#!/usr/bin/env python3
"""Tunnel ingress adapter shared by both `dot remote` twins (#541).

The twins keep what is platform-specific (rendering config.yml, running
cloudflared, the service). This file owns what must behave the same on every
platform:

  check            the exposure rule: every ingress entry is declared public or
                   Access-protected, never neither (and never both); a public
                   entry must be a website whose origin does not answer with
                   X-Requires-Access: 1
  add NAME ...     write one [data.remote_access.tunnel.ingress.NAME] entry into
                   the local chezmoi.toml; a second identical add changes nothing
  remove NAME      delete the entry's DNS record (Cloudflare API, with the token
                   cloudflared stored in cert.pem) and the entry
  dns-check NAME   is the entry's DNS record there (read-only API lookup)
  system-stage     copy cert.pem, the tunnel credentials and the rendered
                   config.yml from the user's .cloudflared into the directory a
                   system service reads, with credentials-file pointing at the
                   copy; files already identical are not rewritten
  connections      count the live connections in `cloudflared tunnel info
                   --output json` (stdin); prints the number

For check, add, remove and dns-check the effective remote_access JSON
(`chezmoi data`) arrives on stdin, as for remote_keys.py; system-stage reads
no stdin, so it also runs elevated where chezmoi is not available. Lines for a person go to stdout as `OK|WARN|FAIL<TAB>text`; the
twin prints them with its own markers. Exit codes: 0 done (or a clean check),
1 refused or failed, 3 nothing to change, 4 record absent, 5 check unavailable.
No output ever carries the API token, the cert, or the credentials file.
"""
import argparse
import base64
import copy
import json
import os
from pathlib import Path
import re
import sys
import tomllib
import urllib.error
import urllib.parse
import urllib.request

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent / "lib"))
from ssh_authorization import FileSnapshot, FileWriteError, PermissionPolicy, replace_authorization  # noqa: E402

UNCHANGED, ABSENT, UNAVAILABLE = 3, 4, 5
NAME_RE = re.compile(r"^[A-Za-z0-9_-]{1,63}$")
LABEL_RE = re.compile(r"^(?!-)[a-z0-9-]{1,63}(?<!-)$")
SERVICE_RE = re.compile(r"^(http|https|ssh|rdp|tcp)://([^/:]+):([0-9]{1,5})(/.*)?$")
ACCESS_KEYS = ("team", "aud")


def say(kind, text):
    print(f"{kind}\t{text}", flush=True)


class Refused(ValueError):
    pass


# --- the exposure rule -------------------------------------------------------

def exposure(entry):
    """('public' | 'access' | 'neither' | 'both' | 'incomplete', detail)."""
    public = entry.get("public") is True
    access = entry.get("access")
    declared = isinstance(access, dict) and any(access.get(k) for k in ACCESS_KEYS)
    if public and declared:
        return "both", ""
    if public:
        return "public", ""
    if declared:
        missing = [k for k in ACCESS_KEYS if not isinstance(access.get(k), str) or not access.get(k)]
        if missing:
            return "incomplete", ", ".join(missing)
        return "access", access["team"]
    return "neither", ""


REQUIRES_ACCESS = "X-Requires-Access"


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def probe_origin(service):
    """'requires-access' | 'open' | 'down' for an http(s) loopback origin.

    One GET to /, redirects not followed (a 3xx still carries the header), TLS
    not verified (the origin is on 127.0.0.1 and often has a private CA). An
    origin that wants Access in front of it says so with X-Requires-Access: 1
    on every answer; nothing else about it is assumed.
    """
    import ssl
    context = ssl.create_default_context()
    context.check_hostname = False
    context.verify_mode = ssl.CERT_NONE
    opener = urllib.request.build_opener(_NoRedirect, urllib.request.HTTPSHandler(context=context))
    url = service.rstrip("/") + "/" if "/" not in service.split("://", 1)[1] else service
    try:
        with opener.open(urllib.request.Request(url, method="GET"), timeout=5) as response:
            headers = response.headers
    except urllib.error.HTTPError as error:
        headers = error.headers
    except (urllib.error.URLError, OSError, ValueError):
        return "down"
    return "requires-access" if (headers.get(REQUIRES_ACCESS) or "").strip() == "1" else "open"


def check(remote):
    ingress = ((remote or {}).get("tunnel") or {}).get("ingress") or {}
    failed = False
    for name in sorted(ingress):
        entry = ingress[name] if isinstance(ingress[name], dict) else {}
        host = entry.get("hostname", "?")
        kind, detail = exposure(entry)
        if kind == "public":
            service = entry.get("service", "")
            origin = probe_origin(service) if service.startswith(("http://", "https://")) else "not-web"
            if origin == "requires-access":
                failed = True
                say("FAIL", f"{name} ({host}): declared public, but its origin asks for Cloudflare Access "
                            f"({REQUIRES_ACCESS}: 1) (fix: dot remote tunnel remove {name}, then add it with the Access flags)")
            elif origin == "not-web":
                failed = True
                say("FAIL", f"{name} ({host}): declared public, but {service.split(':', 1)[0]} is not a website "
                            "(fix: public is for http or https previews; protect it with Access)")
            elif origin == "down":
                say("WARN", f"{name} ({host}): declared public; its origin did not answer, so its kind was not checked")
            else:
                say("OK", f"{name} ({host}): declared public")
        elif kind == "access":
            say("WARN", f"{name} ({host}): Access-protected by declaration (team {detail}); "
                        "the Access check itself is not run yet (#420)")
        elif kind == "both":
            failed = True
            say("FAIL", f"{name} ({host}): declared both public and Access-protected "
                        "(fix: keep public = true or the access table, not both)")
        elif kind == "incomplete":
            failed = True
            say("FAIL", f"{name} ({host}): access table is missing {detail} "
                        "(fix: set access.team and access.aud from the Access application)")
        else:
            failed = True
            say("FAIL", f"{name} ({host}): neither declared public nor Access-protected "
                        f"(fix: public = true for a client preview, or an access table with team and aud; "
                        f"never public for an agent backend)")
    return 1 if failed else 0


# --- validation ----------------------------------------------------------------

def valid_hostname(host):
    if not host or len(host) > 253 or host != host.lower():
        return False
    labels = host.split(".")
    return len(labels) >= 2 and all(LABEL_RE.match(label) for label in labels)


def validate_entry(name, hostname, service):
    if not NAME_RE.match(name or ""):
        raise Refused(f"invalid name {name!r}: use letters, digits, - and _ (up to 63)")
    if not valid_hostname(hostname):
        raise Refused(f"invalid hostname {hostname!r}: a lower-case DNS name such as preview.example.com")
    match = SERVICE_RE.match(service or "")
    if not match:
        raise Refused(f"invalid service {service!r}: use scheme://127.0.0.1:PORT (http, https, ssh, rdp or tcp)")
    if match.group(2) != "127.0.0.1":
        raise Refused(f"service {service!r} is not on 127.0.0.1: the origin must stay on loopback")
    if not 0 < int(match.group(3)) < 65536:
        raise Refused(f"service {service!r} has no valid port")


# --- chezmoi.toml editing ---------------------------------------------------------

def ingress_of(document):
    return document.get("data", {}).get("remote_access", {}).get("tunnel", {}).get("ingress", {})


def toml_str(value):
    # Hostnames, services and Access values are ASCII; json.dumps writes a valid
    # TOML basic string for them.
    return json.dumps(value)


def entry_block(name, entry):
    head = f"[data.remote_access.tunnel.ingress.{name}]"
    keys = [(k, entry[k]) for k in ("hostname", "service", "public") if k in entry]
    width = max(len(k) for k, _ in keys)
    lines = ["", head]
    for key, value in keys:
        rendered = "true" if value is True else toml_str(value)
        lines.append(f"  {key.ljust(width)} = {rendered}")
    if "access" in entry:
        lines += ["", f"[data.remote_access.tunnel.ingress.{name}.access]"]
        for key in ACCESS_KEYS:
            lines.append(f"  {key.ljust(4)} = {toml_str(entry['access'][key])}")
    return "\n".join(lines) + "\n"


def drop_entry(document, name):
    """The document without ingress NAME. With no entry left the ingress table
    goes too: TOML has no header-less way to keep an empty one."""
    tunnel = document["data"]["remote_access"]["tunnel"]
    del tunnel["ingress"][name]
    if not tunnel["ingress"]:
        del tunnel["ingress"]
    return document


def remove_tables(text, name):
    """Drop the [..ingress.NAME] table and its sub-tables from TOML text."""
    header = re.compile(r"^[ \t]*\[\s*data\.remote_access\.tunnel\.ingress\." + re.escape(name) +
                        r"(\.[A-Za-z0-9_-]+)*\s*\][ \t]*(#.*)?$")
    any_header = re.compile(r"^[ \t]*\[")
    out, skipping = [], False
    for line in text.splitlines(keepends=True):
        bare = line.rstrip("\r\n")
        if header.match(bare):
            skipping = True
            while out and not out[-1].strip():
                out.pop()
            continue
        if skipping and any_header.match(bare):
            skipping = False
            out.append("\n")
        if not skipping:
            out.append(line)
    return "".join(out)


def edit_config(snapshot, updated, expected):
    try:
        parsed = tomllib.loads(updated)
    except tomllib.TOMLDecodeError as error:
        raise Refused(f"the edit would not parse ({error}); edit chezmoi.toml by hand") from error
    if parsed != expected:
        raise Refused("this chezmoi.toml declares the tunnel in a shape this edit cannot change safely "
                      "(inline or dotted tables); edit it by hand")
    try:
        backup = replace_authorization(snapshot, updated, PermissionPolicy("copy"))
    except FileWriteError as error:
        raise Refused(str(error)) from error
    if backup:
        say("OK", f"configuration backup: {backup}")


def load_local(config, remote):
    snapshot = FileSnapshot.read(config)
    if snapshot.data is None:
        raise Refused(f"no chezmoi config at {config}")
    text = snapshot.data.decode("utf-8")
    document = tomllib.loads(text)
    local_tunnel = document.get("data", {}).get("remote_access", {}).get("tunnel", {})
    if local_tunnel != ((remote or {}).get("tunnel") or {}):
        raise Refused("the effective tunnel configuration differs from the local chezmoi.toml; no changes made")
    if not local_tunnel.get("id"):
        raise Refused("no tunnel id: run cloudflared tunnel create, then set id under [data.remote_access.tunnel]")
    return snapshot, text, document


def add(args, remote):
    validate_entry(args.name, args.hostname, args.service)
    entry = {"hostname": args.hostname, "service": args.service}
    if args.public:
        if args.access_team or args.access_aud:
            raise Refused("choose --public or the Access flags, not both")
        entry["public"] = True
    elif args.access_team and args.access_aud:
        entry["access"] = {"team": args.access_team, "aud": args.access_aud}
    else:
        raise Refused(f"{args.name}: an entry is declared public or Access-protected, never neither. "
                      "Add --public for a client preview of a site (never an agent backend), "
                      "or --access-team and --access-aud from its Access application")
    snapshot, text, document = load_local(Path(args.config), remote)
    ingress = ingress_of(document)
    if args.name in ingress:
        if ingress[args.name] == entry:
            say("OK", f"{args.name}: already declared ({args.hostname})")
            return UNCHANGED
        raise Refused(f"{args.name} already exists with other settings; run: dot remote tunnel remove {args.name}")
    for other, existing in ingress.items():
        if isinstance(existing, dict) and existing.get("hostname") == args.hostname:
            raise Refused(f"{args.hostname} is already declared as {other}")
    if args.public:
        if not args.service.startswith(("http://", "https://")):
            raise Refused(f"--public is for a website preview: {args.service} is not http or https; "
                          "protect it with --access-team and --access-aud")
        origin = probe_origin(args.service)
        if origin == "requires-access":
            raise Refused(f"{args.service} asks for Cloudflare Access ({REQUIRES_ACCESS}: 1); "
                          "use --access-team and --access-aud instead of --public")
        if origin == "down" and not args.origin_down:
            raise Refused(f"{args.service} did not answer, so whether it may be public cannot be checked; "
                          "start it and retry, or pass --origin-down to declare it anyway")
        if origin == "down":
            say("WARN", f"{args.name}: origin not answering; declared public without the check (--origin-down)")
    expected = copy.deepcopy(document)
    expected["data"]["remote_access"]["tunnel"].setdefault("ingress", {})[args.name] = entry
    edit_config(snapshot, text.rstrip("\n") + "\n" + entry_block(args.name, entry), expected)
    say("OK", f"{args.name}: declared {args.hostname} -> {args.service}"
              f" ({'public' if args.public else 'Access-protected'})")
    return 0


def remove(args, remote):
    snapshot, text, document = load_local(Path(args.config), remote)
    ingress = ingress_of(document)
    if args.name not in ingress:
        say("OK", f"{args.name}: not declared, nothing to remove")
        return UNCHANGED
    host = ingress[args.name].get("hostname", "")
    tunnel_id = document["data"]["remote_access"]["tunnel"]["id"]
    record = dns_delete(host, tunnel_id) if host else ABSENT
    expected = drop_entry(copy.deepcopy(document), args.name)
    edit_config(snapshot, remove_tables(text, args.name), expected)
    say("OK", f"{args.name}: entry removed")
    return 1 if record == UNAVAILABLE else 0


# --- Cloudflare API, through the token in cert.pem --------------------------------

def api_base():
    return os.environ.get("RA_CF_API_BASE", "https://api.cloudflare.com/client/v4").rstrip("/")


def cert_path():
    for value in (os.environ.get("RA_CF_CERT"), os.environ.get("TUNNEL_ORIGIN_CERT")):
        if value:
            return Path(value)
    home = os.environ.get("HOME") or os.environ.get("USERPROFILE") or str(Path.home())
    return Path(home) / ".cloudflared" / "cert.pem"


def read_token():
    """(zone_id, api_token) from cert.pem's ARGO TUNNEL TOKEN block, or None."""
    path = cert_path()
    try:
        text = path.read_text(encoding="ascii")
    except (OSError, UnicodeDecodeError):
        return None
    match = re.search(r"-----BEGIN ARGO TUNNEL TOKEN-----(.+?)-----END ARGO TUNNEL TOKEN-----", text, re.S)
    if not match:
        return None
    try:
        token = json.loads(base64.b64decode("".join(match.group(1).split())))
    except (ValueError, json.JSONDecodeError):
        return None
    if not isinstance(token, dict) or not token.get("zoneID") or not token.get("apiToken"):
        return None
    return token["zoneID"], token["apiToken"]


def api(method, path, token, query=None):
    url = api_base() + path + ("?" + urllib.parse.urlencode(query) if query else "")
    request = urllib.request.Request(url, method=method, headers={
        "Authorization": "Bearer " + token, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(request, timeout=15) as response:
            return response.status, json.loads(response.read() or b"{}")
    except urllib.error.HTTPError as error:
        return error.code, {}
    except (urllib.error.URLError, OSError, ValueError):
        return 0, {}


def find_records(host, tunnel_id):
    """(status, [record ids pointing at this tunnel], other_content) or UNAVAILABLE reason."""
    creds = read_token()
    if not creds:
        return None, f"no usable API token in {cert_path().name} (run cloudflared tunnel login)"
    zone, token = creds
    status, body = api("GET", f"/zones/{zone}/dns_records", token, {"name": host})
    if status != 200 or not isinstance(body.get("result"), list):
        reason = {0: "the Cloudflare API did not answer", 403: "the cert.pem token may not read DNS records",
                  401: "the cert.pem token was refused"}.get(status, f"the Cloudflare API answered {status}")
        return None, reason
    target = f"{tunnel_id}.cfargotunnel.com"
    ours = [r.get("id") for r in body["result"] if r.get("type") == "CNAME" and r.get("content") == target]
    others = [r for r in body["result"] if r.get("content") != target]
    return (zone, token, ours, others), ""


def dns_check(host, tunnel_id):
    found, reason = find_records(host, tunnel_id)
    if found is None:
        say("WARN", f"{host}: DNS record not checked ({reason})")
        return UNAVAILABLE
    _, _, ours, others = found
    if ours:
        say("OK", f"{host}: DNS record points at the tunnel")
        return 0
    if others:
        say("FAIL", f"{host}: a DNS record exists but does not point at this tunnel (fix it in the dashboard)")
        return 1
    say("WARN", f"{host}: no DNS record")
    return ABSENT


def dns_delete(host, tunnel_id):
    manual = f"delete it in the Cloudflare dashboard: DNS > Records > {host}"
    found, reason = find_records(host, tunnel_id)
    if found is None:
        say("FAIL", f"{host}: DNS record not deleted ({reason}); {manual}")
        return UNAVAILABLE
    zone, token, ours, others = found
    if others and not ours:
        say("WARN", f"{host}: its DNS record does not point at this tunnel, so it was left alone")
        return ABSENT
    if not ours:
        say("OK", f"{host}: no DNS record to delete")
        return ABSENT
    for record_id in ours:
        status, _ = api("DELETE", f"/zones/{zone}/dns_records/{record_id}", token)
        if status != 200:
            say("FAIL", f"{host}: DNS record not deleted (the Cloudflare API answered {status or 'nothing'}); {manual}")
            return UNAVAILABLE
    say("OK", f"{host}: DNS record deleted")
    return 0


TUNNEL_LINE = re.compile(r"^tunnel:[ \t]*([0-9A-Fa-f-]{36})[ \t]*$", re.M)
CREDENTIALS_LINE = re.compile(r"^credentials-file:.*$", re.M)


def _write_private(target, content, secret):
    """Atomic replace; a secret is 0600 before it holds any bytes (POSIX)."""
    tmp = target.with_name(f".{target.name}.tmp-{os.getpid()}")
    flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC | getattr(os, "O_BINARY", 0)
    fd = os.open(tmp, flags, 0o600 if secret else 0o644)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(content)
        os.replace(tmp, target)
    finally:
        if tmp.exists():
            tmp.unlink()


def system_stage(args):
    source, dest = Path(args.source_dir), Path(args.dest_dir)
    config = source / "config.yml"
    # Run as root, a symlink here would copy whatever it points at.
    for name in ("config.yml", "cert.pem"):
        if (source / name).is_symlink():
            raise Refused(f"{source / name} is a symbolic link; the service copies only regular files")
    if not config.is_file():
        raise Refused(f"{config} is missing (run: dot remote tunnel render)")
    text = config.read_text(encoding="utf-8")
    match = TUNNEL_LINE.search(text)
    if not match:
        raise Refused(f"{config} has no tunnel id line (run: dot remote tunnel render)")
    tunnel_id = match.group(1)
    cert, credentials = source / "cert.pem", source / f"{tunnel_id}.json"
    if credentials.is_symlink():
        raise Refused(f"{credentials} is a symbolic link; the service copies only regular files")
    for path, hint in ((cert, "cloudflared tunnel login"), (credentials, "cloudflared tunnel create")):
        if not path.is_file():
            raise Refused(f"{path} is missing (operator step: {hint})")
    staged_credentials = dest / credentials.name
    # A function replacement: a Windows path's backslashes are not escapes.
    staged, count = CREDENTIALS_LINE.subn(lambda _: f"credentials-file: {staged_credentials}", text)
    if count != 1:
        raise Refused(f"{config} must have exactly one credentials-file line (run: dot remote tunnel render)")
    dest.mkdir(parents=True, exist_ok=True)
    changed = 0
    for target, content, secret in ((dest / "cert.pem", cert.read_bytes(), True),
                                    (staged_credentials, credentials.read_bytes(), True),
                                    (dest / "config.yml", staged.encode("utf-8"), False)):
        loose = secret and os.name == "posix" and target.is_file() and target.stat().st_mode & 0o077
        if target.is_file() and target.read_bytes() == content and not loose:
            continue
        _write_private(target, content, secret)
        say("OK", f"{target}: staged")
        changed += 1
    if not changed:
        say("OK", f"{dest}: cert, credentials and config already current")
        return UNCHANGED
    return 0


def connections(raw):
    """Live connections across every connector; pending reconnects do not count."""
    info = json.loads(raw or "{}")
    total = 0
    for connector in info.get("conns") or []:
        for conn in (connector or {}).get("conns") or []:
            if not (conn or {}).get("is_pending_reconnect"):
                total += 1
    print(total)
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="action", required=True)
    sub.add_parser("check")
    p_add = sub.add_parser("add")
    p_add.add_argument("name")
    p_add.add_argument("--hostname", required=True)
    p_add.add_argument("--service", required=True)
    p_add.add_argument("--public", action="store_true")
    p_add.add_argument("--access-team", default="")
    p_add.add_argument("--access-aud", default="")
    p_add.add_argument("--origin-down", action="store_true")
    p_add.add_argument("--config", required=True)
    p_remove = sub.add_parser("remove")
    p_remove.add_argument("name")
    p_remove.add_argument("--config", required=True)
    p_dns = sub.add_parser("dns-check")
    p_dns.add_argument("name")
    p_stage = sub.add_parser("system-stage")
    p_stage.add_argument("--source-dir", required=True)
    p_stage.add_argument("--dest-dir", required=True)
    sub.add_parser("connections")
    args = parser.parse_args()
    if args.action == "system-stage":
        return system_stage(args)
    if args.action == "connections":
        return connections(sys.stdin.buffer.read().decode("utf-8-sig"))
    remote = json.loads(sys.stdin.buffer.read().decode("utf-8-sig") or "{}")
    if args.action == "check":
        return check(remote)
    if args.action == "add":
        return add(args, remote)
    if args.action == "remove":
        return remove(args, remote)
    tunnel = (remote or {}).get("tunnel") or {}
    entry = (tunnel.get("ingress") or {}).get(args.name)
    if not isinstance(entry, dict) or not entry.get("hostname") or not tunnel.get("id"):
        raise Refused(f"{args.name}: not declared")
    return dns_check(entry["hostname"], tunnel["id"])


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, OSError) as error:
        say("FAIL", str(error))
        sys.exit(1)
