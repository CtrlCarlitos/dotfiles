#!/usr/bin/env bash
set -euo pipefail

# The Windows installer's JSON readers must pass -Encoding UTF8 to Get-Content
# (#527). chezmoi runs run_onchange_install_packages.ps1 under Windows
# PowerShell 5.1, whose Get-Content reads a BOM-less file as ANSI
# (Windows-1252). Each reader below writes its file back as UTF-8, so a
# missing flag adds one layer of mojibake to every non-ASCII character:
#
#   ~/.claude/settings.json (Set-ClaudeAttribution) and Antigravity's
#   mcp_config.json are written back BOM-less, so the damage compounds on
#   every run. One em dash grew to ~246 KB after 15 runs and Claude Code
#   refused the 2.7 MB settings.json (File exceeds maxBytes limit).
#
#   Windows Terminal and VS Code settings.json are written back with a BOM by
#   5.1's Set-Content -Encoding utf8, so a BOM-less file is corrupted once.
#
# This is a source contract: the suite runs under pwsh 7, where Get-Content
# already defaults to UTF-8, so the bug cannot reproduce here.

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
ps_t="$repo_root/run_onchange_install_packages.ps1.tmpl"

. "$repo_root/tests/lib.sh"

# Claude Code settings.json (Set-ClaudeAttribution): compounds every run.
require "$ps_t" 'Get-Content -Raw -Encoding UTF8 -LiteralPath $settings'
forbid  "$ps_t" 'Get-Content -Raw -LiteralPath $settings'

# Antigravity mcp_config.json: compounds every run.
require "$ps_t" 'Get-Content $agyGlobalMcp -Raw -Encoding UTF8'
forbid  "$ps_t" 'Get-Content $agyGlobalMcp -Raw |'

# Windows Terminal settings.json: corrupts a BOM-less file once.
require "$ps_t" 'Get-Content $wtSettings -Raw -Encoding UTF8'
forbid  "$ps_t" 'Get-Content $wtSettings -Raw)'

# VS Code settings.json: corrupts a BOM-less file once.
require "$ps_t" 'Get-Content $vscodeSettings -Raw -Encoding UTF8'
forbid  "$ps_t" 'Get-Content $vscodeSettings -Raw)'

# The fix itself must keep the template ASCII-only (#298, docs/invariants.md 16).
if LC_ALL=C grep -n '[^[:print:][:space:]]' "$ps_t" >/dev/null; then
    fail "run_onchange_install_packages.ps1.tmpl contains non-ASCII bytes"
else
    pass
fi

finish
