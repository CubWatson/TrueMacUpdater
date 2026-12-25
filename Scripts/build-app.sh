#!/bin/bash
# Builds dist/TrueMacUpdater.app. Needs only the Xcode Command Line Tools (no Xcode).
#
#   Scripts/build-app.sh            build dist/TrueMacUpdater.app
#   Scripts/build-app.sh --install  also copy it to /Applications and link the `tmu` command
#
# To package a release (archive, signature, Homebrew cask), run Scripts/make-release.sh instead.
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$PWD"
APP="$ROOT/dist/TrueMacUpdater.app"

echo "==> Compiling (release)"
swift build -c release --product TMUApp
swift build -c release --product tmu
BIN="$(swift build -c release --show-bin-path)"

echo "==> Assembling TrueMacUpdater.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/TMUApp" "$APP/Contents/MacOS/TrueMacUpdater"
cp "$BIN/tmu" "$APP/Contents/Resources/tmu"
# The compiler leaves notes for debuggers that name every file by its full path on the Mac that built
# it, home folder included. Nothing in the app reads them, and releases are public.
strip -S "$APP/Contents/MacOS/TrueMacUpdater" "$APP/Contents/Resources/tmu"
if grep -qF "$HOME" "$APP/Contents/MacOS/TrueMacUpdater" "$APP/Contents/Resources/tmu"; then
    echo "The built app still contains the path of your home folder. Stopping." >&2
    exit 1
fi
cp "$ROOT/Scripts/Info.plist" "$APP/Contents/Info.plist"
# The version lives in one place: Engine.version.
VERSION="$(sed -n 's/.*static let version = "\(.*\)".*/\1/p' "$ROOT/Sources/TMUCore/Engine.swift")"
[[ -n "$VERSION" ]] || { echo "Could not read the version from Engine.swift" >&2; exit 1; }
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"

echo "==> Drawing icon"
ICONSET="$(mktemp -d)/AppIcon.iconset"
swift "$ROOT/Scripts/make-icon.swift" "$ICONSET" >/dev/null
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$(dirname "$ICONSET")"

echo "==> Signing (ad hoc, for this Mac)"
codesign --force --sign - "$APP/Contents/Resources/tmu"
codesign --force --sign - "$APP"

echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
    echo "==> Installing to /Applications"
    if pgrep -x TrueMacUpdater >/dev/null; then
        echo "TrueMacUpdater is running. Quit it and run this again." >&2
        exit 1
    fi
    rm -rf "/Applications/TrueMacUpdater.app"
    ditto "$APP" "/Applications/TrueMacUpdater.app"

    # Put the command-line tool on the PATH, next to Homebrew's own commands when possible.
    for dir in "$(brew --prefix 2>/dev/null || true)/bin" "/usr/local/bin"; do
        if [[ -d "$dir" && -w "$dir" ]]; then
            ln -sf "/Applications/TrueMacUpdater.app/Contents/Resources/tmu" "$dir/tmu"
            echo "Linked $dir/tmu"
            break
        fi
    done
    echo "Installed. Open TrueMacUpdater from Launchpad or Spotlight, or run: tmu"
fi
