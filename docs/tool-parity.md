# Tool Parity & Installation Matrix

This document outlines the tools installed by the dotfiles configuration across different platforms, ensuring a consistent development environment.

> **Privilege requirements differ by platform, and getting them wrong causes
> real failures - confirmed live this session, not theoretical:**
> - **Linux/macOS/WSL:** Run `install.sh` as a normal user, never with `sudo`
>   in front of it. `run_onchange_install_packages.sh.tmpl` elevates
>   internally (its own `$SUDO` variable, via a single `sudo -v` prompt
>   cached for the run) only for the specific apt/package steps that need
>   root. Running the whole script as root breaks things it shouldn't:
>   Claude Code's official installer explicitly detects and refuses this
>   (`Error: do not run this installer with sudo`), and would previously
>   have taken the entire rest of the install down with it under
>   `set -euo pipefail` before this was hardened - now it warns and
>   continues, but Claude Code still won't be installed.
> - **Windows:** Chocolatey requires an **elevated PowerShell** ("Run as
>   Administrator"). Without it, every `choco install` in
>   `run_onchange_install_packages.ps1.tmpl` fails with exit code 1 -
>   confirmed live, every single package in the list failed the same way in
>   one non-elevated run.

## AI Coding Tools

| Tool | Linux (Mint/Ubuntu) | macOS | Windows (Host) | WSL (Ubuntu) | Devcontainer | Upgrade Method |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Claude Code** | Native (`curl \| sh`) | Native (`curl \| sh`) | Native (`irm \| iex`) | Native (`curl`) | ❌ | `dot upgrade` re-runs the native installer on every platform (deliberately not `claude update`: `dot upgrade` runs with agents closed) |
| **Antigravity CLI (agy)** | install script (`antigravity.google/cli/install.sh`) | `brew install --cask antigravity-cli` | `choco install antigravity-cli` | install script (`antigravity.google/cli/install.sh`) | ❌ | Re-run the install method for your platform - agy also self-updates on its own (verifies its own checksum each run). Replaces Gemini CLI in this repo: Google retired standalone Gemini Code Assist for individuals in favor of the Antigravity suite |
| **Codex CLI** | `@openai/codex` | `@openai/codex` | `@openai/codex` | `@openai/codex` | ❌ | `dot upgrade` (`npm install -g @openai/codex@latest`, skipped when the installed version is already the latest; deferred while a codex session is live). `~/.codex/config.toml` is merged by `dot_codex/modify_private_config.toml`, which forces `tui.keymap.editor.insert_newline` (adds Ctrl+Enter and Alt+Enter) and `tui.copy_on_select = "always"` (Codex's default `auto` copies nothing in Windows Terminal) and leaves every other key to Codex |
| **OpenCode** | Native (`curl \| bash`) | Native (`curl \| bash`) | `choco install opencode` | Native (`curl`) | ❌ | One major per machine, chosen by `opencodeMajor` in chezmoi.toml (#395 Model A; default 1). `dot upgrade` runs `opencode upgrade` (no `--major`: it follows the machine's line; on 1.x the "OpenCode 2 is available" notice is surfaced as one line, never acted on), re-running the line's installer script only when that command fails — the V2 script on a 2.x machine, V1's otherwise (each serves only its own major); deferred while an opencode session is live. On Windows a 1.x machine installs and upgrades choco's `opencode` (winget's `SST.opencode` is gone), and a 2.x machine installs winget's `Anomaly.OpenCode` (2.x only), which self-upgrades via `opencode upgrade` and the winget sweep; `dotfiles-doctor`'s `opencode-major` check compares the binary against `opencodeMajor`. MCP servers (serena) are registered in `opencode.json` (V1 `mcp.<name>.enabled`, V2 native `mcp.servers.<name>.disabled`) and converge on `.chezmoidata/agents.yaml` on every apply; the shells export `OPENCODE_EXPERIMENTAL_DISABLE_COPY_ON_SELECT=false` so highlighting copies. NOT npm on Windows for 1.x: opencode-ai's npm package ships a dead exe whenever its postinstall didn't run (confirmed live 2026-08-31 - "not a valid application for this OS platform") |
| **Superpowers (Claude Code)** | `claude plugin install` | `claude plugin install` | `claude plugin install` | `claude plugin install` | ❌ | `dot upgrade` runs `claude plugin update superpowers@superpowers-marketplace -y` (user scope), skipping it when `installed_plugins.json` already shows upstream's newest release (the update took 14 s to answer "already at the latest version"). Project- and local-scope installs in other repositories are never touched by it; the version report at the end of `dot upgrade` names any that lag |
| **Superpowers (OpenCode)** | git `plugin` entry in `opencode.json`; OpenCode installs it into its own cache (`~/.cache/opencode/packages/superpowers@…`) on first start | same | `npm i --prefix %USERPROFILE%\.config\opencode`, `opencode.json` pointing at that path (the git spec has OpenCode/Windows issues); on V2 the absolute path, since OpenCode 2 does not expand `~` | same as Linux | ❌ | V1 (`opencodeMajor = 1`): `dot upgrade` re-resolves the git dependency inside the directory OpenCode loads (its cache; on Windows also the path install). OpenCode v1 never re-resolves an unpinned git spec itself, and the `~/.config/opencode` tree the updater refreshed until 2026-10-10 is not read for a git spec - the loaded copy sat at 6.3.0 for two months. V2 (major 2, #395): plugins live in the npm cache layout (`~/.cache/opencode/npm/<name>-<hash>/<epoch>/`) and `dot upgrade` runs `opencode plugin update`; `plugin list` reports the git spec's commit hash (never a release tag), and is eventually consistent for a few seconds right after an install. The Windows path install is a directory plugin, which `plugin update` never moves and `plugin list` never shows, so on V2 `dot upgrade` refreshes it with `npm --prefix` and reports its `package.json` version (#434 Run 15) |
| **Superpowers (Antigravity)** | `agy plugin install <url>` | `agy plugin install <url>` | `agy plugin install <url>` | `agy plugin install <url>` | ❌ | `dot upgrade` re-runs `agy plugin install https://github.com/obra/superpowers` (installs and updates are the same command), skipped when the plugin's own plugin.json already shows upstream's newest release; `dot up` skips it once `agy plugin list` names the plugin. The officially-documented mechanism per obra/superpowers' own README.md, not hand-copying skill files into a guessed plugin directory |
| **Curated skills** (repository catalog) | shared-location fan-out | shared-location fan-out | shared-location fan-out | shared-location fan-out | ❌ | `dot upgrade`, or `scripts/update_ai_tools.sh` / `scripts/update_ai_tools.ps1` directly (sources whose upstream commit is already installed are skipped; `DOT_SKILLS_FORCE=1` refetches). 27 skills from `scripts/curated-agent-skills.txt`; see [skills-install-strategy.md](skills-install-strategy.md). Curated skills land in `~/.claude/skills`, shared `~/.agents/skills` (OpenCode and Codex), and `~/.gemini/antigravity-cli/skills`; `--copy` creates real directories, not symlinks. |
| **Superpowers (Codex CLI)** | `codex plugin add superpowers@<marketplace>` (name read from `codex plugin list`) | same | same | same | ❌ | `dot upgrade` re-runs the same `codex plugin add` (installs and updates are the same command, like `agy plugin install`) in the background from the curated-skills step and joins it just before the version report - the add reaches OpenAI's backend and took 25 s on WSL (2026-10-12) to change nothing; the marketplace name comes from the plugin cache; `dot up` skips it once the plugin sits in Codex's plugin cache (`~/.codex/plugins/cache/<marketplace>/superpowers/<version>/`), asking `codex plugin list` only when nothing is cached (that call reaches OpenAI's backend and took 19 s on WSL, 2026-10-12). Codex installs only from a marketplace, and the official catalog can lag obra/superpowers' releases (6.4.2 offered on 2026-10-10 with v7.0.0 out): the version report says so, and there is nothing for the dotfiles to do about it. The in-app `/plugins` UI and the rejected third-party `codex-plugin` npm helper are not involved |
| **Playwright Chromium** | `npx playwright install chromium` (+ `install-deps` on apt) | `npx playwright install chromium` | `npx playwright install chromium` | `npx playwright install chromium` (+ `install-deps`) | ❌ | `dot upgrade` runs `npx playwright install chromium`; `dot up` skips both steps once a `chromium-*` build sits in the browser cache (`~/.cache/ms-playwright`, `%LOCALAPPDATA%\ms-playwright`, or `PLAYWRIGHT_BROWSERS_PATH`) |
| **act** (local GitHub Actions) | install script | `brew install act` | `choco install act-cli` | install script | ❌ | Re-run the install method for your platform. Note: act runs every job inside Docker, and this repo's isDevcontainer check treats any container as one, so it can validate script/template syntax but can never exercise `core`/`agent_toolkit`/etc content - confirmed this session, had to fall back to isolated `docker run` tests instead |
| **Serena** | `uv tool install -p 3.13 serena-agent` | same | same | same (uv works in WSL) | ❌ | `uv tool upgrade serena-agent` via `dot upgrade`. uv auto-manages Python 3.13 - no system Python needed. Claude checks `claude mcp get serena` before `serena setup claude-code`; Codex uses `serena setup codex`; OpenCode merges its global `mcp` key and converges on the catalog each apply; Antigravity gets it in `~/.gemini/config/mcp_config.json` with `forceAllToolsEager` (not a plugin bundle; the old `dotfiles-mcp` bundle is retired by the installer). `dot upgrade` only (deferred while a serena process is live). See docs/agent-context-tools.md |
| guardrail | opt-in flag: fetch + verify the pinned release's `install.sh`, run it with `--version <pin> --state <enabled\|disabled>` (desired state from `packages.guardrail`) | same | opt-in flag: fetch + verify the pinned release's `install.ps1`, run it with `-Version <pin> -State <enabled\|disabled>` | same as Linux | not installed (no `claude` there) | bump `guardrail.version` in `.chezmoidata.yaml` (single source of truth - templates render it, updaters read it at runtime), re-`chezmoi update` (the new tag's installer updates the binary and re-runs `guardrail setup`) |

> **Note on Updates**: `dot up` never upgrades tools; `dot upgrade` is the single owner of upgrades (packages and the AI tools above) and should run with no agent or harness running. A live session defers its own tool (codex, serena, opencode), and on an interactive console `dot upgrade` offers to stop live sessions first. agy self-updates.
>
> What `dot up` may still do on Linux and WSL: when the installer script changed it re-runs, refreshes the apt package index (`apt update`, no upgrade) and installs what is missing. It carries no `apt upgrade` sweep (removed 2026-10-05; `tests/dot_cli_contract.sh` forbids it in both installers). On Linux and WSL the installer also keeps apt quiet: `apt install|update` and `apt-get install|update` run as `apt-get -qq` (`apt -qq` still prints "already the newest version"; `apt-get -qq` prints only errors and dpkg's own lines), through functions defined once the package manager is known, so no call site changed and nothing is piped (sudo's prompt and exit codes are untouched). Installs always run non-interactively (`DEBIAN_FRONTEND=noninteractive`, `NEEDRESTART_MODE=a`, changed conffiles kept) with a bounded lock wait (`DOT_APT_LOCK_TIMEOUT`); `DOT_APT_VERBOSE=1` shows everything but changes neither. Playwright's own `install-deps` runs apt inside `sudo npx`; its output goes to a temporary file (stdin stays the terminal, so the guard for its known pty hang is unchanged) and is shown only on failure, with apt's summary line when it installed something. agent-browser follows the same rule: `dot up` installs it only when missing, and `dot upgrade` reinstalls it only when `npm` reports a newer version (the browser setup and verification run either way). One apt behaviour remains: `apt install` on a package the installer lists and that is already present moves that one package to the repository's current version. Use `dot upgrade` for any deliberate sweep.

> **Curated skills:** the installer refreshes the repository catalog and fans it
> out to each native target. It verifies each `SKILL.md` before generating the
> matching OpenCode command in `~/.config/opencode/commands`; `/teach <topic>`
> is one example. Claude Code, Antigravity CLI, and OpenCode use `/teach
> <topic>`; Codex uses `/skills`, then `$teach <topic>`.
> Only OpenCode receives generated command adapters. Codex has no generated command files. Generated
> command files are marker-owned, so refresh may
> update them safely but preserves a user-owned command conflict with a warning.
> Use `dot upgrade` (the full sweep: packages + AI tools, live-session
> gated) or `bash "$(chezmoi source-path)/scripts/update_ai_tools.sh"` on
> Linux/macOS/WSL or `& (Join-Path (chezmoi source-path)
> 'scripts\update_ai_tools.ps1')` on Windows for AI-tools-only updates, then restart
> OpenCode and start a new Claude Code, Antigravity CLI, or Codex CLI session
> before using a refreshed skill. OpenCode and Codex discover the catalog-managed shared
> `~/.agents/skills` directory; other existing content there is not deleted.
> Superpowers is unchanged
> (still `claude plugin install` / npm / `agy plugin install <url>` per its own
> rows).

> **Note on Antigravity**: the old desktop surfaces (IDE + hub app) were
> removed from this repo on 2026-09-11 (VS Code + `agy` in a terminal cover
> that workflow); the 2.0 hub app came back on 2026-09-13 as its own
> `antigravity_desktop` group. `agy`, its Superpowers plugin, and the
> curated skills set all live under `antigravity_cli`.

> **guardrail** is gated by the `guardrail` group (prompted, default true;
> non-interactive default false). The dotfiles download the pinned
> `CtrlCarlitos/agent-guardrails` release's `install.sh` / `install.ps1`, verify
> it against that release's `SHA256SUMS`, and run it with the pin and the desired
> state. The installer does the rest: it downloads and verifies the binary,
> installs it to `~/.local/bin/guardrail` (`%USERPROFILE%\.local\bin\guardrail.exe`),
> and runs `guardrail setup`, which registers every detected agent host with one
> passkey approval. Independent of `agent_toolkit` — the installer call sites
> are hoisted out of that gate. See docs/guardrail-install.md.
> The Linux/WSL shfmt release binary is also checksum-verified before installation, and so are the
> pinned lychee and vale release tarballs (`install_release_binary`; the pins live in `.chezmoidata.yaml`, the weekly auto-update moves them and `dot upgrade` reinstalls at the pin). `markdownlint-cli2` is an npm
> global on every OS (catalog field `npm`): `dot up` installs it when missing, `dot upgrade` updates it.

## Core & Modern CLI Tools

The package table below is **generated** from the catalog
(`.chezmoidata/packages.yaml`) by [scripts/gen-tool-parity.sh](../scripts/gen-tool-parity.sh)
- one row per tool, with each manager's name for it (#105). `procedure` means
the tool installs on that platform through a procedure (a repo + signing key,
a `.deb`/`.dmg`/binary download) instead of a plain package-manager install,
as the tool's `note` documents; `—` means the catalog names no package for
that manager. `tests/docs_contracts.sh` fails when this section drifts from
the catalog, so edit the catalog and rerun the script - never this table.

<!-- tool-parity:packages-begin (generated by scripts/gen-tool-parity.sh from .chezmoidata/packages.yaml - do not edit by hand; rerun the script) -->
| Tool | Group | apt (Linux/WSL) | brew | cask (macOS) | winget (Windows) | choco (Windows, fallback) | Notes |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `git` | core | `git` | `git` | — | `Git.Git` | — |  |
| `curl` | core | `curl` | `curl` | — | `cURL.cURL` | — |  |
| `wget` | core | `wget` | `wget` | — | — | `wget` | winget (JernejSimoncic.Wget) 1.21.4's manifest hash no longer matches eternallybored.org's hosted installer - reproduced on two independent installs (2026-10-24); winget also refuses to override a hash mismatch while elevated. Move back to winget once upstream's manifest is corrected. |
| `jq` | core | `jq` | `jq` | — | `jqlang.jq` | — |  |
| `fzf` | core | `fzf` | `fzf` | — | `junegunn.fzf` | — |  |
| `zsh` | core | `zsh` | `zsh` | — | — | — |  |
| `tmux` | core | `tmux` | `tmux` | — | — | — |  |
| `neovim` | core | procedure | `neovim` | — | `Neovim.Neovim` | — | apt: installed by a procedure with a fallback (the release's neovim may be too old) |
| `ripgrep` | core | `ripgrep` | `ripgrep` | — | `BurntSushi.ripgrep.MSVC` | — |  |
| `htop` | core | `htop` | `htop` | — | — | — |  |
| `gh` | core | procedure | `gh` | — | `GitHub.cli` | — | apt: installed from GitHub's own repo by a procedure |
| `tree` | core | `tree` | `tree` | — | `GnuWin32.Tree` | — |  |
| `7zip` | core | `p7zip-full` | `sevenzip` | — | `7zip.7zip` | — |  |
| `cmake` | core | `cmake` | `cmake` | — | `Kitware.CMake` | — |  |
| `ffmpeg` | core | `ffmpeg` | `ffmpeg` | — | `Gyan.FFmpeg` | — |  |
| `python` | core | `python3` | `python3` | — | — | `python` |  |
| `python-venv` | core | `python3-venv` | — | — | — | — |  |
| `node` | core | procedure | `node@24` | — | `OpenJS.NodeJS.LTS` | — | apt: NodeSource setup script by procedure; winget: Install-Node installs OpenJS.NodeJS.LTS by procedure (the LTS line, versions.node_major); choco only where winget is missing |
| `coreutils` | core | — | `coreutils` | — | — | — | GNU coreutils on macOS (gtimeout for net_timeout) |
| `build-tools` | core | `build-essential` | `gcc` | — | — | — | Windows: not installed - nothing the dotfiles install there builds native code |
| `bc` | core | `bc` | — | — | — | — |  |
| `openssh-client` | core | `openssh-client` | — | — | — | — |  |
| `ca-certificates` | core | `ca-certificates` | — | — | — | — |  |
| `zstd` | core | `zstd` | — | — | — | — |  |
| `socat` | core | `socat` | — | — | — | — | ssh-agent-relay bridges the Windows agent into WSL through socat |
| `ssh-agent-filter` | core | `ssh-agent-filter` | — | — | — | — | ssh-agent-relay's per-account key filtering |
| `go` | core | `golang-go` | `go` | — | `GoLang.Go` | — | the Go toolchain (agent-guardrails builds with it); apt: the archive's golang-go, older than upstream |
| `terraform` | core | procedure | `hashicorp/tap/terraform` | — | `Hashicorp.Terraform` | — | apt: HashiCorp's apt repo by procedure; brew: HashiCorp's tap (Homebrew core froze terraform at 1.5.7 after the license change) |
| `flyctl` | core | procedure | `flyctl` | — | `Fly-io.flyctl` | — | the Fly.io CLI; apt: Fly's install script by procedure (no apt package), into ~/.fly/bin, where flyctl updates itself; winget: machine-wide like gum, because dot upgrade runs elevated and winget cannot upgrade a user-scope package from an elevated shell; winget's package exposes only flyctl, so ~/.local/bin/fly.cmd forwards fly to it. On Windows, upgrade with dot upgrade, not the install.ps1 command flyctl's update notice suggests (that adds a second copy in ~/.fly) |
| `mkcert` | core | `mkcert` | `mkcert` | — | `FiloSottile.mkcert` | — | locally trusted TLS certificates for local development; kept until caddy's own local CA replaces it |
| `gsudo` | core | — | — | — | `gerardog.gsudo` | — |  |
| `powershell-core` | core | — | — | — | `Microsoft.PowerShell` | — | Unix has no manager key on purpose - pwsh is installed by procedure there (install_powershell): Linux takes the pinned GitHub release tarball, because Microsoft's apt repo is published per Ubuntu release and lags new ones; macOS takes the `powershell` cask. It is wanted on Unix for one reason - half this repo's suite is PowerShell, and `tests/run.sh --strict` counts a skip as a failure, so without pwsh a Linux/macOS checkout can never run a green suite. See docs/testing.md. |
| `psmux` | core | — | — | — | `marlocarlo.psmux` | — | The native Windows tmux (Rust, github.com/psmux/psmux) - official Chocolatey package, ships psmux/pmux/tmux commands. Listed right after powershell-core deliberately: psmux recommends PS 7+, and the install order follows this list. The dotfiles manage its config at dot_config/psmux/psmux.conf (the Windows twin of dot_tmux.conf) and a matching "psmux" Windows Terminal profile; ~/.tmux.conf and ~/.tmux/ stay Windows-ignored. |
| `wsl2` | core | — | — | — | — | — | Windows: not in the catalog loop. When WSL is missing the installer enables its Windows features (DISM), installs the WSL package with winget (Microsoft.WSL; the inbox `wsl --install` stub failed with REGDB_E_CLASSNOTREG on a fresh Windows 11) and checks `wsl --version`; `dot upgrade` runs `wsl --update`, WSL's own updater (winget's Microsoft.WSL lags it). The old Chocolatey record is dropped with --skip-autouninstaller, which keeps WSL itself (scripts/migrate-to-winget.ps1). |
| `npiperelay` | core | — | — | — | — | `npiperelay` | Bridges the Windows ssh-agent named pipe into WSL, so a WSL distro (and any devcontainer launched from it) uses the Windows agent and holds no private keys of its own. See docs/ssh-agents.md. |
| `bat` | modern_cli | `bat` | `bat` | — | `sharkdp.bat` | — | apt: binary installs as batcat, aliased to bat; shares its apt install line with fd - a multi-package apt install fails wholesale if one name is unavailable on a release |
| `less` | modern_cli | `less` | `less` | — | `jftuga.less` | — | bat's pager on Windows: Chocolatey's bat pulled it in as a dependency, winget's bat does not |
| `eza` | modern_cli | procedure | `eza` | — | `eza-community.eza` | — | apt: from the gierens repo with its signing key, by procedure |
| `fd` | modern_cli | `fd-find` | `fd` | — | `sharkdp.fd` | — | apt: package is fd-find, binary installs as fdfind (aliased to fd) - same naming conflict as batcat |
| `delta` | modern_cli | procedure | `git-delta` | — | `dandavison.delta` | — | apt: GitHub release .deb by procedure |
| `starship` | modern_cli | procedure | `starship` | — | `Starship.Starship` | — | apt: upstream install script by procedure |
| `zoxide` | modern_cli | procedure | `zoxide` | — | `ajeetdsouza.zoxide` | — | apt: package where the release has it, upstream script as fallback - by procedure |
| `direnv` | modern_cli | `direnv` | `direnv` | — | `direnv.direnv` | — | hooked from .zshrc (direnv hook zsh); .envrc files are allowed per project, never by the installer |
| `lazygit` | modern_cli | procedure | `lazygit` | — | `JesseDuffield.lazygit` | — | apt: GitHub release tarball by procedure |
| `gum` | modern_cli | procedure | `gum` | — | `charmbracelet.gum` | — | apt: Charm's repo by procedure; winget: machine-wide, because dot upgrade runs elevated and winget cannot upgrade a user-scope package from an elevated shell |
| `tealdeer` | modern_cli | procedure | `tealdeer` | — | `dbrgn.tealdeer` | — | apt: official static binary by procedure (not in the archive before Ubuntu 23.04/lunar) |
| `dust` | modern_cli | procedure | `dust` | — | `bootandy.dust` | — | apt: GitHub release .deb by procedure |
| `duf` | modern_cli | `duf` | `duf` | — | `muesli.duf` | — | aliased over df when present |
| `procs` | modern_cli | procedure | `procs` | — | `dalance.procs` | — | apt: GitHub release by procedure |
| `shellcheck` | modern_cli | `shellcheck` | `shellcheck` | — | `koalaman.shellcheck` | — | CI and .pre-commit-config.yaml lint shell with it - a fresh machine needs it locally, not only in CI |
| `shfmt` | modern_cli | procedure | `shfmt` | — | `mvdan.shfmt` | — | apt: official release binary by procedure, checksum-verified on x86_64/amd64 and aarch64/arm64 |
| `psscriptanalyzer` | modern_cli | — | — | — | — | — | Windows only: a PowerShell Gallery module, so no manager column names it. The PowerShell counterpart of shellcheck - CI lints every .ps1 and stripped .ps1.tmpl with it (ci.yml pins its own version), and a fresh machine needs it locally too |
| `strace` | modern_cli | `strace` | — | — | — | — | Linux only - macOS has no equivalent packaged here (dtrace/dtruss are a different tool); no Windows package |
| `markdownlint-cli2` | modern_cli | — | — | — | — | — | npm global on every OS (`npm install -g markdownlint-cli2` after Node), so no manager column names it. Markdown structure lint for any repo; the release-notes and update-docs skills check their output with it (CtrlCarlitos/skills#2, #3) |
| `lychee` | modern_cli | procedure | `lychee` | — | `lycheeverse.lychee` | — | broken-link checker for docs (CtrlCarlitos/skills#3); apt: not in the archive - pinned GitHub release tarball by procedure, checksum-verified (pin in .chezmoidata.yaml versions.*, moved by the weekly auto-update, followed by dot upgrade) |
| `vale` | modern_cli | procedure | `vale` | — | — | `vale` | prose and style linter for docs (CtrlCarlitos/skills#3); apt: not in the archive - pinned GitHub release tarball by procedure, checksum-verified (pin in .chezmoidata.yaml versions.*, moved by the weekly auto-update, followed by dot upgrade) |
| `pstop` | modern_cli | — | — | — | `marlocarlo.pstop` | — |  |
| `net-tools` | modern_cli | `net-tools` | — | — | — | — | ifconfig/netstat/route/arp; Linux only - macOS and Windows ship their own |
| `dnsutils` | modern_cli | `dnsutils` | — | — | — | — | dig/nslookup/host; macOS ships dig and nslookup |
| `traceroute` | modern_cli | `traceroute` | — | — | — | — | macOS ships traceroute natively; tracepath rides iproute2 on Linux |
| `mtr` | modern_cli | `mtr-tiny` | `mtr` | — | — | — | apt: mtr-tiny is the curses traceroute+ping without the GUI dep |
| `tcpdump` | modern_cli | `tcpdump` | — | — | — | — | macOS ships tcpdump natively (sudo required) |
| `nmap` | modern_cli | `nmap` | `nmap` | — | — | — |  |
| `whois` | modern_cli | `whois` | — | — | — | — | macOS ships whois natively |
| `iperf3` | modern_cli | `iperf3` | `iperf3` | — | — | — | apt: its postinst may ask whether to start the daemon - the default (no) is what we want; nothing here starts it |
| `telnet` | modern_cli | `telnet` | `telnet` | — | — | — | macOS removed telnet in 10.13+ - the brew formula fills that gap |
| `meslo-nerd-font` | fonts | procedure | — | `font-meslo-lg-nerd-font` | — | `nerd-fonts-meslo` | apt: downloaded from the Nerd Fonts release by procedure |
| `firacode-nerd-font` | fonts | — | — | `font-fira-code-nerd-font` | — | `nerd-fonts-FiraCode` | apt/WSL: downloaded from the Nerd Fonts release by procedure, same as meslo-nerd-font |
| `powertoys` | dev_desktop | — | — | — | `Microsoft.PowerToys` | — |  |
| `files` | dev_desktop | — | — | — | `FilesCommunity.Files` | — |  |
| `cpu-z` | dev_desktop | — | — | — | `CPUID.CPU-Z` | — |  |
| `crystaldiskinfo` | dev_desktop | — | — | — | `CrystalDewWorld.CrystalDiskInfo` | — |  |
| `crystaldiskmark` | dev_desktop | — | — | — | `CrystalDewWorld.CrystalDiskMark` | — |  |
| `everything` | dev_desktop | — | — | — | `voidtools.Everything` | — |  |
| `ghostscript` | dev_desktop | `ghostscript` | — | `ghostscript` | — | — | Windows: none - it came with CutePDF, which Microsoft Print to PDF replaced |
| `docker-desktop` | dev_desktop | procedure | — | `docker` | — | — | apt: official .deb download by procedure. Windows: winget (Docker.DockerDesktop, Docker's own EXE installer) by procedure, not Chocolatey: the Chocolatey package installs Docker's MSI, lags Docker's releases, and `winget upgrade` refuses a Chocolatey copy (different install technology). Moving an existing Chocolatey copy is manual and keeps the data disk: docs/windows.md, Docker Desktop through winget. |
| `vscode` | dev_desktop | procedure | — | `visual-studio-code` | `Microsoft.VisualStudioCode` | — | apt: Microsoft's repo by procedure |
| `geany` | dev_desktop | `geany` | — | `geany` | `Geany.Geany` | — | Replaces Notepad++ (Windows-only): free, open source, and the same "lightweight quick-edit GUI editor" role on all three platforms. |
| `obs-studio` | dev_desktop | `obs-studio` | — | `obs` | `OBSProject.OBSStudio` | — |  |
| `qbittorrent` | dev_desktop | `qbittorrent` | — | `qbittorrent` | `qBittorrent.qBittorrent` | — |  |
| `sharex` | dev_desktop | — | — | — | `ShareX.ShareX` | — |  |
| `meld` | dev_desktop | `meld` | — | `meld` | — | — | Replaces WinMerge (Windows-only): Meld is already the Linux/macOS diff/merge tool here, so one tool everywhere. Windows installs it via winget (Meld.Meld) by procedure, not Chocolatey: the Chocolatey package lags (3.22.2 vs 3.24.0) and `winget upgrade --all` refuses to upgrade a Chocolatey-installed copy (different installer technology). |
| `wiztree` | dev_desktop | — | — | — | `AntibodySoftware.WizTree` | — |  |
| `termius` | dev_desktop | procedure | — | `termius` | `Termius.Termius` | — | Replaces FileZilla: one SSH/SFTP client on all three platforms. FileZilla's Homebrew cask was pulled outright (adware concerns). apt: vendor .deb download by procedure. |
| `telegram` | dev_desktop | `telegram-desktop` | — | `telegram` | `Telegram.TelegramDesktop` | — | apt: telegram-desktop where the release ships it; where it does not (Ubuntu 26.04), Telegram's official Linux build from its GitHub release, sha256-checked, into ~/.local/opt/Telegram by procedure (it updates itself). |
| `vlc` | dev_desktop | `vlc` | — | `vlc` | `VideoLAN.VLC` | — |  |
| `handy` | dev_desktop | procedure | — | `handy` | `cjpais.Handy` | — | Speech-to-text (handy.computer). Whisper/Parakeet model choice is GUI-only, nothing to pre-seed: for Spanish + English pick a Whisper model after install (Parakeet is English-only) - Large for accuracy, Turbo for speed. apt: GitHub release .deb by procedure. |
| `orca` | dev_desktop | procedure | — | `stablyai/orca/orca` | `StablyAI.Orca` | — | Agent IDE: parallel coding agents, one git worktree each (github.com/stablyai/orca). cask: Stably's own tap - Homebrew's `orca` cask is Plotly's unrelated chart exporter. apt: GitHub release .deb (orca-ide, amd64/arm64), sha256-checked, by procedure; Orca updates it itself (it shows a sudo apt line to confirm). Windows: per-user installer, so no --scope machine; dot upgrade holds it while Orca runs (its installer closes Orca and every terminal in it). |
| `google-chrome` | dev_desktop | procedure | — | `google-chrome` | — | — | apt: Google's .deb download by procedure. Windows: winget (Google.Chrome - installs the same enterprise MSI Google publishes), not Chocolatey, by procedure (a lingering Chocolatey copy is removed first - see the install script's Google Chrome block). |
| `ghostty` | dev_desktop | procedure | — | `ghostty` | — | — | apt: universe on Ubuntu 26.04+, warns elsewhere - by procedure. Windows: Windows Terminal instead |
| `flameshot` | dev_desktop | `flameshot` | — | `flameshot` | — | — |  |
| `rectangle` | dev_desktop | — | — | `rectangle` | — | — |  |
| `raycast` | dev_desktop | — | — | `raycast` | — | — |  |
| `codexbar` | dev_desktop | — | — | `codexbar` | — | — | Windows: Win-CodexBar via winget by procedure |
| `screenrec` | dev_desktop | procedure | — | procedure | — | procedure | Screen capture recorder; no package-manager name on any platform by design. apt: vendor repo + signing key, then apt install, by procedure - the .deb hard-depends on the removed libgdk-pixbuf2.0-0 on Ubuntu 24.04+, so the source is rolled back on failure. cask: none - the vendor .dmg by procedure. choco: none - the vendor .exe by procedure. winget: checked 2026-10 - no package for this app, only unrelated screen-recording tools under similar names. |
| `tailscale` | remote_access | procedure | — | `tailscale-app` | `Tailscale.Tailscale` | — | apt: Tailscale's repo by procedure. |
| `cloudflared` | remote_access | procedure | `cloudflared` | — | `Cloudflare.cloudflared` | — | apt: Cloudflare's repo by procedure |
| `cf` | remote_access | — | — | — | — | — | Cloudflare's CLI for the public API and Workers (#531): npm global on every OS (installs `cf` and `cloudflare`; needs Node 22.19+), so no manager column names it. npm_major holds it on the 1.x line, the one Cloudflare publishes - older `cf` releases on npm were an unrelated package: dot up installs cf@1, dot upgrade moves it to the newest 1.x and says when a later major is out. Not `cf self-update`, which would leave the pin. Sign-in (`cf auth login`) is manual. |
| `act` | agent_toolkit | procedure | procedure | — | `nektos.act` | — | brew/apt: installed by procedure in the agent_toolkit block |
| `antigravity-cli` | antigravity_cli | — | — | — | — | `antigravity-cli` |  |
| `claude-desktop` | claude_desktop | — | — | — | `Anthropic.Claude` | — |  |
| `antigravity-desktop` | antigravity_desktop | — | — | — | `Google.Antigravity` | — |  |
| `opencode-desktop` | opencode_desktop | — | — | — | `Anomaly.OpenCode.Desktop` | — | winget's SST.OpenCodeDesktop is gone (2026-11-14): upstream republished it as Anomaly.OpenCode.Desktop, a 2.x app |
| `opencode-cli` | opencode_cli | — | — | — | — | `opencode` | Windows only here: the Unix installers use OpenCode's own install script. The 1.x line (opencodeMajor 1, dotfiles#395): winget's 1.x SST.opencode is gone (2026-11-14) and Anomaly.OpenCode is 2.x only, so 1.x is Chocolatey's |
| `opencode-cli-2` | opencode_cli | — | — | — | `Anomaly.OpenCode` | — | Windows only here. The 2.x line (opencodeMajor 2, dotfiles#395). No choco_was: migrate-to-winget must never move a 1.x install to the 2.x package |
<!-- tool-parity:packages-end -->

A few rows the catalog deliberately does not carry, kept by hand:

| Tool | Linux (Mint/Ubuntu) | macOS | Windows (Host) | WSL (Ubuntu) | Devcontainer | Parity Status |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Shell** | `zsh` | `zsh` | `pwsh` (PowerShell 7) | `zsh` (Default) | `zsh` | ✅ Consistent Shell Experience |
| **Tab completion** | `fzf-tab` (zsh plugin) | `fzf-tab` (zsh plugin) | ❌ (PowerShell, no zsh) | `fzf-tab` (zsh plugin) | ❌ | Not gated by a package toggle - installed the same way as the other OMZ custom plugins (`.chezmoiexternal.toml`), zsh platforms only |

## Desktop Applications

| App | Linux (Host) | macOS | Windows (Host) | WSL | Devcontainer | Notes |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Editor** | VS Code | VS Code | VS Code | `code` (Remote) | ❌ | WSL uses `code` CLI to open Host VS Code |
| **Terminal** | Ghostty (`apt install ghostty` where the release has it - Ubuntu 26.04+; otherwise warns) | Ghostty (`brew install --cask ghostty`) | Windows Terminal (ships with Windows 11; config only) | runs in Windows Terminal | ❌ | `dev_desktop` group. Same look, keys and clipboard on all 3 (see [Terminal Experience](terminal.md)). Installing Ghostty doesn't make it the default terminal. |
| **Browser** | Chrome | Chrome | Chrome | ❌ | ❌ | Browsers run on Host |
| **Container** | Docker Desktop | Docker Desktop | Docker Desktop | Docker (CLI) | ❌ | WSL connects to Docker Desktop Engine - requires WSL Integration enabled on the Windows side first. The WSL installer checks this before installing anything else and prompts whether to continue if it's off (default no); the Windows installer also reports it, naming only the distros where Docker Desktop's integration is still off. Linux host: installer adds the user to the **`kvm`** group (Desktop's VM backend), not `docker` - requires a logout/login to take effect |
| **AI Chat (Claude)** | ❌ (no official build - installer info-skips) | `brew install --cask claude` | `choco install claude` | ❌ | ❌ | `claude_desktop` group, host only. Claude *Code* (the CLI) is a separate `claude_cli` group - different software, different gate |
| **AI Chat (ChatGPT)** | ❌ (no official build - installer info-skips) | `brew install --cask chatgpt` | `winget install --id 9PLM9XGG6VKS --source msstore` | ❌ | ❌ | `chatgpt_desktop` group, host only. Windows installs ChatGPT Work/Codex. The Codex CLI is separate (`chatgpt_cli`) |
| **AI Usage Monitor (CodexBar)** | manual Linux opt-in | `brew install --cask codexbar` | `winget install --id Finesssee.Win-CodexBar --exact --source winget` | ❌ | ❌ | `dev_desktop` group. macOS uses upstream CodexBar; Windows uses native Win-CodexBar. Linux needs matched upstream desktop/CLI archives plus Qt/glibc dependencies, so remains manual. |
| **AI IDE (Antigravity 2.0)** | tar.gz (pinned hub-channel URL) | dmg (pinned hub-channel URL) | `choco install antigravity` | ❌ | ❌ | `antigravity_desktop` group, host only - distinct from the `agy` CLI (`antigravity_cli`). Pins live in `run_onchange_install_packages.sh.tmpl`; `scripts/update-versions.sh` re-checks them (Windows floats via choco) |
| **AI IDE (OpenCode Desktop)** | `.deb` (GitHub release, amd64) | `brew install --cask opencode-desktop` | `choco install opencode-desktop` | ❌ | ❌ | `opencode_desktop` group, host only - distinct from the OpenCode CLI (`opencode_cli`). Linux curls the latest `opencode-desktop-linux-amd64.deb` from the anomalyco/opencode releases (idempotence guard on the installed package/binary); all three platforms float on their package channel - no pin |
| **ScreenRec** | `.deb` / Apt | `.dmg` | `.exe` | ❌ | ❌ | Host Only. The old Antigravity IDE row that used to sit here went with the IDE itself (2026-09-11); the 2.0 hub app has its own row above |
| **Screenshot** | Flameshot | Flameshot | ShareX | ❌ | ❌ | Platform equivalents |
| **Diff/Merge** | Meld | Meld | Meld | ❌ | ❌ | Standardized on one tool across all 3 platforms; WinMerge (Windows-only) dropped in favor of Meld, installed via winget (Meld.Meld) on Windows |
| **SFTP Client** | Termius | Termius | Termius | ❌ | ❌ | Standardized on one tool across all 3 platforms; replaced FileZilla after its Homebrew cask was pulled entirely on macOS (adware concerns) |
| **Media** | VLC | VLC | VLC | ❌ | ❌ | |
| **Streaming** | OBS Studio | OBS Studio | OBS Studio | ❌ | ❌ | |
| **Torrent** | qBittorrent | qBittorrent | qBittorrent | ❌ | ❌ | |
| **PDF** | Ghostscript | Ghostscript | Ghostscript | ❌ | ❌ | |
| **Speech-to-Text** | Handy | Handy | Handy | ❌ | ❌ | [handy.computer](https://handy.computer) - offline Whisper/Parakeet dictation. Model choice (best for Spanish+English: Whisper Large or Turbo) is GUI-only, no scriptable pre-selection |

## Remote Access

| Tool | Linux (Host) | macOS | Windows (Host) | WSL | Devcontainer | Notes |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Mesh VPN** | Tailscale | Tailscale (`tailscale-app` cask, GUI) | Tailscale | *(via Host)* | ❌ | `remote_access` group. **Never installed inside WSL**: WSL uses the Windows host's tailnet connection. Login is manual; no authkey is stored in this shared template. |
| **Application Tunnel** | cloudflared | cloudflared | cloudflared | cloudflared | ❌ | `remote_access` group. Tunnel login and service activation are manual. |
| **SSH Server Prerequisite** | `openssh-server` | Remote Login built in | Windows OpenSSH Server capability | `openssh-server` | ❌ | `remote_access_server` installs prerequisites only. It deliberately does not create a reachable SSH service: activation, firewall, keys, and access configuration remain manual. |

> **Post-Install:** Launch Docker Desktop once from your applications menu (Start menu on Windows) to accept the EULA and start the engine, then confirm it works with `docker ps`. On a Linux host the installer also adds you to the `kvm` group for Desktop's VM backend — that needs a logout/login. The Windows installer prints its post-install notes (Docker EULA, WSL Integration per distro, Tailscale sign-in, sshd) only while each is still true on that machine: nothing is printed when Docker answers, integration is on for every distro, Tailscale is connected and sshd runs. See [remote-access.md](remote-access.md).

## Docker and VS Code on Linux and macOS

A Docker upgrade restarts Docker and stops every running container, and a VS Code window attached to a
dev container loses it. The Windows `dot upgrade` therefore offers to close VS Code and stop Docker
Desktop before a pending Docker Desktop upgrade (see [windows.md](windows.md)); the shell
`dot upgrade` does the same on native Linux and macOS (`scripts/lib/docker-vscode.sh`, called from
`scripts/dotupgrade.sh`). The rule is identical: only when an upgrade is **pending** and Docker is
**running**; never without a `y` (and never with `DOTUPGRADE_NO_PROMPT=1` or without a terminal); VS
Code is closed first, then Docker; neither is reopened; a VS Code that hosts the terminal running
`dot upgrade` is never closed.

| | Linux | macOS |
|---|---|---|
| "Pending" | `apt-get -s upgrade` lists a Docker package (`docker-ce`, `docker-ce-cli`, `containerd.io`, `docker-desktop`, the compose/buildx plugins), checked between `apt-get update` and `upgrade` | the `docker` cask is outdated (`brew outdated --cask --greedy`; it auto-updates itself, so a plain `brew upgrade` skips it) |
| "Running" | Docker Desktop (`/opt/docker-desktop/`) or a native `dockerd` | Docker Desktop (`/Applications/Docker.app`) |
| Close VS Code | `TERM`, then `KILL` after 20 s | a normal quit through `osascript`, then `KILL` after 20 s |
| Stop Docker | `docker desktop stop`, then `systemctl --user stop docker-desktop`, then the processes; a native engine alone is not stopped (its package upgrade restarts it) | `docker desktop stop`, then `osascript` quit, then the processes |
| If you decline | those Docker packages are held for this run (`apt-mark hold`, released at exit; a hold you already had is never touched) | the cask is not upgraded this run |
| If Docker is not running | the upgrade just proceeds | the cask is upgraded explicitly (`brew upgrade --cask --greedy docker`) |

WSL runs none of this: Docker Desktop and VS Code live on Windows there, nothing in the WSL
`dot upgrade` upgrades either, and the Windows run closes VS Code (including windows connected to WSL).
`tests/dotupgrade_docker_vscode_unix_contract.sh` runs the logic against real throwaway processes and
fake `docker` / `osascript` / `brew` / `apt-get` / `apt-mark` binaries (Linux only: CI and WSL);
it has not been run on a real Mac or a native Linux desktop.

## Network-step timeouts

Every unbounded network fetch in the install scripts (large `.deb`/`.dmg`/
`.msi`/tarball downloads, `curl | sh` installers, `npx` (Playwright, the
`skills` CLI), git clones) is wrapped in a wall-clock guard so one stalled
transfer can't freeze an otherwise-unattended 20-minute run - confirmed
live: Ollama's ~1.5 GB bundle stalled mid-download for 15+ min with nothing
able to proceed until it was killed by hand.

| Script | Mechanism |
| :--- | :--- |
| `run_onchange_install_packages.sh.tmpl`, `install.sh` | `net_timeout <secs> <cmd>` / `_net` helper - wraps coreutils `timeout` (always on Linux) or `gtimeout` (macOS: `coreutils` is first in the brew core list, so it's present before the download-heavy steps; resolved per-call so a mid-run install is picked up). Runs unguarded if neither exists (e.g. Homebrew's own bootstrap, which runs first). Small key/API fetches use `curl --max-time` instead. |
| `run_onchange_install_packages.ps1.tmpl`, `install.ps1` | `Invoke-WithTimeout -Seconds <n> { … }` (job + `Wait-Job -Timeout`) for `irm \| iex` installers, `npx`, and **every `choco install`** (600s cap, live-streamed output, env-var handoff - one bad installer with no cap and `\| Out-Null` once sat invisible for 22 minutes and ate a whole CI job); `-TimeoutSec` on `Invoke-WebRequest`/`Invoke-RestMethod`; `Start-Process -PassThru` + `.WaitForExit(ms)` for silent installers; `--fetch-timeout`/`--fetch-retries` on `npm install -g`. |

On timeout the step is killed and the run continues (`\|\| warn` / a warning
line) - the tool is just left uninstalled or half-installed and can be
re-run by hand. Ollama additionally `rm`s its binary on failure so a
partial extract isn't mistaken for a finished install on the next pass.
`apt` / `brew` are left alone - they carry their own network
timeouts.

A missing winget package is installed one id at a time, so one dropped link
costs exactly one package (Go, on a fresh Windows install: `0x80072EE7` in under
a second, the neighbours fine). `Invoke-DotWingetInstall`
(`scripts/lib/ps-winget-retry.ps1`) retries that id once, 15 s later, when
winget's exit code is a WinINet network error. Anything still missing is named
after `Package installation complete!` with the command that reruns the
installer, because the next `dot up` does not rerun it and `dot upgrade` only
upgrades what is installed. `apt` and `brew` install a group in one call and
have no per-package loop to retry.

## SSH agent & key loading

Every declared account's **auth key and signing key** (`id_<account>` +
`id_<account>_sign`) is loaded into the SSH agent - loading only the auth key
and missing the signing key is the classic mistake, so the verification is
`ssh-add -l` must show the `*_sign` keys too. Scope is the accounts declared
in `chezmoi.toml`, not a blind glob of `~/.ssh`; keys a user loads themselves
are never touched, and are never flushed.

| | Linux / WSL | macOS | Windows |
| :--- | :--- | :--- | :--- |
| **`~/.ssh/config`** | `AddKeysToAgent yes` | `AddKeysToAgent yes` + `UseKeychain yes` | `AddKeysToAgent yes` |
| **Agent** | OMZ `ssh-agent` plugin (per-user process) | same | `ssh-agent` **service** (`Automatic` + `Running`), set by the identity generator |
| **Key list** | `run_onchange_generate_identities.sh.tmpl` writes `~/.ssh/agent-identities.zsh` (a `zstyle :omz:plugins:ssh-agent identities …` line); `~/.zshrc` sources it *before* oh-my-zsh, the plugin does the `ssh-add` | same as Linux, plus `zstyle … ssh-add-args --apple-use-keychain` | `run_onchange_generate_identities.ps1.tmpl` `ssh-add`s them directly + writes `~/.ssh/agent-identities.ps1`; both PowerShell profiles do an idempotent startup top-up |
| **Passphrase persistence** | agent lifetime only (re-enter on logout) | login keychain (survives reboot) | service persists keys DPAPI-encrypted in `HKCU\…\OpenSSH\Agent\Keys`, reloads on boot |
| **Removing a key** | `ssh-add -d` / ends with the agent | `ssh-add -d` + remove from keychain | `ssh-add -d` **required** - see [testing.md](testing.md), de-declaring the account does not evict it |

`commit.gpgsign` is unaffected by any of this - signing key *selection* is
per-account gitconfig, and whether a commit is signed is the existing
`commit.gpgsign` / explicit `-S`, not agent contents.

## Windows vs. WSL Separation

**Windows (Host)**:
- Handles GUI applications (VS Code, Chrome).
- Manages hardware-proximal tools (Docker Desktop backend).
- Uses **Chocolatey** and **PowerShell** for package management - requires an
  elevated PowerShell (see "Privilege requirements" above); Chocolatey
  install failures with no elevation are silent-per-package, not a single
  loud error, which is why they're easy to miss until checking real state.

**WSL (Ubuntu)**:
- Acts as the primary development environment.
- Shares the Linux toolset (apt, native binaries).
- Inherits `zsh`, `starship`, and CLI tools from the Linux configuration.
- **Does not** install GUI apps by default (relies on Host).

## Devcontainers

- **Every** package category defaults to `false` in a devcontainer, Core
  included - see [devcontainer.md](devcontainer.md) for the full explanation.
  `run_onchange_install_packages.*` effectively does not run there by default.
- AI tools (Claude, Codex, etc.) should be installed via [devcontainer features](../docs/devcontainer.md) instead.
- Fonts must be installed on the **host machine** — VS Code uses host fonts.
