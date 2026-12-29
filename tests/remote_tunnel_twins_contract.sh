#!/usr/bin/env bash
# remote_tunnel twins contract (#541): `dot remote tunnel add` / `tunnel remove`
# through both twins, executed against the same fixtures - a scratch
# chezmoi.toml that a stub `chezmoi` reads back as `chezmoi data`, a stub
# `cloudflared` that records every call (its `route dns` registers the record
# with a fake Cloudflare API), and a fake cert.pem whose token the fake API
# checks. Per twin:
#   - add without --public or Access flags is refused, with no cloudflared call
#   - add writes the entry, creates the record once and re-renders config.yml
#   - a second identical add makes zero mutations: no cloudflared call, no API
#     write, chezmoi.toml and config.yml byte-identical
#   - remove deletes the record through the API, drops the entry and the
#     hostname from config.yml; a second remove is a no-op
#   - no output carries the API token
# The PowerShell half runs under pwsh with function overrides, the way
# tests/remote_access.ps1 stubs commands; it is skipped where pwsh is absent.
repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$repo_root/tests/lib.sh"

python="$(command -v python3 || command -v python || true)"
[ -n "$python" ] || skip "python3 not installed"
"$python" -c 'import tomllib' 2>/dev/null || skip "python 3.11+ (tomllib) not installed"

scratch="$(mktemp -d "${TMPDIR:-/tmp}/remote-tunnel-twins-XXXXXX")"
server_pid=''
origin_pid=''
trap '[ -z "$server_pid" ] || kill "$server_pid" 2>/dev/null; [ -z "$origin_pid" ] || kill "$origin_pid" 2>/dev/null; rm -rf "$scratch"' EXIT
# PATH keeps the shell's own spelling: a C:/... entry splits at the drive colon,
# the stubs vanish, and the twin reaches the real chezmoi and cloudflared.
scratch_sh="$scratch"
if command -v cygpath >/dev/null 2>&1; then scratch="$(cygpath -m "$scratch")"; fi
tunnel_id='6ff42ae2-765d-4adf-8684-a115a1b92d95'
token='tok-SECRET-DO-NOT-PRINT-0123456789'

# --- fake Cloudflare API: GET/DELETE dns_records, plus a test-only POST that the
# cloudflared stub uses to register a record ------------------------------------
cat >"$scratch/fake_api.py" <<'EOF'
import json, sys, urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer
log, token, tunnel = sys.argv[1], sys.argv[2], sys.argv[3]
records = {}
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def reply(self, code, body):
        data = json.dumps(body).encode(); self.send_response(code)
        self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(data)))
        self.end_headers(); self.wfile.write(data)
    def handle_one(self):
        with open(log, "a") as f: f.write(f"{self.command} {self.path}\n")
        url = urllib.parse.urlparse(self.path); q = urllib.parse.parse_qs(url.query)
        if self.command == "POST" and url.path == "/test/record":
            name = q["name"][0]; records[name] = {"id": "r-" + name, "type": "CNAME", "name": name, "content": tunnel + ".cfargotunnel.com"}
            return self.reply(200, {})
        if self.headers.get("Authorization") != "Bearer " + token: return self.reply(401, {})
        if self.command == "GET" and url.path == "/zones/zone-1/dns_records":
            return self.reply(200, {"result": [r for r in records.values() if r["name"] == q.get("name", [""])[0]]})
        if self.command == "DELETE" and url.path.startswith("/zones/zone-1/dns_records/"):
            rid = url.path.rsplit("/", 1)[1]
            for k in [k for k, r in records.items() if r["id"] == rid]: del records[k]
            return self.reply(200, {"result": {}})
        self.reply(404, {})
    do_GET = do_DELETE = do_POST = handle_one
s = HTTPServer(("127.0.0.1", 0), H)
print(s.server_address[1], flush=True)
s.serve_forever()
EOF
: >"$scratch/api.log"
"$python" "$scratch/fake_api.py" "$scratch/api.log" "$token" "$tunnel_id" >"$scratch/port" &
server_pid=$!
for _ in $(seq 1 50); do [ -s "$scratch/port" ] && break; sleep 0.1; done
port="$(tr -d '\r\n' <"$scratch/port")"
[ -n "$port" ] || { fail "fake API did not start"; finish; }
export RA_CF_API_BASE="http://127.0.0.1:$port"
blob="$("$python" -c 'import base64,json,sys; print(base64.b64encode(json.dumps({"zoneID":"zone-1","accountID":"acct","apiToken":sys.argv[1]}).encode()).decode())' "$token")"
printf -- '-----BEGIN ARGO TUNNEL TOKEN-----\n%s\n-----END ARGO TUNNEL TOKEN-----\n' "$blob" >"$scratch/cert.pem"
export RA_CF_CERT="$scratch/cert.pem"

# An open loopback origin for the public adds: `add --public` probes it.
cat >"$scratch/origin.py" <<'EOF'
from http.server import BaseHTTPRequestHandler, HTTPServer
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        self.send_response(200); self.send_header("Content-Length", "0"); self.end_headers()
s = HTTPServer(("127.0.0.1", 0), H)
print(s.server_address[1], flush=True)
s.serve_forever()
EOF
"$python" "$scratch/origin.py" >"$scratch/origin.port" 2>/dev/null &
origin_pid=$!
for _ in $(seq 1 50); do [ -s "$scratch/origin.port" ] && break; sleep 0.1; done
open_url="http://127.0.0.1:$(tr -d '\r\n' <"$scratch/origin.port")"

# toml_to_data FILE: what `chezmoi data --format json` prints for that config
cat >"$scratch/toml_to_data.py" <<'EOF'
import json, sys, tomllib
print(json.dumps(tomllib.load(open(sys.argv[1], "rb")).get("data", {})))
EOF
# record_dns HOST: what the cloudflared stub's `tunnel route dns` does
cat >"$scratch/record_dns.py" <<'EOF'
import sys, urllib.request
urllib.request.urlopen(urllib.request.Request(sys.argv[1] + "/test/record?name=" + sys.argv[2], method="POST"), timeout=5).read()
EOF

seed_config() { # seed_config FILE
    cat >"$1" <<EOF
[data.remote_access]
  enabled = true

[data.remote_access.tunnel]
  id = "$tunnel_id"

[data.remote_access.tunnel.ingress.agent]
  hostname = "agent.example.com"
  service  = "http://127.0.0.1:4096"

[data.remote_access.tunnel.ingress.agent.access]
  team = "example-team"
  aud  = "aud-0000"
EOF
}
mutations() { # mutations CALLS-FILE: cloudflared calls that change something, plus API writes
    { grep -c 'route dns' "$1" 2>/dev/null || true; } | tr -d '\r'
}
api_writes() { { grep -cE '^(DELETE|POST) ' "$scratch/api.log" 2>/dev/null || true; } | tr -d '\r'; }

# --- the bash twin -------------------------------------------------------------------
sh_dir="$scratch/sh"
mkdir -p "$sh_dir/bin" "$sh_dir/home/.cloudflared"
seed_config "$sh_dir/chezmoi.toml"
cat >"$sh_dir/bin/chezmoi" <<EOF
#!/usr/bin/env bash
case "\$1" in
    data) "$python" "$scratch/toml_to_data.py" "$sh_dir/chezmoi.toml" ;;
    execute-template) printf '%s\n' "$sh_dir/chezmoi.toml" ;;
esac
EOF
cat >"$sh_dir/bin/cloudflared" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$sh_dir/calls"
if [ "\$1 \$2 \$3" = "tunnel route dns" ]; then "$python" "$scratch/record_dns.py" "$RA_CF_API_BASE" "\$5"; fi
exit 0
EOF
chmod +x "$sh_dir/bin/chezmoi" "$sh_dir/bin/cloudflared"
: >"$sh_dir/calls"
sh_path="$scratch_sh/sh/bin:$PATH"
# Never reach the real tools: the twin edits chezmoi.toml and runs cloudflared.
for tool in chezmoi cloudflared; do
    resolved="$(PATH="$sh_path" command -v "$tool" || true)"
    [ "$resolved" = "$scratch_sh/sh/bin/$tool" ] || { fail "stub $tool must shadow the real one (resolved: ${resolved:-none}); nothing run"; finish; }
done
sh_run() { # sh_run ARGS... -> $out, $rc
    rc=0
    out="$(RA_DNS_FLUSH=0 PATH="$sh_path" HOME="$sh_dir/home" bash "$repo_root/scripts/remote-access.sh" "$@" 2>&1)" || rc=$?
}
cfgyml="$sh_dir/home/.cloudflared/config.yml"

sh_run tunnel add preview --hostname preview.example.com --service "$open_url"
[ "$rc" -eq 1 ] && pass || fail "sh add: without --public must exit 1 (got $rc: $out)"
[ "$(mutations "$sh_dir/calls")" = 0 ] && pass || fail "sh add: a refused add must not call cloudflared"

sh_run tunnel add preview --hostname preview.example.com --service "$open_url" --public
[ "$rc" -eq 0 ] && pass || fail "sh add: must exit 0 (got $rc: $out)"
[ "$(mutations "$sh_dir/calls")" = 1 ] && pass || fail "sh add: must create the record once (calls: $(cat "$sh_dir/calls"))"
grep -Fq "tunnel route dns $tunnel_id preview.example.com" "$sh_dir/calls" && pass || fail "sh add: route dns must name the tunnel and the hostname"
grep -Fq 'hostname: preview.example.com' "$cfgyml" 2>/dev/null && pass || fail "sh add: config.yml must carry the new hostname"
grep -Fq '✓ preview.example.com: DNS record created' <<<"$out" && pass || fail "sh add: must report the record (out: $out)"

toml_before="$(cat "$sh_dir/chezmoi.toml")"; yml_before="$(cat "$cfgyml")"; writes_before="$(api_writes)"
sh_run tunnel add preview --hostname preview.example.com --service "$open_url" --public
[ "$rc" -eq 0 ] && pass || fail "sh add again: must exit 0 (got $rc: $out)"
[ "$(mutations "$sh_dir/calls")" = 1 ] && pass || fail "sh add again: must not call route dns again"
[ "$(api_writes)" = "$writes_before" ] && pass || fail "sh add again: must not write through the API"
[ "$(cat "$sh_dir/chezmoi.toml")" = "$toml_before" ] && pass || fail "sh add again: chezmoi.toml must be byte-identical"
[ "$(cat "$cfgyml")" = "$yml_before" ] && pass || fail "sh add again: config.yml must be byte-identical"

sh_run tunnel remove preview
[ "$rc" -eq 0 ] && pass || fail "sh remove: must exit 0 (got $rc: $out)"
grep -Fq 'DELETE /zones/zone-1/dns_records/r-preview.example.com' "$scratch/api.log" && pass || fail "sh remove: must delete the record"
grep -Fq 'preview' "$sh_dir/chezmoi.toml" && fail "sh remove: the entry must leave chezmoi.toml" || pass
grep -Fq 'preview.example.com' "$cfgyml" && fail "sh remove: config.yml must drop the hostname" || pass
grep -Fq 'hostname: agent.example.com' "$cfgyml" && pass || fail "sh remove: the other entry must stay rendered"
sh_run tunnel remove preview
[ "$rc" -eq 0 ] && pass || fail "sh remove again: a second remove is a no-op that exits 0 (got $rc: $out)"
grep -Fq "$token" <<<"$out$(cat "$sh_dir/calls")" && fail "sh: no output may carry the API token" || pass

# --- the PowerShell twin --------------------------------------------------------------
pwsh_bin="$(command -v pwsh || true)"
if [ -z "$pwsh_bin" ]; then
    skip_part "PowerShell twin: pwsh not installed"
    finish
fi
ps_dir="$scratch/ps"
mkdir -p "$ps_dir/home/.cloudflared"
seed_config "$ps_dir/chezmoi.toml"
: >"$ps_dir/calls"
writes_ps_start="$(api_writes)"
cat >"$ps_dir/driver.ps1" <<'EOF'
param([string]$Repo, [string]$Dir, [string]$Scratch, [string]$Api, [string]$Origin, [string]$Step)
$ErrorActionPreference = 'Stop'
$env:REMOTE_ACCESS_NO_MAIN = '1'
$env:RA_DNS_FLUSH = '0'
$env:HOME = Join-Path $Dir 'home'
# The stubs read script-scoped names only: a bare $Python inside them resolves
# dynamically, to whatever local the twin's calling function happens to hold.
$script:StubDir = $Dir
$script:StubScratch = $Scratch
$script:StubApi = $Api
$script:StubOrigin = $Origin
$script:StubPython = @(Get-Command python, python3 -CommandType Application -ErrorAction SilentlyContinue)[0].Source
. (Join-Path $Repo 'scripts/remote-access.ps1')
function chezmoi {
    if ($args[0] -eq 'data') { & $script:StubPython (Join-Path $script:StubScratch 'toml_to_data.py') (Join-Path $script:StubDir 'chezmoi.toml') }
    elseif ($args[0] -eq 'execute-template') { Join-Path $script:StubDir 'chezmoi.toml' }
}
function cloudflared {
    Add-Content -LiteralPath (Join-Path $script:StubDir 'calls') -Value ($args -join ' ')
    if ($args[0] -eq 'tunnel' -and $args[1] -eq 'route' -and $args[2] -eq 'dns') { & $script:StubPython (Join-Path $script:StubScratch 'record_dns.py') $script:StubApi $args[4] }
    $global:LASTEXITCODE = 0
}
function Get-Service { $null }
# Never reach the real tools: the twin edits chezmoi.toml and runs cloudflared.
foreach ($tool in 'chezmoi', 'cloudflared') {
    if ((Get-Command $tool).CommandType -ne 'Function') { Write-Host "STUB-MISSING=$tool"; exit 3 }
}
$steps = @{
    'refuse' = { Add-TunnelIngress -Arguments @('preview', '--hostname', 'preview.example.com', '--service', $script:StubOrigin) }
    'add'    = { Add-TunnelIngress -Arguments @('preview', '--hostname', 'preview.example.com', '--service', $script:StubOrigin, '--public') }
    'remove' = { Remove-TunnelIngress -Arguments @('preview') }
}
$ok = & $steps[$Step]
Write-Host ("RESULT=" + [string]$ok)
EOF
ps_run() { # ps_run STEP -> $out
    out="$("$pwsh_bin" -NoProfile -File "$ps_dir/driver.ps1" -Repo "$repo_root" -Dir "$ps_dir" -Scratch "$scratch" -Api "$RA_CF_API_BASE" -Origin "$open_url" -Step "$1" 2>&1)" || true
}
ps_yml="$ps_dir/home/.cloudflared/config.yml"

ps_run refuse
grep -Fq 'RESULT=False' <<<"$out" && pass || fail "ps add: without --public must fail (out: $out)"
[ "$(mutations "$ps_dir/calls")" = 0 ] && pass || fail "ps add: a refused add must not call cloudflared"

ps_run add
grep -Fq 'RESULT=True' <<<"$out" && pass || fail "ps add: must succeed (out: $out)"
[ "$(mutations "$ps_dir/calls")" = 1 ] && pass || fail "ps add: must create the record once (calls: $(cat "$ps_dir/calls"))"
grep -Fq "tunnel route dns $tunnel_id preview.example.com" "$ps_dir/calls" && pass || fail "ps add: route dns must name the tunnel and the hostname"
grep -Fq 'hostname: preview.example.com' "$ps_yml" 2>/dev/null && pass || fail "ps add: config.yml must carry the new hostname"

toml_before="$(cat "$ps_dir/chezmoi.toml")"; yml_before="$(cat "$ps_yml")"; writes_before="$(api_writes)"
ps_run add
grep -Fq 'RESULT=True' <<<"$out" && pass || fail "ps add again: must succeed (out: $out)"
[ "$(mutations "$ps_dir/calls")" = 1 ] && pass || fail "ps add again: must not call route dns again"
[ "$(api_writes)" = "$writes_before" ] && pass || fail "ps add again: must not write through the API"
[ "$(cat "$ps_dir/chezmoi.toml")" = "$toml_before" ] && pass || fail "ps add again: chezmoi.toml must be byte-identical"
[ "$(cat "$ps_yml")" = "$yml_before" ] && pass || fail "ps add again: config.yml must be byte-identical"

ps_run remove
grep -Fq 'RESULT=True' <<<"$out" && pass || fail "ps remove: must succeed (out: $out)"
[ "$(api_writes)" -gt "$writes_ps_start" ] && pass || fail "ps remove: must delete the record through the API"
grep -Fq 'preview' "$ps_dir/chezmoi.toml" && fail "ps remove: the entry must leave chezmoi.toml" || pass
grep -Fq 'preview.example.com' "$ps_yml" && fail "ps remove: config.yml must drop the hostname" || pass
ps_run remove
grep -Fq 'RESULT=True' <<<"$out" && pass || fail "ps remove again: a second remove is a no-op that succeeds (out: $out)"
grep -Fq "$token" <<<"$out$(cat "$ps_dir/calls")" && fail "ps: no output may carry the API token" || pass

finish
