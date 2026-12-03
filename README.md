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

![TrueMacUpdater showing available updates](docs/screenshot.jpg)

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
| **App Store apps** | [`mas`](https://github.com/mas-cli/mas) in accurate mode | `mas update` |
| **Apps you installed yourself** (from a `.dmg`, `.zip`, …) | The app's own [Sparkle](https://sparkle-project.org) update feed when it has one, otherwise the public Homebrew cask catalog | The developer's own download, verified; or Homebrew |
| **Homebrew formulae and casks** | `brew outdated` | `brew upgrade` |
| **Global npm packages** | `npm outdated -g` | `npm install -g` |

Nothing is configured per app. TrueMacUpdater scans `/Applications` and `~/Applications` every time it
checks, so an app you install tomorrow is picked up automatically.

### How hand-installed apps are handled

This is the part most updaters skip, so it is worth spelling out.

1. **The app's own feed.** Most independently distributed Mac apps embed Sparkle and publish a
   feed. TrueMacUpdater reads that feed, downloads the same file the app would, and checks it twice before
   installing: against the developer's EdDSA key embedded in the app, and against the Apple
   Developer team that signed the copy you already have. A download that fails either check is
   never installed.
2. **Homebrew's catalog.** For apps without a feed, TrueMacUpdater looks the app up in Homebrew's catalog
   of about 8,000 Mac apps. A match counts as *verified* only when the catalog entry names the app's
   bundle identifier or the vendor's domain. Installing the update hands the app to Homebrew
   (`brew install --cask --force`), which then tracks it from that point on.
3. **Name-only matches** are shown under "Needs Your Review" and left out of *Update All* unless
   you opt in.
4. **Everything else** is listed under *All Apps → Not Tracked*, with the reason. TrueMacUpdater does not
   pretend to cover an app it cannot check.

## Install

TrueMacUpdater needs a Mac with Apple silicon (M1 or later), macOS 14 or later, and
[Homebrew](https://brew.sh).

### With Homebrew (recommended)

Open **Terminal** (in Applications → Utilities), paste this line, and press Return:

```bash
brew tap cubwatson/truemacupdater https://github.com/CubWatson/TrueMacUpdater && brew install --cask cubwatson/truemacupdater/truemacupdater
```

That installs the app into Applications and the `tmu` command for Terminal. Then open
TrueMacUpdater from Launchpad or Spotlight. To update App Store apps as well, also run:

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
- **Update apps with no discoverable update source**, such as apps with a private, built-in
  updater and no Homebrew cask. These appear under *Not Tracked*.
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

## Development

The project builds with just the Xcode Command Line Tools and has no third-party dependencies.

```bash
swift build                  # debug build of everything
swift run tmu-selftest       # run the tests
swift run tmu check          # run the command-line tool from source
Scripts/build-app.sh         # release build of dist/TrueMacUpdater.app
```

[CONTRIBUTING.md](CONTRIBUTING.md) explains how the code is organised, the design principles
behind it, how to test, the pitfalls worth knowing about, and how to add a new update source.
[CHANGELOG.md](CHANGELOG.md) lists what changed in each release.

## Support the project

TrueMacUpdater is free and open source. If it saves you time, you can support its development
through [GitHub Sponsors](https://github.com/sponsors/CubWatson). The app has a small **Sponsor**
link in the bottom-right corner and under the Help menu; it never asks on its own.

## License

MIT. See [LICENSE](LICENSE).
