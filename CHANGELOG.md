# Changelog

Notable changes to TrueMacUpdater, newest first. Versions follow
[Semantic Versioning](https://semver.org).

## 1.2.2 (3 December 2026)

The first public release.

### Installing
- **Install with Homebrew**: `brew tap cubwatson/truemacupdater https://github.com/CubWatson/TrueMacUpdater`
  then `brew install --cask cubwatson/truemacupdater/truemacupdater`. This installs the app and the
  `tmu` command, and the app opens without macOS's "could not verify" warning.
- **Or with one command**, `install.sh`, which needs no Homebrew cask.

### Update sources
- **macOS and Apple components**, through `softwareupdate`. Updates that need a restart open in
  System Settings rather than restarting the Mac.
- **Mac App Store apps**, through `mas`.
- **Apps installed by hand**, through the app's own Sparkle feed when it has one and Homebrew's
  cask catalog otherwise. Downloads are verified against the developer's signing key and the Apple
  Developer team of the installed copy before anything is replaced.
- **Homebrew formulae and casks.**
- **Global npm packages.**

### App
- One window listing every available update, grouped by source, with Update All and per-item
  Update buttons, live progress and a full activity log.
- An All Apps view showing every application found and where its updates come from, including
  the ones that cannot be tracked and why.
- Asks before quitting an open app; quits it normally, updates it and reopens it.
- Asks for the Mac password once per run, inside the app. It is used for that run only and never
  saved.
- Clears the "downloaded from the internet" flag on apps installed through Homebrew, once macOS's
  own Gatekeeper check accepts them, so updates don't trigger a prompt.
- Stop finishes the update in progress instead of interrupting it.
- Settings for open-app behaviour, name-only matches and ignored updates.

### Updating TrueMacUpdater itself
- When a newer release exists, the version number in the corner of the window becomes an
  **Update to TMU x.y.z** button. After you confirm, the app downloads the release, verifies it,
  installs it and reopens.
- Releases are signed. An update is installed only if its signature matches the key built into
  the app, the download really is the claimed, newer version of TrueMacUpdater, and its code
  signature is intact.

### Command line
- `tmu check`, `tmu update`, `tmu apps`, `tmu ignore`, `tmu unignore` and `tmu self-update`, with
  `--json` output for scripts.

### Known limitations
- Installing macOS system updates has not been exercised end to end. Checking for them is tested.
- No background or scheduled checks.
- The app is for Apple silicon and is not notarized by Apple, which is why it is installed with
  Homebrew or the install script rather than downloaded by hand.
