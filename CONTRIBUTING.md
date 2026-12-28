# Contributing to TrueMacUpdater

Thanks for your interest. This guide covers everything needed to build the project, understand how
it is put together, and make a change that fits.

- [Where things stand](#where-things-stand)
- [Getting set up](#getting-set-up)
- [How the code is organised](#how-the-code-is-organised)
- [How a check works](#how-a-check-works)
- [How an update run works](#how-an-update-run-works)
- [Design principles](#design-principles)
- [Continuous integration](#continuous-integration)
- [Testing](#testing)
- [Things that will trip you up](#things-that-will-trip-you-up)
- [Adding an update source](#adding-an-update-source)
- [Submitting a change](#submitting-a-change)
- [Working on issues](#working-on-issues)
- [Releasing](#releasing-maintainers)
- [Reporting a security problem](#reporting-a-security-problem)

## Where things stand

Read this first if you are picking the project up, whether you are a person or an AI agent.

**The latest release is 1.5.1.** `main` may be ahead of it. From 1.5.0 on, every release, its tag
and the commits between them are kept (see [Releasing](#releasing-maintainers)); earlier versions
are not in this repository. Work done after a release is listed under "Unreleased"
in [CHANGELOG.md](CHANGELOG.md) until the next one.

**What 1.3.0 changed.** TrueMacUpdater no longer needs extra software to update apps. It
installs downloads itself through one shared installer (`Installer.swift`), finds an app's source
through a chain of sources (`AppResolver.swift`), and has a *check only* state for apps whose
newest version it can see but not install. Start with
[How an app is classified](#how-an-app-is-classified) and
[Design principles](#design-principles).

**What 1.4.0 changed.** pnpm is a source, Sparkle's rules about who may get an update are followed,
what was installed is remembered (`LookupCache.installs`), the installer checks the processor type,
and results say when a source could not be reached. The changelog has the full list.

**What 1.5.0 changed.** The news feed of a developer's website is a check-only source
(`NewsFeed.swift`), an app that another app's installer brought along is listed as belonging to it,
and a launcher without an icon borrows the one of its app (`AppResolver.owner` and `iconPath`).

**What 1.5.1 changed.** An app that installs its own update when TrueMacUpdater quits it is
recognised as updated (`Engine.reachedWithoutUs`), and the installer stops when the installed app is no
longer the copy it started from (`Installer.requireUnchanged`).

**How it has been verified.**
- The self-tests (`swift run tmu-selftest`) cover every parser, matching rule and installer
  refusal, and the part of the decision chain that needs no network.
- Each source that installs has been run end to end on scratch copies of real apps with
  `tmu-selftest --live-e2e` (see [Testing](#testing)), including apps that were not installed on
  the test Mac, and a copy signed by a different developer, which was refused.
- The code of 1.3.0 has had a security review and a correctness review; every finding that was
  fixed has a test. The changes since 1.4.0 have tests but no
  independent review yet.

**What has not been verified yet**, and is worth doing:
- an update through the new sources applied to a real app in `/Applications` (all runs so far
  replaced scratch copies);
- a Mac that really has no Homebrew and no `mas` (so far simulated with `--without homebrew,mas`);
- the App Store hand-off and the "Open Page" button, by clicking them;
- electron-updater feeds on hosts other than Amazon S3 and GitHub, against a live feed;
- disk images that show a licence agreement;
- real web apps, Setapp apps and iPhone or iPad apps (so far only made-up bundles), and a cask
  pinned in Homebrew.

**Known limits and open work**, roughly in order of value:
1. Installer packages (`.pkg`) are never run. An app that only installs that way goes through
   Homebrew when it is installed and is otherwise check only. Running a vendor's package means
   running it as administrator; discuss it in an issue before building it.
2. Signed electron-updater manifests (electron-builder 27 and later) are not verified; the
   signature is ignored and the developer-team check carries the proof.
3. There is no limit on download size.
4. The catalog file from Homebrew is not signed, and files in `~/Library/Caches/TrueMacUpdater`
   are trusted inputs. The installer's developer check bounds what a tampered one could do.
5. Updates can't run in the background, and other package managers (pipx, uv, cargo, gem) are not
   covered.

**Rules that must not be loosened without the maintainer's say-so**: what may replace an
installed app (the checks in `Installer.install`), what counts as evidence that a source belongs
to an app (`CaskCatalog.match`, `InstallomatorCatalog.match`, `GitHubReleases.discover`), and
that a notice is never part of Update All.

## Getting set up

You need macOS 14 or later, the Xcode Command Line Tools (`xcode-select --install`), and
[Homebrew](https://brew.sh). Full Xcode is **not** required, and the project is deliberately kept
buildable without it. There are no third-party Swift dependencies.

```bash
git clone https://github.com/CubWatson/TrueMacUpdater.git
```

```bash
cd TrueMacUpdater && swift build
```

Everyday commands:

| Command | What it does |
| --- | --- |
| `swift build` | Debug build of every target |
| `swift run tmu-selftest` | Runs the tests. Must end with `✓ N checks passed` |
| `swift run tmu check` | Lists available updates on your Mac. Changes nothing |
| `swift run tmu apps` | Lists every app found and where its updates come from. Changes nothing |
| `Scripts/build-app.sh` | Release build of `dist/TrueMacUpdater.app` |
| `Scripts/build-app.sh --install` | Also copies it to `/Applications` and links `tmu` onto your `PATH` |
| `Scripts/make-release.sh` | Builds a release: the signed archive of the app, and the updated Homebrew cask |

`tmu check` and `tmu apps` are read-only and are the quickest way to see what the engine really
produces. `tmu update` and the app's Update buttons install real software on the Mac you run them
on, so use them deliberately while developing.

## How the code is organised

```text
Sources/
  TMUCore/            All logic. No UI, no printing.
    Engine.swift        The only entry point the front ends use: check() and update()
    Models.swift        Shared value types (UpdateItem, UpdateMethod, AppRecord, CheckResult, …)
    Shell.swift         Runs every external command
    Version.swift       Orders version strings
    AppScanner.swift    Finds application bundles on disk and reads what identifies them
    AppResolver.swift   Decides, for one app, which source its updates come from
    Installer.swift     The only code that replaces an app: download, verify, swap
    CodeSignature.swift Who signed a bundle, and proof that a given developer team did
    CaskCatalog.swift   Matches apps on disk to Homebrew's cask catalog
    FeedDiscovery.swift Finds update addresses an app keeps outside its Info.plist
    LookupCache.swift   Remembers slow public lookups for a short time
    SelfUpdate.swift    Finds and installs newer versions of TrueMacUpdater itself
    Support.swift       Settings, administrator password handling, running-app control, Gatekeeper
    Providers/          One file per update source
      Homebrew.swift        brew
      AppStore.swift        mas
      AppStoreLookup.swift  Apple's public app catalog (used when mas is absent)
      SystemUpdates.swift   softwareupdate
      Sparkle.swift         Sparkle appcast feeds
      ElectronFeed.swift    electron-updater feeds (app-update.yml, latest-mac.yml)
      Installomator.swift   Installomator's labels, read as data
      GitHubReleases.swift  An app's own GitHub releases
      NewsFeed.swift        Versions announced in the news feed of the developer's website
      Npm.swift             npm
      Pnpm.swift            pnpm
  tmu/                The command-line tool (one file)
  TMUApp/             The SwiftUI app
  TMUSelfTest/        The tests, as a plain executable
Scripts/              Build, icon, release and release-signing scripts
Casks/                The Homebrew cask. This repository doubles as its own Homebrew tap
install.sh            The one-command installer people run from the README
.github/              Workflows, issue forms, funding and the pull request template
```

Two rules keep this shape intact:

- **`TMUCore` has no user interface.** It returns values and reports progress through callbacks.
- **Both front ends call `Engine` and nothing below it.** A change in behaviour belongs in the
  core, so the app and the command-line tool cannot drift apart.

### Vocabulary

These words are used consistently in the code.

| Term | Meaning |
| --- | --- |
| **Source** | Where an update comes from, and how the UI groups it: `system`, `appStore`, `application`, `homebrew` (formulae), `npm`, `pnpm` |
| **Provider** | The code that talks to one external tool |
| **Item** (`UpdateItem`) | One thing that can be updated now. Has a stable `id` |
| **Method** (`UpdateMethod`) | The concrete mechanism that installs an item |
| **Record** (`AppRecord`) | One application found on disk, with how it is managed and its status. Every app gets exactly one |
| **Catalog** | Homebrew's public list of every cask |
| **Adopt** | Install a Homebrew cask over an app that was installed by hand; Homebrew tracks it afterwards. Only for casks that need an installer |
| **Download** (`Download`) | A new version TrueMacUpdater installs itself, with what it must match (checksum, developer team) |
| **Finding** | What one source says about one app: current, an update, or a notice |
| **Notice** | A newer version TrueMacUpdater can see but not install. It carries a link and is never part of Update All |
| **Tracked / check only / updated by another program / not tracked** | The four states an app can be in (see [How an app is classified](#how-an-app-is-classified)) |
| **Verified / name-only** | How certain a catalog match is (see [Design principles](#design-principles)) |

Item identifiers are saved in the user's ignore list, so their formats are a compatibility
surface: `system:<label>`, `mas:<App Store id>`, `app:<bundle id>` (or `app:<path>` when two apps share a
bundle id), `cask:<token>`, `formula:<name>`, `npm:<package>`, `pnpm:<package>`.

## How a check works

`Engine.check` scans `/Applications` and `~/Applications`, then runs four tasks concurrently and
merges their results:

1. **System.** `softwareupdate --list`. Updates that need a restart are given a method that opens
   System Settings instead of installing.
2. **App Store.** Apps carrying an App Store receipt. With `mas`, checked with
   `mas outdated --accurate`. Without it, checked against Apple's public lookup, and each update
   becomes a hand-off that opens the App Store.
3. **Homebrew and everything else.** The largest step:
   - refresh Homebrew, ask it which apps it installed, and load the cask catalog;
   - emit items for outdated formulae;
   - resolve every remaining app into exactly one record with `AppResolver`, all apps at once.
4. **npm and pnpm.** Globally installed packages.

Results are delivered progressively, so one slow source does not hold back the rest. A source
that fails adds an issue to the result and never fails the whole check.

### How an app is classified

`AppResolver.resolve` tries the sources in a fixed order; the first that can answer wins. Nothing
is stored: the classification is recomputed on every check.

| # | Source | Condition | Result |
| --- | --- | --- | --- |
| 1 | Another program | The main executable is a link to a file outside the bundle; a browser saved it as a web app; Setapp delivered it | `.helper(of:)`, `.managed(by:)` |
| 2 | Part of macOS | The bundle really lives under `/System/` | `.system` |
| 3 | Homebrew | Homebrew says it installed this app (`brew info --cask --json=v2 --installed`) | `.homebrew(token:)`, `brew upgrade` |
| 4 | Sparkle feed | `SUFeedURL`; or, for apps with a usable `SUPublicEDKey`, a feed in saved preferences or the one appcast address inside the executable | `.sparkle` |
| 5 | Electron feed | `Contents/Resources/app-update.yml` names a feed TrueMacUpdater can read | `.electron` |
| 6 | Homebrew's catalog | `CaskCatalog.match`: by file name, or by bundle identifier when the cask is recognisably about the app | `.catalog(token:confidence:)` |
| 7 | Another installed app | That app is a verified match for a cask with an installer, the cask's removal rules name this app's exact identifier, its program names this app, Apple certified both for the same developer, and no cask is for this app itself | `.companion(of:)` |
| 8 | Installomator | A label with the same app name **and** the same developer team | `.installomator(label:)` |
| 9 | GitHub releases | A repository named like the app, whose owner the app itself links to, that has published the installed version | `.github(repository:)` |
| 10 | Developer's website | The site in the bundle identifier, which the app also links to, names an RSS or Atom feed that has announced the installed version under the app's exact name (`NewsFeed`) | `.checkOnly(source:)` |
| 11 | Nothing | | `.untracked(reason:)` |

Sources 4 to 6, 8 and 9 lead either to an update TrueMacUpdater installs itself (the app is **tracked**)
or only to the knowledge that a newer version exists (the app is **check only**,
`.checkOnly(source:)`, and gets a notice with a link). "Tracked" is `AppManagement.isTracked`.

Things that are easy to get wrong:

- **A catalog app is installed directly** when its cask is one `.app` in a plain archive
  (`CaskInfo.directDownload`), even if Homebrew is installed. Casks that need an installer go to
  `brew` when it exists and are check only when it doesn't.
- **A feed that says "current" is overruled** only when a *verified* cask is newer and the catalog
  can deliver that version on this Mac.
- **A name-only catalog match is kept in reserve** while sources 7 to 9 are tried: a source that
  can prove it is this app's is better. A name-only match never produces a notice.
- **A known source that fails is not "up to date".** It is that source with status unknown and
  the reason. A web page served where a feed used to be counts as a failure.
- **An app with no developer team** can only be updated through its own EdDSA-signed Sparkle
  feed; every other source offers Homebrew or a notice.
- **`CheckResult.offered` never contains a notice**, whatever the settings, so a notice can't be
  part of Update All. `CheckResult.notices` lists them.
- **Every link from a feed, catalog or cache must pass `URL.isSecureWeb`** before it is shown or
  opened.
- **A major upgrade is held for review**, like a name-only match (`CheckResult.needsReview`). Sparkle
  feeds mark one with `minimumAutoupdateVersion`.
- **An installed update is remembered** (`Engine.rememberInstall`), because a feed and the app it
  delivers can disagree about the version for ever.
- `CheckResult.trackedCount`, shown as "N items tracked", sums formulae, npm and pnpm packages, App
  Store apps, tracked apps and 1 for macOS. It is not the number of tracked apps.

## How an update run works

`Engine.update` installs items strictly one at a time, in a fixed order: Homebrew formulae, npm
and pnpm packages, applications, App Store apps, then system updates as a single `softwareupdate` run.
Last come the hand-offs, which something else finishes: restart-required macOS updates (System
Settings), App Store updates found without `mas` (the App Store), and notices (their link).
Nothing is quit or replaced for a hand-off.

Everything TrueMacUpdater installs itself, from any source, goes through `Installer.install`.

For each application it first applies the user's open-app policy (quit and reopen, skip, or update
in place), then installs, then reports an outcome. Every item always receives a final outcome,
including when the run is stopped.

Stopping is cooperative: the engine polls a `shouldStop` closure between items and lets the one in
progress finish. It never kills an installer half-way.

## Design principles

These are the decisions most likely to matter when you change behaviour. Each comes with its
reason, because the reason is what tells you whether your change is safe.

**Never replace an app unless the replacement is proven to be the same app.**
`Installer` is the only code that replaces an app, and it refuses unless all of these hold: the
bundle identifier matches; the code signature is valid; the new bundle is signed with a
certificate Apple issued to the installed copy's developer team; the developer's EdDSA signature
verifies when the installed app embeds a key, or else the file matches the checksum its source
published and macOS's Gatekeeper accepts it; the new version is not older, is not the
copy already installed, and runs on this macOS and processor; and the installed app has not changed since
the update started. Replacing an application is the most dangerous thing this tool does. A new source must
feed this path, never add a second one.

**A team identifier is not proof of who signed something.**
The team in a code signature is a text field the signer writes; an ad-hoc signature can carry any
value and still pass `codesign --verify`. Use `CodeSignature.isSigned(at:byTeam:)`, which
validates against a certificate chain ending at Apple. Never compare team identifiers as text.
`isMade(at:byTeam:)` proves the signer without reading the whole bundle. It is for describing
installed apps, never for deciding what to install.

**Third-party data is read, never run, and never trusted for where to go.**
Installomator's script is parsed as text; anything it would compute by running a command is
"unknown". Any address taken from a feed, a catalog or a cache is used only if it is an ordinary
`https` address (`URL.isSecureWeb`), checked where it enters and again where it is opened.

**Tracked means "can install it". Knowing a version is not enough.**
An app whose newest version can be seen but not installed is *check only*: it gets a notice with
a link and is never part of Update All. Don't promote a notice into the update list, and don't
hide one either.

**A catalog match by file name alone is not proof.**
Unrelated apps share file names. A match against Homebrew's catalog is *verified* only when the
cask also names the app's bundle identifier or lives on the vendor's domain. A *name-only* match
is shown for review and left out of Update All. An ambiguous match is no match.

**Prefer the app's own feed; catalogs are the fallback.**
A Sparkle or electron-updater feed is the developer's own channel. The catalog covers apps
without a feed, feeds that cannot be read, and the case where a feed has gone stale but a
verified catalog entry is newer and can deliver. Installomator's labels and GitHub releases come
after the catalog.

**No extra software for apps.**
Homebrew and `mas` are used when present and never required to check or update an app. Homebrew
is still needed for its own packages and to run casks that install from a package.

**Do not trust a second-hand version number.**
Many apps update themselves, so Homebrew's record of what it installed goes stale. Always compare
against the version read from the bundle on disk. Likewise, an App Store update is judged
successful by re-reading the installed version, because `mas` can exit 0 without installing.

**Offer an update only when it is strictly newer.**
If either version cannot be ordered, the answer is "unknown", never "outdated".

**The administrator password exists in memory for one run only.**
It is typed into the app (or the terminal), verified immediately, and handed to `sudo` through a
private named pipe read by an askpass script. It is never written to disk, logged, passed as an
argument, or placed in the environment.

**Clear the download flag only for apps Gatekeeper accepts.**
Homebrew marks every app it installs as freshly downloaded, which makes macOS prompt after every
update. The flag is removed only after `spctl --assess` passes.

**Installers are never interrupted, and the Mac is never restarted.**
Stop finishes the item in progress. Updates that need a restart are handed to System Settings.

**Nothing is silently skipped.**
An app with no update source is listed as "Not Tracked" with the reason. A failed or skipped
update says so, and why. A tool that claims to update everything has to be explicit about what it
could not check.

**Updates to TrueMacUpdater itself must be signed.**
The app has no Apple Developer ID, so Apple's code signature cannot vouch for a download. Release
archives are signed with an EdDSA key whose public half is compiled into the app. Before
replacing itself, the app checks that signature, that the archive contains TrueMacUpdater, that the
version is the one claimed and newer than the running copy, and that the code signature is intact.

**Support is offered, never requested.**
The Sponsor link is always available and the app never raises the subject itself.

## Continuous integration

Two workflows run on GitHub-hosted Macs.

- **[CI](.github/workflows/ci.yml)** runs on every push and pull request: a debug build, the
  tests, a release build of the app and the command-line tool, a check that the cask, the app and
  `install.sh` all agree on the release archive's name, and a run of `install.sh` that confirms the
  installed app opens.
- **[Homebrew](.github/workflows/homebrew.yml)** runs when a release is published or the cask
  changes. It makes sure `Casks/truemacupdater.rb` matches the latest release (correcting the
  version and checksum if not), then runs the README's install commands on a clean Mac and
  confirms the app opens without being blocked.

Releases are built and signed by hand rather than in CI, because the release signing key is
deliberately kept off GitHub.

## Testing

Tests live in `Sources/TMUSelfTest/main.swift` as a plain executable, because XCTest and Swift
Testing both require full Xcode. Run them with:

```bash
swift run tmu-selftest
```

- Add cases with `section("…") { expect(condition, "what should be true") }`.
- `expect` takes an autoclosure, which cannot `await`. For async conditions use
  `check(await …, "message")`.
- Parsers are tested against real command output. If you fix a parsing bug, add the output that
  broke it.
- The self-update tests build and sign real archives of real app bundles.

There are also live modes that exercise real network paths without touching installed software:

| Command | What it does |
| --- | --- |
| `swift run tmu-selftest --live-e2e <scratch folder> [--without <sources>] [--install]` | Runs the whole engine with a scratch folder in place of `/Applications`. Put copies of apps in it and lower a copy's version in its `Info.plist` to make it look old. `--install` updates the copies in place (only items TrueMacUpdater installs itself); `--without` leaves sources out, to exercise one at a time |
| `swift run tmu-selftest --live-sweep [n]` | Counts how many casks and Installomator labels are usable, and resolves `n` sampled labels against GitHub |
| `swift run tmu apps --without homebrew,mas` | Read-only: what a Mac without those tools would get |
| `swift run tmu-selftest --live-sparkle <app> <scratch dir>` | Downloads and fully verifies a real Sparkle update, installing into the scratch folder |
| `swift run tmu-selftest --live-selfupdate` | Shows what the release lookup finds on GitHub |
| `swift run tmu-selftest --live-selfupdate-install <archive.zip> <scratch app>` | Installs a signed release archive over a scratch copy of the app |
| `swift run tmu-selftest --live-gatekeeper <scratch app>` | Tries the download-flag clearing on a copy of an app |

To see the self-update button without a newer release existing, launch with a lower pretend
version: `open -n --env TMU_PRETEND_VERSION=1.0.0 /Applications/TrueMacUpdater.app`.
`TMU_RELEASES_REPO=owner/name` points the lookup at a fork. `TMU_SCAN_ROOTS=<folder>` makes the
app scan a scratch folder in place of the real application folders, to look at the window with
test apps; don't press Update All in that mode.

When testing on scratch copies, remember that a copy has the same bundle identifier as the real
app (so never let a run quit apps: `--live-e2e` uses the "update in the background" policy), and
that GitHub discovery needs the copy's version to be one the repository really released.

Before opening a pull request:

- `swift build` reports no errors and `swift run tmu-selftest` passes.
- `swift run tmu check` still produces a sensible list.
- A change to the interface has been looked at in the running app, not only compiled.

## Things that will trip you up

**Building without Xcode**

- `@State` does not compile: its macro plugin ships only inside Xcode. Keep view state in the
  observable `AppModel`. `@Bindable`, `@Binding`, `@Environment`, `@AppStorage` and `@FocusState`
  are fine.
- A bare `swift build -c release` fails, because the test target uses `@testable import`. Build
  release products by name, as `Scripts/build-app.sh` does.
- `TMUCore.Settings` and SwiftUI's `Settings` scene share a name. Write `SwiftUI.Settings { … }`
  for the scene.

**Running external commands**

- An app launched from Finder has almost no `PATH`. Always find tools with `Shell.locate` and run
  them through `Shell.run`.
- Nothing may wait for keyboard input. `Shell.run` connects stdin to `/dev/null`.
- `sudo` discards most environment variables, and asks for the password again for every separate
  command, because a GUI app has no terminal for it to cache against.
- `CommandLine.arguments[0]` is what was typed, not where the program lives. Use
  `Bundle.main.executableURL?.resolvingSymlinksInPath()`.
- `/usr/bin/open` passes its environment to the app it launches.

**Tool behaviour that is easy to get wrong**

- `mas outdated` under-reports without `--accurate`. But `mas update --accurate` cancels its own
  download, because accurate mode probes by starting and cancelling one. Check with `--accurate`,
  install with `--force`, one app per run.
- `mas outdated --json` prints one JSON object per line, not an array.
- `brew outdated` hides self-updating casks unless given `--greedy-auto-updates`, and can print
  plain text before its JSON.
- A cask version can carry a build after a comma (`5.4.0,30093`), and a cask can rename the app
  it installs with `target:`.
- Do not compare a cask version loosely against a bundle's build number. Some build numbers are
  timestamps that sort above any real version.
- `softwareupdate --list` splits its output across stdout and stderr.
- GitHub's API answers 404, not 403, for a private repository. It also allows only 60 requests an
  hour without an account, so release lookups use GitHub's ordinary pages instead
  (`GitHubReleases`): `/releases/latest` redirects to the newest tag, and
  `/releases/expanded_assets/<tag>` lists a release's files.
- GitHub redirects a release file to a storage host. Resolve other file names against the
  address you asked for, not the one you were redirected to.
- Which apps Homebrew installed must be asked of Homebrew (`brew info --cask --json=v2
  --installed`). The public catalog doesn't list casks from other taps and can fail to load.
- A cask with a `languages` stanza lists only its default language in the catalog; installing
  that file over a localized app would be wrong, so such casks are left to Homebrew.
- A cask's uninstall and zap rules name helpers, launch agents and sibling apps as well as the
  app itself. A bundle identifier found there is evidence only together with something else.
- Apple's lookup lists an app sold for Mac and iPhone together as `software`, not
  `mac-software`, and that listing's minimum system is the iPhone's.
- A disk image has no reliable signature at its start (`file` may call it bzip2 or zlib data).
  Ask `hdiutil imageinfo`.

**Verifying downloads**

- The team identifier in a code signature is text the signer wrote. An ad-hoc signature can carry
  any value and still pass `codesign --verify`. Prove who signed something with
  `CodeSignature.isSigned(at:byTeam:)`.
- An address from a feed, catalog or cache may use any scheme. Check `URL.isSecureWeb` before
  showing or opening it.
- A feed can answer 200 with a web page (a parked domain). No entries means "couldn't be read",
  never "up to date".
- Installomator labels are shell code. Read them as text and treat anything computed by a
  command, or set under a condition you can't decide, as unknown. Its custom version rule,
  `appCustomVersion(){ … }`, is a function, not an assignment.

**The interface**

- Engine callbacks arrive off the main thread. Forward them with `DispatchQueue.main.async`, which
  preserves order; a `Task` per event does not.
- Presenting a sheet while an alert is still closing silently does nothing.

**Packaging**

- Every route that installs the app has to avoid macOS's download flag, because the app is not
  notarized. Homebrew adds the flag to cask downloads, so the cask removes it; `curl` and the
  app's own updater never add it. A file a person downloads in a browser always carries it.
- Homebrew's cask rules change. This repository's cask uses `postflight_steps` (the older
  `postflight` block is deprecated), and Homebrew only loads a cask from a non-official tap once it
  is trusted, which a fully qualified `brew install --cask user/tap/cask` does. Check
  `$(brew --repository)/docs/Cask-Cookbook.md` before changing it.
- SF Symbols may not be used in an app icon. The icon is drawn from plain shapes in
  `Scripts/make-icon.swift`.

## Adding an update source

There are two kinds of source.

**A source for apps** (another feed format, another catalog) answers "is there a newer version
of this app, and where?":

1. Add `Sources/TMUCore/Providers/<Name>.swift` with a `check` that returns a `Finding`:
   `.current`, `.update(Download)` or `.notice(version:page:)`. Keep parsing in `static`
   functions so it can be tested without the network.
2. Add a case to `Download.Origin` and, if apps can be tracked through it, to `AppManagement`.
3. Give it a step in `AppResolver.resolve`, with the evidence that ties the source to the app
   written down next to it. Add it to `Engine.SourceKind` so tests can switch it off.
4. Do **not** write an installer. `Installer` takes the `Download`.
5. Add self-tests for the parser and the matching rule, and run it end to end with
   `tmu-selftest --live-e2e`.

**A source for something else** (another package manager):

1. Add `Sources/TMUCore/Providers/<Name>.swift`: a small type that locates its tool, lists what
   is outdated, and installs one thing. Keep parsing in a `static` function so it can be tested
   without the tool installed.
2. Add a case to `Source` and to `UpdateMethod` in `Models.swift`.
3. In `Engine.check`, add a task that turns the provider's results into `UpdateItem`s. Report
   failure as a `SourceIssue`; never throw out of the check.
4. In `Engine.update`, give the new method a place in the order and handle it in `install`.
5. Add an icon for the source in `ItemIcon` (`Sources/TMUApp/Lists.swift`).
6. Add self-tests for the parser, using real output from the tool.

## Submitting a change

- Open an issue first for anything that changes behaviour, so the approach can be agreed before
  you write it. The [issue forms](https://github.com/CubWatson/TrueMacUpdater/issues/new/choose)
  cover problems, apps that aren't handled, and ideas.
- Keep a pull request to one change. Describe what it does, why, and how you tested it.
- Match the surrounding code: small focused types, doc comments that explain *why*, and
  user-facing text in plain language.
- Add a line to [CHANGELOG.md](CHANGELOG.md) for anything a user would notice.
- By contributing you agree that your contribution is licensed under the project's
  [MIT license](LICENSE).

## Releasing (maintainers)

Releases are signed with a private key that is not in the repository. Installed copies accept
updates signed with that key only, so it must be backed up and never shared or committed. If it is
lost, existing installs can no longer update themselves and the next version has to be installed
by hand.

1. Set `Engine.version` in `Sources/TMUCore/Engine.swift`. It is the only place the version is
   written; the build script stamps it into the app, and the command-line tool prints it.
2. Add a section to `CHANGELOG.md`, or rename "Unreleased" to the new version and date. Then
   update [Where things stand](#where-things-stand) at the top of this file.
3. Run `swift run tmu-selftest`, then `Scripts/build-app.sh`.
4. Run `Scripts/make-release.sh`. It builds the app, archives it as
   `dist/TrueMacUpdater-<version>.zip`, signs that (`….zip.sig`), and writes the new version and
   checksum into `Casks/truemacupdater.rb`. If it stops because there is no signing key, do not
   work around it.
5. Commit the cask, tag `v<version>`, and push both.
6. Publish a GitHub release for that tag with **both files from the same run** attached.
   Rebuilding changes the archive, and with it the signature and the cask's checksum.

Older releases stay. Don't delete a release or its tag, and don't rewrite `main`: add commits on
top. The newest release must be the one GitHub marks as "Latest", because the app's updater,
`install.sh` and the Homebrew workflow all ask for that one.

Publishing starts the Homebrew workflow, which double-checks the cask against the published
archive (and corrects it if they differ), then installs the release on a clean Mac. Watch that run
go green before announcing a release.

The archive's name is part of the release format. The cask, `install.sh` and the app's updater
each build `TrueMacUpdater-<version>.zip` from the version; CI checks that they agree.

The app is ad-hoc signed, not notarized, so macOS blocks a copy downloaded in a web browser.
Both install routes avoid that: the Homebrew cask removes the download flag after installing
(Homebrew adds it to every cask download), and `install.sh` downloads with `curl`, which never adds
it. That is also why releases ship a plain archive for those tools to fetch, and no disk image for
people to download by hand. A real fix needs an Apple Developer ID and notarization. When changing `install.sh`, test it the way
people run it: `cat install.sh | bash`, over an existing install, and over a copy macOS has
blocked. `TMU_INSTALL_DIR`, `TMU_VERSION` and `TMU_NO_OPEN=1` help with testing.

## Working on issues

New issues arrive labelled `needs triage`. Labels in use:

| Label | Meaning |
| --- | --- |
| `bug`, `enhancement`, `app support`, `question`, `documentation`, `accessibility` | What kind of issue it is. `app support` means one specific app isn't detected or updated correctly |
| `needs triage`, `needs info`, `confirmed` | Where it stands |
| `area: …` | Which part of the project it touches |
| `good first issue`, `help wanted` | Good places to start contributing |
| `duplicate`, `not a problem`, `not planned` | Why it was closed |

`app support` issues are usually the quickest to fix: they tend to come down to a matching rule in
`CaskCatalog.swift` or a quirk of one app's update feed, and they make a good first contribution.

## Reporting a security problem

Please do not open a public issue for a vulnerability. [SECURITY.md](SECURITY.md) explains how to
report one privately.
