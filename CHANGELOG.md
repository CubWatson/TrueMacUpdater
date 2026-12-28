# Changelog

Notable changes to TrueMacUpdater, newest first. Versions follow
[Semantic Versioning](https://semver.org).

## 1.5.1 (28 December 2026)

### Fixed
- **An app that updates itself when it closes is no longer reported as failed.** TrueMacUpdater quits an
  open app to update it, and some apps use that moment to install an update they had waiting. The result
  now says the app is updated, and the details say that it did so itself.
- **A newer copy is never replaced with an older one** when an app updates itself while TrueMacUpdater is
  still preparing its download. If the app changes in the meantime, it is left as it is.

### Releases
- Older versions now stay available on the Releases page. Up to 1.5.0 each release replaced the last.

## 1.5.0 (25 December 2026)

### More covered
- **Versions announced on the developer's website.** When an app names its site and the site has a news
  feed, the app is *Check Only* instead of *Not Tracked*: you are told when a new version is out,
  with a link.
- **Apps that came with another app** are recognised and listed under **Updated by Another Program**,
  with the name of the app that updates them.

### Clearer results
- A launcher without an icon of its own shows the icon of the app it is named for, when the same
  developer made both.

### Safer and lighter
- The app no longer carries file paths of the Mac it was built on.

## 1.4.0 (22 December 2026)

### More covered
- **Global pnpm packages**, and pnpm itself.
- **iPhone and iPad apps** on Apple silicon are listed like any other app.
- `corepack` is listed when npm installed it. It used to be taken for part of Homebrew's Node.
- **Web apps saved by a browser and Setapp apps** are recognised and left to the program that updates
  them, in a group now called **Updated by Another Program** (it was Helpers).

### Fewer wrong offers
- An update that has been installed is no longer offered again when the developer's feed and the app
  disagree about its version number.
- Sparkle feeds: updates meant for older systems or another processor are passed over. A version the
  developer marks as a **major upgrade** waits under **Needs Your Review** and isn't part of
  *Update All*, because it may need a new licence.
- Electron apps: the minimum system in a feed is read the way electron-updater means it, so updates
  are no longer hidden from, or offered to, the wrong macOS.
- Casks pinned in Homebrew are left alone, and *All Apps* says so.
- Versions such as `v1.2.3-mac` and `1.2.0-beta` are compared correctly.

### Clearer results
- When a source couldn't be reached, the window and `tmu` no longer say everything is up to date.
- An update that Homebrew reports as done but that left the app unchanged is shown as failed.
- *All Apps* shows an app's new version right after it is updated.
- A command that takes too long is stopped, and the message says that is what happened.
- `tmu self-update` says when GitHub couldn't be reached.

### Safer and lighter
- A download built for another processor, or identical to the installed copy, is refused.
- Homebrew's catalog (about 20 MB) is downloaded again only when it has changed.

## 1.3.0 (7 December 2026)

### No extra software needed for apps
- **Homebrew is optional.** Apps you installed by hand are still found through Homebrew's public
  catalog, and TrueMacUpdater now downloads and installs them itself instead of handing them to
  Homebrew, whether or not Homebrew is installed. Apps that install from a `.pkg` installer still
  go through Homebrew when you have it.
- **`mas` is optional.** Without it, App Store apps are checked against Apple's public app
  catalog and their updates open in the App Store for you to confirm.

### More apps tracked
- **Update feeds that aren't in the app's `Info.plist`**: a Sparkle feed saved in the app's
  settings or built into its program file (used only when the app carries its own signing key),
  and the electron-updater feed that Electron apps name in `app-update.yml`.
- **[Installomator](https://github.com/Installomator/Installomator) labels** as a second catalog,
  matched by app name and Apple Developer team. The labels are read as data; Installomator is
  never run.
- **An app's own GitHub releases**, when the app links to that GitHub account, the repository is
  named like the app, and it has published the version you have.
- Apps that were renamed, and apps that arrive in an installer, are matched to Homebrew's catalog
  by bundle identifier.

### Check only
- A new group for apps whose latest version TrueMacUpdater can see but can't install. When a
  newer version is out, the app appears under **Update These Yourself** with a button that opens
  where that version is. These are never part of *Update All*.
- Small launchers that belong to another program are listed under **Helpers** instead of
  *Not Tracked*.
- *Not Tracked* reasons say more about what is true of the app.

### Safer installs
- One installer now handles every source, and it refuses a download unless it is signed with a
  certificate Apple issued to the same developer team as your copy. The previous check compared a
  team identifier that a forged signature could carry.
- Downloads are also checked against the checksum their source publishes, must be accepted by
  macOS's Gatekeeper when there is no developer signature, must not be older than what you have,
  and must run on your macOS.
- A link offered for a newer version is opened only if it is an ordinary `https` address.
- An update feed that answers with something that isn't a feed is reported as unreadable rather
  than as "up to date".

### Fixed
- An Apple app downloaded outside the App Store is no longer labelled "Part of macOS".
- Apps installed by Homebrew from another tap are recognised as Homebrew's.

### Command line
- `tmu check` lists newer versions it can't install, each with its link.
- `tmu apps` shows tracked, check-only, helper and not-tracked counts.
- `tmu check --without homebrew,mas` (also `apps`) shows what a Mac without those tools would get.

### Documentation
- The README explains the four groups an app can be in and the sources tried for each app.
  CONTRIBUTING documents the same rules for developers.

## 1.2.2 (3 December 2026)

The first public release.

### Installing
- **Install with Homebrew**: `brew tap cubwatson/tmu https://github.com/CubWatson/TrueMacUpdater`
  then `brew install --cask cubwatson/tmu/truemacupdater`. This installs the app and the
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
