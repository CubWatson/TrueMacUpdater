# Security

TrueMacUpdater installs software and handles an administrator password, so security reports are
taken seriously.

## Reporting a problem

**Please do not open a public issue for a security problem.** Report it privately instead:

1. Go to the [Security tab](https://github.com/CubWatson/TrueMacUpdater/security) of this repository.
2. Click **Report a vulnerability**.

Or use this direct link: [report a vulnerability](https://github.com/CubWatson/TrueMacUpdater/security/advisories/new).

Please include what you found, the steps to reproduce it, and the version of TrueMacUpdater and
macOS you used. You will get a reply through that same private report.

## What counts

Anything that could let TrueMacUpdater be used against the person running it. For example:

- getting it to install something other than the genuine update for an app: a different app, the
  same app from a different developer, or an older version;
- bypassing the checks on app updates (the developer's signature, the published checksum, the
  Apple Developer team of the installed copy, Gatekeeper) or on TrueMacUpdater's own updates;
- getting it to tie an app to a source that isn't that app's (a look-alike catalog entry, label
  or GitHub repository);
- getting it to open an address that isn't an ordinary `https` web address;
- getting it to run any part of the third-party data it reads (catalogs, labels, feeds);
- exposing the administrator password;
- running commands with administrator rights that the person did not ask for.

## How updates are verified

Everything TrueMacUpdater installs itself goes through one installer
(`Sources/TMUCore/Installer.swift`). It replaces an app only when the download has the same
bundle identifier, is signed with a certificate Apple issued to the same developer team as the
installed copy, matches the developer's own signature or the checksum its source published, is
accepted by Gatekeeper where there is no developer signature, is not older than the installed
version, and runs on the Mac's macOS. [CONTRIBUTING.md](CONTRIBUTING.md#design-principles) gives
the reasoning. A way around any of these is a security problem.

## Supported versions

Fixes are made to the latest release. TrueMacUpdater can update itself, so staying current is one
click on the version number in the corner of its window.
