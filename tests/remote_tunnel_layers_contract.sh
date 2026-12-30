#!/usr/bin/env bash
# remote_tunnel layers contract (#541): what `dot remote status` reports for
# the tunnel, one layer at a time, each failure with its fix and every check
# that could not run named as not checked. Executed against one fake server
# that plays the Cloudflare API, the public resolver (DNS-over-HTTPS JSON), the
# public site (by Host header) and an open origin:
#   zone       active OK; pending FAILs naming the nameservers to set; no
#              usable cert token is "not checked", and so are the records
#   records    a CNAME to this tunnel OK; one pointing elsewhere FAILs; a
#              missing one FAILs with the route dns fix; a name outside the
#              cert's zone is "not checked"
#   connector  N connections OK (1 connection, singular); 0 FAILs with the
#              tunnel service fix; -1 (lookup could not run) is "not checked"
#   origins    an answering origin OK; a closed port FAILs; a non-loopback
#              service is "not checked"
#   dns        a name the public resolver has but this machine lacks FAILs
#              naming the local cache; a name in neither FAILs as not in DNS
#   public     HTTP 200 OK; 530 / error 1033 FAILs as the tunnel unreachable;
#              502 FAILs as the origin behind it
#   access     (#420) an Access-protected name asked with no token: the redirect
#              to its team's sign-in OK; another team's sign-in FAILs; a 200
#              FAILs as open; an answer carrying the origin's
#              X-Requires-Access: 1 FAILs as reached without a sign-in; any
#              other answer FAILs as closed but with nobody able to sign in
#   cache      same-host static files the page links that Cloudflare serves as
#              cf-cache-status HIT are a hint naming the oldest (by Age), the
#              ?v=2 remedy and that purging needs a Cache Purge token; no HIT,
#              no line; another host's files are not fetched
#   settings   Always Use HTTPS and Email Address Obfuscation: "not checked"
#              naming the dashboard path when the cert token cannot read them
#              (403) and no cf is installed, the value when the token can; a
#              stub cf (#531) is asked next: its value is read "with cf" and
#              the fix names the cf edit command, its failure is "not checked"
#              with cf's own message; http:// answering 200 is named, a
#              redirect to https is OK; the email-decode script is named
#   twins      status prints the layers with the connector count each twin
#              read; add's DNS flush runs resolvectl / ipconfig
#   secrets    no output carries the API token
repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$repo_root/tests/lib.sh"

python="$(command -v python3 || command -v python || true)"
[ -n "$python" ] || skip "python3 not installed"
"$python" -c 'import tomllib' 2>/dev/null || skip "python 3.11+ (tomllib) not installed"

scratch="$(mktemp -d "${TMPDIR:-/tmp}/remote-tunnel-layers-XXXXXX")"
server_pid=''
trap '[ -z "$server_pid" ] || kill "$server_pid" 2>/dev/null; rm -rf "$scratch"' EXIT
scratch_sh="$scratch"
if command -v cygpath >/dev/null 2>&1; then scratch="$(cygpath -m "$scratch")"; fi
helper="$repo_root/scripts/remote_tunnel.py"
tunnel_id='6ff42ae2-765d-4adf-8684-a115a1b92d95'
token='tok-SECRET-DO-NOT-PRINT-0123456789'
all_out=''

cat >"$scratch/fake.py" <<'EOF'
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
mode_file, token, tunnel = sys.argv[1], sys.argv[2], sys.argv[3]
target = tunnel + ".cfargotunnel.com"
records = {"ok.example.com": [{"type": "CNAME", "content": target}],
           "elsewhere.example.com": [{"type": "A", "content": "192.0.2.1"}]}
public_dns = {"stale.example.com"}
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, code, body, ctype="application/json"):
        data = body.encode() if isinstance(body, str) else json.dumps(body).encode()
        self.send_response(code); self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    def do_GET(self):
        mode = dict(line.split("=", 1) for line in open(mode_file).read().split() if "=" in line)
        path = self.path
        if path.startswith("/api/"):
            if self.headers.get("Authorization") != "Bearer " + token: return self.send(401, {})
            if path == "/api/zones/zone-1":
                return self.send(200, {"result": {"name": "example.com", "status": mode.get("zone", "active"),
                                                  "name_servers": ["ana.ns.example.net", "bob.ns.example.net"]}})
            if path.startswith("/api/zones/zone-1/dns_records?"):
                name = path.split("name=", 1)[1].split("&")[0]
                return self.send(200, {"result": records.get(name, [])})
            if path.startswith("/api/zones/zone-1/settings/"):
                key = path.rsplit("/", 1)[1]
                if mode.get("settings", "403") == "403": return self.send(403, {"success": False})
                values = dict(pair.split(":") for pair in mode["settings"].split(","))
                return self.send(200, {"result": {"id": key, "value": values.get(key, "off")}})
            return self.send(404, {})
        if path.startswith("/dns-query?"):
            name = path.split("name=", 1)[1].split("&")[0]
            known = name in public_dns
            return self.send(200, {"Status": 0 if known else 3, "Answer": [{"data": "192.0.2.7"}] if known else []})
        if path.startswith("/http/"):
            if mode.get("http", "200") == "301":
                self.send_response(301); self.send_header("Location", "https://" + self.headers.get("Host") + "/")
                self.send_header("Content-Length", "0"); self.end_headers(); return
            return self.send(200, "plain", "text/html")
        if path.startswith("/pub/"):
            open(mode_file + ".hits", "a").write(path + "\n")
            access = mode.get("access")
            if access in ("redirect", "other"):
                team = "t" if access == "redirect" else "u"
                self.send_response(302)
                self.send_header("Location", f"https://{team}.cloudflareaccess.com/cdn-cgi/access/login/"
                                 + self.headers.get("Host") + "?kid=k&redirect_url=%2F")
                self.send_header("Content-Length", "0"); self.end_headers(); return
            if access == "origin":
                data = b"<html>Odoo sign-in</html>"
                self.send_response(200); self.send_header("X-Requires-Access", "1")
                self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data); return
            if access == "open":
                return self.send(200, "<html>open</html>", "text/html")
            if access == "refused":
                return self.send(403, "Forbidden", "text/plain")
            if path.startswith("/pub/img/") or path.startswith("/pub/site.css"):
                hit = mode.get("cache", "miss") == "hit"
                data = b"asset"
                self.send_response(200); self.send_header("Content-Type", "application/octet-stream")
                self.send_header("cf-cache-status", "HIT" if hit else "MISS")
                if hit: self.send_header("Age", "7380" if "logo" in path else "60")
                self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data); return
            code = int(mode.get("public", "200"))
            if code == 530:
                body = "<html>Error 1033 Argo Tunnel error</html>"
            else:
                body = ('<html><head><link rel="stylesheet" href="/site.css">'
                        '<meta property="og:image" content="https://localhost/img/logo.png">'
                        '<script src="https://cdn.example.net/lib.js"></script></head>'
                        '<body><img src="img/photo.jpg?v=1"><a href="/about">about</a>'
                        + ('<a class="__cf_email__">[email protected]</a>'
                           '<script src="/cdn-cgi/scripts/5c5dd728/cloudflare-static/email-decode.min.js"></script>'
                           if mode.get("email") == "on" else "") + '</body></html>')
            return self.send(code, body, "text/html")
        return self.send(200, "origin", "text/html")
s = HTTPServer(("127.0.0.1", 0), H)
print(s.server_address[1], flush=True)
s.serve_forever()
EOF
printf 'zone=active public=200\n' >"$scratch/mode"
"$python" "$scratch/fake.py" "$scratch/mode" "$token" "$tunnel_id" >"$scratch/port" 2>/dev/null &
server_pid=$!
for _ in $(seq 1 50); do [ -s "$scratch/port" ] && break; sleep 0.1; done
port="$(tr -d '\r\n' <"$scratch/port")"
[ -n "$port" ] || { fail "fake server did not start"; finish; }
closed="$("$python" -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
blob="$("$python" -c 'import base64,json,sys; print(base64.b64encode(json.dumps({"zoneID":"zone-1","accountID":"acct","apiToken":sys.argv[1]}).encode()).decode())' "$token")"
printf -- '-----BEGIN ARGO TUNNEL TOKEN-----\n%s\n-----END ARGO TUNNEL TOKEN-----\n' "$blob" >"$scratch/cert.pem"
# RA_CF_BIN='' keeps the machine's own cf (#531) out: it would ask the real Cloudflare.
export RA_CF_API_BASE="http://127.0.0.1:$port/api" RA_DOH_URL="http://127.0.0.1:$port/dns-query" \
    RA_PUBLIC_BASE="http://127.0.0.1:$port/pub" RA_CF_CERT="$scratch/cert.pem" RA_CF_BIN=''

access='"access":{"team":"t","aud":"a"}'
cat >"$scratch/records.json" <<EOF
{"tunnel":{"id":"$tunnel_id","ingress":{
  "ok":{"hostname":"ok.example.com","service":"http://127.0.0.1:$port",$access},
  "elsewhere":{"hostname":"elsewhere.example.com","service":"http://127.0.0.1:$closed",$access},
  "missing":{"hostname":"missing.example.com","service":"ssh://127.0.0.1:$port",$access},
  "stale":{"hostname":"stale.example.com","service":"http://192.0.2.5:80",$access},
  "outside":{"hostname":"outside.example.org","service":"tcp://127.0.0.1:$closed",$access}}}}
EOF
layers() { # layers JSON-FILE CONNECTIONS -> $out, $rc
    rc=0
    out="$("$python" "$helper" layers --connections "$2" <"$1" 2>&1)" || rc=$?
    all_out="$all_out$out"
}
has() { grep -Fq -- "$1" <<<"$out" && pass || fail "$2: missing '$1' (out: $out)"; }

# --- zone, records, connector, origins, dns -----------------------------------------
layers "$scratch/records.json" 4
[ "$rc" -eq 1 ] && pass || fail "layers: failures must exit 1 (got $rc)"
has 'OK	zone example.com: active' "zone: active"
has 'OK	record ok.example.com: CNAME to this tunnel' "records: ours"
has 'FAIL	record elsewhere.example.com: exists but does not point at this tunnel' "records: pointing elsewhere"
has "FAIL	record missing.example.com: missing (fix: cloudflared tunnel route dns $tunnel_id missing.example.com)" "records: missing, with the fix"
has 'WARN	record outside.example.org: not checked (outside the zone example.com' "records: outside the cert's zone"
has 'OK	connector: connected (4 connections)' "connector: connected"
has "OK	origin ok (127.0.0.1:$port): answers" "origins: http answers"
has "FAIL	origin elsewhere (127.0.0.1:$closed): nothing answers" "origins: closed port"
has "OK	origin missing (127.0.0.1:$port): answers" "origins: tcp answers"
has 'WARN	origin stale: not checked' "origins: non-loopback not checked"
has 'FAIL	dns stale.example.com: resolves publicly but not here' "dns: the local cache is named"
has 'flushdns' "dns: the fix names the flush"
has 'FAIL	dns missing.example.com: not in public DNS yet' "dns: a name in neither"
grep -qE $'^(OK|WARN|FAIL)\tpublic ' <<<"$out" && fail "public: Access-protected names are not fetched here ($out)" || pass

layers "$scratch/records.json" 1
has 'OK	connector: connected (1 connection)' "connector: singular"
layers "$scratch/records.json" 0
has 'FAIL	connector: no connections (fix: dot remote tunnel service, elevated)' "connector: down"
layers "$scratch/records.json" -1
has 'WARN	connector: not checked' "connector: lookup could not run"

printf 'zone=pending public=200\n' >"$scratch/mode"
layers "$scratch/records.json" 4
has 'FAIL	zone example.com: pending - nameservers not switched yet (fix: at your registrar, set the nameservers to ana.ns.example.net, bob.ns.example.net' "zone: pending names the nameservers"
RA_CF_CERT="$scratch/no-cert.pem" layers "$scratch/records.json" 4
has 'WARN	zone: not checked (no usable API token' "zone: no token"
has 'WARN	record ok.example.com: not checked (the zone could not be read)' "records: not checked without the zone"

# --- public answers ---------------------------------------------------------------
cat >"$scratch/public.json" <<EOF
{"tunnel":{"id":"$tunnel_id","ingress":{"site":{"hostname":"localhost","service":"http://127.0.0.1:$port","public":true}}}}
EOF
printf 'zone=active public=200\n' >"$scratch/mode"
layers "$scratch/public.json" 4
has 'OK	public localhost: answers HTTP 200' "public: answers"
grep -qE $'^(OK|WARN|FAIL)\tcache ' <<<"$out" && fail "cache: no HIT must print no cache line ($out)" || pass
has 'WARN	zone setting Always Use HTTPS: not checked (the tunnel certificate cannot read zone settings; cf is not installed; dashboard: SSL/TLS > Edge Certificates > Always Use HTTPS)' "settings: unreadable is not checked, with the path"
has 'WARN	zone setting Email Address Obfuscation: not checked (the tunnel certificate cannot read zone settings; cf is not installed; dashboard: Scrape Shield > Email Address Obfuscation)' "settings: unreadable is not checked, with the path"
grep -qE $'^(OK|WARN|FAIL)\tpublic http://' <<<"$out" && fail "http probe: unconfigured seam must not claim a probe ($out)" || pass
grep -Fq 'cdn.example.net' "$scratch/mode.hits" 2>/dev/null && fail "cache: another host's files must not be fetched" || pass
grep -Fq '/pub/about' "$scratch/mode.hits" 2>/dev/null && fail "cache: a page link is not a static file" || pass

printf 'zone=active public=200 cache=hit http=200 email=on settings=always_use_https:off,email_obfuscation:on\n' >"$scratch/mode"
RA_PUBLIC_HTTP_BASE="http://127.0.0.1:$port/http" layers "$scratch/public.json" 4
[ "$rc" -eq 0 ] && pass || fail "cache and settings are hints, never a failure (got $rc: $out)"
has 'WARN	cache localhost: 3 of 3 static files served from Cloudflare'"'"'s cache (oldest: /img/logo.png, cached for 2h 03m)' "cache: HIT names the oldest by Age"
has 'give it a new address or a query such as ?v=2 (purging needs an API token with Cache Purge' "cache: the remedy and the purge limit"
grep -Fq '/pub/cdn-cgi/' "$scratch/mode.hits" && fail "cache: Cloudflare's own /cdn-cgi/ files are not the site's" || pass
has 'WARN	public http://localhost: answers HTTP 200 without a redirect to https (fix: SSL/TLS > Edge Certificates > Always Use HTTPS, on)' "http probe: 200 without redirect"
has 'WARN	public localhost: the page carries Cloudflare'"'"'s email-decode script' "email: the decode script is named"
has 'WARN	zone setting Always Use HTTPS: off (fix: SSL/TLS > Edge Certificates > Always Use HTTPS, on; or: cf zones settings edit always_use_https --zone example.com --body '"'"'{"value":"on"}'"'"')' "settings: read off, with the cf fix"
has 'WARN	zone setting Email Address Obfuscation: on (fix: Scrape Shield > Email Address Obfuscation, off; or: cf zones settings edit email_obfuscation' "settings: read on"

printf 'zone=active public=200 http=301 settings=always_use_https:on,email_obfuscation:off\n' >"$scratch/mode"
RA_PUBLIC_HTTP_BASE="http://127.0.0.1:$port/http" layers "$scratch/public.json" 4
has 'OK	public http://localhost: redirects to https' "http probe: redirect OK"
has 'OK	zone setting Always Use HTTPS: on' "settings: clean https"
has 'OK	zone setting Email Address Obfuscation: off' "settings: clean email"

# --- an Access-protected name, from outside (#420) ---------------------------------------
cat >"$scratch/access.json" <<EOF
{"tunnel":{"id":"$tunnel_id","ingress":{"signin":{"hostname":"localhost","service":"http://127.0.0.1:$port",$access}}}}
EOF
printf 'zone=active access=redirect\n' >"$scratch/mode"
layers "$scratch/access.json" 4
[ "$rc" -eq 0 ] && pass || fail "access: the sign-in redirect is a pass (got $rc: $out)"
has 'OK	access localhost: asks for the Access sign-in (t.cloudflareaccess.com)' "access: the team's sign-in"
grep -qE $'^(OK|WARN|FAIL)\t(public|cache|zone setting) ' <<<"$out" && fail "access: an Access name gets none of the public-site lines ($out)" || pass
printf 'zone=active access=other\n' >"$scratch/mode"
layers "$scratch/access.json" 4
[ "$rc" -eq 1 ] && pass || fail "access: another team's sign-in fails (got $rc)"
has 'FAIL	access localhost: asks for another team'"'"'s sign-in (u.cloudflareaccess.com)' "access: names the other team"
printf 'zone=active access=open\n' >"$scratch/mode"
layers "$scratch/access.json" 4
[ "$rc" -eq 1 ] && pass || fail "access: an open answer fails (got $rc)"
has 'FAIL	access localhost: answers HTTP 200 without asking for the Access sign-in (fix: create the Access application for exactly localhost in team t' "access: open, with the fix"
printf 'zone=active access=origin\n' >"$scratch/mode"
layers "$scratch/access.json" 4
[ "$rc" -eq 1 ] && pass || fail "access: the origin reached without a sign-in fails (got $rc)"
has 'FAIL	access localhost: the origin answered a request without an Access sign-in (HTTP 200) (fix: stop the app behind signin' "access: the origin's header is the proof"
printf 'zone=active access=refused\n' >"$scratch/mode"
layers "$scratch/access.json" 4
[ "$rc" -eq 1 ] && pass || fail "access: a refusal without a sign-in fails (got $rc)"
has 'FAIL	access localhost: answers HTTP 403 instead of the Access sign-in; closed, but nobody can sign in' "access: closed but unusable"
printf 'zone=active public=200\n' >"$scratch/mode"

# --- the zone settings through cf (#531), when the cert token gets 403 ---------------------
cat >"$scratch/cf.py" <<'EOF'
import json, os, sys
args = sys.argv[1:]
open(os.environ["CF_LOG"], "a").write(" ".join(args) + "\n")
if os.environ.get("CF_MODE") == "fail":
    sys.stderr.write(json.dumps({"error": {"kind": "auth", "message": "Not logged in. Run cf auth login"}}) + "\n")
    sys.exit(1)
key = args[3]
print(json.dumps({"id": key, "value": {"always_use_https": "off", "email_obfuscation": "on"}[key], "editable": True}))
EOF
printf '#!/usr/bin/env bash\nexec "%s" "%s" "$@"\n' "$python" "$scratch/cf.py" >"$scratch/cf"
chmod +x "$scratch/cf"
cf_stub="$scratch/cf"
if [ -n "${OS:-}" ] && [ "$OS" = Windows_NT ]; then
    printf '@"%s" "%s" %%*\r\n' "$(cygpath -w "$python")" "$(cygpath -w "$scratch/cf.py")" >"$scratch/cf.cmd"
    cf_stub="$scratch/cf.cmd"
fi
printf 'zone=active public=200 settings=403\n' >"$scratch/mode"
CF_LOG="$scratch/cf.log" RA_CF_BIN="$cf_stub" layers "$scratch/public.json" 4
has 'WARN	zone setting Always Use HTTPS: off (read with cf) (fix: SSL/TLS > Edge Certificates > Always Use HTTPS, on; or: cf zones settings edit always_use_https --zone example.com' "cf: a 403 for the token is read with cf"
has 'WARN	zone setting Email Address Obfuscation: on (read with cf)' "cf: the second setting too"
grep -Fxq 'zones settings get always_use_https --zone example.com -q' "$scratch/cf.log" && pass || fail "cf: asked by zone name, quiet ($(cat "$scratch/cf.log" 2>/dev/null))"
CF_LOG="$scratch/cf.log" CF_MODE=fail RA_CF_BIN="$cf_stub" layers "$scratch/public.json" 4
has 'WARN	zone setting Always Use HTTPS: not checked (the tunnel certificate cannot read zone settings; cf could not: Not logged in. Run cf auth login; operator step: cf auth login; dashboard:' "cf: a failure is not checked, with cf's reason"
[ "$rc" -eq 0 ] && pass || fail "cf: a failed read is a hint, never a failure (got $rc)"
grep -Fq 'email-decode' <<<"$out" && fail "email: no script, no line ($out)" || pass
printf 'zone=active public=530\n' >"$scratch/mode"
layers "$scratch/public.json" 4
has 'FAIL	public localhost: Cloudflare cannot reach the tunnel (HTTP 530, error 1033) (fix: dot remote tunnel service, elevated)' "public: tunnel unreachable"
printf 'zone=active public=502\n' >"$scratch/mode"
layers "$scratch/public.json" 4
has 'FAIL	public localhost: the tunnel answered but the origin did not (HTTP 502)' "public: origin behind the tunnel"
printf 'zone=active public=200\n' >"$scratch/mode"

# --- the twins: status prints the layers; add flushes the DNS cache ----------------
home="$scratch/home"
mkdir -p "$home/.cloudflared" "$scratch/bin"
cp "$scratch/cert.pem" "$home/.cloudflared/cert.pem"
printf 'tunnel: %s\ncredentials-file: x\ningress:\n  - service: http_status:404\n' "$tunnel_id" >"$home/.cloudflared/config.yml"
printf '{"remote_access":%s}\n' "$(cat "$scratch/public.json")" >"$scratch/data.json"
cat >"$scratch/bin/cloudflared" <<EOF
#!/usr/bin/env bash
case "\$*" in
    *"info --output json"*) printf '{"id":"x","conns":[{"id":"c","conns":[{"colo_name":"a"},{"colo_name":"b"}]}]}\n' ;;
esac
exit 0
EOF
cat >"$scratch/bin/chezmoi" <<EOF
#!/usr/bin/env bash
[ "\$1" = data ] && cat "$scratch/data.json"
exit 0
EOF
cat >"$scratch/bin/resolvectl" <<EOF
#!/usr/bin/env bash
printf 'resolvectl %s\n' "\$*" >>"$scratch/flush.log"
EOF
chmod +x "$scratch/bin/"*
for tool in cloudflared chezmoi resolvectl; do
    resolved="$(PATH="$scratch_sh/bin:$PATH" command -v "$tool" || true)"
    [ "$resolved" = "$scratch_sh/bin/$tool" ] || { fail "stub $tool must shadow the real one (resolved: ${resolved:-none}); nothing run"; finish; }
done
rc=0
out="$(PATH="$scratch_sh/bin:$PATH" HOME="$home" RA_NO_MAIN=1 bash -c '. "$1"; ra_status_cloudflare; ra_dns_flush' _ "$repo_root/scripts/remote-access.sh" 2>&1)" || rc=$?
all_out="$all_out$out"
has '✓ zone example.com: active' "sh status: the zone layer"
has '✓ connector: connected (2 connections)' "sh status: the connector count the twin read"
has '✓ public localhost: answers HTTP 200' "sh status: the public layer"
grep -Fxq 'resolvectl flush-caches' "$scratch/flush.log" 2>/dev/null && pass || fail "sh: the DNS flush must run resolvectl flush-caches"
has '✓ local DNS cache flushed' "sh: the flush is reported"

pwsh_bin="$(command -v pwsh || true)"
if [ -z "$pwsh_bin" ]; then
    skip_part "PowerShell twin: pwsh not installed"
else
    cat >"$scratch/driver.ps1" <<'EOF'
param([string]$Repo, [string]$Scratch)
$ErrorActionPreference = 'Stop'
$env:REMOTE_ACCESS_NO_MAIN = '1'
$env:HOME = Join-Path $Scratch 'home'
$script:StubScratch = $Scratch
. (Join-Path $Repo 'scripts/remote-access.ps1')
function chezmoi { if ($args[0] -eq 'data') { Get-Content -Raw -LiteralPath (Join-Path $script:StubScratch 'data.json') } }
function cloudflared {
    if ($args -contains 'info') { '{"id":"x","conns":[{"id":"c","conns":[{"colo_name":"a"},{"colo_name":"b"},{"colo_name":"c"}]}]}' }
    $global:LASTEXITCODE = 0
}
function ipconfig { Add-Content -LiteralPath (Join-Path $script:StubScratch 'ipconfig.log') -Value ($args -join ' '); $global:LASTEXITCODE = 0 }
foreach ($tool in 'chezmoi', 'cloudflared', 'ipconfig') {
    if ((Get-Command $tool).CommandType -ne 'Function') { Write-Host "STUB-MISSING=$tool"; exit 3 }
}
Get-RemoteStatusCloudflare
Clear-RemoteDnsCache
EOF
    out="$("$pwsh_bin" -NoProfile -File "$scratch/driver.ps1" -Repo "$repo_root" -Scratch "$scratch" 2>&1)" || true
    all_out="$all_out$out"
    has 'zone example.com: active' "ps status: the zone layer"
    has 'connector: connected (3 connections)' "ps status: the connector count the twin read"
    has 'public localhost: answers HTTP 200' "ps status: the public layer"
    grep -Fxq '/flushdns' "$scratch/ipconfig.log" 2>/dev/null && pass || fail "ps: the DNS flush must run ipconfig /flushdns ($out)"
fi

grep -Fq "$token" <<<"$all_out" && fail "no output may carry the API token" || pass

finish
