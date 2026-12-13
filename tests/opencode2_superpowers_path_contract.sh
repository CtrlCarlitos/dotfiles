#!/usr/bin/env bash
set -euo pipefail

# OpenCode 2 on Windows loads Superpowers from the installer's path install
# (~\.config\opencode\node_modules\superpowers), a DIRECTORY plugin. A fresh
# install on the LAB-DOT-WIN-HOM VM (dotfiles#434 Run 15, 2026-11-15) showed
# three things the V1-era code got wrong for major 2:
#   - OpenCode 2 does not expand `~`: it read the V1 spelling as an npm `file:`
#     package, failed its update check on every start ("Package checks only
#     support registry and Git package specs") and left a literal `~` tree in
#     its npm cache. Superpowers' own index.js asks for an absolute path.
#   - `opencode plugin update` never moves a directory plugin, so `dot upgrade`
#     refreshed nothing (invariant 19).
#   - `opencode plugin list` never lists one, so the report always said
#     "version unknown".
#
# Executed under StrictMode on pwsh and, where it exists, Windows PowerShell 5.1:
#   a. Add-OpenCodePluginSpec -Supersedes swaps the V1 `~` entry for the
#      absolute one under V2's `plugins` key and keeps the user's entries;
#      also removes superseded entries (and any duplicate of $Spec) from a
#      legacy V1 `plugin` key - dropping `plugin` when emptied, keeping
#      unrelated user entries - because OpenCode 2 merges `plugin` + `plugins`
#      and fails duplicates with "Duplicate plugin ID: superpowers";
#   b. Invoke-OpenCodeSuperpowersPathRefresh re-resolves the path install with
#      npm --prefix (its config dir) and reports npm's exit code;
#   c. Get-OpenCodeSuperpowersPathVersion reads the path install's package.json;
#   e. Invoke-OpenCodeV2Upgrade says what version `opencode upgrade` left behind
#      (#430 Run 25: it printed nothing, invariant 19) and shows a failure.
# And the major-2 Windows render writes the absolute spec with the supersede.
repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$repo_root/tests/lib.sh"

command -v python3 >/dev/null 2>&1 || skip 'python3 not installed'
shells=()
command -v pwsh >/dev/null 2>&1 && shells+=(pwsh)
command -v powershell.exe >/dev/null 2>&1 && shells+=(powershell.exe)
[ "${#shells[@]}" -gt 0 ] || skip 'no PowerShell installed'

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
q() { # $1 = json file, $2 = python expression over d -> compact JSON
    python3 -c 'import json,sys; d=json.load(open(sys.argv[1], encoding="utf-8-sig")); print(json.dumps(eval(sys.argv[2]), separators=(",", ":")))' "$1" "$2"
}

# Stubs: an OpenCode 2 and an npm that logs its arguments, bumps the path
# install's version, and exits with $NPM_EXIT.
mkdir -p "$tmp/bin"
cat >"$tmp/bin/opencode.ps1" <<'PSSTUB'
$vf = $env:OC_VER_FILE
$ver = if ($vf -and (Test-Path -LiteralPath $vf)) { (Get-Content -LiteralPath $vf -Raw).Trim() } else { '2.2.7' }
if ($args[0] -eq '--version') { "opencode v$ver" }
if ($args[0] -eq 'upgrade') {
    if ($env:OC_UPGRADE_TO) { Set-Content -LiteralPath $vf -Value $env:OC_UPGRADE_TO }
    'upgrade chatter'
    exit [int]$env:OC_UPGRADE_EXIT
}
exit 0
PSSTUB
cat >"$tmp/bin/npm.ps1" <<'PSSTUB'
Add-Content -LiteralPath $env:NPM_LOG -Value ($args -join ' ')
$i = [array]::IndexOf($args, '--prefix')
if ($args[0] -eq 'install' -and $i -ge 0) {
    $f = Join-Path $args[$i + 1] 'node_modules/superpowers/package.json'
    if (Test-Path $f) { Set-Content -LiteralPath $f -Value "{`n  `"name`": `"superpowers`",`n  `"version`": `"7.1.0`"`n}" }
}
exit [int]$env:NPM_EXIT
PSSTUB
# The report also asks the other harnesses; empty stubs keep it off the real CLIs.
for t in claude agy codex; do printf "if (\$args[0] -eq 'plugin') { '[]' }\nexit 0\n" >"$tmp/bin/$t.ps1"; done

cat >"$tmp/harness.ps1" <<'PSEOF'
param([string]$Lib, [string]$Bin, [string]$UserDir, [string]$Cfg, [string]$CfgLegacyBoth, [string]$CfgLegacyKeep, [string]$CfgLegacyAbs, [string]$Spec, [string]$Old, [string]$OldGit, [string]$NpmLog)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
# Functions, not PATH: a function wins over any command on every OS, while on Linux `$env:Path`
# is not PATH (names are case-sensitive) and the runner's real npm answered instead (#492 CI).
foreach ($t in 'opencode', 'npm', 'claude', 'agy', 'codex') {
    Set-Item -Path "function:global:$t" -Value ([scriptblock]::Create("& '$(Join-Path $Bin "$t.ps1")' @args"))
}
$env:USERPROFILE = $UserDir
$env:HOME = $UserDir
$env:NPM_LOG = $NpmLog
. $Lib
$supersedes = @($Old, $OldGit)
Add-OpenCodePluginSpec -Path $Cfg -Spec $Spec -Supersedes $supersedes
Add-OpenCodePluginSpec -Path $CfgLegacyBoth -Spec $Spec -Supersedes $supersedes
Add-OpenCodePluginSpec -Path $CfgLegacyKeep -Spec $Spec -Supersedes $supersedes
Add-OpenCodePluginSpec -Path $CfgLegacyAbs -Spec $Spec -Supersedes $supersedes
Write-Output ('version-before=' + (Get-OpenCodeSuperpowersPathVersion))
$env:NPM_EXIT = '0'
Write-Output ('refresh=' + (Invoke-OpenCodeSuperpowersPathRefresh))
Write-Output ('version-after=' + (Get-OpenCodeSuperpowersPathVersion))
$env:NPM_EXIT = '1'
Write-Output ('refresh-failed=' + (Invoke-OpenCodeSuperpowersPathRefresh))
$env:CODEX_HOME = Join-Path $UserDir '.codex'
Write-Output ('report=' + ((Write-SuperpowersReport -Upstream '7.1.0' *>&1 | ForEach-Object { "$_" } | Where-Object { $_ -match 'OpenCode' }) -join '|'))
$env:OC_VER_FILE = Join-Path $UserDir 'oc-version'
Set-Content -LiteralPath $env:OC_VER_FILE -Value '2.2.7'
function Upgrade { $lines = @(& { $script:r = Invoke-OpenCodeV2Upgrade } *>&1 | ForEach-Object { "$_" }); "$($script:r)|$($lines -join '|')" }
$env:OC_UPGRADE_TO = ''; $env:OC_UPGRADE_EXIT = '0'
Write-Output ('upgrade-current=' + (Upgrade))
$env:OC_UPGRADE_TO = '2.2.8'
Write-Output ('upgrade-moved=' + (Upgrade))
$env:OC_UPGRADE_TO = ''; $env:OC_UPGRADE_EXIT = '3'
Write-Output ('upgrade-failed=' + (Upgrade))
PSEOF

# shellcheck disable=SC2088  # the literal V1 spec the installer used to write
old='~/.config/opencode/node_modules/superpowers'
old_git='superpowers@git+https://github.com/obra/superpowers.git'
for sh in "${shells[@]}"; do
    home="$tmp/$sh-home"
    sp="$home/.config/opencode/node_modules/superpowers"
    mkdir -p "$sp"
    printf '{\n  "name": "superpowers",\n  "version": "7.0.2"\n}\n' >"$sp/package.json"
    spec="$(ps_path "$sh" "$sp")"
    cfg="$home/.config/opencode/opencode.json"
    cfg_legacy_both="$tmp/$sh-legacy-both.json"
    cfg_legacy_keep="$tmp/$sh-legacy-keep.json"
    cfg_legacy_abs="$tmp/$sh-legacy-abs.json"
    printf '{"mcp":{"servers":{}},"plugins":["%s","other"]}' "$old" >"$cfg"
    python3 -c 'import json,sys; json.dump({"plugin":[sys.argv[1],sys.argv[2]],"plugins":[sys.argv[3],"guardrail"]}, open(sys.argv[4],"w"))' "$old_git" "$old" "$spec" "$cfg_legacy_both"
    printf '{"plugin":["%s","user-v1-plugin"]}' "$old" >"$cfg_legacy_keep"
    python3 -c 'import json,sys; json.dump({"plugin":[sys.argv[1]]}, open(sys.argv[2],"w"))' "$spec" "$cfg_legacy_abs"
    : >"$tmp/$sh-npm.log"
    # `|| true`: a harness that throws must reach the assertions below, not end the test silently.
    out="$("$sh" -NoProfile -ExecutionPolicy Bypass -File "$(ps_path "$sh" "$tmp/harness.ps1")" \
        -Lib "$(ps_path "$sh" "$repo_root/scripts/lib/ps-skills.ps1")" -Bin "$(ps_path "$sh" "$tmp/bin")" \
        -UserDir "$(ps_path "$sh" "$home")" -Cfg "$(ps_path "$sh" "$cfg")" \
        -CfgLegacyBoth "$(ps_path "$sh" "$cfg_legacy_both")" \
        -CfgLegacyKeep "$(ps_path "$sh" "$cfg_legacy_keep")" \
        -CfgLegacyAbs "$(ps_path "$sh" "$cfg_legacy_abs")" \
        -Spec "$spec" -Old "$old" -OldGit "$old_git" \
        -NpmLog "$(ps_path "$sh" "$tmp/$sh-npm.log")" 2>&1 | tr -d '\r' || true)"

    # a. the `~` entry is replaced in place by the absolute one; the user's entry and mcp stay.
    want="$(python3 -c 'import json,sys; print(json.dumps([sys.argv[1], "other"], separators=(",", ":")))' "$spec")"
    [ "$(q "$cfg" 'd.get("plugins")')" = "$want" ] || fail "$sh: a: plugins must be [absolute spec, other] (got $(q "$cfg" 'd.get("plugins")'); output: $out)"
    [ "$(q "$cfg" '"plugin" in d')" = 'false' ] || fail "$sh: a: a V2 machine must not gain a V1 plugin key"
    [ "$(q "$cfg" 'd["mcp"]')" = '{"servers":{}}' ] || fail "$sh: a: the mcp key must survive"

    # a2. V1->V2 upgrade with both legacy specs in `plugin` and existing V2 `plugins`: legacy
    #     superpowers entries are dropped, empty `plugin` key is removed, V2 `plugins` stays intact.
    want_both="$(python3 -c 'import json,sys; print(json.dumps([sys.argv[1], "guardrail"], separators=(",", ":")))' "$spec")"
    [ "$(q "$cfg_legacy_both" '"plugin" in d')" = 'false' ] || fail "$sh: a2: emptied legacy plugin key must be removed (got $(q "$cfg_legacy_both" 'd.get("plugin")'); output: $out)"
    [ "$(q "$cfg_legacy_both" 'd.get("plugins")')" = "$want_both" ] || fail "$sh: a2: V2 plugins must stay [absolute spec, guardrail] (got $(q "$cfg_legacy_both" 'd.get("plugins")'); output: $out)"

    # a3. V1->V2 upgrade where legacy `plugin` also has an unrelated user entry: superseded entry
    #     is removed, user entry stays as an array in `plugin`, absolute spec is added to `plugins`.
    want_only="$(python3 -c 'import json,sys; print(json.dumps([sys.argv[1]], separators=(",", ":")))' "$spec")"
    [ "$(q "$cfg_legacy_keep" 'd.get("plugin")')" = '["user-v1-plugin"]' ] || fail "$sh: a3: unrelated legacy plugin must stay as an array (got $(q "$cfg_legacy_keep" 'd.get("plugin")'); output: $out)"
    [ "$(q "$cfg_legacy_keep" 'd.get("plugins")')" = "$want_only" ] || fail "$sh: a3: absolute spec must land in plugins (got $(q "$cfg_legacy_keep" 'd.get("plugins")'); output: $out)"

    # a4. V1->V2 upgrade where legacy `plugin` already held the absolute spec: migrated to `plugins`
    #     and removed from `plugin` so OpenCode 2 does not load it twice.
    [ "$(q "$cfg_legacy_abs" '"plugin" in d')" = 'false' ] || fail "$sh: a4: duplicate absolute spec must be removed from legacy plugin key (got $(q "$cfg_legacy_abs" 'd.get("plugin")'); output: $out)"
    [ "$(q "$cfg_legacy_abs" 'd.get("plugins")')" = "$want_only" ] || fail "$sh: a4: migrated absolute spec must be in plugins (got $(q "$cfg_legacy_abs" 'd.get("plugins")'); output: $out)"

    # b./c. the refresh goes through npm --prefix on the config dir, and the version is read back.
    printf '%s\n' "$out" | grep -Fxq 'version-before=7.0.2' || fail "$sh: c: the path install's version must be read (output: $out)"
    printf '%s\n' "$out" | grep -Fxq 'refresh=True' || fail "$sh: b: a successful npm must report True (output: $out)"
    printf '%s\n' "$out" | grep -Fxq 'version-after=7.1.0' || fail "$sh: b: the refresh must update the copy OpenCode loads (output: $out)"
    printf '%s\n' "$out" | grep -Fxq 'refresh-failed=False' || fail "$sh: b: a failing npm must report False (output: $out)"
    grep -Eq '^install superpowers@git\+https://github\.com/obra/superpowers\.git --prefix [^ ]*-home[/\\]\.config[/\\]opencode ' "$tmp/$sh-npm.log" \
        || fail "$sh: b: npm must re-resolve the git spec into the prefix (log: $(cat "$tmp/$sh-npm.log"))"
    # d. the report reads the path install, not V2's plugin list (which never shows it).
    printf '%s\n' "$out" | grep -Fxq 'report=   OpenCode: 7.1.0 (current)' || fail "$sh: d: the report must name the path install's version (output: $out)"
    # e. `opencode upgrade` reports the version it left; its chatter shows only on failure.
    printf '%s\n' "$out" | grep -Fxq 'upgrade-current=True|  OpenCode is current (2.2.7)' || fail "$sh: e: a current OpenCode must say its version (output: $out)"
    printf '%s\n' "$out" | grep -Fxq 'upgrade-moved=True|  OpenCode upgraded to 2.2.8' || fail "$sh: e: an upgrade must name the new version (output: $out)"
    printf '%s\n' "$out" | grep -Fxq 'upgrade-failed=False|    upgrade chatter|  Warning: opencode upgrade failed (exit 3) - continuing' || fail "$sh: e: a failure must show the output and the exit code (output: $out)"
    pass
done

# The major-2 Windows render writes the absolute directory spec and supersedes the
# `~` and git-spec V1 spellings; major 1 keeps the V1 spelling.
if command -v chezmoi >/dev/null 2>&1; then
    : >"$tmp/empty.toml"
    for major in 1 2; do
        chezmoi execute-template --config "$tmp/empty.toml" --source "$repo_root" \
            --override-data "{\"chezmoi\":{\"os\":\"windows\"},\"packages\":{\"opencode_cli\":true,\"agent_toolkit\":true},\"opencodeMajor\":\"$major\"}" \
            < "$repo_root/run_onchange_install_packages.ps1.tmpl" | tr -d '\r' >"$tmp/v$major.ps1"
    done
    require "$tmp/v2.ps1" "\$ocPluginSpec = Join-Path \$ocConfigDir 'node_modules\\superpowers'"
    require "$tmp/v2.ps1" "'superpowers@git+https://github.com/obra/superpowers.git'"
    require "$tmp/v2.ps1" 'Add-OpenCodePluginSpec -Path $ocConfig -Spec $ocPluginSpec -Supersedes $ocSupersedes'
    forbid "$tmp/v1.ps1" "\$ocPluginSpec = Join-Path \$ocConfigDir"
    pass
else
    skip_part 'chezmoi not installed - render check skipped'
fi

finish
