#!/bin/bash
# Installs or updates TrueMacUpdater from its latest GitHub release.
#
#   curl -fsSL https://raw.githubusercontent.com/CubWatson/TrueMacUpdater/main/install.sh | bash
#
# What it does, in order:
#   1. checks this Mac can run TrueMacUpdater (Apple silicon, macOS 14 or later);
#   2. downloads the latest release from GitHub;
#   3. checks the app inside is intact and really is TrueMacUpdater;
#   4. copies it into /Applications (or ~/Applications if that isn't writable);
#   5. links the `tmu` command next to Homebrew's commands, and opens the app.
#
# Why a script: the app is not notarized by Apple, and macOS refuses to open an un-notarized app
# that a web browser downloaded. Files downloaded by `curl` are not marked that way, so an app
# installed by this script opens normally. Nothing here needs your password.
#
# Environment overrides, for testing: TMU_INSTALL_DIR (where to put the app), TMU_VERSION
# (install a specific version instead of the latest), TMU_NO_OPEN=1 (don't open it afterwards).

# Everything runs inside main(), so a download of this script that is cut off half-way cannot
# run half a script.
main() {
    set -euo pipefail

    local repo="CubWatson/TrueMacUpdater"
    local bundle_id="io.github.cubwatson.TrueMacUpdater"

    if [[ -t 1 ]]; then
        local bold=$'\033[1m' dim=$'\033[2m' green=$'\033[32m' red=$'\033[31m' reset=$'\033[0m'
    else
        local bold="" dim="" green="" red="" reset=""
    fi
    step() { printf '%s==>%s %s\n' "$bold" "$reset" "$1"; }
    fail() { printf '%sError:%s %s\n' "$red" "$reset" "$1" >&2; exit 1; }

    # 1. Can this Mac run it?
    [[ "$(uname -s)" == "Darwin" ]] || fail "TrueMacUpdater is for macOS."
    # `uname -m` reports x86_64 inside Rosetta even on Apple silicon, so ask the hardware.
    [[ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" == "1" ]] \
        || fail "TrueMacUpdater needs a Mac with Apple silicon (M1 or later)."
    local macos_major
    macos_major="$(sw_vers -productVersion | cut -d. -f1)"
    (( macos_major >= 14 )) || fail "TrueMacUpdater needs macOS 14 or later (you have $(sw_vers -productVersion))."

    # 2. Which version, and where is it?
    local version="${TMU_VERSION:-}"
    if [[ -z "$version" ]]; then
        step "Finding the latest release"
        # GitHub redirects /releases/latest to /releases/tag/v<version>.
        local latest
        latest="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/$repo/releases/latest")" \
            || fail "Couldn't reach GitHub. Check your internet connection and try again."
        version="${latest##*/v}"
    fi
    [[ "$version" =~ ^[0-9]+(\.[0-9]+)*$ ]] || fail "Couldn't work out the latest version (got \"$version\")."

    local work
    work="$(mktemp -d -t truemacupdater-install)"
    # Always tidy up, however the script ends.
    trap 'rm -rf "'"$work"'"' EXIT

    step "Downloading TrueMacUpdater $version"
    curl -fL --progress-bar -o "$work/TrueMacUpdater.zip" \
        "https://github.com/$repo/releases/download/v$version/TrueMacUpdater-$version.zip" \
        || fail "The download failed. Check your internet connection and try again."

    # 3. Is it intact, and is it really TrueMacUpdater?
    step "Checking the download"
    mkdir -p "$work/unpacked"
    ditto -x -k "$work/TrueMacUpdater.zip" "$work/unpacked" \
        || fail "The download couldn't be unpacked."
    local source_app="$work/unpacked/TrueMacUpdater.app"
    [[ -d "$source_app" ]] || fail "The download doesn't contain TrueMacUpdater."
    local found_id
    found_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$source_app/Contents/Info.plist" 2>/dev/null || true)"
    [[ "$found_id" == "$bundle_id" ]] || fail "The downloaded app isn't TrueMacUpdater."
    codesign --verify --deep --strict "$source_app" >/dev/null 2>&1 \
        || fail "The downloaded app is damaged (its code signature is not intact)."

    # 4. Where does it go?
    local dest_dir="${TMU_INSTALL_DIR:-/Applications}"
    if [[ -z "${TMU_INSTALL_DIR:-}" && ! -w "/Applications" ]]; then
        dest_dir="$HOME/Applications"
        printf '%s    /Applications isn'"'"'t writable for your account, so installing to %s instead.%s\n' "$dim" "$dest_dir" "$reset"
    fi
    mkdir -p "$dest_dir"
    local dest="$dest_dir/TrueMacUpdater.app"

    # A running copy is asked to quit normally, and reopened at the end. The "is running" guard
    # matters: telling an app that isn't running to quit makes macOS launch it first, and a copy
    # macOS has blocked would just show its warning again.
    local was_running=0
    if [[ -z "${TMU_INSTALL_DIR:-}" ]] && pgrep -x TrueMacUpdater >/dev/null 2>&1; then
        step "Quitting TrueMacUpdater"
        osascript -e "if application id \"$bundle_id\" is running then tell application id \"$bundle_id\" to quit" \
            >/dev/null 2>&1 || true
        local waited=0
        while pgrep -x TrueMacUpdater >/dev/null 2>&1; do
            sleep 1
            waited=$((waited + 1))
            (( waited < 30 )) || fail "TrueMacUpdater is still open, probably mid-update. Quit it and run this again."
        done
        was_running=1
    fi

    step "Installing to $dest_dir"
    # Copy beside the destination first, then swap, so a failure never leaves a half-copied app.
    local staged="$dest_dir/.TrueMacUpdater.app.installing"
    rm -rf "$staged"
    ditto "$source_app" "$staged" || fail "Couldn't copy the app into $dest_dir."
    rm -rf "$dest"
    mv "$staged" "$dest"
    # The copy isn't flagged as downloaded, but make certain.
    xattr -dr com.apple.quarantine "$dest" 2>/dev/null || true

    # 5. The command-line tool, next to Homebrew's own commands.
    local linked=""
    if command -v brew >/dev/null 2>&1; then
        local bin
        bin="$(brew --prefix)/bin"
        if [[ -z "${TMU_INSTALL_DIR:-}" && -d "$bin" && -w "$bin" ]]; then
            ln -sf "$dest/Contents/Resources/tmu" "$bin/tmu"
            linked="$bin/tmu"
        fi
    fi

    printf '\n%s✓ TrueMacUpdater %s is installed.%s\n' "$green" "$version" "$reset"
    [[ -n "$linked" ]] && printf '  The %stmu%s command is ready in Terminal.\n' "$bold" "$reset"
    if ! command -v brew >/dev/null 2>&1; then
        printf '\n  Homebrew is not installed. TrueMacUpdater updates your apps without it; Homebrew is only\n'
        printf '  needed for Homebrew packages and for apps that install from a .pkg installer.\n'
        printf '  To use the command-line tool, run: %s%s/Contents/Resources/tmu%s\n' "$bold" "$dest" "$reset"
    fi
    if ! command -v mas >/dev/null 2>&1 && command -v brew >/dev/null 2>&1; then
        printf '\n  App Store apps are checked either way. To have their updates installed for you\n'
        printf '  (instead of opened in the App Store), run: %sbrew install mas%s\n' "$bold" "$reset"
    fi
    printf '  Future updates install from inside the app: click the version number in its corner.\n'

    if [[ "${TMU_NO_OPEN:-0}" != "1" ]]; then
        open "$dest"
    elif (( was_running )); then
        open "$dest"
    fi
}

main "$@"
