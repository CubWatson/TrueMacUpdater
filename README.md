<p align="center">
  <img src="docs/logo.png" width="128" height="128" alt="TrueMacUpdater icon">
</p>

<h1 align="center">TrueMacUpdater</h1>

<p align="center"><strong>TMU</strong> · one window that keeps everything on a Mac up to date</p>

[![Release](https://img.shields.io/github/v/release/CubWatson/TrueMacUpdater?color=2ea44f)](https://github.com/CubWatson/TrueMacUpdater/releases/latest)
![Platform](https://img.shields.io/badge/macOS-14%2B-000000?logo=apple&logoColor=white)
![Swift](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)
![Dependencies](https://img.shields.io/badge/dependencies-none-blue)
![Xcode](https://img.shields.io/badge/Xcode-not%20required-lightgrey)
[![CI](https://github.com/CubWatson/TrueMacUpdater/actions/workflows/ci.yml/badge.svg)](https://github.com/CubWatson/TrueMacUpdater/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-MIT-green)](LICENSE)
[![Sponsor](https://img.shields.io/badge/sponsor-%E2%9D%A4-db3d8f?logo=githubsponsors&logoColor=white)](https://github.com/sponsors/CubWatson)

One window that keeps everything on a Mac up to date: macOS itself, App Store apps, Homebrew
packages, and the apps you downloaded and dragged into Applications.

![TrueMacUpdater listing four updates it can install and one newer version to get yourself](docs/screenshot.jpg)

> [!NOTE]
> **A note from the author.** This project is completely vibe-coded: the code was written with AI.
> I built it to solve one small, niche problem on my own MacBook, which is keeping programs from
> many different places up to date. The architecture, the vision and the design are entirely mine,
> and this is a project I genuinely care about. I plan to keep it updated for as long as I use a
> Mac.
>
> Because of that, it is fully open source and you are free to do whatever you want with it. I
> will always take suggestions and I am always looking to improve this tool, so
> [open an issue](https://github.com/CubWatson/TrueMacUpdater/issues/new/choose) if you have one.
>
> **On the AI-written code.** The AI was Anthropic's Claude. Under section 4 of Anthropic's
> [Consumer Terms of Service](https://www.anthropic.com/legal/consumer-terms), Anthropic assigns to
> the user "all of our right, title, and interest—if any—in Outputs". Whatever rights exist in
> this code are therefore mine to share, and I share them under the [MIT license](LICENSE).

## What it updates

| What | How TrueMacUpdater checks | How it installs |
| --- | --- | --- |
| **macOS and Apple components** | `softwareupdate --list` | `softwareupdate --install`. Updates that need a restart open in System Settings instead, so your Mac never restarts on its own. |
| **App Store apps** | [`mas`](https://github.com/mas-cli/mas) when it is installed; otherwise Apple's public app catalog | `mas update`; without `mas`, TrueMacUpdater opens the update in the App Store for you to confirm |
| **Apps you installed yourself** (from a `.dmg`, `.zip`, …) | The app's own update feed when it has one; otherwise Homebrew's public catalog, Installomator's labels, or the app's own GitHub releases | TrueMacUpdater downloads the new version, proves it is the same app from the same developer, and swaps it in |
| **Homebrew formulae and casks** | `brew outdated` | `brew upgrade` |
| **Global npm packages** | `npm outdated -g` | `npm install -g` |
| **Global pnpm packages**, and pnpm itself | `pnpm outdated -g` | `pnpm add -g`, `pnpm self-update` |

Nothing is configured per app. TrueMacUpdater scans `/Applications` and `~/Applications` every time it
checks, so an app you install tomorrow is picked up automatically.

**No extra software is needed for apps.** Homebrew, `mas`, npm and pnpm are used when you have them and
skipped when you don't. Without Homebrew, apps are still found through its public catalog and
installed directly. Without `mas`, App Store apps are still checked, and their updates open in
the App Store.

### How hand-installed apps are handled

This is the part most updaters skip, so it is worth spelling out. For each app, TrueMacUpdater
tries these sources in order and uses the first that can answer.

1. **The app's own update feed.** Most independently distributed Mac apps publish one, through
   [Sparkle](https://sparkle-project.org) or, for Electron apps, electron-updater. TrueMacUpdater
   reads the same feed the app would and downloads the same file. It finds the feed in the app's
   `Info.plist`, in the settings the app saved, inside the app's program file, or in the
   `app-update.yml` file Electron apps carry.
2. **Homebrew's catalog** of about 8,000 Mac apps, which lists each app's newest version, where to
   download it, and usually a checksum. A match counts as *verified* only when the catalog entry
   names the app's bundle identifier or the vendor's domain. You don't need Homebrew installed
   for this: the catalog is a public file.
3. **[Installomator](https://github.com/Installomator/Installomator)'s labels**, a list Mac
   administrators maintain. A label is used only when it names the same app **and** the same
   Apple Developer team that signed your copy. TrueMacUpdater reads the labels as data; it never
   runs Installomator.
4. **The app's own GitHub releases**, when the app itself links to that GitHub account, the
   repository is named like the app, and it has published the exact version you have.
5. **The news feed of the developer's website**, when the app names that site, the site offers a
   feed for programs to read, and the feed has announced the exact version you have. A news feed says
   that a version is out but not where its file is, so such an app is *check only*.

Whatever the source, **nothing replaces an app until the download has been proven to be the same
app from the same developer**:

- it has the same bundle identifier;
- it is signed with a certificate Apple issued to the same developer team as your copy;
- it matches the developer's own signature (Sparkle's EdDSA key) or the checksum the source
  published, and where there is no developer signature, macOS's Gatekeeper must accept it
  (signed and notarized);
- it is not older than what you have, and it runs on your macOS.

A download that fails any of these is not installed, and your app is left exactly as it was.

**Name-only matches** (the catalog has an app of the same name, with no other evidence) are
shown under "Needs Your Review" and left out of *Update All* unless you opt in.

**When an app needs an installer.** Some apps install from a `.pkg` installer rather than by
dragging an app into Applications. TrueMacUpdater doesn't run installers. If you have Homebrew,
it hands such an app to Homebrew (`brew install --cask --force`), which manages it from then on.
If you don't, the app is *check only*.

### Tracked, check only, updated by another program, not tracked

Every app found is in exactly one of these groups, shown on the **All Apps** tab. Nothing is
remembered between checks: every check decides again.

| Group | What it means |
| --- | --- |
| **Tracked** | TrueMacUpdater knows a verified source that can tell it the latest version *and* install it. These are what *Update All* updates. |
| **Check Only** | TrueMacUpdater can see the latest version but can't install it. When a newer one is out, the app appears under **Update These Yourself** with a button that opens where that version is. It is never part of *Update All*. |
| **Updated by Another Program** | Launchers, web apps saved by a browser, Setapp apps, and apps that another app's installer brought along. The program each belongs to keeps it current. |
| **Not Tracked** | No source knows the app. The reason is shown next to it. |

![The All Apps tab, listing a check-only app above the tracked ones](docs/screenshot-all-apps.jpg)

A tracked app can still show "can't be compared" or "its update feed couldn't be read". It is
tracked because the source is known, even though this particular check did not get an answer.

### Why is an app Check Only?

- It installs from a `.pkg` installer and you don't have Homebrew.
- Its developer publishes new versions somewhere public (GitHub, for example) but not as a Mac
  download TrueMacUpdater can verify: a paid app whose download is behind your purchase, or a
  project that publishes only source code.
- Its developer announces new versions in a news feed but offers the download only to people using a
  browser.
- The app isn't signed by an identified developer, so there is nothing to check a download
  against.

### Why is an app Not Tracked?

The reason is shown next to the app:

- **"No known update source"**: none of the sources above knows it. This is normal for internal
  tools and for apps sold only from a developer's own site with no public version listing.
  Update them from inside the app or from where you got them.
- **"Updates itself (…)"**: the app contains its own updater but doesn't publish where it looks.
  The app keeps itself current; TrueMacUpdater just can't see it.
- **"An Apple app from outside the App Store"**: Apple updates it.

If Homebrew's catalog or Installomator's labels couldn't be downloaded, a banner at the top of
the window says so, and apps known only through them show as Not Tracked until the next check.
Apps outside `/Applications` and `~/Applications` (or more than one folder deep in them) are not
checked at all.

To see what your Mac would get without a tool you have, run for example
`tmu apps --without homebrew,mas`. It only looks; nothing is changed.

## Install

TrueMacUpdater needs a Mac with Apple silicon (M1 or later) and macOS 14 or later.
[Homebrew](https://brew.sh) is optional: the first way to install below uses it, the second
doesn't, and the app works either way.

### With Homebrew (recommended)

Open **Terminal** (in Applications → Utilities), paste these two lines, and press Return:

```bash
brew tap cubwatson/tmu https://github.com/CubWatson/TrueMacUpdater
brew install --cask cubwatson/tmu/truemacupdater
```

That installs the app into Applications and the `tmu` command for Terminal. Then open
TrueMacUpdater from Launchpad or Spotlight.

App Store apps are checked either way. To have TrueMacUpdater install their updates itself,
instead of opening them in the App Store for you to confirm, also run:

```bash
brew install mas
```

### Without the Homebrew cask

```bash
curl -fsSL https://raw.githubusercontent.com/CubWatson/TrueMacUpdater/main/install.sh | bash
```

This downloads the latest release from GitHub, checks it, installs it in Applications, sets up
the `tmu` command, and opens the app. It doesn't need your password. You can
[read the script](install.sh) before running it.

> [!IMPORTANT]
> Please install with one of the commands above rather than downloading files from the Releases
> page. TrueMacUpdater isn't notarized by Apple, and macOS refuses to open an un-notarized app that
> was downloaded in a web browser. Homebrew and the install script don't have that problem. The
> files attached to each release exist for them, and for the app's own updater, to download.

### Uninstall

```bash
brew uninstall --cask truemacupdater
```

Add `--zap` to remove its settings too. If you installed with the script, drag TrueMacUpdater from
Applications to the Trash.

### From source

Building it yourself also avoids the warning. This needs the Xcode Command Line Tools (`xcode-select --install`). Full Xcode is **not** needed.

```bash
git clone https://github.com/CubWatson/TrueMacUpdater.git
```

```bash
cd TrueMacUpdater && Scripts/build-app.sh --install
```

That builds `TrueMacUpdater.app`, copies it to `/Applications`, and links the `tmu` command.

## Using the app

Open TrueMacUpdater. It checks everything, then shows what is out of date.

- **Update All** installs everything listed. Each row has its own **Update** button too.
- If an app that needs updating is open, TrueMacUpdater asks before quitting it. Apps are quit the normal
  way, so they can still prompt you to save, and are reopened afterwards.
- **Update These Yourself** lists newer versions TrueMacUpdater found but can't install, each
  with a button that opens where that version is.
- **Needs Your Review** lists updates that need a decision first: a major upgrade, which may need a
  new licence, or an app recognised by its name only. They are left out of *Update All*.
- **All Apps** lists every application found and where its updates come from.
- **Show Activity** shows the exact output of every command TrueMacUpdater runs.
- Right-click a row to ignore an update, reveal the app in Finder, or see details.
- **Stop** lets the update in progress finish, then skips the rest.
- App Store and macOS updates need your Mac password. TrueMacUpdater asks for it once per run, in its own
  window, uses it for that run only, and never saves it.

Shortcuts: <kbd>⌘R</kbd> check again, <kbd>⌘U</kbd> update all, <kbd>⌘L</kbd> activity,
<kbd>⌘,</kbd> settings.

The version number sits in the bottom-right corner of the window. Click it to open that version's
release page on GitHub.

### Updating TrueMacUpdater itself

When a newer TrueMacUpdater has been released, the version number turns into a blue
**Update to TMU x.y.z** button. Click it and confirm: the app downloads the new version, checks
that it is genuine, installs it, and reopens. From the terminal, `tmu check` mentions the new
version and `tmu self-update` installs it.

"Genuine" means the download carries a digital signature made with a key only the maintainer
holds. An update without a valid signature is never installed.

## Using the command line

```text
tmu                      List available updates
tmu update               Install everything (asks first; -y to skip the question)
tmu update Zed node      Install only the named items
tmu apps                 Show every app and how it gets updates
tmu check --json         Machine-readable output
tmu ignore <id>          Stop offering an update (ids: tmu check --ids)
```

`tmu self-update` updates TrueMacUpdater itself. `tmu update` exits non-zero if anything failed,
so it can be used in scripts.

## What it won't do

- **Restart your Mac.** macOS updates that need a restart are handed to System Settings.
- **Install anything it can't verify.** An app whose newest version it can see but not safely
  install is *check only*: you get a link, not an install
  (see [Why is an app Check Only?](#why-is-an-app-check-only)).
- **Run `.pkg` installers.** Apps that install that way go through Homebrew if you have it.
- **Update apps with no discoverable update source.** These appear under *Not Tracked*
  (see [Why is an app Not Tracked?](#why-is-an-app-not-tracked)).
- **Run in the background.** TrueMacUpdater checks when you open it or run `tmu`.
- **Update tools installed by other package managers** (pip, cargo, gem, and so on).

## Getting help

Something not working, or an app TrueMacUpdater doesn't handle? [Open an issue](https://github.com/CubWatson/TrueMacUpdater/issues/new/choose)
and pick the form that fits. Each one walks you through what to include, and no technical
knowledge is needed.

| If… | Use |
| --- | --- |
| TrueMacUpdater crashed, showed an error, or did something unexpected | **Something isn't working** |
| An app is missing, shows as "Not Tracked", or won't update | **An app isn't updating** |
| You have an idea or a request | **Suggest an idea** |
| You found a security problem | [Private reporting](SECURITY.md), not a public issue |

## Contributors wanted

TrueMacUpdater is maintained by one person, and help is very welcome, whether you write Swift or
not. Good places to start:

- **Try it on your Mac** and [report an app it gets wrong](https://github.com/CubWatson/TrueMacUpdater/issues/new/choose).
  Every Mac has a different set of apps, so this is the most useful thing anyone can do.
- **Pick up an issue** labelled [`good first issue`](https://github.com/CubWatson/TrueMacUpdater/labels/good%20first%20issue)
  or [`help wanted`](https://github.com/CubWatson/TrueMacUpdater/labels/help%20wanted).
- **Ask a question or share an idea** in [Discussions](https://github.com/CubWatson/TrueMacUpdater/discussions).

The open work, in order of value, is listed under
[Where things stand](CONTRIBUTING.md#where-things-stand).

## Development

The project builds with just the Xcode Command Line Tools and has no third-party dependencies.

```bash
swift build                  # debug build of everything
swift run tmu-selftest       # run the tests
swift run tmu check          # run the command-line tool from source
swift run tmu apps --without homebrew,mas   # what a Mac without those tools would get
Scripts/build-app.sh         # release build of dist/TrueMacUpdater.app
```

[CONTRIBUTING.md](CONTRIBUTING.md) starts with where the project stands and what is left to do,
then explains how the code is organised, the design principles behind it, how to test, the
pitfalls worth knowing about, and how to add a new update source.
[CHANGELOG.md](CHANGELOG.md) lists what changed in each release.

## Acknowledgements

TrueMacUpdater reads data that other projects publish, and is grateful for it:
[Homebrew](https://brew.sh)'s cask catalog (BSD 2-Clause) and
[Installomator](https://github.com/Installomator/Installomator)'s labels (Apache 2.0). Both are
downloaded when the app checks for updates; neither is bundled with it or run by it. Update
feeds are read in the formats of [Sparkle](https://sparkle-project.org) and
[electron-updater](https://www.electron.build/docs/features/auto-update/).

## Support the project

TrueMacUpdater is free and open source. If it saves you time, you can support its development
through [GitHub Sponsors](https://github.com/sponsors/CubWatson). The app has a small **Sponsor**
link in the bottom-right corner and under the Help menu; it never asks on its own.

## License

MIT. See [LICENSE](LICENSE).
