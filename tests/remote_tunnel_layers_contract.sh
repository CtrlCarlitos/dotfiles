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
            return self.send(404, {})
        if path.startswith("/dns-query?"):
            name = path.split("name=", 1)[1].split("&")[0]
            known = name in public_dns
            return self.send(200, {"Status": 0 if known else 3, "Answer": [{"data": "192.0.2.7"}] if known else []})
        if path.startswith("/pub/"):
            code = int(mode.get("public", "200"))
            body = "<html>Error 1033 Argo Tunnel error</html>" if code == 530 else "ok"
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
export RA_CF_API_BASE="http://127.0.0.1:$port/api" RA_DOH_URL="http://127.0.0.1:$port/dns-query" \
    RA_PUBLIC_BASE="http://127.0.0.1:$port/pub" RA_CF_CERT="$scratch/cert.pem"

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
