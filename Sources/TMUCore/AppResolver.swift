import Foundation

/// Loads Installomator's labels at most once per check, and only if some app needs them.
actor InstallomatorLoader {
    private var task: Task<InstallomatorCatalog?, Never>?
    /// Why the labels could not be loaded, when they couldn't.
    private(set) var failure: String?

    func catalog() async -> InstallomatorCatalog? {
        if let task { return await task.value }
        let load = Task<InstallomatorCatalog?, Never> {
            do {
                return try await InstallomatorCatalog.load()
            } catch {
                self.record(error.localizedDescription)
                return nil
            }
        }
        task = load
        return await load.value
    }

    private func record(_ message: String) { failure = message }
}

/// Decides, for one app that did not come from the App Store, where its updates come from.
///
/// The sources are tried in a fixed order and the first one that can answer wins:
///
/// 1. a launcher for another program (not an app of its own);
/// 2. part of macOS;
/// 3. installed by Homebrew;
/// 4. the app's own Sparkle feed (Info.plist, saved settings, or inside the executable);
/// 5. the app's own electron-updater feed;
/// 6. Homebrew's catalog;
/// 7. an Installomator label;
/// 8. the app's own GitHub releases;
/// 9. nothing: Not Tracked, with the reason.
///
/// Sources 4 to 8 either lead to an update TrueMacUpdater installs itself (the app is tracked),
/// or only to the knowledge that a newer version exists (the app is check-only).
struct AppResolver: Sendable {
    struct Resolution: Sendable {
        var record: AppRecord
        var item: UpdateItem?
        /// The Homebrew cask that manages this app, when one does.
        var homebrewToken: String?
    }

    var hasHomebrew: Bool
    var catalog: CaskCatalog?
    /// Lower-cased file name → token, for casks Homebrew itself installed.
    var caskForApp: [String: String]
    var outdatedCasks: [String: Homebrew.Outdated.Entry]
    var labels: InstallomatorLoader
    var disabled: Set<Engine.SourceKind> = []
    /// Bundle identifiers that more than one scanned app carries ("Foo.app" beside "Foo 2.app").
    /// Their items are identified by path, so two rows never share an id.
    var sharedBundleIDs: Set<String> = []

    func resolve(_ app: InstalledApp) async -> Resolution {
        let itemID: String
        if let bundleID = app.bundleID, !sharedBundleIDs.contains(bundleID) {
            itemID = "app:\(bundleID)"
        } else {
            itemID = "app:\(app.path)"
        }

        func record(_ management: AppManagement, _ status: AppStatus, link: URL? = nil) -> AppRecord {
            AppRecord(path: app.path, name: app.name, bundleID: app.bundleID, version: app.version,
                      management: management, status: status, link: link)
        }
        func item(
            _ version: String, _ method: UpdateMethod, confidence: MatchConfidence = .verified,
            homepage: URL? = nil, note: String? = nil, fallback: Download? = nil
        ) -> UpdateItem {
            UpdateItem(
                id: itemID, name: app.name, source: .application,
                installedVersion: app.version, availableVersion: version, method: method,
                appPath: app.path, bundleID: app.bundleID, confidence: confidence,
                homepage: Self.secure(homepage), note: note, fallback: fallback)
        }
        /// A newer version TrueMacUpdater can only point to. The link is shown and opened only
        /// when it is an ordinary https address. A source that names a newer version but gives
        /// no such address is reported as that, without pretending either way.
        func notice(_ version: String, page: URL?, source: String, homepage: URL? = nil, why: String) -> Resolution {
            guard let page = Self.secure(page) ?? Self.secure(homepage) else {
                return Resolution(record: record(
                    .checkOnly(source: source),
                    .unknown(reason: "Version \(version) is out, but its source gave no secure address for it")))
            }
            return Resolution(
                record: record(.checkOnly(source: source), .updateAvailable(version: version), link: page),
                item: item(version, .manual(page: page), homepage: homepage, note: why))
        }

        // 1. A launcher whose program lives somewhere else updates with that program.
        if let target = app.externalExecutable {
            let owner = (target as NSString).lastPathComponent
            return Resolution(record: record(.helper(of: owner), .unknown(reason: "")))
        }

        // 2. Part of macOS.
        if app.isSystemApp { return Resolution(record: record(.system, .upToDate)) }

        // 3. Installed through Homebrew: Homebrew keeps managing it.
        if let token = caskForApp[app.fileName.lowercased()] {
            guard let entry = outdatedCasks[token] else {
                return Resolution(record: record(.homebrew(token: token), .upToDate), homebrewToken: token)
            }
            let available = Engine.visibleVersion(entry.current)
            // The app may have updated itself since Homebrew last looked.
            if let installed = app.version, Version(installed).isComparable, Version(installed) >= Version(available) {
                return Resolution(record: record(.homebrew(token: token), .upToDate), homebrewToken: token)
            }
            return Resolution(
                record: record(.homebrew(token: token), .updateAvailable(version: available)),
                item: item(available, .brewCask(token: token), homepage: catalog?.cask(token)?.homepage),
                homebrewToken: token)
        }

        /// Installing anything itself needs a developer team to hold the download to…
        let hasTeam = app.teamID != nil
        /// …or, for the app's own Sparkle feed, the developer's key inside the app.
        let hasFeedKey = Sparkle.edKey(app.sparklePublicKey) != nil
        let unsignedWhy = "\(app.name) isn’t signed by an identified developer, so TrueMacUpdater can’t verify a download for it."

        let match = disabled.contains(.catalog) ? nil : catalog?.match(app)
        let verifiedCask = match?.confidence == .verified ? match?.cask : nil
        /// A verified catalog entry positively knows a newer version than the installed one,
        /// **and** the catalog step can actually deliver it on this Mac.
        var catalogDeliversNewer: Bool {
            guard let cask = verifiedCask, cask.supportsThisMac,
                  CaskCatalog.isOutdated(app: app, cask: cask) == true else { return false }
            return (cask.directDownload != nil && hasTeam) || hasHomebrew
        }
        /// A verified catalog download TrueMacUpdater could install in place of a feed's.
        var catalogDownload: Download? {
            guard hasTeam, let cask = verifiedCask, CaskCatalog.isOutdated(app: app, cask: cask) == true else { return nil }
            return cask.directDownload
        }
        /// What to report if no later source can do better. A source that is known but could
        /// not answer this time, or a weaker answer kept in case nothing stronger turns up.
        var fallback: Resolution?

        // 4. The developer's own Sparkle feed.
        if !disabled.contains(.sparkle), let feed = app.sparkleFeed ?? FeedDiscovery.sparkleFeed(for: app) {
            var subject = app
            subject.sparkleFeed = feed
            do {
                if let update = try await Sparkle.check(subject) {
                    let isPackage = ["pkg", "mpkg"].contains(update.downloadURL.pathExtension.lowercased())
                    if !isPackage, hasTeam || hasFeedKey {
                        return Resolution(
                            record: record(.sparkle, .updateAvailable(version: update.shortVersion)),
                            item: item(update.shortVersion, .sparkle(update), homepage: verifiedCask?.homepage,
                                       fallback: catalogDownload))
                    }
                    // The feed's download can't be installed by TrueMacUpdater: it is an installer
                    // package, or nothing in the app lets a download be verified. If the catalog
                    // can deliver the update, step 6 does; otherwise it is a notice.
                    if !catalogDeliversNewer {
                        return notice(update.shortVersion, page: update.downloadURL, source: "Developer’s update feed",
                                      homepage: verifiedCask?.homepage,
                                      why: isPackage
                                        ? "This update comes as an installer package, which TrueMacUpdater doesn’t run. Download it and open it yourself."
                                        : unsignedWhy + " Get version \(update.shortVersion) yourself.")
                    }
                } else if !catalogDeliversNewer {
                    // A feed can go stale when a developer moves it. Only when Homebrew positively
                    // knows a newer version of this exact app, and can deliver it, does the
                    // catalog step below overrule the feed.
                    return Resolution(record: record(.sparkle, .upToDate))
                }
            } catch {
                fallback = Resolution(record: record(
                    .sparkle, .unknown(reason: "Its update feed couldn’t be read (\(error.localizedDescription))")))
            }
        }

        // 5. The developer's own electron-updater feed.
        if !disabled.contains(.electron), app.electronUpdateFile != nil {
            do {
                switch try await ElectronFeed.check(app) {
                case .update(let download) where hasTeam:
                    return Resolution(
                        record: record(.electron, .updateAvailable(version: download.version)),
                        item: item(download.version, .download(download), homepage: verifiedCask?.homepage))
                case .update(let download):
                    if !catalogDeliversNewer {
                        return notice(download.version, page: download.url, source: "Developer’s update feed",
                                      homepage: verifiedCask?.homepage, why: unsignedWhy + " Get version \(download.version) yourself.")
                    }
                case .notice(let version, let page):
                    if !catalogDeliversNewer {
                        return notice(version, page: page, source: "Developer’s update feed", homepage: verifiedCask?.homepage,
                                      why: "The developer’s feed lists version \(version), but not as a download TrueMacUpdater can install.")
                    }
                case .current:
                    if !catalogDeliversNewer { return Resolution(record: record(.electron, .upToDate)) }
                }
            } catch let error as ElectronFeed.FeedError where error.unsupported {
                // A private feed, or a kind TrueMacUpdater can't read: try the other sources.
            } catch {
                fallback = fallback ?? Resolution(record: record(
                    .electron, .unknown(reason: "Its update feed couldn’t be read (\(error.localizedDescription))")))
            }
        }

        // 6. Homebrew's catalog.
        if let match {
            let cask = match.cask
            let management = AppManagement.catalog(token: cask.token, confidence: match.confidence)
            let nameOnlyNote = match.confidence == .nameOnly
                ? "Matched to Homebrew’s “\(cask.token)” by name only. Check it’s the same app before updating."
                : nil
            let available = cask.comparableVersion
            var answer: Resolution?

            if let outdated = CaskCatalog.isOutdated(app: app, cask: cask) {
                if let download = cask.directDownload, hasTeam {
                    // One app in a plain archive: TrueMacUpdater installs it itself, verified.
                    answer = outdated
                        ? Resolution(
                            record: record(management, .updateAvailable(version: available)),
                            item: item(available, .download(download), confidence: match.confidence,
                                       homepage: cask.homepage, note: nameOnlyNote))
                        : Resolution(record: record(management, .upToDate))
                } else if !cask.supportsThisMac {
                    answer = Resolution(record: record(management, outdated
                        ? .unknown(reason: "The newest version doesn’t support this Mac")
                        : .upToDate))
                } else if hasHomebrew {
                    // An installer package or a cask with install steps: Homebrew knows how to run it.
                    answer = outdated
                        ? Resolution(
                            record: record(management, .updateAvailable(version: available)),
                            item: item(available, .brewAdopt(token: cask.token), confidence: match.confidence,
                                       homepage: cask.homepage,
                                       note: nameOnlyNote ?? "Installs through Homebrew, which manages this app from then on."))
                        : Resolution(record: record(management, .upToDate))
                } else if match.confidence == .verified, Self.secure(cask.url) ?? Self.secure(cask.homepage) != nil {
                    // No Homebrew to run the installer. A verified match can still say what is new
                    // and where it is; a name-only match is not enough to point anyone at a download.
                    answer = outdated
                        ? notice(available, page: cask.url, source: "Homebrew catalog", homepage: cask.homepage,
                                 why: cask.isSingleApp
                                    ? unsignedWhy + " Get version \(available) yourself."
                                    : "This app installs from an installer package, which TrueMacUpdater doesn’t run. Download version \(available) and open it yourself.")
                        : Resolution(record: record(.checkOnly(source: "Homebrew catalog"), .upToDate))
                }
            } else if match.confidence == .verified || hasHomebrew {
                fallback = fallback ?? Resolution(record: record(
                    management, .unknown(reason: "Its version can’t be compared")))
            }

            if let answer {
                // A verified match is the answer. A name-only match is kept in reserve: a label
                // or a repository that can prove it is this app's is the better source.
                if match.confidence == .verified { return answer }
                fallback = fallback ?? answer
            }
        }

        // 7. An Installomator label for this app, by name and developer team.
        if !disabled.contains(.installomator), hasTeam, !app.isAppleApp,
           let catalog = await labels.catalog(), let label = catalog.match(app) {
            do {
                if let finding = try await catalog.check(label, for: app) {
                    let tracked = AppManagement.installomator(label: label.key)
                    switch finding {
                    case .current:
                        return Resolution(record: record(
                            label.isInstallable ? tracked : .checkOnly(source: "Installomator"), .upToDate))
                    case .update(let download):
                        return Resolution(
                            record: record(tracked, .updateAvailable(version: download.version)),
                            item: item(download.version, .download(download)))
                    case .notice(let version, let page):
                        return notice(version, page: page, source: "Installomator",
                                      why: "Version \(version) is out, but not as a download TrueMacUpdater can install. Get it from the page.")
                    }
                }
            } catch {
                fallback = fallback ?? Resolution(record: record(
                    label.isInstallable ? .installomator(label: label.key) : .checkOnly(source: "Installomator"),
                    .unknown(reason: "Its release page couldn’t be reached")))
            }
        }

        // 8. The app's own GitHub releases.
        if !disabled.contains(.github), !app.isAppleApp, let installed = app.version, Version(installed).isComparable {
            do {
                let mentioned = FeedDiscovery.gitHubRepositories(mentionedBy: app)
                if let release = try await GitHubReleases.discover(app, mentioned: mentioned) {
                    let asset = GitHubReleases.pickMacAsset(
                        try await GitHubReleases.assets(of: release), appName: app.name, isArm: Self.isArm)
                    // Installing needs a download and a developer team to hold it to.
                    let installable = asset != nil && hasTeam
                    let management: AppManagement = installable
                        ? .github(repository: release.repository)
                        : .checkOnly(source: "GitHub releases")
                    guard Version(release.version).isComparable else {
                        return Resolution(record: record(management, .unknown(reason: "Its newest release can’t be compared")))
                    }
                    guard Version(release.version) > Version(installed) else {
                        return Resolution(record: record(management, .upToDate))
                    }
                    if installable, let asset {
                        let download = Download(url: asset, version: release.version, origin: .github(repository: release.repository))
                        return Resolution(
                            record: record(management, .updateAvailable(version: release.version)),
                            item: item(release.version, .download(download), homepage: release.page))
                    }
                    return notice(release.version, page: release.page, source: "GitHub releases",
                                  why: "Version \(release.version) is published on GitHub (\(release.repository)), but not as a download TrueMacUpdater can install.")
                }
            } catch {
                // GitHub could not be reached. If the app's repository is already known, say that;
                // otherwise this was only a search, and the app is reported as it would be without it.
                if GitHubReleases.knownRepository(for: app) != nil {
                    fallback = fallback ?? Resolution(record: record(
                        .checkOnly(source: "GitHub releases"), .unknown(reason: "GitHub couldn’t be reached")))
                }
            }
        }

        // 9. Nothing answered.
        if let fallback { return fallback }
        return Resolution(record: record(.untracked(reason: Self.untrackedReason(app)), .unknown(reason: "")))
    }

    /// Why an app has no source, in words that say what is actually true of it.
    static func untrackedReason(_ app: InstalledApp) -> String {
        if app.isAppleApp { return "An Apple app from outside the App Store; Apple updates it" }
        switch app.updater {
        case .sparkle?: return "Updates itself (Sparkle); its update feed isn’t published"
        case .squirrel?: return "Updates itself (Squirrel); it has no public update feed"
        case .electronBuilder?: return "Updates itself; its update feed can’t be read from outside the app"
        case .mozilla?, .google?: return "Updates itself (\(app.updater!.displayName))"
        case nil: return "No known update source"
        }
    }

    private static func secure(_ url: URL?) -> URL? {
        guard let url, url.isSecureWeb else { return nil }
        return url
    }

    static var isArm: Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }
}
