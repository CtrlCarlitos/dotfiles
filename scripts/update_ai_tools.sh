#!/bin/bash
# update_ai_tools.sh - refresh the AI coding tools and curated skills, no
# package-manager sweep. Upgrades the AI CLIs (Claude Code, Codex, OpenCode,
# agy, Serena, act) and re-runs the curated-skill install, honoring
# DOTUPGRADE_DEFER. Entry points: `dot upgrade` (which exports the defer
# list) or direct: bash scripts/update_ai_tools.sh
set -e

# Shared helpers + the curated-skills lifecycle (issue #123): logging,
# net_timeout (the updater previously had none - the 2026-08-30 hang class),
# sha256_cmd, fetch_and_verify, skills_add_all, verify_curated_skill_targets.
. "${BASH_SOURCE[0]%/*}/lib/agent-skills.sh"
# The [data.packages] scanner + the 17-group taxonomy (issue #123).
. "${BASH_SOURCE[0]%/*}/lib/chezmoi-config.sh"
# Where the time goes: marks at each section, a summary at the end.
. "${BASH_SOURCE[0]%/*}/lib/timing.sh"

echo "🤖 Updating AI Coding Tools..."

# Defer protocol: scripts/dotupgrade.sh (the ONLY entry point - `dot
# upgrade`) exports DOTUPGRADE_DEFER with the tools whose package dirs
# cannot be recreated while live agent sessions resolve from them.
deferred() { case ",${DOTUPGRADE_DEFER:-}," in *,"$1",*) return 0 ;; *) return 1 ;; esac; }

# npm_global_current <pkg>: 0 when the globally installed <pkg> is already the registry's
# latest, so the reinstall (9 s for codex on WSL) can be skipped. Unknown - no jq, not
# installed, registry unreachable - returns 1 and the caller installs as before.
CURRENT_NPM_VERSION=""
LATEST_NPM_VERSION=""
NEWER_NPM_MAJOR=""
# <label>, when given, opens a timing sub-mark before each of the two npm calls ("<label>: npm ls",
# "<label>: npm view"): three WSL runs booked "NPM: codex" at 6-8 s against ~2.5 s for the same
# calls in isolation (2026-10-13), and the next slow run has to name which one.
# <line>, when given (a catalog record's npm_major, #531), makes "latest" the newest
# <line>.x the registry has, and sets NEWER_NPM_MAJOR to the registry's latest when that is
# a later major - the caller says so and stays on the line.
npm_global_current() {
    local pkg="$1" label="${2:-}" line="${3:-}" have want latest
    LATEST_NPM_VERSION=""
    NEWER_NPM_MAJOR=""
    command -v jq &>/dev/null || return 1
    [ -z "$label" ] || dot_timing_mark "$label: npm ls"
    have="$(npm ls -g "$pkg" --depth=0 --json 2>/dev/null | jq -b -r --arg p "$pkg" '.dependencies[$p].version // empty' 2>/dev/null)" || have=""
    [ -z "$label" ] || dot_timing_mark "$label: npm view"
    if [ -n "$line" ]; then
        want="$(npm view "$pkg@$line" version --json 2>/dev/null | jq -b -r '[if type == "array" then .[] else . end | select(type == "string" and test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))] | max_by(split(".") | map(tonumber)) // empty' 2>/dev/null)" || want=""
        latest="$(npm view "$pkg" version 2>/dev/null | tr -d '[:space:]')" || latest=""
        case "$latest" in
            [0-9]*.*) [ "${latest%%.*}" -gt "$line" ] 2>/dev/null && NEWER_NPM_MAJOR="$latest" ;;
        esac
    else
        want="$(npm view "$pkg" version 2>/dev/null | tr -d '[:space:]')" || want=""
    fi
    LATEST_NPM_VERSION="$want"
    [ -n "$have" ] && [ "$have" = "$want" ] && CURRENT_NPM_VERSION="$have"
}

# npm_global_upgrade <name> <version|""> <npm install -g args...> - the upgrade, quiet on
# success. npm's own summary ("changed 2 packages in 20s", printed even at --loglevel=error)
# says nothing useful; the version is the news. npm's output is shown only on failure.
npm_global_upgrade() {
    local name="$1" ver="$2" out; shift 2
    out="$($npm_sudo npm install -g "$@" --loglevel=error --no-progress 2>&1)" \
        || { printf '%s\n' "$out" >&2; return 1; }
    echo "   $name upgraded to ${ver:-latest}"
}

# Codex ships its native binary as an optional dependency per platform
# (<pkg>-linux-x64 -> npm:<pkg>@<version>-linux-x64), published minutes AFTER
# the main package. npm skips a missing optional dependency silently: a `dot upgrade` in that
# gap removed the old binary, installed none, and every codex command died with "Missing
# optional dependency <pkg>-linux-x64" (2026-10-07: 0.161.0 at 16:04, its Linux
# binary at 16:16) - while the version check went on saying "codex is current".
npm_platform_tag() {
    case "$(uname -s)-$(uname -m)" in
        Linux-x86_64) echo linux-x64 ;;
        Linux-aarch64 | Linux-arm64) echo linux-arm64 ;;
        Darwin-x86_64) echo darwin-x64 ;;
        Darwin-arm64) echo darwin-arm64 ;;
    esac
}
# npm_platform_published <pkg> <version>: 1 only when <pkg>@<version> names a binary package
# for this platform that the registry does not have yet. Unknown (no jq, no such dependency,
# registry unreachable for the first query) counts as published - the install goes ahead.
npm_platform_published() {
    local pkg="$1" ver="$2" tag spec
    tag="$(npm_platform_tag)"
    [ -n "$tag" ] && command -v jq &>/dev/null || return 0
    spec="$(npm view "$pkg@$ver" optionalDependencies --json 2>/dev/null | jq -b -r --arg k "$pkg-$tag" '.[$k] // empty' 2>/dev/null)" || spec=""
    [ -n "$spec" ] || return 0
    case "$spec" in
        npm:*) spec="${spec#npm:}" ;;
        *) spec="$pkg-$tag@$spec" ;;
    esac
    [ -n "$(npm view "$spec" version 2>/dev/null)" ]
}
codex_works() { command -v codex &>/dev/null && codex --version &>/dev/null; }
# upgrade_codex_npm <pkg>: current AND runnable -> nothing; the latest's binary for this
# platform not published yet -> keep what is installed; otherwise install, then make sure it
# starts.
upgrade_codex_npm() {
    local pkg="$1" want
    if codex_works && npm_global_current "$pkg" 'NPM: codex'; then
        echo "   codex is current ($CURRENT_NPM_VERSION)"
        return 0
    fi
    want="$(npm view "$pkg" version 2>/dev/null | tr -d '[:space:]')" || want=""
    if [ -n "$want" ] && ! npm_platform_published "$pkg" "$want"; then
        if codex_works; then
            echo "   codex $want is out, but its $(npm_platform_tag) binary is not published yet - keeping the installed one (the next dot upgrade takes it)"
        else
            echo "   codex cannot start (its platform binary is missing) and $want's $(npm_platform_tag) binary is not published yet - re-run dot upgrade in a few minutes"
        fi
        return 0
    fi
    npm_global_upgrade codex "$want" "${pkg}@latest" || { echo "   Codex upgrade failed - continuing"; return 0; }
    codex_works || echo "   codex was installed but cannot start (npm skipped its platform binary) - re-run dot upgrade in a few minutes"
    return 0
}

# The npm sudo decision, once for every global npm step below. Same rule the
# installer template makes (#114): sudo only for the system-owned /usr prefix -
# a user-managed npm (nvm, homebrew) must never be sudo'd. The agent-browser
# step used to skip it and failed EACCES on apt-Node (WSL, 2026-10-02), hidden
# by its 2>/dev/null.
npm_sudo=""
if command -v npm &>/dev/null; then
    npm_bin="$(command -v npm)"
    npm_sudo="sudo"
    if [[ "$npm_bin" != /usr* ]]; then
        echo "   user-managed npm at $npm_bin - dropping sudo"
        npm_sudo=""
    fi
fi

dot_timing_mark 'NPM packages'
# 1. NPM Packages (Codex)
# Note: OpenCode is native on Linux/Mac, so it's not included here
if command -v npm &>/dev/null; then
    if deferred codex; then
        echo "  codex deferred - a codex session is live (dot upgrade reports it)."
    else
        echo "📦 Updating NPM packages..."
        # Package name from .chezmoidata/agents.yaml, read at runtime like the
        # guardrail pin (chezmoi is a hard prerequisite: this script runs via
        # `chezmoi source-path`). No literal fallback - that would be a copy.
        # Sub-marks: two WSL runs booked "NPM packages 13s" while the section takes ~4 s in
        # isolation (2026-10-12); the next slow run names its part (Codex's sub-marks found 19 s).
        dot_timing_mark 'NPM: codex'
        CODEX_PKG="$(chezmoi execute-template '{{ .agents.npm.codex }}' 2>/dev/null || true)"
        if [ -z "$CODEX_PKG" ]; then
            echo "   codex package name unavailable from chezmoi data - skipping"
        else
            upgrade_codex_npm "$CODEX_PKG"
        fi
    fi
    # The package catalog's npm globals (field `npm`: markdownlint-cli2, cf), read at runtime
    # like the codex name. Updated only when installed and behind; `dot up` installs them.
    # A record with npm_major comes as name@major (cf@1, #531) and stays on that line: the
    # newest <major>.x, never a later major, which is named when it is out.
    for npm_spec in $(chezmoi execute-template '{{ range .catalog.packages }}{{ if hasKey . "npm" }}{{ .npm }}{{ if hasKey . "npm_major" }}@{{ .npm_major }}{{ end }} {{ end }}{{ end }}' 2>/dev/null || true); do
        npm_tool="$npm_spec" npm_line=""
        if [[ "$npm_spec" =~ ^(.+)@([0-9]+)$ ]]; then
            npm_tool="${BASH_REMATCH[1]}" npm_line="${BASH_REMATCH[2]}"
        fi
        dot_timing_mark "NPM: $npm_tool"
        npm ls -g --depth=0 "$npm_tool" >/dev/null 2>&1 || continue
        if npm_global_current "$npm_tool" "" "$npm_line"; then
            echo "   $npm_tool is current ($CURRENT_NPM_VERSION)"
        elif [ -n "$npm_line" ] && [ -z "$LATEST_NPM_VERSION" ]; then
            echo "   $npm_tool: could not tell the newest ${npm_line}.x - skipping"
        elif [ -n "$npm_line" ]; then
            npm_global_upgrade "$npm_tool" "$LATEST_NPM_VERSION" "${npm_tool}@${LATEST_NPM_VERSION}" || echo "   $npm_tool upgrade failed - continuing"
        else
            npm_global_upgrade "$npm_tool" "$LATEST_NPM_VERSION" "${npm_tool}@latest" || echo "   $npm_tool upgrade failed - continuing"
        fi
        [ -z "$NEWER_NPM_MAJOR" ] || echo "   $npm_tool $NEWER_NPM_MAJOR is out; staying on the ${npm_line}.x line (npm_major in .chezmoidata/packages.yaml)"
    done
else
    echo "⚠️  npm not found. Skipping npm packages."
fi

dot_timing_mark 'Superpowers (Antigravity)'
# obra/superpowers' newest release, asked once (git ls-remote): the outcome line under each
# Superpowers refresh below and the report at the end compare against it.
sp_upstream="$(superpowers_latest_version || true)"
# 1a. Superpowers plugin for Antigravity CLI (agy). agy self-updates (checksum
# verify each run), so this just refreshes the plugin - re-running `agy plugin
# install` is the same idempotent pattern used for Claude Code/OpenCode below.
if command -v agy &>/dev/null; then
    echo "✨ Updating Superpowers (Antigravity)..."
    # Already at upstream's release (its own plugin.json): no re-clone, same gate as Claude Code's.
    agy_have="$(antigravity_superpowers_version || true)"
    if [ -n "$agy_have" ] && [ "$agy_have" = "$sp_upstream" ]; then
        echo "   Superpowers (Antigravity) is current ($agy_have)"
    elif agy plugin install https://github.com/obra/superpowers &>/dev/null; then
        superpowers_refresh_line Antigravity "$(antigravity_superpowers_version || true)" "$sp_upstream" "behind upstream v$sp_upstream (re-run dot upgrade)"
    else
        echo "   Superpowers plugin update for Antigravity failed - skipping"
    fi
fi

dot_timing_mark 'curated skills'
# 1b. Curated third-party skills via the `skills` CLI (vercel-labs/skills).
# Re-running the same `skills add` re-fetches latest (--copy overwrites). The
# add batch and the target-verification pass are shared verbatim with
# install_agent_skills() in run_onchange_install_packages.sh.tmpl via
# scripts/lib/agent-skills.sh (issue #123) - the "keep this list in sync"
# comment this block used to carry is obsolete: there is one copy now. The
# per-consumer glue below is only what differs: the catalog sits next to this
# script, the agent list renders from .chezmoidata/agents.yaml at runtime
# (chezmoi is a hard prerequisite: this script runs via `chezmoi
# source-path`), and the no-npx fallback derives its skipped count from the
# catalog - never a literal, which drifted every time the catalog gained a
# skill. Pure builtins in the fallback: the count must also resolve where
# chezmoi/grep are absent.
catalog="${BASH_SOURCE[0]%/*}/curated-agent-skills.txt"
curated_total=0
if [[ -r "$catalog" ]]; then
    while IFS= read -r skill || [[ -n "$skill" ]]; do
        [[ -z "$skill" || "$skill" == \#* ]] || ((curated_total += 1))
    done < "$catalog"
fi
if command -v npx &>/dev/null; then
    echo "✨ Updating curated agent skills (Matt Pocock + Anthropic + Vercel Labs)..."
    # The CLI refreshes $HOME/.claude/skills and $HOME/.agents/skills. OpenCode
    # and Codex discover the shared directory; this is the explicit refresh path.
    # From .chezmoidata/agents.yaml, read at runtime (see CODEX_PKG above).
    read -r -a AGENTS <<<"$(chezmoi execute-template '{{ join " " .agents.skills.agents }}' 2>/dev/null || true)"
    [ "${#AGENTS[@]}" -gt 0 ] || echo "   skills agent list unavailable from chezmoi data - skill updates may fail"
    claude_installed=0; claude_skipped=0; claude_failed=0
    opencode_installed=0; opencode_skipped=0; opencode_failed=0
    codex_installed=0; codex_skipped=0; codex_failed=0
    antigravity_installed=0; antigravity_skipped=0; antigravity_failed=0
    record_cli_result() {
        local status="$1" count="$2"
        for agent in "${AGENTS[@]}"; do
            case "$status:$agent" in
                installed:claude-code) ((claude_installed += count)) ;;
                installed:opencode) ((opencode_installed += count)) ;;
                installed:codex) ((codex_installed += count)) ;;
                skipped:claude-code) ((claude_skipped += count)) ;;
                skipped:opencode) ((opencode_skipped += count)) ;;
                skipped:codex) ((codex_skipped += count)) ;;
                failed:claude-code) ((claude_failed += count)) ;;
                failed:opencode) ((opencode_failed += count)) ;;
                failed:codex) ((codex_failed += count)) ;;
            esac
        done
    }
    # Skills dropped upstream are removed first (retired-agent-skills.txt, next to the catalog).
    skills_remove_retired "${catalog%/*}/retired-agent-skills.txt"
    skills_add_all
    if [[ ! -r "$catalog" ]]; then
        echo "   Warning: curated skill catalog is not readable: $catalog"
    else
        claude_reported="$claude_installed"; opencode_reported="$opencode_installed"; codex_reported="$codex_installed"
        claude_installed=0; opencode_installed=0; codex_installed=0
        verify_curated_skill_targets "$claude_reported" "$opencode_reported" "$codex_reported"
    fi
    echo "   Curated skills: Claude Code present=$claude_installed skipped=$claude_skipped failed=$claude_failed"
    echo "   Curated skills: OpenCode present=$opencode_installed skipped=$opencode_skipped failed=$opencode_failed"
    echo "   Curated skills: Antigravity present=$antigravity_installed skipped=$antigravity_skipped failed=$antigravity_failed"
    echo "   Curated skills: Codex present=$codex_installed skipped=$codex_skipped failed=$codex_failed"
else
    echo "   Curated skills: Claude Code present=0 skipped=$curated_total failed=0"
    echo "   Curated skills: OpenCode present=0 skipped=$curated_total failed=0"
    echo "   Curated skills: Antigravity present=0 skipped=$curated_total failed=0"
    echo "   Curated skills: Codex present=0 skipped=$curated_total failed=0"
fi

# Superpowers for Codex CLI: the pre-configured Codex plugin marketplace
# carries it, and `codex plugin add` both installs and updates (same command,
# idempotent - like `agy plugin install` above). Defer-aware: the plugin dir is
# resolved by live codex sessions, same premise as the npm upgrade above.
#
# The add reaches OpenAI's plugin backend and took 25 s on WSL (2026-10-12) to change nothing.
# It touches only ~/.codex/plugins, so it starts here in the background and is joined in the
# 'Superpowers (Codex)' section just before the report, overlapping sections 1c, 2 and 3 below.
# The marketplace name comes from the plugin cache (codex_superpowers_marketplace,
# scripts/lib/agent-skills.sh - `codex plugin list` only when nothing is cached). The old line also
# MISREPORTED its failure: it sent the error to /dev/null and printed "Superpowers not installed
# for Codex", which was false; a real failure prints what codex said.
# (tests/agent_skill_wiring_contract.sh cuts the curated-skills region at this comment's first line.)
CX_JOB_PID=""; CX_JOB_OUT=""; cx_market=""
if command -v codex &>/dev/null && ! deferred codex; then
    cx_market="$(codex_superpowers_marketplace)"
    if [ -n "$cx_market" ]; then
        CX_JOB_OUT="$(mktemp)"
        ( rc=0; net_timeout 300 codex plugin add "superpowers@$cx_market" >"$CX_JOB_OUT" 2>&1 || rc=$?; echo "$rc" >"$CX_JOB_OUT.rc" ) &
        CX_JOB_PID=$!
    fi
fi
dot_timing_mark 'guardrail'
# guardrail-section: begin
# 1c. Agent guardrails: single opt-in desired-state flag read from
#     ~/.config/chezmoi/chezmoi.toml [data.packages] guardrail (default false,
#     same semantics as the installer template). Installation itself lives in
#     agent-guardrails (its install.sh, ADR-0029 there) - binary download,
#     checksum, self-update of an older binary, and `guardrail setup` (plane
#     wiring, coverage). This script only fetches the pinned release's
#     install.sh + SHA256SUMS, verifies the installer against SHA256SUMS, and
#     runs it from the downloaded file (never piped):
#       true  = install.sh --version <pin> --state enabled
#       false = install.sh --version <pin> --state disabled, only when a
#               binary is already installed (never a download just to
#               disable; nothing is removed).
#     `guardrail setup` prints a WebAuthn approval URL and blocks until the
#     operator responds, so the installer's output streams through
#     untouched. Unlike the auto-run installer template (which fails the
#     whole reconciliation on a bad install), a non-zero installer exit here
#     is a WARNING, not fatal - this script keeps going to the remaining
#     tools below, matching how every other step in this file degrades.
#     Pin: single source of truth is .chezmoidata.yaml guardrail.version
#     (the installer templates render the same key) - read at runtime via
#     `chezmoi execute-template`, which this script can rely on because it is
#     itself invoked through `chezmoi source-path`.
GUARDRAIL_VERSION="$(chezmoi execute-template '{{ .guardrail.version }}' 2>/dev/null || true)"
GUARDRAIL_REPO="CtrlCarlitos/agent-guardrails"
guardrail_dest="$HOME/.local/bin/guardrail"
guardrail_enabled=false
if [ -f "$HOME/.config/chezmoi/chezmoi.toml" ]; then
    # [data.packages] section scanner shared via scripts/lib/chezmoi-config.sh
    # (issue #123); the literal section name above keeps the shape greppable.
    guardrail_enabled="$(pkg_config_flag_true "$HOME/.config/chezmoi/chezmoi.toml" guardrail || true)"
fi
guardrail_state=""
if [ "$guardrail_enabled" = "true" ]; then
    guardrail_state="enabled"
elif [ -x "$guardrail_dest" ]; then
    guardrail_state="disabled"
fi
if [ -n "$guardrail_state" ] && [ -z "$GUARDRAIL_VERSION" ]; then
    echo "  guardrail: pin unavailable from chezmoi data - skipping guardrail steps"
elif [ -z "$guardrail_state" ]; then
    echo "  guardrail disabled in config - nothing to do"
else
    gbase="https://github.com/${GUARDRAIL_REPO}/releases/download/${GUARDRAIL_VERSION}"
    gtmp="$(mktemp -d)"
    # Fetch + verify via the shared lib helper (issue #123): download to temp
    # (net_timeout-guarded - the updater previously had no wall-clock guard
    # here at all) and checksum-verify against the release's SHA256SUMS.
    if ! fetch_and_verify guardrail "$gbase/install.sh" "$gbase/SHA256SUMS" install.sh "$gtmp"; then
        rm -rf "$gtmp"
    else
        echo "  Running agent-guardrails installer ${GUARDRAIL_VERSION} (--state ${guardrail_state}); approval URL prints here if WebAuthn is required..."
        guardrail_code=0
        # Full output to the apply log (same file the installer uses); the console gets the filtered
        # view. The exit status goes through a file so it never depends on pipefail.
        glog="$HOME/.local/state/guardrail/apply.log"
        mkdir -p "$(dirname "$glog")"
        { sh "$gtmp/install.sh" --version "$GUARDRAIL_VERSION" --state "$guardrail_state" 2>&1 || echo "$?" >"$gtmp/exit"; } |
            tee -a "$glog" | guardrail_console_filter
        if [ -f "$gtmp/exit" ]; then guardrail_code="$(cat "$gtmp/exit")"; fi
        rm -rf "$gtmp"
        if [ "$guardrail_code" -ne 0 ]; then
            echo "  guardrail installer exited with code $guardrail_code - continuing"
        fi
    fi
fi
# guardrail-section: end

dot_timing_mark 'Claude Code'
# 2. Claude Code (Native)
if command -v claude &>/dev/null; then
    echo "🧠 Updating Claude Code..."
    # Deliberately NOT `claude update` (same as the Windows twin): dot upgrade is meant to
    # run with every agent and harness closed (codex and the others cannot be
    # replaced while a session runs, and Claude Code should not be replaced under one
    # either), and with nothing running the installer is the simple, predictable path.
    # Same installer URL as the installer template. Fetch-then-run, never piped: a piped
    # `curl | bash` exits 0 on a failed fetch (empty stdin) and would both skip the update
    # silently and - unguarded - abort this set -e script before
    # Playwright/agent-browser/Serena update (#114; this script promises
    # warn-and-continue).
    # Already the latest? The installer took ~20 s on every run to change nothing. Its npm
    # package carries the same version numbers; an unknown answer re-runs it as before.
    cl_pkg="$(chezmoi execute-template '{{ .agents.npm.claude_code_version }}' 2>/dev/null || true)"
    cl_have="$(claude --version 2>/dev/null | awk 'NR==1 {print $1}')"
    cl_want=""
    [ -n "$cl_pkg" ] && cl_want="$(npm view "$cl_pkg" version 2>/dev/null | tr -d '[:space:]')"
    if [ -n "$cl_have" ] && [ "$cl_have" = "$cl_want" ]; then
        echo "   Claude Code is current ($cl_have)"
    else
        cl_inst="$(mktemp)"
        if curl -fsSL -o "$cl_inst" https://claude.ai/install.sh; then
            # The installer prints a banner, a location and a "next steps" block on every run; the
            # version is the only news. Its whole output is shown only when it fails.
            cl_out="$(mktemp)"
            if bash "$cl_inst" >"$cl_out" 2>&1; then
                cl_ver="$(sed -n 's/^[[:space:]]*Version:[[:space:]]*//p' "$cl_out")"
                echo "   Claude Code ${cl_ver:-installed} (installer re-run)"
            else
                cat "$cl_out"
                echo "   Claude Code installer failed - continuing"
            fi
            rm -f "$cl_out"
        else
            echo "   Claude Code installer download failed - continuing"
        fi
        rm -f "$cl_inst"
    fi

    # Superpowers skills plugin
    dot_timing_mark 'Superpowers (Claude Code)'
    echo "✨ Updating Superpowers (Claude Code)..."
    # `claude plugin update` took 14 s on WSL (2026-10-12) to answer "already at the latest version",
    # booked under "Claude Code" for want of a mark. The user-scope version sits in
    # ~/.claude/plugins/installed_plugins.json and upstream's newest release was asked once above
    # (sp_upstream): an install already at that release skips the update. The marketplace
    # can lag upstream; the update then runs as before and the outcome line says what it found.
    # Named with its marketplace: a machine can carry superpowers from several marketplaces, and
    # the bare name then fails with "installed from more than one marketplace" (silently, here).
    sp_have="$(claude_superpowers_user_version || true)"
    if [ -n "$sp_have" ] && [ "$sp_have" = "$sp_upstream" ]; then
        echo "   Superpowers (Claude Code) is current ($sp_have)"
    elif claude plugin update superpowers@superpowers-marketplace -y &>/dev/null; then
        sp_after="$(claude_superpowers_user_version || true)"
        if [ -z "$sp_after" ]; then
            echo "   Superpowers (Claude Code): plugin update run (its version could not be read back)"
        elif [ "$sp_after" != "$sp_have" ]; then
            echo "   Superpowers (Claude Code) upgraded to $sp_after"
        elif [ -n "$sp_upstream" ] && [ "$sp_after" != "$sp_upstream" ]; then
            echo "   Superpowers (Claude Code) is $sp_after - the marketplace has not published v$sp_upstream yet"
        else
            echo "   Superpowers (Claude Code) is current ($sp_after)"
        fi
    else
        echo "   Superpowers update for Claude Code failed - skipping"
    fi
fi

dot_timing_mark 'OpenCode'
# 3. OpenCode (Native)
if command -v opencode &>/dev/null; then
    if deferred opencode; then
        echo "  opencode deferred - an opencode session is live (upgrading it races the running binary)."
    else
        echo "💻 Updating OpenCode..."
        # `opencode upgrade` (no --major): OpenCode's own path, 1.2 s when current against 7 s for
        # the installer re-run, and it follows the 1.x line this repo supports - OpenCode 2 replaces
        # the binary in place and the dotfiles are not ready for it (dotfiles#395). Its "OpenCode 2
        # is available" notice is surfaced as one line, never acted on. The installer below stays
        # as the fallback when the command itself fails (no install method detected, network).
        oc_before="$(opencode --version 2>/dev/null | head -n 1)" || oc_before=""
        if oc_up="$(net_timeout 600 opencode upgrade </dev/null 2>&1)"; then
            oc_ver="$(opencode --version 2>/dev/null | head -n 1)" || oc_ver=""
            if [ -n "$oc_ver" ] && [ "$oc_ver" != "$oc_before" ]; then
                echo "   OpenCode upgraded to $oc_ver"
            else
                echo "   OpenCode is current (${oc_ver:-installed})"
            fi
            if printf '%s\n' "$oc_up" | grep -q 'OpenCode 2 is available'; then
                echo "   OpenCode 2 is available - a major this machine has not chosen (opencodeMajor, dotfiles#395); 'opencode upgrade --major' only on purpose"
            fi
        else
            printf '%s\n' "$oc_up"
            echo "   opencode upgrade failed - re-running the installer"
        # Fetch-then-run with the same guard shape as the Claude installer
        # above (#114). The URL follows the machine's major (opencodeMajor /
        # the detected binary): each line's installer only serves its own
        # major (the V1 script refuses --version >= 2), so this can never
        # cross majors by accident.
        oc_major_now="$(opencode_detected_major 2>/dev/null || printf '1')"
        oc_installer_url="https://opencode.ai/install"
        [ "$oc_major_now" = 2 ] && oc_installer_url="https://opencode.ai/v2/install"
        oc_inst="$(mktemp)"
        if curl -fsSL -o "$oc_inst" "$oc_installer_url"; then
            # The installer prints a progress bar, an ASCII logo and a "to start" block; the
            # version is the only news. Its whole output is shown only when it fails.
            oc_out="$(mktemp)"
            if bash "$oc_inst" >"$oc_out" 2>&1; then
                oc_ver="$(opencode --version 2>/dev/null | head -n 1)" || oc_ver=""
                if grep -q 'already installed' "$oc_out"; then
                    echo "   OpenCode is current (${oc_ver:-installed})"
                else
                    echo "   OpenCode ${oc_ver:-updated} (installer re-run)"
                fi
            else
                cat "$oc_out"
                echo "   OpenCode installer failed - continuing"
            fi
            rm -f "$oc_out"
        else
            echo "   OpenCode installer download failed - continuing"
        fi
        rm -f "$oc_inst"
        fi
    fi
    # A legacy npm-global opencode-ai shim (dead binary - postinstall never
    # ran) can shadow the native binary this installer just refreshed; remove
    # it if present. Harmless when npm or the package is absent.
    npm rm -g opencode-ai &>/dev/null || true

    # Superpowers skills - not a `claude plugin`: OpenCode installs the `plugin` entry from
    # opencode.json into its OWN cache (opencode_superpowers_cache_dirs, scripts/lib/
    # agent-skills.sh) on the first start that sees it, pinned there by a lockfile for good.
    # Until 2026-10-10 this step ran `npm install --prefix ~/.config/opencode` - a tree OpenCode
    # never reads: that copy reached 7.0.0 while the loaded one sat at 6.3.0 for two months. The
    # refresh re-resolves the git dependency inside the directory OpenCode loads. Defer-aware: a
    # live opencode session resolves from that directory.
    dot_timing_mark 'Superpowers (OpenCode)'
    echo "✨ Updating Superpowers (OpenCode)..."
    if deferred opencode; then
        echo "  opencode deferred - Superpowers (OpenCode) update skipped with it."
    elif [ "$(opencode_detected_major 2>/dev/null || printf '1')" = 2 ]; then
        # V2 (dotfiles#395): plugins live in the npm cache layout and are
        # owned by `opencode plugin`. The list table's VERSION is a commit
        # hash for git specs, so there is no semver "is current" gate - the
        # update itself is the cheap no-op ("No plugin updates available").
        if opencode_superpowers_refresh_v2; then
            oc_sp_after="$(opencode_superpowers_version_v2 || true)"
            echo "   Superpowers (OpenCode) refreshed (${oc_sp_after:-version unknown - plugin list still warming up})"
        else
            echo "   Superpowers (OpenCode) plugin update failed - skipping"
        fi
    elif [ -z "$(opencode_superpowers_cache_dirs)" ]; then
        echo "   OpenCode has not installed its Superpowers plugin yet (it does on its next start) - skipping"
    else
        oc_sp_before="$(opencode_superpowers_version)" || oc_sp_before=""
        # Already at upstream's release (the loaded copy's package.json): no npm re-resolve, the
        # same gate as Claude Code's and Antigravity's.
        if [ -n "$oc_sp_before" ] && [ "$oc_sp_before" = "$sp_upstream" ]; then
            echo "   Superpowers (OpenCode) is current ($oc_sp_before)"
        elif opencode_superpowers_refresh "$(command -v npm)"; then
            oc_sp_after="$(opencode_superpowers_version)" || oc_sp_after=""
            if [ -n "$oc_sp_after" ] && [ "$oc_sp_after" != "$oc_sp_before" ]; then
                echo "   Superpowers (OpenCode) upgraded to $oc_sp_after"
            else
                echo "   Superpowers (OpenCode) is current (${oc_sp_after:-installed})"
            fi
        else
            echo "   Superpowers (OpenCode) refresh failed - skipping"
        fi
    fi
fi

dot_timing_mark 'Playwright Chromium'
# 4. Playwright Chromium (headless browser for agent automation)
if command -v npx &>/dev/null; then
    echo "🌐 Updating Playwright Chromium..."
    # Its output is a download log or nothing; the header printed with nothing under it on every
    # current run (2026-10-12). "Downloading ..." lines mean a new build arrived.
    if pw_out="$(net_timeout 600 npx --yes playwright install chromium 2>&1)"; then
        if printf '%s\n' "$pw_out" | grep -q '^Downloading'; then
            echo "   Playwright Chromium: new build downloaded"
        else
            echo "   Playwright Chromium is up to date"
        fi
    else
        printf '%s\n' "$pw_out"; echo "   Playwright Chromium update failed - skipping"
    fi
fi

dot_timing_mark 'agent-browser'
# 5. agent-browser. Playwright runs first so this CLI can reuse its Chromium.
if command -v npm &>/dev/null; then
    NPM_BIN="$(command -v npm)"
    echo "🌐 Updating agent-browser..."
    # Skipped when already the registry's latest (the reinstall always printed "changed 1 package").
    # The browser setup and the verification below still run.
    if npm_global_current agent-browser; then
        echo "   agent-browser is current ($CURRENT_NPM_VERSION)"
    else
        npm_global_upgrade agent-browser "$LATEST_NPM_VERSION" --allow-scripts=agent-browser agent-browser || echo "   agent-browser install failed - skipping"
    fi
    AGENT_BROWSER_BIN="$("$NPM_BIN" prefix -g)/bin/agent-browser"
    if [[ -x "$AGENT_BROWSER_BIN" ]]; then
        # sudo only to install the AppArmor profile the first time (dot upgrade primed it).
        agent_browser_sandbox_workaround "$([ "$(id -u)" = 0 ] || echo sudo)"
        net_timeout 600 "$AGENT_BROWSER_BIN" install &>/dev/null || echo "   agent-browser browser setup failed - skipping"
        "$AGENT_BROWSER_BIN" doctor --json &>/dev/null || echo "   agent-browser verification failed - continuing"
    fi
fi

dot_timing_mark 'mobile_dev'
# 5b. mobile_dev: Maestro, agent-device, the Android platform-tools - only where the group's
# installer ran (its marker, the one dot_zshrc gates on). `dot upgrade` did not know the group
# existed (2026-10-11): nothing of it was ever refreshed, and a Maestro whose `dot up` download
# had failed stayed missing. Maestro follows the repo's pin through install_maestro (shared with
# the installer); agent-device follows the registry like the other npm globals; the installer's
# own SDK gets `sdkmanager --update` (its licenses were accepted at install time).
if [ -f "$HOME/.local/state/dotfiles/mobile_dev" ]; then
    echo "📱 Updating mobile_dev (Maestro, agent-device, Android platform-tools)..."
    MAESTRO_VER="$(chezmoi execute-template '{{ .versions.maestro_version }}' 2>/dev/null || true)"
    MAESTRO_SHA="$(chezmoi execute-template '{{ .versions.maestro_sha256 }}' 2>/dev/null || true)"
    if [ -z "$MAESTRO_VER" ] || [ -z "$MAESTRO_SHA" ]; then
        echo "   Maestro pin unavailable from chezmoi data - skipping"
    else
        maestro_before="$(/bin/cat "$HOME/.local/opt/maestro/.dotfiles-version" 2>/dev/null || true)"
        install_maestro "$MAESTRO_VER" "$MAESTRO_SHA" 're-run dot upgrade'
        if [ "$maestro_before" = "$MAESTRO_VER" ] && [ -x "$HOME/.local/opt/maestro/bin/maestro" ]; then
            echo "   Maestro is current ($MAESTRO_VER)"
        fi
    fi
    if command -v npm &>/dev/null && npm ls -g --depth=0 agent-device >/dev/null 2>&1; then
        if npm_global_current agent-device; then
            echo "   agent-device is current ($CURRENT_NPM_VERSION)"
        else
            npm_global_upgrade agent-device "$LATEST_NPM_VERSION" agent-device@latest || echo "   agent-device upgrade failed - continuing"
        fi
    fi
    MD_SDKMANAGER="$HOME/.local/opt/android-sdk/cmdline-tools/latest/bin/sdkmanager"
    if [ -x "$MD_SDKMANAGER" ]; then
        # Output hidden (sdkmanager's progress bar, and Google's "sdkmanager is deprecated"
        # banner on every call) and replayed without the banner only on failure.
        md_out="$(mktemp)"
        if net_timeout 600 "$MD_SDKMANAGER" --update </dev/null >"$md_out" 2>&1; then
            echo "   Android platform-tools: sdkmanager --update done"
        else
            grep -Ev "sdkmanager\) is deprecated|The 'android' binary can also be found|To learn more about the Android CLI|^[[:space:]]*$" "$md_out" || true
            echo "   sdkmanager --update failed or timed out - continuing"
        fi
        rm -f "$md_out"
    fi
fi

dot_timing_mark 'Serena'
# 6. Serena (uv-managed). Defer-aware: uv recreates the package dir that live
# sessions resolve from (2026-09-20 live incidents).
if command -v serena &>/dev/null; then
    if deferred serena; then
        echo "  serena deferred - a serena process is live (dot upgrade reports it)."
    else
        echo "🧩 Updating Serena..."
        # uv's own news ("Nothing to upgrade" / "Upgraded serena-agent vX -> vY") prints to
        # stderr, not stdout (confirmed live, uv 0.12.24) - discarding it left this step
        # silent on every run, unlike every other tool here. Capture it instead.
        if serena_output=$(uv tool upgrade serena-agent 2>&1); then
            # uv also lists every dependency it moved (16 lines for the 2.0.0 upgrade, 2026-10-13):
            # the console keeps uv's verdict lines, the rest goes to the upgrade log under a dated
            # header (the apt treatment of #389). DOT_UV_VERBOSE=1 shows everything.
            serena_news="$(printf '%s\n' "$serena_output" | grep -E 'Nothing to upgrade|Updated |Upgraded |Installed [0-9]+ executable|rror|arning' || true)"
            # `grep -c` exits 1 on zero matches: without the `|| true` an empty uv output ended the
            # whole updater here under set -e (every step after Serena vanished, caught by tests).
            serena_lines="$(printf '%s\n' "$serena_output" | grep -c . || true)"
            serena_news_lines="$(printf '%s\n' "$serena_news" | grep -c . || true)"
            serena_hidden=$(( serena_lines - serena_news_lines ))
            if [ "${DOT_UV_VERBOSE:-}" = 1 ] || [ "$serena_hidden" -le 0 ]; then
                [ -n "$serena_output" ] && printf '%s\n' "$serena_output" | sed 's/^/  serena-agent: /'
            else
                [ -n "$serena_news" ] && printf '%s\n' "$serena_news" | sed 's/^/  serena-agent: /'
                serena_log="${XDG_STATE_HOME:-$HOME/.local/state}/dotfiles/upgrade.log"
                if mkdir -p "$(dirname "$serena_log")" 2>/dev/null; then
                    { printf '=== %s uv tool upgrade serena-agent\n' "$(date '+%Y-%m-%dT%H:%M:%S' 2>/dev/null)"; printf '%s\n' "$serena_output"; } >>"$serena_log" 2>/dev/null || true
                fi
                echo "  serena-agent: ($serena_hidden dependency line(s) hidden; full output in $serena_log, or DOT_UV_VERBOSE=1)"
            fi
        else
            serena_code=$?
            echo "  Warning: serena upgrade failed (exit $serena_code) - continuing"
            [ -n "$serena_output" ] && printf '%s\n' "$serena_output" | sed 's/^/    /'
        fi
    fi
fi

dot_timing_mark 'Graft retirement'
# 7. Graft was dropped from the dotfiles (2026-10-09): remove it where an earlier
# run installed it (graft_retire, scripts/lib/agent-skills.sh; quiet when there
# is nothing to do). Same npm sudo decision as the npm steps above.
graft_retire "$npm_sudo"

dot_timing_mark 'Superpowers (Codex)'
# The add started after the curated skills (see there); its output is read here.
cx_ver=""
if command -v codex &>/dev/null; then
    if deferred codex; then
        echo "  codex deferred - Superpowers (Codex) update skipped with it."
    else
        echo "✨ Updating Superpowers (Codex)..."
        if [ -z "$cx_market" ]; then
            echo "   no Codex marketplace lists a superpowers plugin - skipping"
        else
            [ -z "$CX_JOB_PID" ] || wait "$CX_JOB_PID" 2>/dev/null || true
            cx_rc="$(/bin/cat "$CX_JOB_OUT.rc" 2>/dev/null || echo 1)"
            cx_out="$(/bin/cat "$CX_JOB_OUT" 2>/dev/null || true)"
            rm -f "$CX_JOB_OUT" "$CX_JOB_OUT.rc"
            if [ "$cx_rc" = 0 ]; then
                # "Installed plugin root: .../superpowers/<version>" is the add's one fact; the
                # version is its last path element (no second `codex plugin list` round-trip), and
                # the report below takes it as the marketplace's catalog version.
                cx_ver="$(printf '%s\n' "$cx_out" | sed -n 's#^Installed plugin root: .*/##p' | head -n 1)"
                superpowers_refresh_line Codex "$cx_ver" "$sp_upstream" "the marketplace has not published v$sp_upstream yet"
            else
                printf '%s\n' "$cx_out"; echo "   Superpowers update for Codex failed - skipping"
            fi
        fi
    fi
fi

dot_timing_mark 'Superpowers report'
# 8. Superpowers per harness, against upstream's latest release. Four install mechanisms are
# four ways to fall behind while every step above reports success (2026-10-10: OpenCode at 6.3.0
# for two months, Codex at 6.4.2 behind a lagging catalog, project-scope Claude installs at
# 6.2.0). Read-only; every lookup degrades to "unknown" offline.
superpowers_report() {
    local upstream claude_user claude_stale claude_gone claude_installs ver scope project codex_ver codex_cat
    upstream="$sp_upstream"
    echo "✨ Superpowers versions (upstream: ${upstream:+v}${upstream:-unreachable}):"
    if command -v claude &>/dev/null; then
        claude_user=""
        claude_stale=""
        claude_gone=""
        # A lookup that fails (`claude plugin list --json` hung for its whole 60 s budget on a
        # WSL box, 2026-10-11) is reported as that, never as "not installed".
        if ! claude_installs="$(claude_superpowers_installs)"; then
            echo "   Claude Code: lookup failed (claude plugin list --json errored or timed out - re-run dot upgrade)"
        else
            while IFS=$'\t' read -r ver scope project; do
                [ -n "$ver" ] || continue
                if [ "$scope" = user ]; then
                    claude_user="$ver"
                elif [ -n "$project" ] && [ ! -d "$project" ]; then
                    # a deleted worktree leaves its install behind (2026-10-11: two, at 6.2.0 and
                    # 6.3.0); "update inside each" cannot be followed there
                    claude_gone="$claude_gone, $ver ($scope) in ${project/#"$HOME"/\~}"
                elif [ -n "$upstream" ] && [ "$ver" != "$upstream" ]; then
                    claude_stale="$claude_stale, $ver ($scope) in ${project/#"$HOME"/\~}"
                fi
            done <<<"$claude_installs"
            superpowers_version_line "Claude Code" "$claude_user" "$upstream" "re-run dot upgrade"
            # `claude plugin update` run here never touches another repository's project/local-scope
            # install; the scope is named as Claude reports it, and the user-scope install covers
            # every project once the project's own is removed.
            if [ -n "$claude_stale" ]; then
                echo "     project/local-scope installs behind: ${claude_stale#, } - inside each: 'claude plugin update superpowers@superpowers-marketplace', or 'claude plugin uninstall superpowers@superpowers-marketplace --scope <scope>' so the user-scope install applies"
            fi
            if [ -n "$claude_gone" ]; then
                echo "     stale installs (directory gone): ${claude_gone#, } - recreate the directory, run 'claude plugin uninstall superpowers@superpowers-marketplace --scope <scope>' inside it, then delete it"
            fi
        fi
    fi
    if command -v opencode &>/dev/null; then
        if [ "$(opencode_detected_major 2>/dev/null || printf '1')" = 2 ]; then
            # V2's plugin list reports the git spec's commit hash, never a
            # release tag - incomparable to upstream's semver, so it prints
            # as the loaded revision, not as "behind".
            oc_sp_ver="$(opencode_superpowers_version_v2 || true)"
            if [ -n "$oc_sp_ver" ]; then
                echo "   OpenCode: ${oc_sp_ver} (git revision; refreshed by dot upgrade)"
            else
                echo "   OpenCode: version unknown (plugin list empty - still warming up or not installed)"
            fi
        else
            superpowers_version_line OpenCode "$(opencode_superpowers_version || true)" "$upstream" "re-run dot upgrade"
        fi
    fi
    if command -v agy &>/dev/null; then
        superpowers_version_line Antigravity "$(antigravity_superpowers_version || true)" "$upstream" "re-run dot upgrade"
    fi
    if command -v codex &>/dev/null; then
        codex_ver="$(codex_superpowers_installed_version || true)"
        # The add's "Installed plugin root" version IS what the marketplace offers; only a run
        # without it asks `codex plugin list`.
        codex_cat="${cx_ver:-$(codex_superpowers_catalog_version || true)}"
        # Codex installs only from a marketplace: when the catalog itself is behind upstream there
        # is nothing `codex plugin add` could fetch, and nothing for the dotfiles to do.
        # That is not a problem to act on, so it prints as "latest there", not as "behind".
        if [ -n "$codex_cat" ] && [ "$codex_ver" = "$codex_cat" ] && [ -n "$upstream" ] && [ "$codex_ver" != "$upstream" ]; then
            printf '   Codex: %s (marketplace latest - upstream v%s is not published there yet)
' "$codex_ver" "$upstream"
        else
            superpowers_version_line Codex "$codex_ver" "$upstream" "the marketplace offers ${codex_cat:-nothing}; re-run dot upgrade"
        fi
    fi
}
superpowers_report

dot_timing_summary 'AI tools'
echo "✅ AI Tools Update Complete!"
