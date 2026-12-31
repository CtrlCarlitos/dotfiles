#!/usr/bin/env bash
# scripts/remote-access.sh - `dot remote` Unix twin: the machine-local
# plumbing for private remote access (Tailscale as the primary path, SSH/RDP
# as the transport, tmux as session persistence, Cloudflare Tunnel + Access
# as the optional browser path). Runs natively on Linux and macOS, and
# inside WSL for the WSL-local arm; the Windows host is driven by
# scripts/remote-access.ps1. Called by the `dot` dispatchers
# (`dot remote <subcommand>`) or directly from scripts/. Configuration comes
# from `chezmoi data` ([data.remote_access], machine-local, never
# committed); provider-side steps (tailnet enrollment, `cloudflared tunnel
# login`, Access policies) stay manual and are never automated here.

set -euo pipefail

ra_usage() {
    cat <<'EOF'
usage: remote-access.sh <subcommand> [args]

dot remote - personal remote access plumbing (#165). Tailscale provides
connectivity; SSH/RDP provide remote access; tmux provides session
persistence. Cloudflare Tunnel is the optional browser path: behind
Cloudflare Access, or declared public for a site preview (never an agent
backend).

subcommands:
  setup             idempotently configure this host's remote-access plumbing
  status            read-only doctor: report the current state
  fix               repair deterministic machine-local state only
  keys status       compare declared and authorized incoming keys (read-only)
  keys sync         enforce the local login_keys list, including revocation
  keys remove NAME  remove the declaration and its local authorization
  harden-ssh        flip sshd to key-only (guarded; needs --confirmed)
  wsl-reconcile     re-sync the :2222 portproxy (Windows host only)
  ssh-shell         point sshd's login shell at the newest PowerShell 7+ (Windows host only)
  tunnel render     write the machine-local cloudflared config.yml
  tunnel validate   validate the local cloudflared config.yml
  tunnel add NAME --hostname HOST --service URL (--public [--origin-down] | --access-team T --access-aud A)
                    declare one hostname, create its DNS record, re-render
  tunnel remove NAME
                    delete the hostname's DNS record and its entry, re-render
  tunnel service    register or repair the cloudflared service so it connects:
                    unelevated, render and validate, then print the one
                    elevated command; elevated (sudo), stage cert, credentials
                    and config in /etc/cloudflared, install or repair the unit,
                    restart it and verify its connections

Config: [data.remote_access] in your machine-local chezmoi config.
Manual provider steps are never automated by this script.
EOF
}

ra_die() {
    printf 'remote-access: %s\n' "$1" >&2
    exit 1
}

cmd_tunnel_render()   { ra_tunnel_render; }
cmd_tunnel_validate() { ra_tunnel_validate && ra_tunnel_access_check; }
cmd_tunnel_add()      { ra_tunnel_add ${1+"$@"}; }
cmd_tunnel_remove()   { ra_tunnel_remove ${1+"$@"}; }
cmd_tunnel_service()  { ra_tunnel_service ${1+"$@"}; }

cmd_wsl_reconcile() {
    # The :2222 portproxy rule lives on the Windows host (wsl.exe +
    # netsh interface portproxy land); the Unix twin owns nothing here.
    printf 'not applicable on this platform - run on the Windows host\n'
}

cmd_ssh_shell() {
    # sshd's DefaultShell registry value is a Windows OpenSSH setting; a
    # Unix sshd starts the account's own login shell.
    printf 'not applicable on this platform - run on the Windows host\n'
}

ra_data_json() {
    # The [data.remote_access] object from `chezmoi data`, as compact JSON;
    # an empty object when the key is absent. jq first, python3 fallback
    # (both are present in WSL and CI).
    local data
    data="$(chezmoi data --format json)"
    if command -v jq >/dev/null 2>&1; then
        printf '%s' "$data" | jq -b -c '.remote_access // {}'
    elif command -v python3 >/dev/null 2>&1; then
        printf '%s' "$data" | python3 -c '
import json, sys
doc = json.load(sys.stdin)
print(json.dumps(doc.get("remote_access") or {}))
'
    else
        ra_die "need jq or python3 to read chezmoi data"
    fi
}

# ra_cfg DOTTED.PATH DEFAULT: read [data.remote_access.PATH], yielding
# DEFAULT when the path is absent or false (jq `//` semantics). The lookup
# path is built by joining the dotted segments, so `ra_cfg linux.ssh false`
# reads .remote_access.linux.ssh through the same resolver as ra_data_json.
ra_cfg() {
    local dotted="$1" default="$2" json="" seg jqpath=""
    json="$(ra_data_json)"
    while [ -n "$dotted" ]; do
        seg="${dotted%%.*}"
        jqpath="${jqpath}[\"${seg}\"]"
        [ "$dotted" = "$seg" ] && break
        dotted="${dotted#*.}"
    done
    if command -v jq >/dev/null 2>&1; then
        # The leading dot matters: without it jq reads ["a"]["b"] as array
        # construction, not indexing, and every lookup returns the path.
        printf '%s' "$json" | jq -b -r --arg default "$default" ".${jqpath} // \$default"
    elif command -v python3 >/dev/null 2>&1; then
        printf '%s' "$json" | python3 -c '
import json, sys
doc = json.load(sys.stdin)
cur = doc
for seg in sys.argv[1].split("."):
    if not isinstance(cur, dict) or seg not in cur:
        cur = None
        break
    cur = cur[seg]
if cur is None or cur is False:
    print(sys.argv[2])
elif cur is True:
    print("true")
else:
    print(cur)
' "$1" "$default"
    else
        ra_die "need jq or python3 to read chezmoi data"
    fi
}

# ---------------------------------------------------------------------------
# status - the read-only doctor (spec §7). One section per area, ✓ verified /
# ○ absent-or-manual-action / ✗ FAIL lines, exit 0 always. FAIL lines name
# what `fix` would repair; WARN lines name the manual action. Never prints
# secrets: probes that could echo configuration (cloudflared validate) run
# quietly and only the verdict is printed.
# ---------------------------------------------------------------------------

# The doctor's markers: ✓ verified, ○ absent / skipped / WARN (the line names
# the manual action), ✗ FAIL.
ra_ok()   { printf '✓ %s\n' "$1"; }
ra_warn() { printf '○ %s\n' "$1"; }
ra_fail() { printf '✗ %s\n' "$1"; }

# ra_json_str RAWJSON DOTTED.PATH DEFAULT: scalar lookup inside an arbitrary
# JSON document, DEFAULT when the path is absent, null/false, or a non-scalar
# (a dict/array is never repr'd). Numeric segments index arrays
# (Self.TailscaleIPs.0). jq first, python3 fallback - the same split
# ra_data_json and ra_cfg use.
ra_json_str() {
    local json="$1" dotted="$2" default="$3" orig="$2" seg jqpath="" out=""
    [ -n "$json" ] || { printf '%s' "$default"; return 0; }
    while [ -n "$dotted" ]; do
        seg="${dotted%%.*}"
        case "$seg" in
            *[!0-9]*) jqpath="${jqpath}[\"${seg}\"]" ;;
            *)        jqpath="${jqpath}[${seg}]" ;;
        esac
        [ "$dotted" = "$seg" ] && break
        dotted="${dotted#*.}"
    done
    if command -v jq >/dev/null 2>&1; then
        # Leading dot: see the note in ra_cfg.
        out="$(printf '%s' "$json" | jq -b -r --arg default "$default" ".${jqpath} // \$default" 2>/dev/null)" || out=""
        [ -n "$out" ] || out="$default"
    elif command -v python3 >/dev/null 2>&1; then
        out="$(printf '%s' "$json" | python3 -c '
import json, sys
cur = json.load(sys.stdin)
for seg in sys.argv[1].split("."):
    if isinstance(cur, dict) and seg in cur:
        cur = cur[seg]
    elif isinstance(cur, list) and seg.isdigit() and int(seg) < len(cur):
        cur = cur[int(seg)]
    else:
        cur = None
        break
if cur is None or cur is False or isinstance(cur, (dict, list)):
    print(sys.argv[2])
elif cur is True:
    print("true")
else:
    print(cur)
' "$orig" "$default" 2>/dev/null)" || out=""
        [ -n "$out" ] || out="$default"
    else
        ra_die "need jq or python3 to read chezmoi data"
    fi
    printf '%s' "$out"
}

# ra_cfg_keys DOTTED.PATH: child keys of the object at
# [data.remote_access.PATH], one per line; empty when absent or not an
# object. Same jq/python3 split as ra_cfg.
ra_cfg_keys() {
    local dotted="$1" json seg jqpath=""
    json="$(ra_data_json)"
    while [ -n "$dotted" ]; do
        seg="${dotted%%.*}"
        jqpath="${jqpath}[\"${seg}\"]"
        [ "$dotted" = "$seg" ] && break
        dotted="${dotted#*.}"
    done
    if command -v jq >/dev/null 2>&1; then
        # Leading dot: see the note in ra_cfg.
        printf '%s' "$json" | jq -b -r ".${jqpath} // {} | keys[]?" 2>/dev/null || true
    elif command -v python3 >/dev/null 2>&1; then
        printf '%s' "$json" | python3 -c '
import json, sys
doc = json.load(sys.stdin)
for seg in sys.argv[1].split("."):
    if not isinstance(doc, dict) or seg not in doc:
        doc = None
        break
    doc = doc[seg]
if isinstance(doc, dict):
    for key in doc:
        print(key)
' "$1" 2>/dev/null || true
    else
        ra_die "need jq or python3 to read chezmoi data"
    fi
}

# ra_os: the running platform (uname -s), cached per process.
ra_os() {
    [ -n "${_RA_OS:-}" ] || _RA_OS="$(uname -s)"
    printf '%s\n' "$_RA_OS"
}

# ra_in_wsl: true when this shell runs inside WSL. RA_PROC_VERSION overrides
# the /proc/version content so tests pin either side of the branch on any
# host (the same seam ra_desktop_detected will use for setup).
ra_in_wsl() {
    local pv="${RA_PROC_VERSION:-}"
    if [ -z "$pv" ] && [ -r /proc/version ]; then
        pv="$(cat /proc/version)"
    fi
    case "$pv" in
        *microsoft* | *Microsoft*) return 0 ;;
        *) return 1 ;;
    esac
}

# ra_tcp_probe HOST PORT: best-effort TCP connect through bash /dev/tcp,
# 1s timeout when `timeout` exists. rc 0 = something accepted the connect.
ra_tcp_probe() {
    local host="$1" port="$2"
    if command -v timeout >/dev/null 2>&1; then
        timeout 1 bash -c ": <'/dev/tcp/${host}/${port}'" 2>/dev/null
    else
        bash -c ": <'/dev/tcp/${host}/${port}'" 2>/dev/null
    fi
}

# ra_tailscale_state: resolves the tailscale CLI into RA_TS_STATE =
# absent | unauth | ok, with the status JSON in RA_TS_JSON for the ok detail
# lines. Globals on purpose: callers must not run this inside a command
# substitution - the subshell would drop both. unauth covers everything
# short of a Running backend; the doctor renders it as the authenticate
# WARN, never a crash.
ra_tailscale_state() {
    RA_TS_STATE="absent"
    RA_TS_JSON=""
    command -v tailscale >/dev/null 2>&1 || return 0
    RA_TS_JSON="$(tailscale status --json 2>/dev/null)" || RA_TS_JSON=""
    if [ -z "$RA_TS_JSON" ]; then
        RA_TS_STATE="unauth"
        return 0
    fi
    case "$(ra_json_str "$RA_TS_JSON" BackendState unknown)" in
        Running) RA_TS_STATE="ok" ;;
        *)       RA_TS_STATE="unauth" ;;
    esac
    return 0
}

ra_status_tailscale() {
    printf 'Tailscale:\n'
    local name address
    ra_tailscale_state
    case "$RA_TS_STATE" in
        absent)
            ra_warn 'tailscale: not installed (manual: install Tailscale, then: sudo tailscale up)'
            ;;
        unauth)
            ra_warn 'tailscale: not authenticated - manual action required: authenticate (run: sudo tailscale up, then log in)'
            ;;
        ok)
            name="$(ra_json_str "$RA_TS_JSON" CurrentTailnet.Name 'unknown tailnet')"
            address="$(ra_json_str "$RA_TS_JSON" Self.TailscaleIPs.0 'none')"
            ra_ok "tailscale: connected (tailnet: ${name}, address: ${address})"
            ;;
    esac
    return 0
}

ra_status_ssh() {
    printf 'SSH:\n'
    local out
    case "$(ra_os)" in
        Darwin)
            if [ "$(ra_cfg ssh.enabled false)" != "true" ]; then
                ra_warn 'ssh: not configured for this host (ssh.enabled)'
                return 0
            fi
            # Check-only: enabling Remote Login stays a manual step.
            out="$(systemsetup -getremotelogin 2>/dev/null)" || out=""
            case "$out" in
                *"Remote Login: On"*)  ra_ok 'ssh: Remote Login on' ;;
                *"Remote Login: Off"*) ra_fail 'ssh: Remote Login off (manual: System Settings > General > Sharing > Remote Login)' ;;
                *)                     ra_warn 'ssh: Remote Login state unavailable (check manually: systemsetup -getremotelogin)' ;;
            esac
            ;;
        *)
            if [ "$(ra_cfg ssh.enabled false)" != "true" ]; then
                ra_warn 'ssh: not configured for this host (ssh.enabled)'
                return 0
            fi
            if ! command -v systemctl >/dev/null 2>&1; then
                ra_warn 'ssh: systemctl unavailable - sshd state unknown'
                return 0
            fi
            if [ "$(systemctl is-active ssh 2>/dev/null || true)" = "active" ]; then
                ra_ok 'ssh: sshd active'
            else
                ra_fail 'ssh: sshd not active (fix: systemctl enable --now ssh)'
            fi
            ;;
    esac
    ra_keys status || ra_fail 'ssh keys: authorization check failed'
    return 0
}

ra_status_rdp() {
    printf 'RDP:\n'
    case "$(ra_os)" in
        Darwin)
            if [ "$(ra_cfg macos.screen_sharing false)" != "true" ]; then
                ra_warn 'rdp: not configured for this host (macos.screen_sharing)'
                return 0
            fi
            if ra_tcp_probe 127.0.0.1 5900; then
                ra_ok 'rdp: Screen Sharing listening on :5900 (recovery path)'
            else
                ra_warn 'rdp: Screen Sharing not active (manual: System Settings > General > Sharing > Screen Sharing)'
            fi
            ;;
        *)
            if [ "$(ra_cfg rdp.enabled false)" != "true" ]; then
                ra_warn 'rdp: not configured for this host (rdp.enabled)'
                return 0
            fi
            if ra_in_wsl; then
                ra_warn 'rdp: not applicable inside WSL'
                return 0
            fi
            local state=""
            if command -v systemctl >/dev/null 2>&1; then
                state="$(systemctl is-active xrdp 2>/dev/null || true)"
            fi
            case "$state" in
                active)   ra_ok 'rdp: xrdp active' ;;
                inactive) ra_fail 'rdp: xrdp not active (fix: systemctl enable --now xrdp)' ;;
                *)        ra_warn 'rdp: xrdp not resolved yet (desktop environment detection runs during setup)' ;;
            esac
            ;;
    esac
    return 0
}

ra_status_serve() {
    printf 'Tailscale Serve:\n'
    local out
    ra_tailscale_state
    case "$RA_TS_STATE" in
        absent)
            ra_warn 'serve: skipped (tailscale not installed)'
            return 0
            ;;
        unauth)
            ra_warn 'serve: skipped (tailscale not authenticated)'
            return 0
            ;;
    esac
    if ! out="$(tailscale serve status 2>/dev/null)"; then
        ra_warn 'serve: status unavailable'
        return 0
    fi
    case "$out" in
        "" | *"No serve configuration"*)
            ra_warn 'serve: none active (dot remote setup re-applies the configured mappings)'
            ;;
        *)
            ra_ok 'serve: active mappings'
            printf '%s\n' "$out" | sed 's/^/  /'
            ;;
    esac
    return 0
}

# ra_status_cf: the Cloudflare CLI (#531) - its version and whether it is signed in, never
# the account. Sign-in stays the operator's (cf auth login). On WSL a cf found under /mnt is
# the Windows copy (invariant #21), not one this side installed. RA_TUNNEL_LAYERS=0 (the
# offline status tests) leaves the sign-in, which asks Cloudflare, unchecked.
ra_status_cf() {
    local cf_bin ver
    cf_bin="$(command -v cf 2>/dev/null || true)"
    if [ -z "$cf_bin" ]; then
        ra_warn 'cf: not installed (the remote_access group installs it: dot up)'
        return 0
    fi
    case "$cf_bin" in
        /mnt/*)
            ra_warn "cf: only the Windows copy is on PATH (${cf_bin}); the remote_access group installs this side's: dot up"
            return 0 ;;
    esac
    ver="$(ra_cf_run 15 --version | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true)"
    if [ "${RA_TUNNEL_LAYERS:-1}" = 0 ]; then
        ra_ok "cf: ${ver:-installed} (sign-in not checked)"
    elif ra_cf_signed_in; then
        ra_ok "cf: ${ver:-installed}, signed in"
    else
        ra_warn "cf: ${ver:-installed}, not signed in (operator step: cf auth login)"
    fi
}

# ra_cf_signed_in: cf auth whoami exits 0 signed in or not (cf 1.4.0), so its JSON decides:
# authenticated and a valid token, both true. Only those two fields are looked at; the rest
# (the account) is never printed.
ra_cf_signed_in() {
    local who
    who="$(ra_cf_run 20 auth whoami --json | tr -d ' \t\r\n')" || return 1
    case "$who" in *'"authenticated":true'*) ;; *) return 1 ;; esac
    case "$who" in *'"tokenValid":true'*) return 0 ;; esac
    return 1
}

ra_cf_run() { # SECONDS ARGS... - cf with no stdin and stderr dropped, under timeout when there is one
    local seconds="$1"
    shift
    if command -v timeout >/dev/null 2>&1; then
        timeout "$seconds" cf "$@" </dev/null 2>/dev/null
    else
        cf "$@" </dev/null 2>/dev/null
    fi
}

ra_status_cloudflare() {
    printf 'Cloudflare:\n'
    ra_status_cf
    if ! command -v cloudflared >/dev/null 2>&1; then
        ra_warn 'cloudflared: not installed'
        return 0
    fi
    local cfg="${HOME}/.cloudflared/config.yml"
    if [ ! -f "$cfg" ]; then
        ra_warn "cloudflared: no local tunnel config at ${cfg} (dot remote tunnel render writes it)"
        return 0
    fi
    # Validate quietly: cloudflared's errors can echo config lines, and the
    # doctor never prints configuration content. --config is a `tunnel` flag:
    # placed after `ingress validate`, cloudflared prints its help and exits 0.
    if cloudflared tunnel --config "$cfg" ingress validate >/dev/null 2>&1; then
        ra_ok "cloudflared: tunnel config valid (${cfg})"
    else
        ra_fail "cloudflared: tunnel config invalid (${cfg}) (fix: dot remote tunnel render)"
    fi
    # Every entry is declared public or Access-protected, never neither (#541).
    if [ -n "$(ra_cfg_keys tunnel.ingress)" ]; then
        ra_tunnel_py check || true
        # ...and each Access-protected one is enforced by cloudflared (#420).
        ra_tunnel_py access-check --config-file "$cfg" || true
    fi
    # The layers, each with its own failure and fix (#541): zone, records,
    # connector, origins, local resolution against public DNS, public answers.
    # RA_TUNNEL_LAYERS=0 leaves them out (the status tests, which run offline).
    local id n
    id="$(ra_cfg tunnel.id "")"
    if [ -n "$id" ] && [ "${RA_TUNNEL_LAYERS:-1}" != 0 ]; then
        n="$(ra_tunnel_connections "$id" "${HOME}/.cloudflared")"
        ra_tunnel_py layers --connections "${n:--1}" || true
    fi
    return 0
}

ra_status_services() {
    printf 'Applications:\n'
    local names name host port svc_env
    names="$(ra_cfg_keys services)"
    if [ -z "$names" ]; then
        ra_warn 'applications: none configured'
        return 0
    fi
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        if [ "$(ra_cfg "services.${name}.enabled" false)" != "true" ]; then
            ra_warn "${name}: disabled"
            continue
        fi
        host="$(ra_cfg "services.${name}.host" "127.0.0.1")"
        port="$(ra_cfg "services.${name}.port" "")"
        svc_env="$(ra_cfg "services.${name}.environment" "unknown")"
        if [ "$host" != "127.0.0.1" ]; then
            ra_fail "${name}: target ${host}:${port} is not loopback (fix: bind the app to 127.0.0.1)"
            continue
        fi
        if [ -z "$port" ]; then
            ra_warn "${name}: no port configured (${svc_env})"
            continue
        fi
        if ! command -v timeout >/dev/null 2>&1; then
            ra_warn "${name}: port check skipped, timeout unavailable (127.0.0.1:${port}, ${svc_env})"
            continue
        fi
        if ra_tcp_probe "$host" "$port"; then
            ra_ok "${name}: listening on 127.0.0.1:${port} (${svc_env})"
        else
            ra_fail "${name}: not listening on 127.0.0.1:${port} (${svc_env}; start the app or fix its bind)"
        fi
    done <<EOF
$names
EOF
    return 0
}

ra_status_tmux() {
    printf 'tmux:\n'
    # RA_TMUX_BIN overrides the resolved binary: a host-installed tmux
    # cannot be un-installed, so tests pin the absent branch through an
    # unresolvable name instead of PATH games.
    local tmux_bin="${RA_TMUX_BIN:-tmux}" out
    if ! command -v "$tmux_bin" >/dev/null 2>&1; then
        ra_warn 'tmux: not installed (session persistence unavailable here)'
        return 0
    fi
    if ! out="$("$tmux_bin" ls 2>/dev/null)"; then
        ra_warn 'tmux: no active sessions'
        return 0
    fi
    ra_ok 'tmux: active sessions'
    printf '%s\n' "$out" | sed 's/^/  /'
    return 0
}

# Sections run best-effort: a probe failing inside one section degrades that
# section, never the doctor (exit 0 always).
ra_status_section() {
    "$@" || ra_fail "section probe failed: ${1#ra_status_}"
}

cmd_status() {
    # Read-only doctor; with [data.remote_access] absent or disabled there
    # is nothing to doctor.
    local enabled
    enabled="$(ra_cfg enabled false)"
    if [ "$enabled" != "true" ]; then
        printf 'not configured\n'
        return 0
    fi
    ra_status_section ra_status_tailscale
    ra_status_section ra_status_ssh
    ra_status_section ra_status_rdp
    ra_status_section ra_status_serve
    ra_status_section ra_status_cloudflare
    ra_status_section ra_status_services
    ra_status_section ra_status_tmux
    return 0
}

# ---------------------------------------------------------------------------
# tunnel render/validate - the machine-local cloudflared config (spec §4).
# render writes $RA_TUNNEL_CONFIG (default $HOME/.cloudflared/config.yml)
# from [data.remote_access.tunnel]: one ingress entry per declared
# hostname/service pair, terminal http_status:404 always appended,
# credentials referenced by path only. validate line-scans an existing
# config: every http:// origin must be 127.0.0.1 and the last ingress entry
# must be http_status:404. Findings name the problem class only - the
# config's own lines are never echoed (credential material lives next door
# in ~/.cloudflared, and validate's output is not the place it leaks).
# ---------------------------------------------------------------------------

ra_tunnel_render() {
    local cfg="${RA_TUNNEL_CONFIG:-${HOME}/.cloudflared/config.yml}"
    local json id name hostname service team aud ingress=""
    json="$(ra_data_json)"
    id="$(ra_json_str "$json" tunnel.id "")"
    [ -n "$id" ] || ra_die "tunnel render: no tunnel id under [data.remote_access.tunnel]"
    mkdir -p -- "${cfg%/*}"
    # ra_cfg_keys yields the ingress names sorted (jq `keys`), so repeated
    # renders are byte-identical for the same data.
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        hostname="$(ra_json_str "$json" "tunnel.ingress.${name}.hostname" "")"
        service="$(ra_json_str "$json" "tunnel.ingress.${name}.service" "")"
        [ -n "$hostname" ] || ra_die "tunnel render: ingress ${name} has no hostname"
        [ -n "$service" ] || ra_die "tunnel render: ingress ${name} has no service"
        ingress="${ingress}  - hostname: ${hostname}
    service: ${service}
"
        # An access table on a website makes cloudflared itself require a
        # valid Access token for this hostname (#420): without one the request
        # is refused before the origin, so a missing or wrong Access
        # application keeps the name closed. Cloudflare documents the check
        # for HTTP requests only, so ssh/rdp/tcp entries stay guarded at the
        # edge alone. Both values land as bare YAML scalars.
        team="$(ra_json_str "$json" "tunnel.ingress.${name}.access.team" "")"
        aud="$(ra_json_str "$json" "tunnel.ingress.${name}.access.aud" "")"
        case "$service" in
            http://* | https://*) ;;
            *) team="" aud="" ;;
        esac
        if [ -n "$team" ] || [ -n "$aud" ]; then
            case "$team" in
                "" | -* | *- | *[!a-z0-9-]*) ra_die "tunnel render: ingress ${name} has no valid access.team" ;;
            esac
            case "$aud" in
                "" | *[!A-Za-z0-9-]*) ra_die "tunnel render: ingress ${name} has no valid access.aud" ;;
            esac
            ingress="${ingress}    originRequest:
      access:
        required: true
        teamName: ${team}
        audTag:
          - ${aud}
"
        fi
    done <<EOF
$(ra_cfg_keys tunnel.ingress)
EOF
    cat >"$cfg" <<EOF
tunnel: ${id}
credentials-file: ${HOME}/.cloudflared/${id}.json

ingress:
${ingress}  - service: http_status:404
EOF
    printf 'tunnel config written: %s\n' "$cfg"
}

ra_tunnel_validate() {
    local cfg="${RA_TUNNEL_CONFIG:-${HOME}/.cloudflared/config.yml}"
    [ -f "$cfg" ] || ra_die "tunnel validate: no config at ${cfg}"
    local line origin last="" loopback=0 terminal=0
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            *"service: http://"*)
                # Origin host check: everything between http:// and the
                # next : or / must be the loopback literal.
                origin="${line#*"service: http://"}"
                origin="${origin%%[:/]*}"
                [ "$origin" = "127.0.0.1" ] || loopback=$((loopback + 1))
                ;;
        esac
        case "$line" in
            *service:*) last="$line" ;;
        esac
    done <"$cfg"
    case "$last" in
        *"service: http_status:404"*) terminal=1 ;;
    esac
    [ "$loopback" -eq 0 ] ||
        ra_fail "tunnel validate: loopback - ${loopback} http:// origin(s) not on 127.0.0.1 (${cfg})"
    [ "$terminal" -eq 1 ] ||
        ra_fail "tunnel validate: http_status:404 - the last ingress entry must be service: http_status:404 (${cfg})"
    if [ "$loopback" -eq 0 ] && [ "$terminal" -eq 1 ]; then
        ra_ok "tunnel config valid (${cfg})"
        return 0
    fi
    return 1
}

# ra_tunnel_access_check: every Access-protected entry's rule in the rendered
# config makes cloudflared require a valid Access token for its hostname
# (#420). It needs the chezmoi data, so the elevated service step, which
# validates the staged copy as root, relies on its unelevated half having
# run it.
ra_tunnel_access_check() {
    local cfg="${RA_TUNNEL_CONFIG:-${HOME}/.cloudflared/config.yml}"
    ra_tunnel_py access-check --config-file "$cfg"
}

# ---------------------------------------------------------------------------
# tunnel add/remove (#541) - one command per hostname. scripts/remote_tunnel.py
# owns what both twins must do alike: the exposure rule (public or
# Access-protected, never neither), the chezmoi.toml edit and the DNS record
# delete through the token cloudflared keeps in cert.pem. This side runs
# cloudflared and re-renders. A second add of the same entry changes nothing:
# no TOML write, no DNS call (unless its record is missing), no render.
# ---------------------------------------------------------------------------

# ra_tunnel_py ACTION ARGS...: run the helper on the effective data and print
# its OK/WARN/FAIL lines with the doctor's markers; returns the helper's exit.
ra_tunnel_py() {
    local script_dir out rc=0 python
    script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
    python="$(command -v python3 || command -v python || true)"
    [ -n "$python" ] || { ra_fail 'tunnel: python3 is required'; return 1; }
    out="$(ra_data_json | "$python" "$script_dir/remote_tunnel.py" "$@")" || rc=$?
    ra_tunnel_print "$out"
    return "$rc"
}

# ra_tunnel_py_lines PYTHON ACTION ARGS...: the same, for an action that reads
# no chezmoi data (system-stage runs as root).
ra_tunnel_py_lines() {
    local python="$1" out rc=0
    shift
    out="$("$python" "$(ra_tunnel_helper)" "$@" </dev/null)" || rc=$?
    ra_tunnel_print "$out"
    return "$rc"
}

ra_tunnel_print() {
    local out="$1" kind text
    while IFS="$(printf '\t')" read -r kind text; do
        case "$kind" in
            OK)   ra_ok "$text" ;;
            WARN) ra_warn "$text" ;;
            FAIL) ra_fail "$text" ;;
            "")   ;;
            *)    printf '%s\n' "$kind${text:+ $text}" ;;
        esac
    done <<EOF
$out
EOF
}

ra_chezmoi_config_path() {
    local config
    config="$(chezmoi execute-template '{{ .chezmoi.configFile }}')" || return 1
    [ -n "$config" ] || ra_die 'cannot resolve the local chezmoi config path'
    printf '%s' "$config"
}

# ra_tunnel_service_note: a registered connector reads its own copy of the
# config, so a changed ingress reaches it only through the service step.
ra_tunnel_service_note() {
    command -v systemctl >/dev/null 2>&1 || return 0
    grep -q '^cloudflared' <<<"$(systemctl list-unit-files cloudflared.service 2>/dev/null || true)" || return 0
    ra_warn 'cloudflared service: registered - it serves the change after: dot remote tunnel service'
}

# ---------------------------------------------------------------------------
# tunnel service (#541) - a connector that verifiably connects. The service
# runs as root and reads /etc/cloudflared, while login, create and render all
# write to ~/.cloudflared; the elevated run copies the three files across
# (remote_tunnel.py system-stage, so it needs no chezmoi as root), installs
# or repairs the unit, restarts it when anything changed or it is not
# connected, and then reads the connections from Cloudflare's side. An
# unelevated run does the user's half - render and validate - and prints the
# one elevated command. A healthy service with nothing to stage is verified,
# not restarted. RA_TUNNEL_SYSTEM_DIR and RA_TUNNEL_SOURCE_DIR are the seams.
# ---------------------------------------------------------------------------

ra_plural() { if [ "$1" = 1 ]; then printf '1 %s' "$2"; else printf '%s %ss' "$1" "$2"; fi; }

# ra_dns_flush: after a record changes, drop this machine's cached answers so
# a stale "no such name" does not outlive the change. Best effort: systemd-
# resolved only. An unprivileged flush can be refused, so tunnel service (root)
# flushes too, once connected. RA_DNS_FLUSH=0 turns it off (the tests).
ra_dns_flush() {
    [ "${RA_DNS_FLUSH:-1}" = 1 ] || return 0
    command -v resolvectl >/dev/null 2>&1 || return 0
    if resolvectl flush-caches >/dev/null 2>&1; then
        ra_ok 'local DNS cache flushed'
    else
        ra_warn 'local DNS cache: not flushed - tunnel service, run elevated, flushes it (or: sudo resolvectl flush-caches)'
    fi
}

ra_tunnel_helper() {
    printf '%s/remote_tunnel.py' "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
}

# ra_tunnel_connections ID CERT_DIR: live connections Cloudflare reports, -1
# when the lookup cannot run.
ra_tunnel_connections() {
    local info python
    python="$(command -v python3 || command -v python || true)"
    info="$(cloudflared tunnel --origincert "$2/cert.pem" info --output json "$1" 2>/dev/null)" || { printf -- '-1'; return 0; }
    printf '%s' "$info" | "$python" "$(ra_tunnel_helper)" connections 2>/dev/null || printf -- '-1'
}

ra_tunnel_wait_connected() { # ID SYSTEM_DIR -> count on stdout, 0 after the wait
    local tries="${RA_TUNNEL_WAIT_TRIES:-15}" n=0
    while :; do
        n="$(ra_tunnel_connections "$1" "$2")"
        [ "${n:-0}" -gt 0 ] && break
        tries=$((tries - 1))
        [ "$tries" -gt 0 ] || break
        sleep "${RA_TUNNEL_WAIT_STEP:-2}"
    done
    printf '%s' "${n:-0}"
}

ra_tunnel_service() {
    local sysdir="${RA_TUNNEL_SYSTEM_DIR:-/etc/cloudflared}" source user_home python rc=0 changed=0 id n script
    [ "$(ra_os)" = "Linux" ] ||
        ra_die 'tunnel service: Linux (systemd) here, Windows through remote-access.ps1; elsewhere register cloudflared by hand'
    command -v cloudflared >/dev/null 2>&1 || ra_die 'tunnel service: cloudflared is not installed'
    command -v systemctl >/dev/null 2>&1 || ra_die 'tunnel service: systemctl unavailable (systemd is required)'
    python="$(command -v python3 || command -v python || true)"
    [ -n "$python" ] || ra_die 'tunnel service: python3 is required'
    if [ "$(id -u)" != "0" ]; then
        ra_tunnel_render || return 1
        ra_tunnel_validate || return 1
        ra_tunnel_access_check || return 1
        script="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/$(basename -- "${BASH_SOURCE[0]}")"
        printf '%s
' 'ACTION REQUIRED (elevated):' "    sudo bash ${script} tunnel service"
        return 1
    fi
    # Root: the files come from the invoking user's profile, not root's.
    source="${RA_TUNNEL_SOURCE_DIR:-}"
    if [ -z "$source" ]; then
        user_home="$HOME"
        if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
            user_home="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
        fi
        source="${user_home}/.cloudflared"
    fi
    RA_TUNNEL_CONFIG="${source}/config.yml" ra_tunnel_validate || return 1
    ra_tunnel_py_lines "$python" system-stage --source-dir "$source" --dest-dir "$sysdir" || rc=$?
    case "$rc" in
        0) changed=1 ;;
        3) ;;
        *) return 1 ;;
    esac
    id="$(sed -n 's/^tunnel:[[:space:]]*\([0-9A-Fa-f-]\{36\}\)[[:space:]]*$/\1/p' "${sysdir}/config.yml")"
    if ! grep -q '^cloudflared' <<<"$(systemctl list-unit-files cloudflared.service 2>/dev/null || true)"; then
        cloudflared --config "${sysdir}/config.yml" service install >/dev/null 2>&1 ||
            { ra_fail 'cloudflared service: install failed (run: sudo cloudflared --config '"${sysdir}"'/config.yml service install)'; return 1; }
        ra_ok 'cloudflared service: unit installed'
        changed=1
    fi
    if ! grep -Fq -- "${sysdir}/config.yml" <<<"$(systemctl show -p ExecStart --value cloudflared 2>/dev/null || true)"; then
        ra_fail "cloudflared service: the unit does not read ${sysdir}/config.yml (fix: sudo cloudflared service uninstall, then rerun)"
        return 1
    fi
    if [ "$(systemctl is-enabled cloudflared 2>/dev/null || true)" != "enabled" ]; then
        systemctl enable cloudflared >/dev/null 2>&1 && ra_ok 'cloudflared service: enabled at boot'
    fi
    if [ "$changed" -eq 0 ] && [ "$(systemctl is-active cloudflared 2>/dev/null || true)" = "active" ]; then
        n="$(RA_TUNNEL_WAIT_TRIES=1 ra_tunnel_wait_connected "$id" "$sysdir")"
        if [ "$n" -gt 0 ]; then
            ra_ok "cloudflared service: connected ($(ra_plural "$n" connection)), nothing to change"
            ra_dns_flush
            return 0
        fi
    fi
    systemctl restart cloudflared || { ra_fail 'cloudflared service: restart failed (journalctl -u cloudflared)'; return 1; }
    ra_ok 'cloudflared service: restarted'
    n="$(ra_tunnel_wait_connected "$id" "$sysdir")"
    if [ "$n" -gt 0 ]; then
        ra_ok "cloudflared service: connected ($(ra_plural "$n" connection))"
        ra_dns_flush
        return 0
    fi
    ra_fail 'cloudflared service: running but no tunnel connections (journalctl -u cloudflared)'
    return 1
}

ra_tunnel_add() {
    local name="${1:-}" config rc=0 route=0 dns=0 id hostname
    case "$name" in "" | -*) ra_die 'usage: dot remote tunnel add NAME --hostname HOST --service URL (--public [--origin-down] | --access-team T --access-aud A)' ;; esac
    command -v cloudflared >/dev/null 2>&1 || ra_die 'tunnel add: cloudflared is not installed'
    config="$(ra_chezmoi_config_path)" || return 1
    ra_tunnel_py add "$@" --config "$config" || rc=$?
    case "$rc" in
        0) route=1 ;;
        3)
            # Already declared: create the record only when it is missing.
            ra_tunnel_py dns-check "$name" || dns=$?
            [ "$dns" -eq 4 ] && route=1
            ;;
        *) return 1 ;;
    esac
    id="$(ra_cfg tunnel.id "")"
    hostname="$(ra_cfg "tunnel.ingress.${name}.hostname" "")"
    if [ "$route" -eq 1 ]; then
        if cloudflared tunnel route dns "$id" "$hostname" >/dev/null 2>&1; then
            ra_ok "${hostname}: DNS record created"
            ra_dns_flush
        else
            ra_fail "${hostname}: cloudflared tunnel route dns failed (check: cloudflared tunnel login, and that the zone is on this account)"
            return 1
        fi
    fi
    [ "$rc" -eq 0 ] || return 0
    ra_tunnel_render
    ra_tunnel_validate || return 1
    ra_tunnel_access_check || return 1
    ra_tunnel_service_note
}

ra_tunnel_remove() {
    local name="${1:-}" config rc=0
    { [ $# -eq 1 ] && [ -n "$name" ]; } || ra_die 'usage: dot remote tunnel remove NAME'
    config="$(ra_chezmoi_config_path)" || return 1
    ra_tunnel_py remove "$name" --config "$config" || rc=$?
    case "$rc" in
        3) return 0 ;;
        0 | 1) ;;
        *) return 1 ;;
    esac
    # The entry is gone either way (rc 1: its record was not deleted).
    [ "$rc" -ne 0 ] || ra_dns_flush
    ra_tunnel_render
    ra_tunnel_validate || return 1
    ra_tunnel_access_check || return 1
    ra_tunnel_service_note
    return "$rc"
}

# ---------------------------------------------------------------------------
# Local authoritative public-key contract. No generation or cross-OS targets.
# ---------------------------------------------------------------------------

ra_keys() {
    [ "$#" -le 2 ] || ra_die 'usage: dot remote keys {status|sync|remove NAME}'
    local action="${1:-status}" name="${2:-}" config script_dir
    script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
    local args=("$script_dir/remote_keys.py" "$action" --public-key-dir "$HOME/.ssh"
        --authorized-keys "$HOME/.ssh/authorized_keys" --platform unix
        --sshd-config "${RA_SSHD_CONFIG:-/etc/ssh/sshd_config}")
    if [ "$action" = sync ] || [ "$action" = remove ]; then
        config="$(chezmoi execute-template '{{ .chezmoi.configFile }}')" || return 1
        [ -n "$config" ] || ra_die 'cannot resolve the local chezmoi config path'
        args+=(--config "$config")
    fi
    if [ "$action" = remove ]; then
        [ -n "$name" ] || ra_die 'keys remove requires NAME'
        args+=("$name")
    elif [ -n "$name" ]; then
        ra_die 'unexpected key argument'
    fi
    # `count` reads only authorized_keys and exits without touching stdin. Piping
    # the data into it lets the writer die of SIGPIPE (rc 141), which under
    # `set -o pipefail` turns a plain count into a silent failure. It needs no
    # data, so it gets none.
    if [ "$action" = count ]; then
        python3 "${args[@]}" </dev/null
        return
    fi
    ra_data_json | python3 "${args[@]}"
}

# ---------------------------------------------------------------------------
# setup (spec §6) - idempotent configure, Unix arm. Prerequisites are
# checked, never installed (xrdp is the sanctioned exception, §11); an
# unauthenticated Tailscale prints the issue's ACTION REQUIRED block and
# stops only the Tailscale-dependent paths (Serve mappings, the
# tailnet-scoped firewall verification); every write verifies current state
# first, so an already-correct host is verified, not rewritten - a second
# run records no mutations and setup exits non-zero only on hard failure.
# ---------------------------------------------------------------------------

# ra_desktop_detected: the spec §6 signal chain for the xrdp decision. WSL
# exclusion first - the /proc/version microsoft fingerprint (RA_PROC_VERSION
# overrides it for tests, the same seam ra_in_wsl uses; an exported
# WSL_DISTRO_NAME is the other fingerprint) - then `systemctl get-default`
# returning graphical.target (servers default to multi-user.target), then
# the corroborating signals: a non-empty session directory or the
# display-manager unit alias. rc 0 = desktop present, 1 = server/WSL/none.
ra_desktop_detected() {
    local pv dir unit
    pv="${RA_PROC_VERSION:-}"
    if [ -z "$pv" ]; then
        if [ -n "${WSL_DISTRO_NAME:-}" ]; then
            return 1
        fi
        if [ -r /proc/version ]; then
            pv="$(cat /proc/version 2>/dev/null)" || pv=""
        fi
    fi
    case "$pv" in
        *microsoft* | *Microsoft*) return 1 ;;
    esac
    if command -v systemctl >/dev/null 2>&1; then
        [ "$(systemctl get-default 2>/dev/null || true)" = "graphical.target" ] && return 0
    fi
    # RA_DESKTOP_SESSION_DIRS / RA_DESKTOP_DM_UNITS override these two real
    # filesystem probes (tests only, same seam family as RA_PROC_VERSION):
    # unlike every other signal above, these two read the REAL host
    # unconditionally, so a test runner that is itself a desktop install
    # (not just the target host under test) detects its OWN session files
    # and takes the xrdp branch even for a fixture meant to simulate a
    # headless server - confirmed live on a real Ubuntu Desktop VM, where a
    # "server" test fixture's `setup` ran straight into the strict
    # no-apt-get-calls-expected stub (issue #431 Run 6).
    for dir in ${RA_DESKTOP_SESSION_DIRS:-/usr/share/xsessions /usr/share/wayland-sessions}; do
        [ -d "$dir" ] || continue
        set -- "$dir"/*
        [ -e "$1" ] && return 0
    done
    for unit in ${RA_DESKTOP_DM_UNITS:-\
        /etc/systemd/system/display-manager.service \
        /lib/systemd/system/display-manager.service \
        /usr/lib/systemd/system/display-manager.service}; do
        [ -e "$unit" ] && return 0
    done
    return 1
}

# ra_serve_apply: one Tailscale Serve mapping per configured service with
# tailscale = true (spec §6: path-scoped per instance, targets stay
# loopback). Idempotent: `tailscale serve status` is read first and a
# service whose target is already mapped is verified, not rewritten. A
# non-loopback configured host is refused, never served. The caller gates
# this on ra_tailscale_state = ok.
ra_serve_apply() {
    local json name host port target status
    json="$(ra_data_json)"
    status="$(tailscale serve status 2>/dev/null)" || status=""
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        [ "$(ra_json_str "$json" "services.${name}.tailscale" false)" = "true" ] || continue
        host="$(ra_json_str "$json" "services.${name}.host" "127.0.0.1")"
        port="$(ra_json_str "$json" "services.${name}.port" "")"
        if [ "$host" != "127.0.0.1" ]; then
            ra_fail "serve ${name}: target ${host}:${port} is not loopback - refused (fix the app's bind first)"
            continue
        fi
        if [ -z "$port" ]; then
            ra_warn "serve ${name}: no port configured - skipped"
            continue
        fi
        target="http://${host}:${port}"
        case "$status" in
            *"$target"*)
                ra_ok "serve ${name}: already mapped (${target})"
                ;;
            *)
                tailscale serve --bg --set-path "/${name}" "$target"
                ra_ok "serve ${name}: mapped /${name} to ${target}"
                ;;
        esac
    done <<EOF
$(ra_cfg_keys services)
EOF
    return 0
}

# ra_setup_linux: the spec §6 Linux arm - sshd enable + running, the
# tailnet-scoped firewall verification (authenticated gate only, see
# ra_firewall_check), then the desktop-gated xrdp path. linux.ssh /
# linux.rdp guard their branches so a host that did not declare them is
# not touched.
ra_setup_linux() {
    if [ "$(ra_cfg ssh.enabled false)" = "true" ]; then
        if ! command -v systemctl >/dev/null 2>&1; then
            ra_warn 'ssh: systemctl unavailable - enable sshd manually (sudo systemctl enable --now ssh)'
        elif [ "$(systemctl is-active ssh 2>/dev/null || true)" = "active" ]; then
            ra_ok 'ssh: sshd already active'
        else
            systemctl enable --now ssh
            ra_ok 'ssh: sshd enabled and started'
        fi
    fi
    if [ "$RA_TS_STATE" = "ok" ]; then
        ra_firewall_check
    fi
    ra_setup_linux_rdp
    return 0
}

# ra_setup_linux_rdp: xrdp is the sanctioned setup-time install (spec §11)
# - only on a detected desktop with linux.rdp declared. Detection failure
# reports the server verdict and changes nothing; inside WSL it is not
# applicable. The install goes through RA_PKG_MGR (default apt-get) so
# hosts with another package manager - and the tests - can pin the
# command; an already-resolving xrdp skips straight to the state check.
ra_setup_linux_rdp() {
    [ "$(ra_cfg rdp.enabled false)" = "true" ] || return 0
    if ra_in_wsl; then
        ra_warn 'rdp: not applicable inside WSL'
        return 0
    fi
    if ! ra_desktop_detected; then
        ra_warn 'rdp: server, no GUI - RDP not applicable (nothing changed)'
        return 0
    fi
    local pkg="${RA_PKG_MGR:-apt-get}"
    if ! command -v xrdp >/dev/null 2>&1; then
        "$pkg" install -y xrdp
    else
        ra_ok 'rdp: xrdp already installed'
    fi
    if [ "$(systemctl is-active xrdp 2>/dev/null || true)" = "active" ]; then
        ra_ok 'rdp: xrdp already active'
    else
        systemctl enable --now xrdp
        ra_ok 'rdp: xrdp enabled and started'
    fi
    return 0
}

# ra_setup_darwin: the spec §6 macOS arm - verify Remote Login and Screen
# Sharing state only; enabling stays manual, so this arm never issues a
# write (the tests' strict systemsetup stub fails any call beyond
# -getremotelogin).
ra_setup_darwin() {
    local out
    if [ "$(ra_cfg ssh.enabled false)" = "true" ]; then
        out="$(systemsetup -getremotelogin 2>/dev/null)" || out=""
        case "$out" in
            *"Remote Login: On"*)  ra_ok 'ssh: Remote Login on' ;;
            *"Remote Login: Off"*) ra_fail 'ssh: Remote Login off (manual: System Settings > General > Sharing > Remote Login)' ;;
            *)                     ra_warn 'ssh: Remote Login state unavailable (check manually: systemsetup -getremotelogin)' ;;
        esac
    fi
    if [ "$(ra_cfg macos.screen_sharing false)" = "true" ]; then
        if ra_tcp_probe 127.0.0.1 5900; then
            ra_ok 'rdp: Screen Sharing listening on :5900 (recovery path)'
        else
            ra_warn 'rdp: Screen Sharing not active (manual: System Settings > General > Sharing > Screen Sharing)'
        fi
    fi
    return 0
}

# ra_firewall_check: tailnet-scoped firewall verification, check-only -
# spec §6 lists it among the Tailscale-dependent paths, so it runs only
# behind the authenticated gate, and it never mutates: rule writes stay a
# manual action on Unix (the Windows arm's twin owns its rule writes).
ra_firewall_check() {
    if command -v ufw >/dev/null 2>&1; then
        if ufw status 2>/dev/null | grep -q 'tailscale0'; then
            ra_ok 'firewall: ufw carries a tailscale0 rule'
        else
            ra_warn 'firewall: no tailscale0 rule in ufw (manual: sudo ufw allow in on tailscale0)'
        fi
    elif command -v nft >/dev/null 2>&1; then
        ra_warn 'firewall: nftables present - verify the tailnet scope manually (dot remote does not mutate nftables)'
    fi
    return 0
}

# ra_setup_cloudflared_check: prerequisites are checked, never installed -
# cloudflared's presence is reported with its manual action; service
# registration stays a printed elevated manual step (spec §6).
ra_setup_cloudflared_check() {
    if command -v cloudflared >/dev/null 2>&1; then
        ra_ok 'cloudflared: present (register the service: dot remote tunnel service)'
    else
        ra_warn 'cloudflared: not installed (manual: install cloudflared before using the browser path)'
    fi
    return 0
}

cmd_setup() {
    local enabled
    enabled="$(ra_cfg enabled false)"
    if [ "$enabled" != "true" ]; then
        printf 'not configured\n'
        return 0
    fi
    if [ "$(ra_cfg ssh.enabled false)" = "true" ]; then ra_keys validate || return 1; fi
    # Prerequisite + gate first: RA_TS_STATE is what every later step
    # branches on.
    ra_tailscale_state
    case "$RA_TS_STATE" in
        ok)
            ra_ok 'tailscale: connected'
            ;;
        unauth)
            ra_warn 'tailscale: not authenticated'
            printf '%s\n' 'ACTION REQUIRED:'
            printf '%s\n' 'Authenticate this host with Tailscale, then rerun:'
            printf '%s\n' '    dot remote setup'
            ;;
        absent)
            ra_warn 'tailscale: not installed (manual: install Tailscale, then: sudo tailscale up)'
            ;;
    esac
    # Platform transport writes - independent of Tailscale, run either way.
    case "$(ra_os)" in
        Darwin) ra_setup_darwin ;;
        *)      ra_setup_linux ;;
    esac
    if [ "$(ra_cfg ssh.enabled false)" = "true" ]; then ra_keys sync || return 1; fi
    # Tailscale-dependent path: serve mappings are held unless the backend
    # is authenticated (the firewall verification gates inside the Linux
    # arm on the same state).
    if [ "$RA_TS_STATE" = "ok" ]; then
        ra_serve_apply
    else
        ra_warn "serve: skipped while tailscale is ${RA_TS_STATE} (dependent paths held)"
    fi
    # Tunnel render + service check (machine-local, auth-independent);
    # render only where a tunnel id is actually configured.
    if [ -n "$(ra_cfg tunnel.id "")" ]; then
        ra_tunnel_render
    fi
    ra_setup_cloudflared_check
    printf '%s\n' 'next: verify key login from another device, then run: dot remote harden-ssh'
    return 0
}

# ---------------------------------------------------------------------------
# fix + harden-ssh (spec §8, §4) - the repair-only repairs and the guarded
# key-only flip. fix touches deterministic machine-local state only: sshd
# running again + the expected startup mode restored, the cloudflared
# service restarted when its unit exists but is not running, the configured
# Tailscale Serve mappings re-applied (behind the auth gate, same as setup),
# the local tunnel config re-rendered. It never logs into Tailscale, touches
# Cloudflare Access/ACLs, weakens SSH auth, disables a security control,
# creates a public listener, or exposes a new service - and on an
# already-healthy host it records no mutation at all (the same idempotency
# discipline as setup). The tailnet-scoped firewall stays a verify-only
# path owned by setup, and the :2222 portproxy is Windows-owned - the Unix
# fix only points at the Windows-host arm. harden-ssh is the one place
# remote-access turns an auth control off, so it is guarded twice and
# refuses loudly otherwise.
# ---------------------------------------------------------------------------

# ra_fix_linux: the spec §8 Linux arm - sshd restarted when not active and
# the startup mode restored (enable) when missing, gated on linux.ssh so a
# host that did not declare sshd is not touched. The xrdp path and the
# firewall have no fix arm: setup treats them as detection-gated /
# check-only on Unix (spec §6), so fix owns no repair for them either.
ra_fix_linux() {
    [ "$(ra_cfg ssh.enabled false)" = "true" ] || return 0
    if ! command -v systemctl >/dev/null 2>&1; then
        ra_warn 'ssh: systemctl unavailable - restart sshd manually (sudo systemctl restart ssh)'
        return 0
    fi
    if [ "$(systemctl is-active ssh 2>/dev/null || true)" != "active" ]; then
        systemctl restart ssh
        ra_ok 'ssh: sshd restarted'
    fi
    if [ "$(systemctl is-enabled ssh 2>/dev/null || true)" != "enabled" ]; then
        systemctl enable ssh
        ra_ok 'ssh: sshd startup mode restored (systemctl enable ssh)'
    fi
    return 0
}

# ra_fix_cloudflared: restart the cloudflared service when its unit is
# installed but not running (spec §8). The existence probe is read-only
# (`systemctl list-unit-files` - a unit row in the listing is the cheapest
# reliable existence check); a running service is verified, not bounced
# (repair-only: a healthy host records no mutation); a missing unit has
# nothing to repair; and a host without systemctl (macOS) skips silently -
# its service restarts stay manual, like every other Remote-Login-era
# write.
ra_fix_cloudflared() {
    command -v systemctl >/dev/null 2>&1 || return 0
    if ! systemctl list-unit-files cloudflared.service 2>/dev/null | grep -q '^cloudflared'; then
        return 0
    fi
    if [ "$(systemctl is-active cloudflared 2>/dev/null || true)" = "active" ]; then
        ra_ok 'cloudflared: service running'
    else
        systemctl restart cloudflared
        ra_ok 'cloudflared: service restarted'
    fi
    return 0
}

cmd_fix() {
    # Not configured: a no-op pointing at the docs (spec §4) - never a
    # crash, never a mutation.
    local enabled
    enabled="$(ra_cfg enabled false)"
    if [ "$enabled" != "true" ]; then
        printf 'not configured - see docs/remote-access.md\n'
        return 0
    fi
    if [ "$(ra_cfg ssh.enabled false)" = "true" ]; then ra_keys validate || return 1; fi
    ra_tailscale_state
    case "$RA_TS_STATE" in
        ok)     ra_ok 'tailscale: connected' ;;
        unauth) ra_warn 'tailscale: not authenticated' ;;
        absent) ra_warn 'tailscale: not installed (manual: install Tailscale, then: sudo tailscale up)' ;;
    esac
    case "$(ra_os)" in
        Darwin)
            # Enabling Remote Login / Screen Sharing stays manual on macOS
            # (spec §6) - the Darwin arm's repairs are the shared paths
            # below.
            ;;
        *)
            ra_fix_linux
            ;;
    esac
    # The cloudflared service (spec §8): restart the registered unit when
    # it is not running; the unit-exists gate keeps hosts without the
    # service untouched.
    if [ "$(ra_cfg ssh.enabled false)" = "true" ]; then ra_keys sync || return 1; fi
    ra_fix_cloudflared
    # The :2222 portproxy is Windows-owned - nothing to repair on this side
    # of the pair; point at the Windows-host arm when a WSL arm is declared.
    if [ "$(ra_cfg wsl.enabled false)" = "true" ]; then
        printf 'portproxy: Windows-owned - run: dot remote wsl-reconcile on the Windows host\n'
    fi
    # Tailscale-dependent path, gated exactly like setup: re-applying Serve
    # mappings needs an authenticated backend.
    if [ "$RA_TS_STATE" = "ok" ]; then
        ra_serve_apply
    else
        ra_warn "serve: skipped while tailscale is ${RA_TS_STATE} (dependent paths held)"
    fi
    # The render is deterministic, so a re-render over a valid config is a
    # byte-identical local write, not a mutation.
    if [ -n "$(ra_cfg tunnel.id "")" ]; then
        ra_tunnel_render
    fi
    return 0
}

# ra_sshd_restart: restart the platform sshd after harden-ssh flipped it to
# key-only. Linux (and WSL-local) through systemctl; on macOS the restart
# stays a printed manual step, like every other Remote Login write (spec §6).
ra_sshd_restart() {
    case "$(ra_os)" in
        Darwin)
            ra_warn 'sshd: restart is manual on macOS (sudo launchctl kickstart -k system/com.openssh.sshd)'
            ;;
        *)
            if command -v systemctl >/dev/null 2>&1; then
                systemctl restart ssh
                ra_ok 'sshd: restarted (key-only)'
            else
                ra_warn 'ssh: systemctl unavailable - restart sshd manually (sudo systemctl restart ssh)'
            fi
            ;;
    esac
    return 0
}

# cmd_harden_ssh: flip sshd to key-only (spec §4). Two guards, both
# mandatory: the target's authorized_keys must hold at least one key (a way
# back in exists) and --confirmed must be passed (the operator attests key
# login was tested from another device). A refused run exits 1 with the
# reason and never writes sshd_config. With both guards met, the config at
# RA_SSHD_CONFIG (default /etc/ssh/sshd_config) gains exactly one active
# `PasswordAuthentication no` and sshd restarts. The line is PREPENDED, not
# appended: sshd honors the first value it reads, so a trailing Match block
# can never re-scope the global default. Existing active and commented
# PasswordAuthentication lines are dropped, so a second run is
# byte-identical.
cmd_harden_ssh() {
    local confirmed="" ak="${HOME}/.ssh/authorized_keys" cfg keys=0 line tmp
    while [ $# -gt 0 ]; do
        case "$1" in
            --confirmed) confirmed=1 ;;
            *) ra_die "harden-ssh: unknown argument: $1" ;;
        esac
        shift
    done
    keys="$(ra_keys count)" || return 1
    if [ "$keys" -eq 0 ]; then
        ra_die "harden-ssh: no authorized key in ${ak} - authorize at least one login key first (dot remote setup), then verify key login from another device"
    fi
    if [ -z "$confirmed" ]; then
        ra_die "harden-ssh: needs --confirmed - verify key login from another device first (this writes PasswordAuthentication no)"
    fi
    cfg="${RA_SSHD_CONFIG:-/etc/ssh/sshd_config}"
    [ -f "$cfg" ] || ra_die "harden-ssh: no sshd_config at ${cfg}"
    # Rewrite via a temp file and cat back into place: no sed -i (BSD sed
    # wants a suffix argument) and the original's mode/owner survive, which
    # sshd's StrictModes insists on.
    tmp="$(mktemp "${TMPDIR:-/tmp}/remote-access-sshd-XXXXXX")"
    {
        printf 'PasswordAuthentication no\n'
        while IFS= read -r line || [ -n "$line" ]; do
            case "$line" in
                PasswordAuthentication* | "#PasswordAuthentication"*) ;;
                *) printf '%s\n' "$line" ;;
            esac
        done <"$cfg"
    } >"$tmp"
    cat "$tmp" >"$cfg"
    rm -f -- "$tmp"
    ra_ok "sshd: PasswordAuthentication no (${cfg})"
    ra_sshd_restart
    return 0
}

main() {
    local cmd="${1:-}"
    [ $# -gt 0 ] && shift
    # ${1+"$@"}, not "$@": under set -u, bash 3.2 (macOS /bin/bash, which the
    # header claims to run on) raises "unbound variable" for an empty "$@" -
    # i.e. every argless path (bare invocation, a handler after shift).
    case "$cmd" in
        setup)         cmd_setup ${1+"$@"} ;;
        status)        cmd_status ${1+"$@"} ;;
        fix)           cmd_fix ${1+"$@"} ;;
        keys)
            case "${1:-}" in
                status|sync|remove) ra_keys ${1+"$@"} ;;
                *) ra_usage >&2; return 2 ;;
            esac
            ;;
        harden-ssh)    cmd_harden_ssh ${1+"$@"} ;;
        wsl-reconcile) cmd_wsl_reconcile ${1+"$@"} ;;
        ssh-shell)     cmd_ssh_shell ${1+"$@"} ;;
        tunnel)
            case "${1:-}" in
                render)  shift; cmd_tunnel_render ${1+"$@"} ;;
                validate) shift; cmd_tunnel_validate ${1+"$@"} ;;
                add)     shift; cmd_tunnel_add ${1+"$@"} ;;
                remove)  shift; cmd_tunnel_remove ${1+"$@"} ;;
                service) shift; cmd_tunnel_service ${1+"$@"} ;;
                *) ra_usage >&2; exit 2 ;;
            esac
            ;;
        *) ra_usage >&2; exit 2 ;;
    esac
}

# RA_NO_MAIN=1 keeps dispatch off: tests source this file and drive the
# ra_* helpers function-level (the ps1 twin's REMOTE_ACCESS_NO_MAIN=1
# mirror). Every direct caller goes through main() below.
[ -n "${RA_NO_MAIN:-}" ] || main ${1+"$@"}
