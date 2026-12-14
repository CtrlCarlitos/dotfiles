#!/usr/bin/env bash
set -euo pipefail

# Orca (stablyai/orca, dev_desktop) on Linux, EXECUTED.
#
# Orca has no apt repository: the .deb ships only as a GitHub release asset, with a sha256
# digest in the release JSON (the same shape install_telegram_linux reads). The rendered
# installer's install_orca_linux runs against stubs (dpkg, curl, a logging $SUDO) and a fixture
# release:
#   1. amd64 - the amd64 .deb is downloaded, sha256-checked and handed to apt;
#   2. arm64 - the arm64 .deb, not the amd64 one;
#   3. already installed (dpkg knows orca-ide) - no download;
#   4. the download does not match the published sha256 - apt is never called;
#   5. the release publishes no sha256 - refused before any download;
#   6. an architecture Orca does not build for - skipped before any download.
# The Android app's releases (android-v*) are prereleases, so releases/latest is always the
# desktop app; the asset match (orca-ide_*_<arch>.deb) would refuse an Android release anyway.

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$repo_root/tests/lib.sh"

command -v jq >/dev/null 2>&1 || skip 'jq not installed'
tool_dirs="$(dirname -- "$(command -v jq)")"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

render_to "$tmp/installer.sh" sh '{"dev_desktop": true}'
fn() { awk -v n="$1" 'index($0, n "() {") == 1 {on = 1} on {print} on && /^\}/ {exit}' "$tmp/installer.sh"; }
fn install_orca_linux >"$tmp/fns.sh"
grep -q 'install_orca_linux() {' "$tmp/fns.sh" || fail "install_orca_linux not found in the rendered installer"
grep -Eq '^[[:space:]]+install_orca_linux$' <<<"$(fn install_linux_desktop)" ||
    fail "install_linux_desktop does not call install_orca_linux"
pass

printf 'amd64 deb\n' >"$tmp/amd64.deb"
printf 'arm64 deb\n' >"$tmp/arm64.deb"
amd_sum="$(sha256sum "$tmp/amd64.deb" | cut -d' ' -f1)"
arm_sum="$(sha256sum "$tmp/arm64.deb" | cut -d' ' -f1)"
release() { # $1 = amd64 digest, $2 = arm64 digest ("" = none)
    jq -n --arg a "$1" --arg r "$2" '
        def d($x): if $x == "" then null else $x end;
        {tag_name: "v9.9.9", assets: [
        {name: "orca-ide-9.9.9.x86_64.rpm", browser_download_url: "https://example.invalid/orca.rpm", digest: "sha256:00"},
        {name: "orca-ide_9.9.9_amd64.deb", browser_download_url: "https://example.invalid/orca-amd64.deb", digest: d($a)},
        {name: "orca-ide_9.9.9_arm64.deb", browser_download_url: "https://example.invalid/orca-arm64.deb", digest: d($r)},
        {name: "orca-linux.AppImage", browser_download_url: "https://example.invalid/orca.AppImage", digest: "sha256:00"}]}' >"$tmp/release.json"
}

mkdir -p "$tmp/bin"
cat >"$tmp/bin/curl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"${CURL_LOG:?}"
out=""; url=""
while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift 2 ;; -*) shift ;; *) url="$1"; shift ;; esac; done
case "$url" in
    *api.invalid*) cat "${RELEASE_JSON:?}" ;;
    *orca-amd64.deb) cp "${AMD_DEB:?}" "$out" ;;
    *orca-arm64.deb) cp "${ARM_DEB:?}" "$out" ;;
    *) exit 22 ;;
esac
EOF
cat >"$tmp/bin/dpkg" <<'EOF'
#!/bin/sh
case "$1" in
    --print-architecture) printf '%s\n' "${ARCH:?}" ;;
    -s) [ "${INSTALLED:-}" = 1 ] ;;
    *) exit 2 ;;
esac
EOF
chmod +x "$tmp/bin/curl" "$tmp/bin/dpkg"
{
    printf '%s\n' 'set -euo pipefail'
    printf '%s\n' 'info() { printf "info: %s\n" "$1"; }' 'warn() { printf "warn: %s\n" "$1"; }' 'success() { printf "ok: %s\n" "$1"; }'
    # The stub records the .deb's content, since the function removes the file afterwards.
    printf '%s\n' 'stub_sudo() { printf "%s\n" "$*" >>"$SUDO_LOG"; [ -f "${!#}" ] && cat "${!#}" >>"$SUDO_LOG"; return 0; }' 'SUDO=stub_sudo'
    printf '%s\n' 'net_timeout() { shift; "$@"; }'
    cat "$tmp/fns.sh"
    printf '%s\n' 'install_orca_linux'
} >"$tmp/harness.sh"

run() { # $1 = dpkg architecture; env: INSTALLED, AMD_DEB
    : >"$tmp/sudo.log"; : >"$tmp/curl.log"; rm -rf "$tmp/work"; mkdir -p "$tmp/work"
    WORK="$tmp/work" ARCH="$1" INSTALLED="${INSTALLED:-}" AMD_DEB="${AMD_DEB:-$tmp/amd64.deb}" ARM_DEB="$tmp/arm64.deb" \
        RELEASE_JSON="$tmp/release.json" ORCA_RELEASE_API="https://api.invalid/latest" \
        SUDO_LOG="$tmp/sudo.log" CURL_LOG="$tmp/curl.log" \
        PATH="$tmp/bin:/usr/bin:/bin:$tool_dirs" bash "$tmp/harness.sh" 2>&1
}

# 1. amd64: verified, then installed through apt.
release "sha256:$amd_sum" "sha256:$arm_sum"
out="$(run amd64)"
grep -q '^apt install -y .*orca-ide\.deb$' "$tmp/sudo.log" && grep -qx 'amd64 deb' "$tmp/sudo.log" && pass ||
    fail "amd64: the amd64 .deb must go to apt (sudo: $(tr '\n' ';' <"$tmp/sudo.log"); out: $out)"
[ -z "$(ls -A "$tmp/work")" ] && pass || fail "amd64: the download must be cleaned up ($(ls -A "$tmp/work"))"

# 2. arm64: the arm64 asset.
out="$(run arm64)"
grep -qx 'arm64 deb' "$tmp/sudo.log" && pass || fail "arm64: the arm64 .deb must go to apt (sudo: $(tr '\n' ';' <"$tmp/sudo.log"); out: $out)"
grep -q 'orca-amd64' "$tmp/curl.log" && fail "arm64: the amd64 .deb must not be downloaded" || pass

# 3. Already installed: no download.
out="$(INSTALLED=1 run amd64)"
[ -s "$tmp/curl.log" ] && fail "installed: no download may run (curl: $(cat "$tmp/curl.log"))" || pass
case "$out" in *'already installed'*) pass ;; *) fail "installed: must say so (got: $out)" ;; esac

# 4. Bad sha256: apt never sees it.
release "sha256:$(printf '%064d' 0)" "sha256:$arm_sum"
out="$(run amd64)"
[ -s "$tmp/sudo.log" ] && fail "bad sha256: nothing may reach apt (sudo: $(tr '\n' ';' <"$tmp/sudo.log"))" || pass
case "$out" in *'does not match its published sha256'*) pass ;; *) fail "bad sha256: must warn (got: $out)" ;; esac

# 5. No sha256 published: refused before downloading.
release "" "sha256:$arm_sum"
out="$(run amd64)"
grep -q 'orca-amd64' "$tmp/curl.log" && fail "no sha256: the asset must not be downloaded" || pass
case "$out" in *'no amd64 .deb with a sha256'*) pass ;; *) fail "no sha256: must warn (got: $out)" ;; esac

# 6. An architecture Orca does not build: no release lookup at all.
release "sha256:$amd_sum" "sha256:$arm_sum"
out="$(run armhf)"
[ -s "$tmp/curl.log" ] && fail "armhf: nothing may be fetched (curl: $(cat "$tmp/curl.log"))" || pass
case "$out" in *'no Linux build for armhf'*) pass ;; *) fail "armhf: must say why it skipped (got: $out)" ;; esac

# 7. Orca updates its own .deb: its updater downloads the next one and shows a
#    `sudo apt install --reinstall` line to confirm. So `dot upgrade` on Linux says exactly that
#    when dpkg knows orca-ide, and does NOT list Orca under "no auto-upgrade ... re-run the
#    installer" (re-running the installer skips an installed Orca).
du_sh="$repo_root/scripts/dotupgrade.sh"
{
    awk '/^unmanaged_present\(\) \{/{f=1} f{print} f&&/^}$/{exit}' "$du_sh"
    awk '/^orca_update_note\(\) \{/{f=1} f{print} f&&/^}$/{exit}' "$du_sh"
} >"$tmp/notes.sh"
grep -q '^unmanaged_present() {' "$tmp/notes.sh" || fail "dotupgrade.sh: unmanaged_present() not found"
grep -q '^orca_update_note() {' "$tmp/notes.sh" || fail "dotupgrade.sh: orca_update_note() not found"
linux_branch="$(awk '/^case "\$\(uname -s\)" in/{f=1} f&&/^    Linux\)/{l=1} l{print} l&&/;;/{exit}' "$du_sh")"
grep -Eq '^[[:space:]]+orca_update_note$' <<<"$linux_branch" ||
    fail "dotupgrade.sh: the Linux branch must call orca_update_note"
mkdir -p "$tmp/ubin" "$tmp/uhome"
sed_bin="$(command -v sed)" && printf '#!/bin/sh\nexec "%s" "$@"\n' "$sed_bin" >"$tmp/ubin/sed" && chmod +x "$tmp/ubin/sed"
notes() { HOME="$tmp/uhome" PATH="$tmp/ubin" "$BASH" -c '. "$1"; unmanaged_present; echo "|"; orca_update_note' _ "$tmp/notes.sh" 2>/dev/null; }
printf '#!/bin/sh\n[ "$1" = -s ] && [ "$2" = orca-ide ]\n' >"$tmp/ubin/dpkg"; chmod +x "$tmp/ubin/dpkg"
out="$(notes)"
case "${out%%|*}" in *Orca*) fail "dot upgrade: Orca must not be listed as 'no auto-upgrade' (got: $out)" ;; *) pass ;; esac
case "${out#*|}" in *'Orca updates itself'*'run the sudo apt command it shows'*) pass ;; *) fail "dot upgrade: an installed Orca must get its own update line (got: $out)" ;; esac
printf '#!/bin/sh\nexit 1\n' >"$tmp/ubin/dpkg"
out="$(notes)"
[ "$(printf '%s' "${out#*|}" | tr -d '[:space:]')" = "" ] && pass || fail "dot upgrade: no Orca line when it is not installed (got: $out)"

# The installer's already-installed line says the same thing, not just "already installed".
out="$(INSTALLED=1 run amd64)"
grep -Fq 'Orca already installed - it updates itself' <<<"$out" && pass ||
    fail "installed: the installer must say Orca updates itself"

finish
