#!/bin/bash
# Builds everything a release needs, from the current source:
#
#   dist/TrueMacUpdater-<version>.zip       the app, as downloaded by Homebrew and the in-app updater
#   dist/TrueMacUpdater-<version>.zip.sig   its signature, which installed copies check before updating
#   Casks/truemacupdater.rb                 updated to this version and this archive's checksum
#
# The version comes from Engine.version. Run this, commit the cask, tag v<version>, push, and
# publish a GitHub release with the two files in dist/ attached.
#
# Needs the release signing key (see Scripts/release-signing.swift). It is never read by anything
# but that script, and is not in the repository.
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$PWD"
APP="$ROOT/dist/TrueMacUpdater.app"
CASK="$ROOT/Casks/truemacupdater.rb"
KEY="$HOME/.config/truemacupdater/release-signing.key"

[[ -f "$KEY" ]] || {
    echo "No release signing key at $KEY." >&2
    echo "Without it, installed copies could not update to this release. Stopping." >&2
    exit 1
}

"$ROOT/Scripts/build-app.sh"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
ARCHIVE="$ROOT/dist/TrueMacUpdater-$VERSION.zip"

echo "==> Archiving"
rm -f "$ARCHIVE" "$ARCHIVE.sig"
# --keepParent puts TrueMacUpdater.app at the top of the archive; ditto preserves the code signature.
ditto -c -k --keepParent "$APP" "$ARCHIVE"

echo "==> Checking the archive unpacks to an intact app"
CHECK="$(mktemp -d)"
trap 'rm -rf "$CHECK"' EXIT
ditto -x -k "$ARCHIVE" "$CHECK"
codesign --verify --deep --strict "$CHECK/TrueMacUpdater.app"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$CHECK/TrueMacUpdater.app/Contents/Info.plist")" == "$VERSION" ]]

echo "==> Signing for self-update"
swift "$ROOT/Scripts/release-signing.swift" sign "$ARCHIVE" >/dev/null
[[ -s "$ARCHIVE.sig" ]]

echo "==> Updating the Homebrew cask"
SHA="$(shasum -a 256 "$ARCHIVE" | cut -d' ' -f1)"
sed -i '' -E "s/^  version \".*\"$/  version \"$VERSION\"/; s/^  sha256 \".*\"$/  sha256 \"$SHA\"/" "$CASK"
grep -qx "  version \"$VERSION\"" "$CASK"
grep -qx "  sha256 \"$SHA\"" "$CASK"

cat <<DONE

Built TrueMacUpdater $VERSION
  $ARCHIVE
  $ARCHIVE.sig
  $CASK  (version $VERSION, sha256 $SHA)

Next: commit the cask, tag v$VERSION, push both, and publish a GitHub release with the two
files above attached. Rebuilding changes the archive, so always publish files from one run.
DONE
