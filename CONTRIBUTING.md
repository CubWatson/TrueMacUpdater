# Contributing to TrueMacUpdater

Thanks for your interest. This guide covers everything needed to build the project, understand how
it is put together, and make a change that fits.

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
    AppScanner.swift    Finds application bundles on disk
    CaskCatalog.swift   Matches apps on disk to Homebrew's cask catalog
    SelfUpdate.swift    Finds and installs newer versions of TrueMacUpdater itself
    Support.swift       Settings, administrator password handling, running-app control, Gatekeeper
    Providers/          One file per update source
      Homebrew.swift      brew
      AppStore.swift      mas
      SystemUpdates.swift softwareupdate
      Sparkle.swift       Sparkle appcast feeds
      Npm.swift           npm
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
| **Source** | Where an update comes from, and how the UI groups it: `system`, `appStore`, `application`, `homebrew` (formulae), `npm` |
| **Provider** | The code that talks to one external tool |
| **Item** (`UpdateItem`) | One thing that can be updated now. Has a stable `id` |
| **Method** (`UpdateMethod`) | The concrete mechanism that installs an item |
| **Record** (`AppRecord`) | One application found on disk, with how it is managed and its status. Every app gets exactly one |
| **Catalog** | Homebrew's public list of every cask |
| **Adopt** | Install a Homebrew cask over an app that was installed by hand; Homebrew tracks it afterwards |
| **Verified / name-only** | How certain a catalog match is (see [Design principles](#design-principles)) |

Item identifiers are saved in the user's ignore list, so their formats are a compatibility
surface: `system:<label>`, `mas:<App Store id>`, `app:<bundle id>`, `cask:<token>`,
`formula:<name>`, `npm:<package>`.

## How a check works

`Engine.check` scans `/Applications` and `~/Applications`, then runs four tasks concurrently and
merges their results:

1. **System.** `softwareupdate --list`. Updates that need a restart are given a method that opens
   System Settings instead of installing.
2. **App Store.** Apps carrying an App Store receipt, checked with `mas outdated --accurate`.
3. **Homebrew and everything else.** The largest step:
   - refresh Homebrew and load the cask catalog;
   - emit items for outdated formulae;
   - classify every remaining app into exactly one record, in this order: part of macOS →
     managed by Homebrew → has its own Sparkle feed → matches the catalog → not tracked;
   - check Sparkle feeds in parallel.
4. **npm.** Globally installed packages.

Results are delivered progressively, so one slow source does not hold back the rest. A source
that fails adds an issue to the result and never fails the whole check.

## How an update run works

`Engine.update` installs items strictly one at a time, in a fixed order: Homebrew formulae, npm
packages, applications, App Store apps, then system updates as a single `softwareupdate` run.

For each application it first applies the user's open-app policy (quit and reopen, skip, or update
in place), then installs, then reports an outcome. Every item always receives a final outcome,
including when the run is stopped.

Stopping is cooperative: the engine polls a `shouldStop` closure between items and lets the one in
progress finish. It never kills an installer half-way.

## Design principles

These are the decisions most likely to matter when you change behaviour. Each comes with its
reason, because the reason is what tells you whether your change is safe.

**Never replace an app unless the replacement is proven to be the same app.**
For a download from an app's Sparkle feed, all of these must hold: the developer's EdDSA signature
verifies when the installed app embeds a key; the bundle identifier matches; the code signature is
valid; and the Apple Developer team matches the installed copy. Replacing an application is the
most dangerous thing this tool does, and these are two independent proofs, one controlled by the
developer and one by Apple.

**A catalog match by file name alone is not proof.**
Unrelated apps share file names. A match against Homebrew's catalog is *verified* only when the
cask also names the app's bundle identifier or lives on the vendor's domain. A *name-only* match
is shown for review and left out of Update All. An ambiguous match is no match.

**Prefer the app's own feed; Homebrew is the fallback.**
A Sparkle feed is the developer's own channel and leaves the app managed the way it was
installed. The catalog covers apps without a feed, feeds that cannot be read, and the case where
a feed has gone stale but a verified catalog entry is newer.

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
replacing itself, the app checks that signature, that the image contains TrueMacUpdater, that the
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
| `swift run tmu-selftest --live-sparkle <app> <scratch dir>` | Downloads and fully verifies a real Sparkle update, installing into the scratch folder |
| `swift run tmu-selftest --live-selfupdate` | Shows what the release lookup finds on GitHub |
| `swift run tmu-selftest --live-selfupdate-install <archive.zip> <scratch app>` | Installs a signed release archive over a scratch copy of the app |
| `swift run tmu-selftest --live-gatekeeper <scratch app>` | Tries the download-flag clearing on a copy of an app |

To see the self-update button without a newer release existing, launch with a lower pretend
version: `open -n --env TMU_PRETEND_VERSION=1.0.0 /Applications/TrueMacUpdater.app`.
`TMU_RELEASES_REPO=owner/name` points the lookup at a fork.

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
- GitHub's API answers 404, not 403, for a private repository.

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
2. Add a section to `CHANGELOG.md`.
3. Run `swift run tmu-selftest`, then `Scripts/build-app.sh`.
4. Run `Scripts/make-release.sh`. It builds the app, archives it as
   `dist/TrueMacUpdater-<version>.zip`, signs that (`….zip.sig`), and writes the new version and
   checksum into `Casks/truemacupdater.rb`. If it stops because there is no signing key, do not
   work around it.
5. Commit the cask, tag `v<version>`, and push both.
6. Publish a GitHub release for that tag with **both files from the same run** attached.
   Rebuilding changes the archive, and with it the signature and the cask's checksum.

Only the latest version is kept. When a new release is published, delete the previous releases
and their tags, so the Releases page always shows exactly one version.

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
