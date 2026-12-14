#!/usr/bin/env bash
set -euo pipefail

# Orca (StablyAI.Orca, dev_desktop) and `dot upgrade`'s `winget upgrade --all` sweep.
#
# Orca's Windows installer is electron-builder's NSIS, and run silently it closes every running
# Orca.exe - with it every terminal and agent session Orca hosts, including the shell running
# `dot upgrade` when it was started from an Orca terminal. winget correlates a copy Orca's own
# installer put in %LOCALAPPDATA%\Programs\orca, so the sweep reaches it even on a machine
# where dotfiles never installed it. Orca updates itself, so while it runs it is held out of
# the sweep - after a probe for a pending upgrade, as Docker Desktop, VS Code and Claude Desktop
# are (a hold or a warning with nothing pending is noise). Unlike Claude Desktop's check, this
# one does NOT exclude this shell's ancestry: an Orca ancestor is the case that matters most.
repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$repo_root/tests/lib.sh"

du="$repo_root/scripts/dotupgrade.ps1"
winpath() { if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi; }

start="$(grep -n "if (@(Get-Process -Name 'Orca' -ErrorAction SilentlyContinue).Count -gt 0) {" "$du" | head -1 | cut -d: -f1)"
[ -n "$start" ] || fail "dotupgrade.ps1: the Orca winget-hold check not found"
hold_line="$(grep -n 'Invoke-WingetUpgradeAll -RunningNote' "$du" | head -1 | cut -d: -f1)"
[ "$start" -lt "$hold_line" ] || fail "dotupgrade.ps1: the Orca hold must be decided before the winget sweep runs"
grep -Fq "\$orcaPendingVersion = Get-WingetPackageUpgrade -Id 'StablyAI.Orca'" "$du" ||
    fail "dotupgrade.ps1: the Orca hold must probe for an actual pending upgrade first"
pass

if command -v pwsh >/dev/null 2>&1; then
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    sed -n "${start},$((start + 6))p" "$du" >"$tmp/snippet.ps1"
    cat >"$tmp/harness.ps1" <<'PSEOF'
param([string]$SnippetPath)
Set-StrictMode -Version Latest
$snippet = Get-Content -Raw $SnippetPath
$script:fakeOrca = @()
$script:fakePending = ''
function Get-Process {
    param($Name, [switch]$ErrorAction)
    if ($Name -eq 'Orca') { return $script:fakeOrca }
    return @()
}
function Get-WingetPackageUpgrade {
    param([string]$Id)
    if ($Id -ne 'StablyAI.Orca') { throw "probed the wrong id: $Id" }
    return $script:fakePending
}
function Write-Host { param($Object, $ForegroundColor) }
$cases = @(
    @{ Label = 'running-pending'; Procs = @(@{ Id = 7 }); Pending = '9.9.9' }
    @{ Label = 'running-not-pending'; Procs = @(@{ Id = 7 }); Pending = '' }
    @{ Label = 'not-running-pending'; Procs = @(); Pending = '9.9.9' }
)
foreach ($case in $cases) {
    $script:fakeOrca = @($case.Procs | ForEach-Object { [pscustomobject]$_ })
    $script:fakePending = $case.Pending
    $wingetHold = @()
    Invoke-Expression $snippet
    Write-Output ("$($case.Label)=" + ($wingetHold -join ','))
}
PSEOF
    out="$(pwsh -NoProfile -File "$(winpath "$tmp/harness.ps1")" -SnippetPath "$(winpath "$tmp/snippet.ps1")" 2>&1 | tr -d '\r')"
    expect() { printf '%s\n' "$out" | grep -Fxq "$1" || fail "PowerShell: expected '$1' (got: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-400))"; }
    expect 'running-pending=StablyAI.Orca'
    expect 'running-not-pending='
    expect 'not-running-pending='
    pass
else
    printf 'note: pwsh not installed - executed checks skipped\n'
fi

finish
