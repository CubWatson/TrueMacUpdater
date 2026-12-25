import SwiftUI
import TMUCore

// MARK: - Updates tab

struct UpdatesList: View {
    @Bindable var model: AppModel

    var body: some View {
        if model.result == nil || (model.isChecking && model.offered.isEmpty) {
            CheckingView(model: model)
        } else if model.offered.isEmpty && model.needsReview.isEmpty && model.notices.isEmpty
                    && model.ignoredUpdates.isEmpty && issues.isEmpty {
            AllClearView(model: model)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    ForEach(issues, id: \.self) { IssueBanner(issue: $0) }

                    // The "all clear" seal would contradict a list of newer versions right below it.
                    // So would it next to a source that couldn't be checked.
                    if model.offered.isEmpty, model.notices.isEmpty, issues.isEmpty {
                        AllClearView(model: model).frame(height: 220)
                    }

                    ForEach(Source.allCases, id: \.self) { source in
                        let items = model.offered.filter { $0.source == source }
                        if !items.isEmpty {
                            SectionCard(title: source.title, count: items.count) {
                                ForEach(items) { item in
                                    UpdateRow(model: model, item: item, kind: .offered)
                                    if item.id != items.last?.id { Divider().padding(.leading, 64) }
                                }
                            }
                        }
                    }

                    if !model.notices.isEmpty {
                        SectionCard(
                            title: "Update These Yourself", count: model.notices.count,
                            caption: "A newer version of these is out, but TrueMacUpdater can’t install it. Each one opens where the new version is. They’re left out of Update All."
                        ) {
                            ForEach(model.notices) { item in
                                UpdateRow(model: model, item: item, kind: .notice)
                                if item.id != model.notices.last?.id { Divider().padding(.leading, 64) }
                            }
                        }
                    }

                    if !model.needsReview.isEmpty {
                        SectionCard(
                            title: "Needs Your Review", count: model.needsReview.count,
                            caption: "Each of these needs a decision from you first; the line under its name says why. They’re left out of Update All."
                        ) {
                            ForEach(model.needsReview) { item in
                                UpdateRow(model: model, item: item, kind: .review)
                                if item.id != model.needsReview.last?.id { Divider().padding(.leading, 64) }
                            }
                        }
                    }

                    if !model.ignoredUpdates.isEmpty {
                        SectionCard(title: "Ignored", count: model.ignoredUpdates.count) {
                            ForEach(model.ignoredUpdates) { item in
                                UpdateRow(model: model, item: item, kind: .ignored)
                                if item.id != model.ignoredUpdates.last?.id { Divider().padding(.leading, 64) }
                            }
                        }
                    }
                }
                .padding(24)
            }
        }
    }

    private var issues: [SourceIssue] { model.result?.issues ?? [] }
}

/// Shown during the very first check, while there is nothing else to show.
struct CheckingView: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Source.allCases, id: \.self) { source in
                if let progress = model.sourceProgress[source] {
                    HStack(spacing: 12) {
                        Group {
                            switch progress {
                            case .checking:
                                ProgressView().controlSize(.small)
                            case .done:
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            case .failed:
                                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            }
                        }
                        .frame(width: 20)
                        Text(source.title)
                        Spacer()
                        if case .done(let count) = progress {
                            Text(count == 0 ? "Up to date" : "\(count) update\(count == 1 ? "" : "s")")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.body)
                }
            }
        }
        .frame(maxWidth: 320)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.default, value: model.sourceProgress)
    }
}

struct AllClearView: View {
    let model: AppModel

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 52))
                .foregroundStyle(.green)
                .symbolRenderingMode(.hierarchical)
            Text("Everything is up to date")
                .font(.title2.weight(.semibold))
            if let result = model.result {
                Text("TrueMacUpdater checked \(result.trackedCount) apps, packages and system components.")
                    .foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }
}

struct IssueBanner: View {
    let issue: SourceIssue

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text("\(issue.source.title): \(issue.message)")
                if let suggestion = issue.suggestion {
                    Text(suggestion)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
    }
}

struct SectionCard<Content: View>: View {
    let title: String
    let count: Int
    var caption: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title).font(.headline)
                Text("\(count)").font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
            }
            .padding(.horizontal, 4)
            if let caption {
                Text(caption)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 0) { content }
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(nsColor: .separatorColor).opacity(0.6)))
        }
    }
}

// MARK: - Update row

struct UpdateRow: View {
    enum Kind { case offered, review, ignored, notice }

    @Bindable var model: AppModel
    let item: UpdateItem
    let kind: Kind

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                ItemIcon(appPath: item.appPath, source: item.source)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    versions
                        .font(.callout)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Badge(text: item.method.badge)
                trailing
                    .frame(minWidth: 92, alignment: .trailing)
            }
            if let note = item.note, kind != .ignored, !isFinished {
                Text(note)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 52)
                    .padding(.top, 4)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.expanded.contains(item.id) { details }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .contextMenu { menu }
    }

    private var state: AppModel.RowState { model.state(item) }

    private var isFinished: Bool {
        if case .finished = state { return true }
        return false
    }

    @ViewBuilder private var versions: some View {
        switch (item.installedVersion, item.availableVersion) {
        case let (from?, to?):
            (Text(from).foregroundStyle(.secondary)
                + Text("  →  ").foregroundStyle(.tertiary)
                + Text(to).foregroundStyle(.primary))
                .monospacedDigit()
        case let (nil, to?):
            Text("Version \(to)").foregroundStyle(.secondary)
        default:
            Text("Update available").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var trailing: some View {
        switch state {
        case .idle:
            switch kind {
            case .offered, .review:
                Button(item.method.isHandOff ? "Open…" : "Update") { model.requestUpdate([item]) }
                    .disabled(model.isBusy)
            case .notice:
                Button(noticeTitle) { model.openNotice(item) }
                    .help(noticePage?.absoluteString ?? "")
            case .ignored:
                Button("Stop Ignoring") { model.stopIgnoring(item.id) }
            }
        case .queued:
            Text("Waiting").foregroundStyle(.secondary)
        case .running:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Updating").foregroundStyle(.secondary)
            }
        case .finished(let outcome):
            OutcomeLabel(outcome: outcome) { toggleDetails() }
        }
    }

    @ViewBuilder private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            if case .finished(let outcome) = state {
                switch outcome {
                case .failed(let reason), .skipped(let reason), .handedOff(let reason):
                    Text(reason)
                        .font(.callout)
                        .foregroundStyle(outcome.isSuccess ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                case .updated:
                    EmptyView()
                }
            }
            let lines = model.itemLogs[item.id] ?? []
            if !lines.isEmpty {
                ScrollView {
                    Text(lines.suffix(60).joined(separator: "\n"))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(maxHeight: 130)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            }
            if case .finished(let outcome) = state, !outcome.isSuccess {
                HStack {
                    Button("Try Again") { model.requestUpdate([item]) }.disabled(model.isBusy)
                    if case .appStore = item.method {
                        Button("Open App Store") { NSWorkspace.shared.open(AppStore.updatesPageURL) }
                    }
                    if let path = item.appPath {
                        Button("Open \(item.name)") { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                    }
                }
                .controlSize(.small)
            }
        }
        .padding(.leading, 52)
        .padding(.top, 8)
    }

    /// Where a check-only update is.
    private var noticePage: URL? {
        if case .manual(let page) = item.method { return page }
        return nil
    }

    /// "Download" when the link is the file itself, otherwise "Open Page".
    private var noticeTitle: String {
        let kind = noticePage?.pathExtension.lowercased() ?? ""
        return ["dmg", "pkg", "mpkg", "zip"].contains(kind) ? "Download" : "Open Page"
    }

    private func toggleDetails() {
        if model.expanded.contains(item.id) { model.expanded.remove(item.id) } else { model.expanded.insert(item.id) }
    }

    @ViewBuilder private var menu: some View {
        if kind == .ignored {
            Button("Stop Ignoring") { model.stopIgnoring(item.id) }
        } else if kind == .notice {
            Button(noticeTitle) { model.openNotice(item) }
            if let page = noticePage {
                Button("Copy Link") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(page.absoluteString, forType: .string)
                }
            }
            Button("Ignore Updates for \(item.name)") { model.ignore(item) }
        } else {
            Button("Update \(item.name)") { model.requestUpdate([item]) }.disabled(model.isBusy || isFinished)
            Button("Ignore Updates for \(item.name)") { model.ignore(item) }.disabled(model.isBusy)
        }
        Divider()
        if let path = item.appPath {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
        }
        if let homepage = item.homepage {
            Button("Visit Website") { if homepage.isSecureWeb { NSWorkspace.shared.open(homepage) } }
        }
        if !(model.itemLogs[item.id] ?? []).isEmpty {
            Button(model.expanded.contains(item.id) ? "Hide Details" : "Show Details") { toggleDetails() }
        }
    }
}

struct OutcomeLabel: View {
    let outcome: UpdateOutcome
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                Text(title)
            }
            .foregroundStyle(color)
        }
        .buttonStyle(.plain)
        .help("Show details")
    }

    private var title: String {
        switch outcome {
        case .updated: return "Updated"
        case .handedOff: return "Opened"
        case .skipped: return "Skipped"
        case .failed: return "Failed"
        }
    }

    private var symbol: String {
        switch outcome {
        case .updated: return "checkmark.circle.fill"
        case .handedOff: return "arrow.up.forward.circle.fill"
        case .skipped: return "minus.circle.fill"
        case .failed: return "exclamationmark.circle.fill"
        }
    }

    private var color: Color {
        switch outcome {
        case .updated: return .green
        case .handedOff: return .accentColor
        case .skipped: return .orange
        case .failed: return .red
        }
    }
}

struct Badge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Color(nsColor: .quaternaryLabelColor).opacity(0.5), in: Capsule())
            .lineLimit(1)
            .fixedSize()
    }
}

struct ItemIcon: View {
    let appPath: String?
    let source: Source

    var body: some View {
        Group {
            if let appPath, FileManager.default.fileExists(atPath: appPath) {
                Image(nsImage: IconCache.icon(for: appPath))
                    .resizable()
                    .interpolation(.high)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 9).fill(Color.accentColor.opacity(0.12))
                    Image(systemName: symbol)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                }
                .padding(3)
            }
        }
        .frame(width: 40, height: 40)
        .accessibilityHidden(true)
    }

    private var symbol: String {
        switch source {
        case .system: return "apple.logo"
        case .appStore: return "bag.fill"
        case .application: return "app.dashed"
        case .homebrew: return "shippingbox.fill"
        case .npm, .pnpm: return "cube.fill"
        }
    }
}

enum IconCache {
    private static let cache = NSCache<NSString, NSImage>()

    static func icon(for path: String) -> NSImage {
        if let cached = cache.object(forKey: path as NSString) { return cached }
        let image = NSWorkspace.shared.icon(forFile: path)
        image.size = NSSize(width: 80, height: 80)
        cache.setObject(image, forKey: path as NSString)
        return image
    }
}

// MARK: - All Apps tab

struct AppsList: View {
    let model: AppModel

    var body: some View {
        if let result = model.result {
            let tracked = result.apps.filter { $0.management.isTracked }
            let checkOnly = result.apps.filter { $0.management.isCheckOnly }
            let elsewhere = result.apps.filter { $0.management.isUpdatedElsewhere }
            let untracked = result.apps.filter {
                !$0.management.isTracked && !$0.management.isCheckOnly && !$0.management.isUpdatedElsewhere
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    if !untracked.isEmpty {
                        SectionCard(
                            title: "Not Tracked", count: untracked.count,
                            caption: "TrueMacUpdater couldn’t find an update source for these. Most update themselves; otherwise update them from inside the app."
                        ) {
                            ForEach(untracked) { app in
                                AppRow(app: app)
                                if app.id != untracked.last?.id { Divider().padding(.leading, 64) }
                            }
                        }
                    }
                    if !checkOnly.isEmpty {
                        SectionCard(
                            title: "Check Only", count: checkOnly.count,
                            caption: "TrueMacUpdater can see the latest version of these but can’t install it. When one is out of date, it links to where the new version is."
                        ) {
                            ForEach(checkOnly) { app in
                                AppRow(app: app)
                                if app.id != checkOnly.last?.id { Divider().padding(.leading, 64) }
                            }
                        }
                    }
                    SectionCard(title: "Tracked", count: tracked.count) {
                        ForEach(tracked) { app in
                            AppRow(app: app)
                            if app.id != tracked.last?.id { Divider().padding(.leading, 64) }
                        }
                    }
                    if !elsewhere.isEmpty {
                        SectionCard(
                            title: "Updated by Another Program", count: elsewhere.count,
                            caption: "Launchers, web apps, Setapp apps, and apps that came with another one. The program each belongs to keeps it current."
                        ) {
                            ForEach(elsewhere) { app in
                                AppRow(app: app)
                                if app.id != elsewhere.last?.id { Divider().padding(.leading, 64) }
                            }
                        }
                    }
                }
                .padding(24)
            }
        } else {
            CheckingView(model: model)
        }
    }
}

struct AppRow: View {
    let app: AppRecord

    var body: some View {
        HStack(spacing: 12) {
            ItemIcon(appPath: app.iconPath ?? app.path, source: .application)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name).font(.body.weight(.medium)).lineLimit(1)
                Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            status
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .contextMenu {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: app.path)]) }
            Button("Open \(app.name)") { NSWorkspace.shared.open(URL(fileURLWithPath: app.path)) }
            if let link = app.link {
                Button("Open the New Version’s Page") { if link.isSecureWeb { NSWorkspace.shared.open(link) } }
            }
        }
    }

    private var detail: String {
        let version = app.version.map { "Version \($0)" } ?? "Unknown version"
        switch app.management {
        case .untracked(let reason): return "\(version) · \(reason)"
        case .helper(let owner): return "\(version) · Opens “\(owner)” and updates with it"
        case .companion(let owner): return "\(version) · Comes with \(owner) and updates with it"
        case .checkOnly(let source): return "\(version) · Latest version from \(source)"
        default: return "\(version) · \(app.management.label)"
        }
    }

    @ViewBuilder private var status: some View {
        switch app.status {
        case .upToDate:
            Label("Up to date", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .updateAvailable(let version):
            if let link = app.link {
                Button("Get \(version)") { if link.isSecureWeb { NSWorkspace.shared.open(link) } }
                    .controlSize(.small)
                    .help(link.absoluteString)
            } else {
                Label(version, systemImage: "arrow.down.circle.fill")
                    .foregroundStyle(Color.accentColor)
            }
        case .unknown(let reason):
            if app.management.isUpdatedElsewhere {
                EmptyView()
            } else if app.management.isTracked {
                Label(reason.isEmpty ? "Unknown" : reason, systemImage: "questionmark.circle")
                    .foregroundStyle(.secondary)
            } else {
                Button("Open") { NSWorkspace.shared.open(URL(fileURLWithPath: app.path)) }
                    .controlSize(.small)
            }
        }
    }
}
