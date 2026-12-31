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
  access-check     every Access-protected entry's rule in --config-file makes
                   cloudflared require a valid Access token for it
                   (originRequest.access: required, teamName, audTag)
  layers           what `status` reports for the tunnel, one layer at a time:
                   zone, each record, the connector (the twin passes its
                   connection count), each loopback origin, each name's local
                   resolution against public DNS, each public name's answer, each
                   Access-protected name's redirect to its team's sign-in

For check, access-check, add, remove, dns-check and layers the effective remote_access JSON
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
# The team name is the label before .cloudflareaccess.com; the audience tag is
# the application's AUD (64 hex digits). Both are rendered into config.yml as
# bare YAML scalars, so nothing that could change its shape is accepted.
TEAM_RE = re.compile(r"^(?!-)[a-z0-9-]{1,63}(?<!-)$")
AUD_RE = re.compile(r"^[A-Za-z0-9-]{1,128}$")
ACCESS_DOMAIN = ".cloudflareaccess.com"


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
        bad = [k for k, rule in (("team", TEAM_RE), ("aud", AUD_RE)) if not rule.match(access[k])]
        if bad:
            return "malformed", ", ".join(bad)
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
            say("OK", f"{name} ({host}): Access-protected (team {detail})")
        elif kind == "malformed":
            failed = True
            say("FAIL", f"{name} ({host}): access {detail} is not a valid value "
                        "(fix: team is the name before .cloudflareaccess.com; aud is the application's audience tag)")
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


# --- layers: what `status` reports, one layer at a time ---------------------------
#
# Each layer names its own failure and fix, and a check that cannot run says
# "not checked" with the reason - never OK. Seams for the tests: RA_CF_API_BASE
# (the API), RA_PUBLIC_BASE (where a public name is fetched over https, with its
# Host header), RA_PUBLIC_HTTP_BASE (the same over plain http; with
# RA_PUBLIC_BASE set and this unset, the http probe is skipped), RA_DOH_URL
# (the public resolver, DNS-over-HTTPS JSON).

STATIC_EXT = (".png", ".jpg", ".jpeg", ".gif", ".webp", ".avif", ".svg", ".ico",
              ".css", ".js", ".woff", ".woff2", ".ttf", ".pdf", ".mp4", ".webm")
ASSET_RE = re.compile(r"""(?:src|href|content)\s*=\s*["']([^"'<>\s]+)["']""", re.I)
ASSET_LIMIT = 5
PAGE_LIMIT = 512 * 1024

def doh_base():
    return os.environ.get("RA_DOH_URL") or "https://cloudflare-dns.com/dns-query"


def plural(n, word):
    return f"{n} {word}" + ("" if n == 1 else "s")


def resolves_locally(host):
    import socket
    try:
        return bool(socket.getaddrinfo(host, 443, proto=socket.IPPROTO_TCP))
    except (OSError, UnicodeError):
        return False


def resolves_publicly(host):
    """True / False from the public resolver; None when it cannot be asked."""
    url = doh_base() + "?" + urllib.parse.urlencode({"name": host, "type": "A"})
    request = urllib.request.Request(url, headers={"Accept": "application/dns-json"})
    try:
        with urllib.request.urlopen(request, timeout=5) as response:
            body = json.loads(response.read() or b"{}")
    except (urllib.error.URLError, OSError, ValueError):
        return None
    return body.get("Status") == 0 and bool(body.get("Answer"))


def public_fetch(host, path="/", scheme="https"):
    """(status, headers, body text) for GET on the public name, no redirects followed;
    (None, reason, '') when nothing answers; None when the http probe is not configured."""
    base = os.environ.get("RA_PUBLIC_BASE")
    if scheme == "http":
        http_base = os.environ.get("RA_PUBLIC_HTTP_BASE")
        if base and not http_base:
            return None
        base = http_base
    url = (base.rstrip("/") if base else f"{scheme}://{host}") + path
    headers = {"User-Agent": "dot-remote-status"}
    if base:
        headers["Host"] = host
    opener = urllib.request.build_opener(_NoRedirect)
    try:
        with opener.open(urllib.request.Request(url, headers=headers), timeout=10) as response:
            return response.status, response.headers, response.read(PAGE_LIMIT).decode("utf-8", "replace")
    except urllib.error.HTTPError as error:
        try:
            text = error.read(4096).decode("utf-8", "replace")
        except OSError:
            text = ""
        return error.code, error.headers, text
    except (urllib.error.URLError, OSError, ValueError) as error:
        return None, str(getattr(error, "reason", error)), ""


def public_answer(host):
    """(HTTP status, Cloudflare error code or '', body) for GET / on the public name; (None, reason, '') if none."""
    status, headers, body = public_fetch(host)
    if status is None:
        return None, headers, ""
    if status >= 400:
        code = re.search(r"Error (1\d{3})", body)
        return status, code.group(1) if code else "", body
    return status, "", body


def asset_paths(html, host):
    """Same-host static files the page links, as paths, first ASSET_LIMIT, in page order."""
    found = []
    for ref in ASSET_RE.findall(html):
        parts = urllib.parse.urlsplit(urllib.parse.urljoin(f"https://{host}/", ref))
        if parts.scheme not in ("http", "https") or parts.hostname != host:
            continue
        if not parts.path.lower().endswith(STATIC_EXT) or parts.path.startswith("/cdn-cgi/"):
            continue  # /cdn-cgi/ is Cloudflare's own, not the site's
        path = parts.path + ("?" + parts.query if parts.query else "")
        if path not in found:
            found.append(path)
        if len(found) == ASSET_LIMIT:
            break
    return found


def age_text(seconds):
    if seconds < 3600:
        return f"{seconds // 60}m"
    if seconds < 86400:
        return f"{seconds // 3600}h {seconds % 3600 // 60:02d}m"
    return f"{seconds // 86400}d {seconds % 86400 // 3600}h"


def tcp_open(port):
    import socket
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=3):
            return True
    except OSError:
        return False


def layer_zone(tunnel_id):
    """Zone line; returns (zone_name, zone_id, token) or (None, None, None)."""
    creds = read_token()
    if not creds:
        say("WARN", f"zone: not checked (no usable API token in {cert_path().name}; operator step: cloudflared tunnel login)")
        return None, None, None
    zone_id, token = creds
    status, body = api("GET", f"/zones/{zone_id}", token)
    result = body.get("result") if isinstance(body, dict) else None
    if status != 200 or not isinstance(result, dict):
        reason = {0: "the Cloudflare API did not answer", 401: "the cert.pem token was refused",
                  403: "the cert.pem token may not read the zone"}.get(status, f"the Cloudflare API answered {status}")
        say("WARN", f"zone: not checked ({reason})")
        return None, None, None
    name = result.get("name", "?")
    state = result.get("status", "?")
    if state == "active":
        say("OK", f"zone {name}: active")
    elif state in ("pending", "initializing"):
        servers = ", ".join(result.get("name_servers") or []) or "the ones the dashboard shows"
        say("FAIL", f"zone {name}: {state} - nameservers not switched yet "
                    f"(fix: at your registrar, set the nameservers to {servers}; activation can take hours)")
    else:
        say("FAIL", f"zone {name}: {state} (fix: check the zone in the Cloudflare dashboard)")
    return name, zone_id, token


def layer_records(entries, tunnel_id, zone_name, zone_id, token):
    target = f"{tunnel_id}.cfargotunnel.com"
    failed = False
    for name, host in entries:
        if not zone_name:
            say("WARN", f"record {host}: not checked (the zone could not be read)")
            continue
        if host != zone_name and not host.endswith("." + zone_name):
            say("WARN", f"record {host}: not checked (outside the zone {zone_name} that cert.pem can read)")
            continue
        status, body = api("GET", f"/zones/{zone_id}/dns_records", token, {"name": host})
        records = body.get("result") if isinstance(body, dict) else None
        if status != 200 or not isinstance(records, list):
            say("WARN", f"record {host}: not checked (the Cloudflare API answered {status or 'nothing'})")
            continue
        if any(r.get("type") == "CNAME" and r.get("content") == target for r in records):
            say("OK", f"record {host}: CNAME to this tunnel")
        elif records:
            failed = True
            say("FAIL", f"record {host}: exists but does not point at this tunnel "
                        f"(fix: in the dashboard, DNS > Records > {host}, point it at {target})")
        else:
            failed = True
            say("FAIL", f"record {host}: missing (fix: cloudflared tunnel route dns {tunnel_id} {host})")
    return failed


def layer_connector(count):
    if count < 0:
        say("WARN", "connector: not checked (cloudflared tunnel info could not run; operator step: cloudflared tunnel login)")
        return False
    if count == 0:
        say("FAIL", "connector: no connections (fix: dot remote tunnel service, elevated)")
        return True
    say("OK", f"connector: connected ({plural(count, 'connection')})")
    return False


def layer_origins(ingress):
    failed = False
    for name in sorted(ingress):
        entry = ingress[name] if isinstance(ingress[name], dict) else {}
        service = entry.get("service", "")
        match = SERVICE_RE.match(service)
        if not match or match.group(2) != "127.0.0.1":
            say("WARN", f"origin {name}: not checked ({service or 'no service'} is not a loopback origin)")
            continue
        port = int(match.group(3))
        if match.group(1) in ("http", "https"):
            up = probe_origin(service) != "down"
        else:
            up = tcp_open(port)
        if up:
            say("OK", f"origin {name} (127.0.0.1:{port}): answers")
        else:
            failed = True
            say("FAIL", f"origin {name} (127.0.0.1:{port}): nothing answers (fix: start the app on that port)")
    return failed


def layer_public(name, host):
    status, detail, body = public_answer(host)
    if status is None:
        say("FAIL", f"public {host}: no answer ({detail})")
        return True
    if status == 530 or detail == "1033":
        say("FAIL", f"public {host}: Cloudflare cannot reach the tunnel (HTTP {status}"
                    f"{', error ' + detail if detail else ''}) (fix: dot remote tunnel service, elevated)")
        return True
    if status in (502, 504):
        say("FAIL", f"public {host}: the tunnel answered but the origin did not (HTTP {status}) "
                    f"(fix: start the app behind {name}, then rerun status)")
        return True
    if status >= 500:
        say("FAIL", f"public {host}: answers HTTP {status}")
        return True
    say("OK", f"public {host}: answers HTTP {status}")
    if 200 <= status < 300:
        layer_assets(host, body)
        layer_observed(host, body)
    return False


def layer_access(name, host, team):
    """An Access-protected name, asked from outside with no token: Cloudflare's
    edge must answer with the redirect to the team's sign-in, before the tunnel
    or the origin is involved. The origin's own X-Requires-Access header in the
    answer means a request without a sign-in reached it. Whether a permitted
    identity gets in stays the operator's check: sign in once."""
    status, headers, body = public_fetch(host)
    sign_in = f"https://{team}{ACCESS_DOMAIN}"
    if status is None:
        say("FAIL", f"access {host}: no answer ({headers})")
        return True
    if (headers.get(REQUIRES_ACCESS) or "").strip() == "1":
        say("FAIL", f"access {host}: the origin answered a request without an Access sign-in (HTTP {status}) "
                    f"(fix: stop the app behind {name}; create the Access application for exactly {host}, "
                    "then rerun status)")
        return True
    location = headers.get("Location") or ""
    target = urllib.parse.urlsplit(location)
    if 300 <= status < 400 and target.scheme == "https" and target.netloc == f"{team}{ACCESS_DOMAIN}" \
            and target.path.startswith("/cdn-cgi/access/login"):
        say("OK", f"access {host}: asks for the Access sign-in ({team}{ACCESS_DOMAIN})")
        return False
    if 300 <= status < 400 and target.netloc.endswith(ACCESS_DOMAIN):
        say("FAIL", f"access {host}: asks for another team's sign-in ({target.netloc}) "
                    f"(fix: set access.team to the team that owns the application, or move it to {sign_in})")
        return True
    if 200 <= status < 300:
        say("FAIL", f"access {host}: answers HTTP {status} without asking for the Access sign-in "
                    f"(fix: create the Access application for exactly {host} in team {team}, then rerun status)")
        return True
    code = re.search(r"Error (1\d{3})", body or "")
    say("FAIL", f"access {host}: answers HTTP {status}{', error ' + code.group(1) if code else ''}"
                f"{' (redirect to ' + target.netloc + ')' if target.netloc else ''} instead of the Access sign-in; "
                f"closed, but nobody can sign in (fix: create the Access application for exactly {host} "
                f"in team {team}, then rerun status)")
    return True


def layer_assets(host, html):
    """A hint, never a verdict: static files Cloudflare's edge serves from its cache.
    A file replaced under the same name stays old there until the cache lets it go."""
    hits = []
    paths = asset_paths(html, host)
    for path in paths:
        status, headers, _ = public_fetch(host, path)
        if status is None or not 200 <= status < 300:
            continue
        if (headers.get("cf-cache-status") or "").upper() != "HIT":
            continue
        try:
            age = int(headers.get("Age") or "")
        except ValueError:
            age = -1
        hits.append((age, path))
    if not hits:
        return
    age, path = max(hits)
    held = f"cached for {age_text(age)}" if age >= 0 else "no Age given"
    say("WARN", f"cache {host}: {len(hits)} of {plural(len(paths), 'static file')} served from Cloudflare's cache "
                f"(oldest: {path}, {held}) - a file replaced under the same name stays old there; give it a new "
                f"address or a query such as ?v=2 (purging needs an API token with Cache Purge; the tunnel "
                f"certificate cannot purge)")


def layer_observed(host, html):
    """What the public name shows of the two zone settings, read from its answers."""
    probe = public_fetch(host, "/", "http")
    if probe is not None:
        status, headers, _ = probe
        location = (headers.get("Location") or "") if status is not None else ""
        if status is None:
            say("WARN", f"public http://{host}: not checked (no answer: {headers})")
        elif 300 <= status < 400 and location.startswith("https://"):
            say("OK", f"public http://{host}: redirects to https")
        else:
            say("WARN", f"public http://{host}: answers HTTP {status} without a redirect to https "
                        f"(fix: SSL/TLS > Edge Certificates > Always Use HTTPS, on)")
    if "email-decode" in html or "__cf_email__" in html:
        say("WARN", f"public {host}: the page carries Cloudflare's email-decode script - Email Address "
                    f"Obfuscation rewrites the addresses in its HTML (fix: Scrape Shield > Email Address "
                    f"Obfuscation, off)")


ZONE_SETTINGS = (
    ("always_use_https", "Always Use HTTPS", "on", "SSL/TLS > Edge Certificates > Always Use HTTPS"),
    ("email_obfuscation", "Email Address Obfuscation", "off", "Scrape Shield > Email Address Obfuscation"),
)


def cf_bin():
    """The Cloudflare CLI to ask (#531), or None. RA_CF_BIN overrides (empty: none -
    the tests); on WSL a cf under /mnt is the Windows copy, not this side's."""
    import shutil
    if "RA_CF_BIN" in os.environ:
        return os.environ["RA_CF_BIN"] or None
    found = shutil.which("cf")
    if not found or found.startswith("/mnt/"):
        return None
    return found


def cf_setting(binary, zone_name, key):
    """(value, '') from `cf zones settings get KEY --zone ZONE`; (None, reason) when it cannot say.
    Only the value is read: cf prints nothing about the account here, and nothing else is kept."""
    import subprocess
    try:
        done = subprocess.run([binary, "zones", "settings", "get", key, "--zone", zone_name, "-q"],
                              stdin=subprocess.DEVNULL, capture_output=True, text=True,
                              encoding="utf-8", errors="replace", timeout=30)
    except (OSError, subprocess.SubprocessError) as error:
        return None, f"cf did not run: {type(error).__name__}"
    if done.returncode == 0:
        try:
            value = json.loads(done.stdout).get("value")
        except (ValueError, AttributeError):
            value = None
        if value in ("on", "off"):
            return value, ""
        return None, "cf answered without an on/off value"
    try:
        message = json.loads(done.stderr.strip().splitlines()[-1])["error"]["message"]
    except (ValueError, KeyError, IndexError, TypeError):
        message = f"exit {done.returncode}"
    if re.search(r"auth|login|token|credential", message, re.I):
        message += "; operator step: cf auth login"
    return None, f"cf could not: {message[:160]}"


def layer_zone_settings(zone_name, zone_id, token):
    """The two zone settings that decide whether a published name is clean. Read
    with the cert token when it may, else with a signed-in cf (#531); otherwise
    "not checked", naming the dashboard path and the cf command."""
    binary = cf_bin() if zone_name else None
    for key, label, clean, where in ZONE_SETTINGS:
        value, source, reason = None, "", ""
        if zone_id:
            status, body = api("GET", f"/zones/{zone_id}/settings/{key}", token)
            result = body.get("result") if isinstance(body, dict) and status == 200 else None
            if isinstance(result, dict) and result.get("value") in ("on", "off"):
                value = result["value"]
        if value is None and binary:
            value, reason = cf_setting(binary, zone_name, key)
            source = " (read with cf)"
        fix = (f"{where}, {clean}; or: cf zones settings edit {key} --zone {zone_name} "
               f"--body '{{\"value\":\"{clean}\"}}'") if zone_name else f"{where}, {clean}"
        if value is None:
            why = "the tunnel certificate cannot read zone settings"
            why += f"; {reason}" if reason else ("; cf is not installed" if zone_name and not binary else "")
            say("WARN", f"zone setting {label}: not checked ({why}; dashboard: {where})")
        elif value == clean:
            say("OK", f"zone setting {label}: {value}{source}")
        else:
            say("WARN", f"zone setting {label}: {value}{source} (fix: {fix})")


def layer_cache(host):
    """A name the public resolver knows but this machine does not: the local cache."""
    if resolves_locally(host):
        return False, True
    public = resolves_publicly(host)
    if public is None:
        say("WARN", f"dns {host}: does not resolve here; the public resolver could not be asked, so the cause was not checked")
    elif public:
        say("FAIL", f"dns {host}: resolves publicly but not here - a stale negative answer in a local cache "
                    "(fix: dot remote tunnel service, elevated, flushes it; or ipconfig /flushdns in an elevated "
                    "terminal on Windows, sudo resolvectl flush-caches on Linux; "
                    "a router's own resolver keeps it until its TTL ends)")
    else:
        say("FAIL", f"dns {host}: not in public DNS yet (see its record line; a new record can take a few minutes)")
    return True, False


def layers(remote, connections_count):
    tunnel = (remote or {}).get("tunnel") or {}
    tunnel_id = tunnel.get("id") or ""
    if not tunnel_id:
        say("WARN", "tunnel layers: not checked (no tunnel id under [data.remote_access.tunnel])")
        return 0
    ingress = tunnel.get("ingress") or {}
    entries = [(n, ingress[n].get("hostname", "")) for n in sorted(ingress)
               if isinstance(ingress[n], dict) and ingress[n].get("hostname")]
    failed = False
    zone_name, zone_id, token = layer_zone(tunnel_id)
    failed |= layer_records(entries, tunnel_id, zone_name, zone_id, token)
    failed |= layer_connector(connections_count)
    failed |= layer_origins(ingress)
    public = False
    for name, host in entries:
        missing, local = layer_cache(host)
        failed |= missing
        kind, detail = exposure(ingress[name])
        if kind == "public":
            public = True
            if local:
                failed |= layer_public(name, host)
        elif kind == "access" and local:
            failed |= layer_access(name, host, detail)
    if public:
        layer_zone_settings(zone_name, zone_id, token)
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
        if not TEAM_RE.match(args.access_team):
            raise Refused("--access-team is the team name before .cloudflareaccess.com "
                          "(lowercase letters, digits and hyphens)")
        if not AUD_RE.match(args.access_aud):
            raise Refused("--access-aud is the Access application's audience tag (letters and digits)")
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


INGRESS_HOST = re.compile(r"^[ \t]*-[ \t]+hostname:[ \t]*(\S+)[ \t]*$")
INGRESS_OTHER = re.compile(r"^[ \t]*-[ \t]+[A-Za-z]+:")
RULE_KEY = re.compile(r"^[ \t]+(required|teamName|audTag):[ \t]*(\S*)[ \t]*$")
LIST_ITEM = re.compile(r"^[ \t]+-[ \t]+([A-Za-z0-9-]+)[ \t]*$")


def access_rules(text):
    """{hostname: (required, teamName, [audTag...])} from a config.yml in the
    shape tunnel render writes; a rule written some other way reads as absent,
    which fails closed."""
    rules, host, in_aud = {}, None, False
    for line in text.splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        match = INGRESS_HOST.match(line)
        if match:
            host, in_aud = match.group(1), False
            rules[host] = [False, "", []]
        elif INGRESS_OTHER.match(line) or not line[0].isspace():
            host, in_aud = None, False      # the catch-all rule, or a top-level key
        elif host is None:
            continue
        elif RULE_KEY.match(line):
            key, value = RULE_KEY.match(line).groups()
            in_aud = key == "audTag"
            if key == "required":
                rules[host][0] = value == "true"
            elif key == "teamName":
                rules[host][1] = value
        elif in_aud and LIST_ITEM.match(line):
            rules[host][2].append(LIST_ITEM.match(line).group(1))
        else:
            in_aud = False
    return {h: tuple(r) for h, r in rules.items()}


def access_check(remote, config_file):
    """Every Access-protected website's ingress rule makes cloudflared itself
    require a valid Access token (originRequest.access: required, teamName,
    audTag), so the name stays closed even when the Access application is
    missing or wrong. Cloudflare documents that check for HTTP requests only:
    an Access-protected ssh/rdp/tcp entry is named as guarded at the edge
    alone. Findings name the entry, never the config's lines."""
    ingress = ((remote or {}).get("tunnel") or {}).get("ingress") or {}
    declared = {name: entry for name, entry in sorted(ingress.items())
                if isinstance(entry, dict) and exposure(entry)[0] == "access"}
    wanted = {}
    for name, entry in declared.items():
        if str(entry.get("service", "")).startswith(("http://", "https://")):
            wanted[name] = entry
        else:
            say("WARN", f"tunnel validate: access - {name} ({entry.get('hostname', '')}): not a website, so "
                        "cloudflared does not check its Access token; Cloudflare's edge alone guards it")
    if not wanted:
        return 0
    try:
        rules = access_rules(Path(config_file).read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError):
        say("FAIL", f"tunnel validate: access - {config_file} could not be read (fix: dot remote tunnel render)")
        return 1
    failed = False
    for name, entry in wanted.items():
        host, access = entry.get("hostname", ""), entry["access"]
        required, team, auds = rules.get(host, (False, "", []))
        if not required:
            failed = True
            say("FAIL", f"tunnel validate: access - {name} ({host}) is Access-protected, but its rule does not "
                        "make cloudflared require the Access token (fix: dot remote tunnel render, "
                        "then dot remote tunnel service)")
        elif team != access["team"] or access["aud"] not in auds:
            failed = True
            say("FAIL", f"tunnel validate: access - {name} ({host}): the rule's team or audience tag differs "
                        "from its access table (fix: dot remote tunnel render, then dot remote tunnel service)")
        else:
            say("OK", f"tunnel validate: access - {name} ({host}): cloudflared requires its Access token")
    return 1 if failed else 0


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
    p_access = sub.add_parser("access-check")
    p_access.add_argument("--config-file", required=True)
    p_layers = sub.add_parser("layers")
    p_layers.add_argument("--connections", type=int, default=-1,
                          help="live connections the twin read; -1 when it could not read them")
    args = parser.parse_args()
    if args.action == "system-stage":
        return system_stage(args)
    if args.action == "connections":
        return connections(sys.stdin.buffer.read().decode("utf-8-sig"))
    remote = json.loads(sys.stdin.buffer.read().decode("utf-8-sig") or "{}")
    if args.action == "check":
        return check(remote)
    if args.action == "access-check":
        return access_check(remote, args.config_file)
    if args.action == "layers":
        return layers(remote, args.connections)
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
