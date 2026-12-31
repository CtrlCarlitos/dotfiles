#!/usr/bin/env bash
set -euo pipefail

# Home-scope contract: what may land in $HOME.
#
# chezmoi applies everything in the source dir that .chezmoiignore doesn't
# exclude, so repo-only files leak into $HOME silently. Confirmed live: 29 CI
# test files in ~/tests, a stale ~/scripts (no dotupgrade.ps1, so `dot upgrade`
# and the home copy disagreed), ~/AGENTS.md, ~/graft, ~/guardrail.toml, and on
# Windows 15 MB of ~/.oh-my-zsh + ~/.tmux that no Windows shell can use.
# Everything here is referenced at its SOURCE path or not at all.

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
ignore="$repo_root/.chezmoiignore"

. "$repo_root/tests/lib.sh"

# Repo-only, every OS.
for p in 'tests/**' 'scripts/**' 'AGENTS.md' 'graft/**' 'guardrail.toml' 'devcontainer/**' 'docs/**' 'bin/**' '*mp-skills-repo/**'; do
    grep -Fq "$p" "$ignore" || fail ".chezmoiignore: '$p' must never be applied to \$HOME"
done

# guardrail.toml is per machine: web hosts are granted with --scope global,
# so the repo neither tracks nor commits an overlay (docs/guardrail-install.md).
if git -C "$repo_root" rev-parse --git-dir >/dev/null 2>&1; then
    ! git -C "$repo_root" ls-files --error-unmatch guardrail.toml >/dev/null 2>&1 \
        || fail "guardrail.toml must not be tracked: grant web hosts machine wide instead"
    git -C "$repo_root" check-ignore -q --no-index guardrail.toml \
        || fail ".gitignore: a local guardrail.toml must stay uncommitted"
fi

# Unix-only trees: no zsh or tmux runs on Windows (WSL has its own home).
for p in '.oh-my-zsh/**' '.tmux/**'; do
    grep -Fq "$p" "$ignore" || fail ".chezmoiignore: '$p' must be excluded on Windows"
done

if command -v chezmoi >/dev/null; then
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    : >"$tmp/chezmoi.toml"
    render_ignore() {  # $1 = os, $2 = kernel osrelease (lib.sh's render is the no-override default)
        chezmoi execute-template --config "$tmp/chezmoi.toml" --source "$repo_root" \
            --override-data "{\"chezmoi\":{\"os\":\"$1\",\"kernel\":{\"osrelease\":\"$2\"},\"homeDir\":\"/nonexistent\"}}" \
            <"$ignore"
    }
    win=$(render_ignore windows '')
    for p in 'tests/**' 'scripts/**' 'AGENTS.md' 'graft/**' 'guardrail.toml' '.oh-my-zsh/**' '.tmux/**'; do
        printf '%s\n' "$win" | grep -Fxq "$p" || fail "windows: '$p' is not excluded"
    done
    # The zsh/tmux plugin trees are the point of the externals on Unix: keep them.
    lin=$(render_ignore linux '6.8.0-generic')
    for p in '.oh-my-zsh/**' '.tmux/**'; do
        ! printf '%s\n' "$lin" | grep -Fxq "$p" || fail "linux: '$p' must NOT be excluded (oh-my-zsh/tmux live there)"
    done
    # psmux config is the Windows twin of dot_tmux.conf: deployed on Windows
    # only (ConPTY multiplexer - nothing outside Windows reads it).
    ! printf '%s\n' "$win" | grep -Fxq '.config/psmux/**' ||
        fail "windows: '.config/psmux/**' must NOT be excluded (psmux runs there)"
    printf '%s\n' "$lin" | grep -Fxq '.config/psmux/**' ||
        fail "linux: '.config/psmux/**' must be excluded (no psmux off Windows)"
    for p in 'tests/**' 'scripts/**' 'AGENTS.md' 'graft/**'; do
        printf '%s\n' "$lin" | grep -Fxq "$p" || fail "linux: '$p' is not excluded"
    done
fi

# Devcontainers must not get SSH config or per-account gitconfigs. .chezmoiignore
# matches TARGET paths: the rules read `private_dot_ssh/**` / `dot_gitconfig-*`
# (source paths) until 2026-09-22 and silently matched nothing.
# Devcontainers keep ~/.ssh/config: it is generated host aliases, not key
# material, and .gitconfig's insteadOf rewrites resolve through it. Keys arrive
# via a forwarded agent socket. Guard against re-adding a source-path rule,
# which silently matches nothing (.chezmoiignore matches TARGET paths).
rules_only() { grep -vE '^[[:space:]]*#' "$ignore"; }   # comments mention the old patterns
! rules_only | grep -Fq 'private_dot_ssh/' || fail ".chezmoiignore: private_dot_ssh/ is a source path and matches nothing (use .ssh/)"
! rules_only | grep -Fq 'dot_gitconfig-' || fail ".chezmoiignore: dot_gitconfig- is a source path and matches nothing (use .gitconfig-)"
if command -v chezmoi >/dev/null; then
    DEVCONTAINER=true chezmoi execute-template --source "$repo_root" <"$ignore" | grep -Fxq '.ssh/**' &&
        fail "devcontainer render: ~/.ssh/config must stay managed (aliases; keys come from the forwarded agent)"
fi

# End-to-end view: 'chezmoi managed' = rendered ignore rules against rendered
# source state. #119's leak class is only visible here: modify_ templates run
# with empty stdin on a machine whose agent config dir does not exist and
# CREATE the file (.codex/config.toml, .config/opencode/tui.json), and
# Unix-only scripts shipped to Windows (.local/bin/ssh-agent-relay). The
# fixture home is /nonexistent, so every stat-guarded rule is active - the
# same shape as a fresh machine, where the leaks used to happen.
if command -v chezmoi >/dev/null; then
    managed_for() {  # $1 = os, $2 = kernel osrelease, $3 = output file
        # Output goes to a file, not a pipe: the test runs under pipefail, and
        # `printf | grep -Fxq` false-fails when grep exits early on a match
        # while printf is still writing a long listing (SIGPIPE = write error).
        chezmoi managed --config "$tmp/chezmoi.toml" --source "$repo_root" \
            --override-data "{\"chezmoi\":{\"os\":\"$1\",\"kernel\":{\"osrelease\":\"$2\"},\"homeDir\":\"/nonexistent\"}}" >"$3"
    }
    managed_for windows '' "$tmp/win-managed.txt"
    for p in '.codex/config.toml' '.config/opencode/tui.json' \
        '.local/bin/ssh-agent-relay' '.local/bin/devprofile' \
        '.tmux.conf' '.zshrc' '.aliases.zsh'; do
        grep -Fxq "$p" "$tmp/win-managed.txt" && fail "windows: managed lists '$p'"
    done
    grep -Fxq '.config/psmux/psmux.conf' "$tmp/win-managed.txt" ||
        fail "windows: .config/psmux/psmux.conf must stay managed (psmux runs there)"
    managed_for linux '6.8.0-generic' "$tmp/lin-managed.txt"
    for p in '.codex/config.toml' '.config/opencode/tui.json' '.local/bin/devprofile.ps1' \
        '.config/psmux/psmux.conf'; do
        grep -Fxq "$p" "$tmp/lin-managed.txt" && fail "linux: managed lists '$p'"
    done
    # ...but an apply that INSTALLS the tool manages its config in that same
    # apply. The dir gate alone is decided before the installer runs, so a fresh
    # machine kept Codex's keymap and OpenCode's theme off until its second
    # `dot up` (#431 Run 12: `chezmoi status` right after the one-liner listed
    # `M .codex/config.toml` and `A .config/opencode/tui.json`).
    printf '[data.packages]\nchatgpt_cli = true\nopencode_cli = false\n' >"$tmp/codex-only.toml"
    for os in linux windows; do
        chezmoi managed --config "$tmp/codex-only.toml" --source "$repo_root" \
            --override-data "{\"chezmoi\":{\"os\":\"$os\",\"kernel\":{\"osrelease\":\"6.8.0-generic\"},\"homeDir\":\"/nonexistent\"}}" >"$tmp/sel-managed.txt"
        grep -Fxq '.codex/config.toml' "$tmp/sel-managed.txt" ||
            fail "$os: chatgpt_cli selected, but .codex/config.toml waits for the next apply"
        grep -Fxq '.config/opencode/tui.json' "$tmp/sel-managed.txt" &&
            fail "$os: opencode_cli not selected, yet .config/opencode/tui.json is managed"
    done
    printf '[data.packages]\nopencode_cli = true\n' >"$tmp/opencode-only.toml"
    chezmoi managed --config "$tmp/opencode-only.toml" --source "$repo_root" \
        --override-data '{"chezmoi":{"os":"linux","kernel":{"osrelease":"6.8.0-generic"},"homeDir":"/nonexistent"}}' >"$tmp/sel-managed.txt"
    grep -Fxq '.config/opencode/tui.json' "$tmp/sel-managed.txt" ||
        fail "linux: opencode_cli selected, but .config/opencode/tui.json waits for the next apply"
    grep -Fxq '.codex/config.toml' "$tmp/sel-managed.txt" &&
        fail "linux: chatgpt_cli not selected, yet .codex/config.toml is managed"
    # The general rule, not a fixed list: every legitimate target at the root of
    # $HOME is a dotfile (.gitconfig, .zshrc ...), so a file with a plain name at
    # the root of the REPO (SECURITY.md, CHANGELOG.md, ...) is repo metadata that
    # .chezmoiignore forgot, and chezmoi would copy it into $HOME on the next
    # apply. A fixed list of names only ever catches the files already known:
    # ~/SECURITY.md sat in a real home from 2026-09-25, and CHANGELOG.md was about
    # to join it, with this test green.
    for target in 'windows:' 'linux:6.8.0-generic'; do
        chezmoi managed --include files --config "$tmp/chezmoi.toml" --source "$repo_root" \
            --override-data "{\"chezmoi\":{\"os\":\"${target%%:*}\",\"kernel\":{\"osrelease\":\"${target#*:}\"},\"homeDir\":\"/nonexistent\"}}" >"$tmp/root-files.txt"
        stray="$(grep -v '/' "$tmp/root-files.txt" | grep -v '^\.' || true)"
        [ -z "$stray" ] || fail "${target%%:*}: repo-root files would be deployed to \$HOME: $(tr '\n' ' ' <<<"$stray")- add them to .chezmoiignore"
    done
    # Positive controls: the fixtures must not be ignoring the world.
    grep -Fxq '.local/bin/ssh-agent-relay' "$tmp/lin-managed.txt" ||
        fail "linux: .local/bin/ssh-agent-relay must stay managed"
    grep -Fxq '.gitconfig' "$tmp/lin-managed.txt" ||
        fail "linux: .gitconfig must stay managed"
    grep -Fxq '.gitconfig.local' "$tmp/lin-managed.txt" &&
        fail "linux: .gitconfig.local must remain unmanaged"
    grep -Fxq '.gitconfig' "$tmp/win-managed.txt" ||
        fail "windows: .gitconfig must stay managed"
    grep -Fxq '.gitconfig.local' "$tmp/win-managed.txt" &&
        fail "windows: .gitconfig.local must remain unmanaged"
    # Operator repo policy is a machine capability, not part of the public baseline.
    for f in "$tmp/lin-managed.txt" "$tmp/win-managed.txt"; do
        ! grep -Fxq '.config/repo-policy/policies/default.yaml' "$f" ||
            fail "$(basename "$f"): repo policy is managed without data.repoPolicy.enabled"
    done

    printf '[data.repoPolicy]\nenabled = false\n' >"$tmp/repo-policy-off.toml"
    chezmoi managed --config "$tmp/repo-policy-off.toml" --source "$repo_root" \
        --override-data '{"chezmoi":{"os":"linux","kernel":{"osrelease":"6.8.0-generic"},"homeDir":"/nonexistent"}}' >"$tmp/repo-policy-managed.txt"
    ! grep -Fxq '.config/repo-policy/policies/default.yaml' "$tmp/repo-policy-managed.txt" ||
        fail "repoPolicy.enabled=false still manages the operator policy"

    printf '[data.repoPolicy]\nenabled = true\n' >"$tmp/repo-policy-on.toml"
    chezmoi managed --config "$tmp/repo-policy-on.toml" --source "$repo_root" \
        --override-data '{"chezmoi":{"os":"linux","kernel":{"osrelease":"6.8.0-generic"},"homeDir":"/nonexistent"}}' >"$tmp/repo-policy-managed.txt"
    grep -Fxq '.config/repo-policy/policies/default.yaml' "$tmp/repo-policy-managed.txt" ||
        fail "repoPolicy.enabled=true does not manage the operator policy"

    # Windows apps from dev_desktop: VS Code's keybindings and Geany's dark
    # scheme are gated on the app's dir, which the package installer creates
    # after this file was rendered. A fresh install kept them off until its
    # second `dot up` (#430 Run 12: `chezmoi status` right after the one-liner
    # listed `A AppData/Roaming/Code/User/keybindings.json`, `A .../geany.conf`,
    # `A .../gtk-3.0/settings.ini`). Selecting the group manages them at once.
    win_desktop='AppData/Roaming/Code/User/keybindings.json AppData/Roaming/geany/geany.conf AppData/Local/gtk-3.0/settings.ini'
    printf '[data.packages]\ndev_desktop = true\n' >"$tmp/desktop.toml"
    chezmoi managed --config "$tmp/desktop.toml" --source "$repo_root" \
        --override-data '{"chezmoi":{"os":"windows","kernel":{"osrelease":""},"homeDir":"/nonexistent"}}' >"$tmp/desk-managed.txt"
    for p in $win_desktop; do
        grep -Fxq "$p" "$tmp/desk-managed.txt" ||
            fail "windows: dev_desktop selected, but $p waits for the next apply"
    done
    # The Linux and macOS twins: VS Code's keybindings were gated on the User
    # dir alone, so a fresh install got them only on its second `dot up` (#431
    # Run 15: `A .config/Code/User/keybindings.json` right after the one-liner).
    # Linux installs VS Code only on a host with $DISPLAY set, so the gate
    # follows that; inside a Docker container it stays shut, like the installer.
    lin_kb='.config/Code/User/keybindings.json'
    DISPLAY=:0 chezmoi managed --config "$tmp/desktop.toml" --source "$repo_root" \
        --override-data '{"chezmoi":{"os":"linux","kernel":{"osrelease":"6.8.0-generic"},"homeDir":"/nonexistent"}}' >"$tmp/desk-managed.txt"
    if [ -e /.dockerenv ] || [ "${DEVCONTAINER:-}${REMOTE_CONTAINERS:-}" != '' ]; then
        grep -Fxq "$lin_kb" "$tmp/desk-managed.txt" &&
            fail "linux container: dev_desktop installs no VS Code here, yet $lin_kb is managed"
    else
        grep -Fxq "$lin_kb" "$tmp/desk-managed.txt" ||
            fail "linux: dev_desktop selected with a display, but $lin_kb waits for the next apply"
    fi
    env -u DISPLAY chezmoi managed --config "$tmp/desktop.toml" --source "$repo_root" \
        --override-data '{"chezmoi":{"os":"linux","kernel":{"osrelease":"6.8.0-generic"},"homeDir":"/nonexistent"}}' >"$tmp/desk-managed.txt"
    grep -Fxq "$lin_kb" "$tmp/desk-managed.txt" &&
        fail "linux: no display, so no VS Code is installed, yet $lin_kb is managed"
    DISPLAY=:0 chezmoi managed --config "$tmp/desktop.toml" --source "$repo_root" \
        --override-data '{"chezmoi":{"os":"linux","kernel":{"osrelease":"6.6.87-microsoft-standard-WSL2"},"homeDir":"/nonexistent"}}' >"$tmp/desk-managed.txt"
    grep -Fxq "$lin_kb" "$tmp/desk-managed.txt" &&
        fail "wsl: VS Code is a remote server there, yet $lin_kb is managed"
    grep -Fxq "$lin_kb" "$tmp/lin-managed.txt" &&
        fail "linux: dev_desktop not selected, yet $lin_kb is managed"
    chezmoi managed --config "$tmp/desktop.toml" --source "$repo_root" \
        --override-data '{"chezmoi":{"os":"darwin","kernel":{"osrelease":""},"homeDir":"/nonexistent"}}' >"$tmp/desk-managed.txt"
    grep -Fxq 'Library/Application Support/Code/User/keybindings.json' "$tmp/desk-managed.txt" ||
        fail "darwin: dev_desktop selected, but VS Code's keybindings.json waits for the next apply"

    # Not selected: none of them (the Geany probe also reads the real
    # ProgramFiles, so skip those two where Geany is installed on this host).
    geany_here=$(chezmoi execute-template --config "$tmp/chezmoi.toml" \
        '{{ if stat (joinPath (env "ProgramFiles") "Geany") }}yes{{ end }}')
    for p in $win_desktop; do
        case "$p" in *geany* | *gtk-3.0*) [ -n "$geany_here" ] && continue ;; esac
        grep -Fxq "$p" "$tmp/win-managed.txt" && fail "windows: dev_desktop not selected, yet $p is managed"
    done
fi

finish
