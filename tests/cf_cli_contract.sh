#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2317  # the fakes are called by the sourced functions
# The Cloudflare CLI, cf (#531), in the remote_access group. This pins:
#   - the catalog: an npm record held on the 1.x line by npm_major (older `cf`
#     releases on npm were an unrelated package);
#   - the rendered installers install cf@1 for remote_access alone (no modern_cli):
#     apt brings Node first, Windows defines Install-NpmCatalogTool for every group;
#   - dot upgrade's major line, EXECUTED against a fake npm in both twins: the newest
#     1.x is the target, a later major is named and not taken, a current 1.x is left;
#   - dot remote status's cf line, EXECUTED in both twins: version and signed in or
#     not, never the account; offline (RA_TUNNEL_LAYERS=0) the sign-in is unchecked;
#     on WSL a cf under /mnt is the Windows copy.
repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$repo_root/tests/lib.sh"

catalog="$repo_root/.chezmoidata/packages.yaml"
sh_t="$repo_root/run_onchange_install_packages.sh.tmpl"
ps_t="$repo_root/run_onchange_install_packages.ps1.tmpl"
fx="$(mktemp -d)"
trap 'rm -rf "$fx"' EXIT
fx_sh="$fx"
if command -v cygpath >/dev/null 2>&1; then fx="$(cygpath -m "$fx")"; fi

# --- catalog ---------------------------------------------------------------------------------
record() { awk -v id="$1" '$0 ~ "^    - id: "id"$" {f=1; next} f && /^    - id: / {exit} f' "$catalog"; }
rec="$(record cf)"
grep -Fqx '      group: remote_access' <<<"$rec" && pass || fail "catalog: cf belongs to remote_access"
grep -Fqx '      npm: cf' <<<"$rec" && pass || fail "catalog: cf is an npm record"
grep -Fqx '      npm_major: "1"' <<<"$rec" && pass || fail "catalog: cf is held on the 1.x line"

# --- rendered installers ---------------------------------------------------------------------
if command -v chezmoi >/dev/null 2>&1; then
    on='{"remote_access":true}'
    render --override-data "{\"chezmoi\":{\"os\":\"linux\",\"kernel\":{\"osrelease\":\"6.8-generic\"}},\"packages\":$on}" --file "$sh_t" >"$fx/linux.sh"
    grep -Fq 'npm_remote="cf@1"' "$fx/linux.sh" && grep -Eq '^ *install_npm_tools \$npm_remote$' "$fx/linux.sh" && pass ||
        fail "linux render: remote_access must install cf@1 through install_npm_tools"
    awk '/cf, the Cloudflare CLI \(#531\), is an npm global: Node first/{f=1} f && /^ *install_node$/{print "ok"; exit}' "$fx/linux.sh" | grep -q ok && pass ||
        fail "linux render: remote_access alone must install Node before cf"
    render --override-data "{\"chezmoi\":{\"os\":\"darwin\",\"kernel\":{\"osrelease\":\"24.0.0\"}},\"packages\":$on}" --file "$sh_t" >"$fx/darwin.sh"
    grep -Fq 'npm_remote="cf@1"' "$fx/darwin.sh" && pass || fail "macOS render: remote_access must install cf@1"
    render --override-data "{\"chezmoi\":{\"os\":\"windows\"},\"packages\":$on}" --file "$ps_t" >"$fx/win.ps1"
    grep -Fq "Install-NpmCatalogTool -Package @('cf@1' -split ' '" "$fx/win.ps1" && pass ||
        fail "windows render: remote_access must install cf@1 through Install-NpmCatalogTool"
    grep -Fq 'function Install-NpmCatalogTool {' "$fx/win.ps1" && pass ||
        fail "windows render: Install-NpmCatalogTool must be defined without modern_cli"
    render --override-data "{\"chezmoi\":{\"os\":\"linux\",\"kernel\":{\"osrelease\":\"6.8-generic\"}},\"packages\":{\"modern_cli\":true}}" --file "$sh_t" >"$fx/nora.sh"
    grep -Fq 'cf@1' "$fx/nora.sh" && fail "linux render: cf is remote_access's, not modern_cli's" || pass
else
    skip_part "installer renders: chezmoi not installed"
fi

# --- dot upgrade's major line, bash twin -----------------------------------------------------
# A fake npm: cf 1.3.0 installed, the registry's 1.x are 1.3.0 and 1.4.0, its latest is $LATEST.
mkdir -p "$fx_sh/bin"
cat >"$fx_sh/bin/npm" <<'EOF'
#!/usr/bin/env bash
case "$*" in
    "ls -g cf --depth=0 --json") printf '{"dependencies":{"cf":{"version":"%s"}}}\n' "${HAVE:-1.3.0}" ;;
    "view cf@1 version --json") printf '["1.3.0","1.4.0"]\n' ;;
    "view cf version") printf '%s\n' "${LATEST:-1.4.0}" ;;
    *) exit 1 ;;
esac
EOF
chmod +x "$fx_sh/bin/npm"
awk 'index($0, "npm_global_current() {") == 1 {f=1} f{print} f && /^}$/{exit}' "$repo_root/scripts/update_ai_tools.sh" >"$fx/ngc.sh"
grep -q '^npm_global_current() {' "$fx/ngc.sh" || fail "update_ai_tools.sh: npm_global_current() not found"
if command -v jq >/dev/null 2>&1; then
    ngc() { # HAVE LATEST -> "rc latest newer"
        HAVE="$1" LATEST="$2" PATH="$fx_sh/bin:$PATH" bash -c '. "$1"; dot_timing_mark() { :; }; rc=0; npm_global_current cf "" 1 || rc=$?; printf "%s %s %s\n" "$rc" "$LATEST_NPM_VERSION" "${NEWER_NPM_MAJOR:--}"' _ "$fx/ngc.sh"
    }
    got="$(ngc 1.3.0 2.0.0)"
    [ "$got" = "1 1.4.0 2.0.0" ] && pass || fail "sh upgrade: behind on 1.x with 2.0.0 out must target 1.4.0 and name 2.0.0 (got: $got)"
    got="$(ngc 1.4.0 1.4.0)"
    [ "$got" = "0 1.4.0 -" ] && pass || fail "sh upgrade: the newest 1.x is current, nothing newer (got: $got)"
    got="$(ngc 1.4.0 2.1.0)"
    [ "$got" = "0 1.4.0 2.1.0" ] && pass || fail "sh upgrade: current on 1.x still names a later major (got: $got)"
else
    skip_part "bash upgrade twin: jq not installed"
fi
grep -Fq '"${npm_tool}@${LATEST_NPM_VERSION}"' "$repo_root/scripts/update_ai_tools.sh" && pass ||
    fail "sh upgrade: a pinned tool must install its exact newest line version, never @latest"

# --- dot remote status, bash twin ------------------------------------------------------------
mkdir -p "$fx_sh/cfbin"
cat >"$fx_sh/cfbin/cf" <<'EOF'
#!/usr/bin/env bash
case "$*" in
    --version) printf 'cf 1.4.0\n' ;;
    "auth whoami --json")
        # cf 1.4.0 exits 0 whether or not anyone is signed in; the JSON says which.
        case "${SIGNED_IN:-0}" in
            1) printf '{"authenticated": true, "email": "someone@example.com", "tokenValid": true}\n' ;;
            revoked) printf '{"authenticated": true, "email": "someone@example.com", "tokenValid": null}\n' ;;
            *) printf '{"authenticated": false, "tokenValid": null}\n' ;;
        esac ;;
esac
EOF
chmod +x "$fx_sh/cfbin/cf"
cf_status() { # ENV... -> the ra_status_cf output
    env "$@" PATH="$fx_sh/cfbin:$PATH" RA_NO_MAIN=1 bash -c '. "$1"; ra_status_cf' _ "$repo_root/scripts/remote-access.sh" 2>&1
}
out="$(cf_status SIGNED_IN=1)"
[ "$out" = "✓ cf: 1.4.0, signed in" ] && pass || fail "sh status: signed in (got: $out)"
grep -Fq 'example.com' <<<"$out" && fail "sh status: the account must never be printed" || pass
out="$(cf_status SIGNED_IN=0)"
[ "$out" = "○ cf: 1.4.0, not signed in (operator step: cf auth login)" ] && pass || fail "sh status: not signed in, though whoami exits 0 (got: $out)"
out="$(cf_status SIGNED_IN=revoked)"
[ "$out" = "○ cf: 1.4.0, not signed in (operator step: cf auth login)" ] && pass || fail "sh status: a token that is not valid is not signed in (got: $out)"
out="$(cf_status RA_TUNNEL_LAYERS=0)"
[ "$out" = "✓ cf: 1.4.0 (sign-in not checked)" ] && pass || fail "sh status: offline leaves the sign-in unchecked (got: $out)"
out="$(env PATH="/usr/bin:/bin" RA_NO_MAIN=1 bash -c 'command -v cf >/dev/null && exit 3; . "$1"; ra_status_cf' _ "$repo_root/scripts/remote-access.sh" 2>&1)" || true
case "$out" in
    "○ cf: not installed"*) pass ;;
    *) [ -z "$out" ] && skip_part "sh status: a cf in /usr/bin shadows the not-installed case" || fail "sh status: not installed (got: $out)" ;;
esac
grep -Fq 'only the Windows copy is on PATH' "$repo_root/scripts/remote-access.sh" && pass ||
    fail "sh status: a cf under /mnt (WSL) must be named as the Windows copy"

# --- the PowerShell twins --------------------------------------------------------------------
pwsh_bin="$(command -v pwsh || true)"
if [ -z "$pwsh_bin" ]; then
    skip_part "PowerShell twins: pwsh not installed"
else
    cat >"$fx/upgrade.ps1" <<'EOF'
param([string]$Repo, [string]$Have, [string]$Latest)
$ErrorActionPreference = 'Stop'
. (Join-Path $Repo 'scripts/lib/ps-npm-registry.ps1')
. (Join-Path $Repo 'scripts/lib/ps-common.ps1')
$script:StubHave = $Have
$script:StubLatest = $Latest
function Get-NpmInstalledVersion { param([string]$Package, [string[]]$Root) $script:StubHave }
function Get-NpmLatestVersion { param([string]$Package, [int]$TimeoutSeconds) $script:StubLatest }
function npm {
    $line = $args -join ' '
    if ($line -like 'view cf@1 version --json*') { '["1.3.0","1.4.0"]'; $global:LASTEXITCODE = 0; return }
    $global:LASTEXITCODE = 1
}
$current = Test-NpmGlobalCurrent -Package 'cf' -Line '1'
$newer = if ($script:NpmNewerMajor) { $script:NpmNewerMajor } else { '-' }
Write-Host ("{0} {1} {2}" -f $(if ($current) { 0 } else { 1 }), $script:NpmLatestVersion, $newer)
EOF
    ps_ngc() { "$pwsh_bin" -NoProfile -File "$fx/upgrade.ps1" -Repo "$repo_root" -Have "$1" -Latest "$2" 2>&1 | tr -d '\r'; }
    got="$(ps_ngc 1.3.0 2.0.0)"
    [ "$got" = "1 1.4.0 2.0.0" ] && pass || fail "ps upgrade: behind on 1.x with 2.0.0 out must target 1.4.0 and name 2.0.0 (got: $got)"
    got="$(ps_ngc 1.4.0 1.4.0)"
    [ "$got" = "0 1.4.0 -" ] && pass || fail "ps upgrade: the newest 1.x is current, nothing newer (got: $got)"

    cat >"$fx/status.ps1" <<'EOF'
param([string]$Repo, [string]$SignedIn, [string]$Offline)
$ErrorActionPreference = 'Stop'
$env:REMOTE_ACCESS_NO_MAIN = '1'
if ($Offline -eq '1') { $env:RA_TUNNEL_LAYERS = '0' } else { $env:RA_TUNNEL_LAYERS = '1' }
. (Join-Path $Repo 'scripts/remote-access.ps1')
$script:StubSignedIn = $SignedIn
function cf {
    if ($args[0] -eq '--version') { 'cf 1.4.0'; $global:LASTEXITCODE = 0; return }
    if ($args[0] -eq 'auth') {
        # cf 1.4.0 exits 0 whether or not anyone is signed in; the JSON says which.
        switch ($script:StubSignedIn) {
            '1' { '{"authenticated": true, "email": "someone@example.com", "tokenValid": true}' }
            'revoked' { '{"authenticated": true, "email": "someone@example.com", "tokenValid": null}' }
            default { '{"authenticated": false, "tokenValid": null}' }
        }
        $global:LASTEXITCODE = 0
    }
}
Get-RemoteStatusCf
EOF
    ps_status() { "$pwsh_bin" -NoProfile -File "$fx/status.ps1" -Repo "$repo_root" -SignedIn "$1" -Offline "$2" 2>&1 | tr -d '\r'; }
    out="$(ps_status 1 0)"
    grep -Fq 'cf: 1.4.0, signed in' <<<"$out" && pass || fail "ps status: signed in (got: $out)"
    grep -Fq 'example.com' <<<"$out" && fail "ps status: the account must never be printed" || pass
    out="$(ps_status 0 0)"
    grep -Fq 'cf: 1.4.0, not signed in (operator step: cf auth login)' <<<"$out" && pass || fail "ps status: not signed in, though whoami exits 0 (got: $out)"
    out="$(ps_status revoked 0)"
    grep -Fq 'cf: 1.4.0, not signed in (operator step: cf auth login)' <<<"$out" && pass || fail "ps status: a token that is not valid is not signed in (got: $out)"
    out="$(ps_status 1 1)"
    grep -Fq 'cf: 1.4.0 (sign-in not checked)' <<<"$out" && pass || fail "ps status: offline leaves the sign-in unchecked (got: $out)"
fi

finish
