#!/usr/bin/env bash
# remote_tunnel service contract (#541): `dot remote tunnel service`, the step
# that makes the connector verifiably connect. Executed, not grepped:
#   system-stage  copies cert.pem, the credentials and config.yml into the
#                 system directory with credentials-file pointing at the copy;
#                 a second run rewrites nothing (exit 3); secrets are 0600 on
#                 POSIX; a missing cert names the operator step; a symlinked
#                 source is refused (root would copy its target); no output
#                 carries the cert or credentials
#   connections   counts live connections across connectors, not pending ones
#   bash twin     (stub id, systemctl, cloudflared, chezmoi) unelevated: render,
#                 validate, print the one sudo command, touch no service;
#                 elevated: stage, install the unit, enable, restart, verify;
#                 a second run is verified, not restarted; no connections is a
#                 FAIL; a unit that reads another config is a FAIL
#   ps twin       (function stubs for the service, registry and elevation)
#                 unelevated prints the elevated command; elevated registers,
#                 points ImagePath at the staged config, restarts, verifies; a
#                 second run changes nothing; a stop stuck in STOP_PENDING is
#                 ended and the service still comes back connected
repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$repo_root/tests/lib.sh"

python="$(command -v python3 || command -v python || true)"
[ -n "$python" ] || skip "python3 not installed"
"$python" -c 'import tomllib' 2>/dev/null || skip "python 3.11+ (tomllib) not installed"

scratch="$(mktemp -d "${TMPDIR:-/tmp}/remote-tunnel-service-XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
# PATH keeps the shell's own spelling: a C:/... entry splits at the drive colon.
scratch_sh="$scratch"
if command -v cygpath >/dev/null 2>&1; then scratch="$(cygpath -m "$scratch")"; fi
helper="$repo_root/scripts/remote_tunnel.py"
tunnel_id='6ff42ae2-765d-4adf-8684-a115a1b92d95'
cert_secret='CERT-SECRET-DO-NOT-PRINT-0123'
cred_secret='CRED-SECRET-DO-NOT-PRINT-4567'
all_out=''

seed_profile() { # seed_profile DIR: what login, create and render leave in ~/.cloudflared
    mkdir -p "$1"
    printf '%s\n' "$cert_secret" >"$1/cert.pem"
    printf '{"TunnelSecret":"%s"}\n' "$cred_secret" >"$1/$tunnel_id.json"
    cat >"$1/config.yml" <<EOF
tunnel: $tunnel_id
credentials-file: $1/$tunnel_id.json

ingress:
  - hostname: staff.example.com
    service: http://127.0.0.1:4096
  - service: http_status:404
EOF
}

# --- system-stage ------------------------------------------------------------------
src="$scratch/user/.cloudflared"
dest="$scratch/system/.cloudflared"
seed_profile "$src"
rc=0; out="$("$python" "$helper" system-stage --source-dir "$src" --dest-dir "$dest" </dev/null 2>&1)" || rc=$?
all_out="$all_out$out"
[ "$rc" -eq 0 ] && pass || fail "system-stage: first run must exit 0 (got $rc: $out)"
cmp -s "$src/cert.pem" "$dest/cert.pem" && pass || fail "system-stage: cert.pem must be copied"
cmp -s "$src/$tunnel_id.json" "$dest/$tunnel_id.json" && pass || fail "system-stage: the credentials must be copied"
grep -Fxq "credentials-file: $dest/$tunnel_id.json" "$dest/config.yml" 2>/dev/null ||
    "$python" -c 'import sys,pathlib; t=pathlib.Path(sys.argv[1]).read_text(); assert ("credentials-file: " + str(pathlib.Path(sys.argv[2]) / (sys.argv[3] + ".json"))) in t' "$dest/config.yml" "$dest" "$tunnel_id" &&
    pass || fail "system-stage: credentials-file must point at the staged copy ($(grep credentials-file "$dest/config.yml"))"
grep -Fq 'hostname: staff.example.com' "$dest/config.yml" && pass || fail "system-stage: the ingress must be kept"
if "$python" -c 'import os,sys; sys.exit(0 if os.name == "posix" else 1)'; then
    mode="$("$python" -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$dest/cert.pem")"
    [ "$mode" = "0o600" ] && pass || fail "system-stage: cert.pem must be 0600 (got $mode)"
fi
before="$(cat "$dest/config.yml")"
rc=0; out="$("$python" "$helper" system-stage --source-dir "$src" --dest-dir "$dest" </dev/null 2>&1)" || rc=$?
all_out="$all_out$out"
[ "$rc" -eq 3 ] && pass || fail "system-stage: a second run must exit 3 (got $rc: $out)"
[ "$(cat "$dest/config.yml")" = "$before" ] && pass || fail "system-stage: a second run must not rewrite config.yml"
grep -q 'staged' <<<"$out" && fail "system-stage: a second run must stage nothing ($out)" || pass
seed_profile "$scratch/nocert"
rm -f "$scratch/nocert/cert.pem"
rc=0; out="$("$python" "$helper" system-stage --source-dir "$scratch/nocert" --dest-dir "$scratch/nocert-dest" </dev/null 2>&1)" || rc=$?
[ "$rc" -eq 1 ] && pass || fail "system-stage: a missing cert.pem must exit 1 (got $rc)"
grep -Fq 'cloudflared tunnel login' <<<"$out" && pass || fail "system-stage: a missing cert must name the operator step ($out)"
if symlinks_work; then
    seed_profile "$scratch/linked"
    printf 'not-a-cert\n' >"$scratch/elsewhere"
    rm -f "$scratch/linked/cert.pem"
    ln -s "$scratch/elsewhere" "$scratch/linked/cert.pem"
    rc=0; out="$("$python" "$helper" system-stage --source-dir "$scratch/linked" --dest-dir "$scratch/linked-dest" </dev/null 2>&1)" || rc=$?
    [ "$rc" -eq 1 ] && pass || fail "system-stage: a symlinked cert.pem must be refused (got $rc: $out)"
    [ ! -e "$scratch/linked-dest/cert.pem" ] && pass || fail "system-stage: a refused stage must copy nothing"
else
    skip_part "system-stage symlink refusal: ln -s does not make symlinks here"
fi

# --- connections -------------------------------------------------------------------
info='{"id":"x","conns":[{"id":"c1","conns":[{"colo_name":"a"},{"colo_name":"b"}]},{"id":"c2","conns":[{"colo_name":"c"},{"colo_name":"d","is_pending_reconnect":true}]}]}'
n="$(printf '%s' "$info" | "$python" "$helper" connections | tr -d '\r')"
[ "$n" = 3 ] && pass || fail "connections: two connectors, three live and one pending, must count 3 (got $n)"
n="$(printf '%s' '{"id":"x","conns":[]}' | "$python" "$helper" connections | tr -d '\r')"
[ "$n" = 0 ] && pass || fail "connections: no connector must count 0 (got $n)"

# --- the bash twin -------------------------------------------------------------------
sh_dir="$scratch/sh"
state="$sh_dir/state"
mkdir -p "$sh_dir/bin" "$state"
seed_profile "$sh_dir/home/.cloudflared"
sysdir="$sh_dir/etc-cloudflared"
cat >"$sh_dir/data.json" <<EOF
{"remote_access":{"tunnel":{"id":"$tunnel_id","ingress":{"staff":{"hostname":"staff.example.com","service":"http://127.0.0.1:4096","access":{"team":"t","aud":"a"}}}}}}
EOF
cat >"$sh_dir/bin/chezmoi" <<EOF
#!/usr/bin/env bash
[ "\$1" = data ] && cat "$sh_dir/data.json"
EOF
cat >"$sh_dir/bin/id" <<EOF
#!/usr/bin/env bash
[ "\$1" = -u ] && cat "$state/uid"
EOF
cat >"$sh_dir/bin/systemctl" <<EOF
#!/usr/bin/env bash
printf 'systemctl %s\n' "\$*" >>"$state/calls"
case "\$1" in
    list-unit-files) [ -f "$state/unit" ] && printf 'cloudflared.service enabled enabled\n' ;;
    show) [ -f "$state/unit" ] && cat "$state/unit" ;;
    is-enabled) [ -f "$state/enabled" ] && echo enabled || echo disabled ;;
    enable) : >"$state/enabled" ;;
    is-active) [ -f "$state/active" ] && echo active || echo inactive ;;
    restart) : >"$state/active"; [ -f "$state/connects" ] && : >"$state/connected" ;;
esac
exit 0
EOF
cat >"$sh_dir/bin/cloudflared" <<EOF
#!/usr/bin/env bash
printf 'cloudflared %s\n' "\$*" >>"$state/calls"
case "\$*" in
    *"service install"*) printf '{ path=/usr/bin/cloudflared ; argv[]=/usr/bin/cloudflared --no-autoupdate %s %s tunnel run }\n' "\$1" "\$2" >"$state/unit" ;;
    *"info --output json"*)
        if [ -f "$state/connected" ]; then printf '{"id":"$tunnel_id","conns":[{"id":"c1","conns":[{"colo_name":"a"},{"colo_name":"b"}]}]}\n'
        else printf '{"id":"$tunnel_id","conns":[]}\n'; fi ;;
esac
exit 0
EOF
cat >"$sh_dir/bin/resolvectl" <<EOF
#!/usr/bin/env bash
printf 'resolvectl %s\n' "\$*" >>"$state/calls"
exit 0
EOF
chmod +x "$sh_dir/bin/"*
sh_path="$scratch_sh/sh/bin:$PATH"
# Never reach the real tools: this twin restarts services as root.
for tool in chezmoi id systemctl cloudflared resolvectl; do
    resolved="$(PATH="$sh_path" command -v "$tool" || true)"
    [ "$resolved" = "$scratch_sh/sh/bin/$tool" ] || { fail "stub $tool must shadow the real one (resolved: ${resolved:-none}); nothing run"; finish; }
done
sh_run() {
    rc=0
    out="$(PATH="$sh_path" HOME="$sh_dir/home" _RA_OS=Linux RA_TUNNEL_SYSTEM_DIR="$sysdir" \
        RA_TUNNEL_WAIT_TRIES=2 RA_TUNNEL_WAIT_STEP=0 SUDO_USER='' bash "$repo_root/scripts/remote-access.sh" tunnel service 2>&1)" || rc=$?
    all_out="$all_out$out"
}
service_calls() { { grep -cE '^(systemctl (restart|enable)|cloudflared .*service install)' "$state/calls" 2>/dev/null || true; } | tr -d '\r'; }

printf '1000\n' >"$state/uid"
: >"$state/calls"
sh_run
[ "$rc" -eq 1 ] && pass || fail "sh service: unelevated must exit 1 (got $rc: $out)"
grep -Fq "sudo bash $repo_root/scripts/remote-access.sh tunnel service" <<<"$out" && pass || fail "sh service: unelevated must print the one sudo command ($out)"
grep -Fq 'tunnel config valid' <<<"$out" && pass || fail "sh service: unelevated must render and validate first ($out)"
[ ! -e "$sysdir" ] && pass || fail "sh service: unelevated must not stage anything"
[ "$(service_calls)" = 0 ] && pass || fail "sh service: unelevated must not touch the service ($(cat "$state/calls"))"
grep -Fxq 'resolvectl flush-caches' "$state/calls" && fail "sh service: unelevated must not flush the DNS cache" || pass

printf '0\n' >"$state/uid"
: >"$state/connects"
: >"$state/calls"
sh_run
[ "$rc" -eq 0 ] && pass || fail "sh service: elevated first run must exit 0 (got $rc: $out)"
cmp -s "$sh_dir/home/.cloudflared/cert.pem" "$sysdir/cert.pem" && pass || fail "sh service: cert.pem must be staged in the system directory"
grep -Fq -- "--config $sysdir/config.yml service install" "$state/calls" && pass || fail "sh service: the unit must be installed on the staged config ($(cat "$state/calls"))"
grep -Fxq 'systemctl enable cloudflared' "$state/calls" && pass || fail "sh service: the unit must be enabled"
grep -Fxq 'systemctl restart cloudflared' "$state/calls" && pass || fail "sh service: the service must be restarted"
grep -Fq "info --output json $tunnel_id" "$state/calls" && pass || fail "sh service: connections must be read from Cloudflare"
grep -Fq "connected (2 connections)" <<<"$out" && pass || fail "sh service: must report the connections ($out)"
grep -Fxq 'resolvectl flush-caches' "$state/calls" && pass || fail "sh service: once connected it must flush the DNS cache ($(cat "$state/calls"))"

: >"$state/calls"
sh_run
[ "$rc" -eq 0 ] && pass || fail "sh service: a second run must exit 0 (got $rc: $out)"
[ "$(service_calls)" = 0 ] && pass || fail "sh service: a healthy second run must not restart or reinstall ($(cat "$state/calls"))"
grep -Fq 'nothing to change' <<<"$out" && pass || fail "sh service: a second run must say nothing changed ($out)"
grep -Fxq 'resolvectl flush-caches' "$state/calls" && pass || fail "sh service: a healthy second run still flushes (after an unelevated add)"

rm -f "$state/connects" "$state/connected"
sh_run
[ "$rc" -eq 1 ] && pass || fail "sh service: no connections must exit 1 (got $rc)"
grep -Fq 'no tunnel connections' <<<"$out" && pass || fail "sh service: no connections must be named ($out)"

printf '{ argv[]=/usr/bin/cloudflared tunnel run }\n' >"$state/unit"
sh_run
[ "$rc" -eq 1 ] && pass || fail "sh service: a unit on another config must exit 1 (got $rc)"
grep -Fq "does not read $sysdir/config.yml" <<<"$out" && pass || fail "sh service: a unit on another config must be named ($out)"

# --- the PowerShell twin --------------------------------------------------------------
pwsh_bin="$(command -v pwsh || true)"
if [ -z "$pwsh_bin" ]; then
    skip_part "PowerShell twin: pwsh not installed"
else
    ps_dir="$scratch/ps"
    mkdir -p "$ps_dir"
    seed_profile "$ps_dir/home/.cloudflared"
    cp "$sh_dir/data.json" "$ps_dir/data.json"
    cat >"$ps_dir/driver.ps1" <<'EOF'
param([string]$Repo, [string]$Dir, [string]$Step)
$ErrorActionPreference = 'Stop'
$env:REMOTE_ACCESS_NO_MAIN = '1'
$env:HOME = Join-Path $Dir 'home'
$env:RA_TUNNEL_SYSTEM_DIR = Join-Path $Dir 'systemprofile'
$env:RA_TUNNEL_WAIT_TRIES = '2'
$env:RA_TUNNEL_WAIT_STEP = '0'
$script:StubDir = $Dir
$script:StatePath = Join-Path $Dir 'state.json'
. (Join-Path $Repo 'scripts/remote-access.ps1')
function Get-StubState { Get-Content -Raw -LiteralPath $script:StatePath | ConvertFrom-Json }
function Set-StubState { param($State) $State | ConvertTo-Json | Set-Content -LiteralPath $script:StatePath }
function Add-StubCall { param([string]$Text) Add-Content -LiteralPath (Join-Path $script:StubDir 'calls') -Value $Text }
function chezmoi { if ($args[0] -eq 'data') { Get-Content -Raw -LiteralPath (Join-Path $script:StubDir 'data.json') } }
function cloudflared {
    Add-StubCall ('cloudflared ' + ($args -join ' '))
    $st = Get-StubState
    if ($args -contains 'install') { $st.registered = $true; Set-StubState $st }
    if ($args -contains 'info') {
        if ($st.connected) { '{"id":"x","conns":[{"id":"c1","conns":[{"colo_name":"a"},{"colo_name":"b"},{"colo_name":"c"},{"colo_name":"d"}]}]}' }
        else { '{"id":"x","conns":[]}' }
    }
    $global:LASTEXITCODE = 0
}
function Test-RemoteElevated { [bool](Get-StubState).elevated }
function Get-TunnelCloudflaredExe { 'C:\stub\cloudflared.exe' }
function Get-TunnelServiceImagePath { [string](Get-StubState).imagePath }
function Set-TunnelServiceImagePath { param([string]$Value) Add-StubCall "imagepath $Value"; $st = Get-StubState; $st.imagePath = $Value; Set-StubState $st }
function Get-TunnelServicePid { 4242 }
function Get-Service {
    [CmdletBinding()] param([string]$Name)
    $st = Get-StubState
    if (-not $st.registered) { return $null }
    [pscustomobject]@{ Name = 'cloudflared'; Status = $st.status; StartType = $st.startType }
}
function Set-Service { [CmdletBinding()] param([string]$Name, [string]$StartupType) Add-StubCall "set-service $StartupType"; $st = Get-StubState; $st.startType = $StartupType; Set-StubState $st }
function Stop-Service {
    [CmdletBinding()] param([string]$Name, [switch]$NoWait)
    Add-StubCall 'stop-service'
    $st = Get-StubState
    $st.status = if ($st.stuck) { 'StopPending' } else { 'Stopped' }
    Set-StubState $st
}
function Stop-Process { [CmdletBinding()] param([int]$Id, [switch]$Force) Add-StubCall "stop-process $Id"; $st = Get-StubState; $st.status = 'Stopped'; Set-StubState $st }
function Start-Service { [CmdletBinding()] param([string]$Name) Add-StubCall 'start-service'; $st = Get-StubState; $st.status = 'Running'; $st.connected = [bool]$st.connects; Set-StubState $st }
function Start-Sleep { [CmdletBinding()] param([int]$Seconds) }
function ipconfig { Add-StubCall ('ipconfig ' + ($args -join ' ')); $global:LASTEXITCODE = 0 }
foreach ($tool in 'chezmoi', 'cloudflared', 'ipconfig', 'Get-Service', 'Stop-Service', 'Start-Service', 'Stop-Process', 'Set-Service') {
    if ((Get-Command $tool).CommandType -ne 'Function') { Write-Host "STUB-MISSING=$tool"; exit 3 }
}
$ok = Invoke-TunnelService
Write-Host ("RESULT=" + [string]$ok)
EOF
    ps_state() { # ps_state JSON
        printf '%s\n' "$1" >"$ps_dir/state.json"
    }
    ps_run() {
        : >"$ps_dir/calls"
        out="$("$pwsh_bin" -NoProfile -File "$ps_dir/driver.ps1" -Repo "$repo_root" -Dir "$ps_dir" 2>&1)" || true
        all_out="$all_out$out"
    }
    ps_get() { "$python" -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$ps_dir/state.json" "$1" | tr -d '\r'; }

    ps_state '{"elevated":false,"registered":false,"status":"Stopped","startType":"Manual","imagePath":"","connects":true,"connected":false,"stuck":false}'
    ps_run
    grep -Fq 'RESULT=False' <<<"$out" && pass || fail "ps service: unelevated must return false ($out)"
    grep -Fq 'run as administrator: dot remote tunnel service' <<<"$out" && pass || fail "ps service: unelevated must print the elevated command ($out)"
    [ ! -s "$ps_dir/calls" ] && pass || fail "ps service: unelevated must not touch the service ($(cat "$ps_dir/calls"))"

    ps_state '{"elevated":true,"registered":false,"status":"Stopped","startType":"Manual","imagePath":"","connects":true,"connected":false,"stuck":false}'
    ps_run
    grep -Fq 'RESULT=True' <<<"$out" && pass || fail "ps service: elevated first run must return true ($out)"
    grep -Fq 'cloudflared service install' "$ps_dir/calls" && pass || fail "ps service: the service must be registered ($(cat "$ps_dir/calls"))"
    image="$(ps_get imagePath)"
    case "$image" in
        '"C:\stub\cloudflared.exe" --config "'*'config.yml" tunnel run') pass ;;
        *) fail "ps service: ImagePath must run the staged config ($image)" ;;
    esac
    grep -Fq 'systemprofile' <<<"$image" && pass || fail "ps service: ImagePath must point into the system directory ($image)"
    [ "$(ps_get startType)" = Automatic ] && pass || fail "ps service: the service must start automatically"
    grep -Fxq 'start-service' "$ps_dir/calls" && pass || fail "ps service: the service must be started"
    grep -Fq 'connected (4 connections)' <<<"$out" && pass || fail "ps service: must report the connections ($out)"
    grep -Fxq 'ipconfig /flushdns' "$ps_dir/calls" && pass || fail "ps service: once connected it must flush the DNS cache ($(cat "$ps_dir/calls"))"
    cmp -s "$ps_dir/home/.cloudflared/cert.pem" "$ps_dir/systemprofile/cert.pem" && pass || fail "ps service: cert.pem must be staged"

    ps_run
    grep -Fq 'RESULT=True' <<<"$out" && pass || fail "ps service: a second run must return true ($out)"
    grep -qE '^(stop-service|start-service|imagepath|cloudflared service install)' "$ps_dir/calls" &&
        fail "ps service: a healthy second run must change nothing ($(cat "$ps_dir/calls"))" || pass
    grep -Fq 'nothing to change' <<<"$out" && pass || fail "ps service: a second run must say nothing changed ($out)"
    grep -Fxq 'ipconfig /flushdns' "$ps_dir/calls" && pass || fail "ps service: a healthy second run still flushes (after an unelevated add)"

    "$python" - "$ps_dir/state.json" <<'EOF'
import json, sys
s = json.load(open(sys.argv[1])); s.update(connected=False, stuck=True); json.dump(s, open(sys.argv[1], "w"))
EOF
    ps_run
    grep -Fq 'RESULT=True' <<<"$out" && pass || fail "ps service: a stuck stop must still end connected ($out)"
    grep -Fxq 'stop-process 4242' "$ps_dir/calls" && pass || fail "ps service: a stop stuck in STOP_PENDING must be ended ($(cat "$ps_dir/calls"))"
    grep -Fq 'STOP_PENDING' <<<"$out" && pass || fail "ps service: the ended stop must be reported ($out)"
fi

grep -Fq -e "$cert_secret" -e "$cred_secret" <<<"$all_out" && fail "no output may carry the cert or the credentials" || pass

finish
