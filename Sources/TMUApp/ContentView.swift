import SwiftUI
import TMUCore

struct ContentView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HeaderView(model: model)
            Divider()
            Group {
                switch model.tab {
                case .updates: UpdatesList(model: model)
                case .apps: AppsList(model: model)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if model.showActivity {
                Divider()
                ActivityView(model: model)
                    .frame(height: 190)
            }
            Divider()
            FooterView(model: model)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .ignoresSafeArea(.container, edges: .top)
        .onAppear { if model.result == nil { model.refresh() } }
        .alert(
            "Quit open apps to update them?",
            isPresented: Binding(get: { model.runningPrompt != nil }, set: { if !$0 { model.runningPrompt = nil } }),
            presenting: model.runningPrompt
        ) { prompt in
            Button("Quit and Update") { model.start(prompt.items, policy: .quitAndReopen) }
                .keyboardShortcut(.defaultAction)
            Button("Skip Open Apps") { model.start(prompt.items, policy: .skip) }
            Button("Cancel", role: .cancel) {}
        } message: { prompt in
            Text(Self.quitMessage(for: prompt.runningNames))
        }
        .sheet(item: $model.passwordPrompt) { prompt in
            PasswordSheet(model: model, prompt: prompt)
        }
    }

    private static func quitMessage(for names: [String]) -> String {
        let list = ListFormatter.localizedString(byJoining: names)
        let (verb, pronoun) = names.count == 1 ? ("is", "it") : ("are", "them")
        return "\(list) \(verb) open. TrueMacUpdater will ask \(pronoun) to quit, install the update, and reopen "
            + "\(pronoun). You’ll still get the chance to save your work."
    }
}

// MARK: - Password sheet

/// Asks for the Mac password inside TrueMacUpdater, once per update run.
struct PasswordSheet: View {
    @Bindable var model: AppModel
    let prompt: AppModel.PasswordPrompt
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 44, height: 44)
                    .background(Color.accentColor.opacity(0.14), in: Circle())
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Enter your Mac password")
                        .font(.headline)
                    Text("macOS requires it to install \(reason).")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            SecureField("Password", text: $model.passwordEntry)
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .focused($fieldFocused)
                .disabled(model.isVerifyingPassword)
                .onSubmit { model.submitPassword() }

            if let error = model.passwordError {
                Label(error, systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(.red)
                    .font(.callout)
            }

            Text("TrueMacUpdater uses it for this run only and never saves it.")
                .font(.callout)
                .foregroundStyle(.secondary)

            HStack {
                if hasOtherUpdates {
                    Button("Skip These") { model.continueWithoutPassword() }
                        .help("Install the updates that don’t need a password")
                }
                Spacer()
                if model.isVerifyingPassword { ProgressView().controlSize(.small) }
                Button("Cancel", role: .cancel) { model.cancelPasswordPrompt() }
                    .keyboardShortcut(.cancelAction)
                Button("Continue") { model.submitPassword() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.passwordEntry.isEmpty || model.isVerifyingPassword)
            }
            .padding(.top, 4)
        }
        .padding(22)
        .frame(width: 420)
        .onAppear { fieldFocused = true }
        .onChange(of: model.passwordError) { _, _ in fieldFocused = true }
    }

    private var reason: String {
        let names = prompt.privilegedNames
        if names.count <= 3 { return ListFormatter.localizedString(byJoining: names) }
        return "\(names.count) App Store and system updates"
    }

    private var hasOtherUpdates: Bool {
        prompt.items.contains { !$0.method.needsAdministrator }
    }
}

// MARK: - Header

struct HeaderView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 16) {
                StatusGlyph(model: model)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 24, weight: .semibold))
                        .contentTransition(.numericText())
                    subtitle
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                actions
            }
            Picker("View", selection: $model.tab) {
                Text(updatesTabTitle).tag(AppModel.Tab.updates)
                Text("All Apps").tag(AppModel.Tab.apps)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 280)
        }
        .padding(.horizontal, 24)
        .padding(.top, 44)   // clears the window controls; the title bar is hidden
        .padding(.bottom, 16)
        .animation(.default, value: model.pending.count)
    }

    private var updatesTabTitle: String {
        model.pending.isEmpty ? "Updates" : "Updates (\(model.pending.count))"
    }

    private var title: String {
        if model.isUpdating {
            return "Installing updates…"
        }
        if model.isChecking { return "Checking for updates…" }
        guard model.result != nil else { return "TrueMacUpdater" }
        let count = model.pending.count
        if count == 0 {
            if model.updatedCount > 0 { return "All done" }
            let notices = model.notices.count
            if notices > 0 { return notices == 1 ? "1 update to get yourself" : "\(notices) updates to get yourself" }
            return model.result?.isComplete == true ? "Everything is up to date" : "No updates found"
        }
        return count == 1 ? "1 update available" : "\(count) updates available"
    }

    @ViewBuilder private var subtitle: some View {
        if model.isUpdating {
            Text(model.stopRequested
                 ? "Stopping after \(model.currentName ?? "the current update")…"
                 : "\(min(model.runFinished + 1, model.runTotal)) of \(model.runTotal)\(model.currentName.map { " · \($0)" } ?? "")")
        } else if model.isChecking {
            let waiting = model.sourcesStillChecking.map(\.title)
            Text(model.result == nil || waiting.isEmpty
                 ? "Looking at macOS, the App Store, Homebrew and your apps"
                 : "Still checking \(ListFormatter.localizedString(byJoining: waiting))…")
        } else if let result = model.result {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                Text(summary(result, now: context.date))
            }
        } else {
            Text("Keeps every app on this Mac up to date")
        }
    }

    private func summary(_ result: CheckResult, now: Date) -> String {
        var parts: [String] = []
        if model.updatedCount > 0 { parts.append("\(model.updatedCount) installed") }
        if model.problemCount > 0 { parts.append("\(model.problemCount) need\(model.problemCount == 1 ? "s" : "") attention") }
        parts.append("\(result.trackedCount) items tracked")
        if now.timeIntervalSince(result.date) < 60 {
            parts.append("checked just now")
        } else {
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .full
            parts.append("checked \(formatter.localizedString(for: result.date, relativeTo: now))")
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var actions: some View {
        if model.isUpdating {
            Button("Stop") { model.stopAfterCurrent() }
                .controlSize(.large)
                .disabled(model.stopRequested)
                .help("Finish the update in progress, then stop")
        } else {
            Button {
                model.refresh()
            } label: {
                Label("Check Again", systemImage: "arrow.clockwise")
            }
            .controlSize(.large)
            .disabled(model.isBusy)

            if !model.pending.isEmpty {
                Button {
                    model.requestUpdateAll()
                } label: {
                    Text("Update All").padding(.horizontal, 6)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(model.isBusy)
                .help("Install every update listed (⌘U)")
            }
        }
    }
}

struct StatusGlyph: View {
    let model: AppModel

    var body: some View {
        ZStack {
            Circle().fill(tint.opacity(0.14))
            if model.isBusy {
                ProgressView().controlSize(.regular)
            } else {
                Image(systemName: symbol)
                    .font(.system(size: 26, weight: .medium))
                    .foregroundStyle(tint)
            }
        }
        .frame(width: 56, height: 56)
        .accessibilityHidden(true)
    }

    private var symbol: String {
        guard model.result != nil else { return "leaf.fill" }
        if !model.pending.isEmpty { return "arrow.down" }
        return model.notices.isEmpty || model.updatedCount > 0 ? "checkmark" : "arrow.up.forward"
    }

    private var tint: Color {
        if model.isBusy || model.result == nil { return .accentColor }
        return model.pending.isEmpty && (model.notices.isEmpty || model.updatedCount > 0) ? .green : .accentColor
    }
}

// MARK: - Footer

struct FooterView: View {
    @Bindable var model: AppModel

    var body: some View {
        HStack(spacing: 12) {
            if model.isUpdating {
                ProgressView(value: Double(model.runFinished), total: Double(max(model.runTotal, 1)))
                    .frame(maxWidth: 220)
                Text("\(model.runFinished) of \(model.runTotal) done")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            } else if !hint.isEmpty {
                Button {
                    model.tab = .apps
                } label: {
                    HStack(spacing: 4) {
                        Text(hint)
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                    }
                    .font(.callout)
                    .lineLimit(1)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.link)
                .help("Show these apps in All Apps")
            }
            Spacer()
            SponsorLink()
            VersionBadge(model: model)
            Button {
                model.showActivity.toggle()
            } label: {
                Label(model.showActivity ? "Hide Activity" : "Show Activity", systemImage: "text.alignleft")
            }
            .buttonStyle(.borderless)
            .help("Show exactly what TrueMacUpdater is running")
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
        .animation(.spring(duration: 0.4), value: model.newerRelease)
        .animation(.default, value: model.selfUpdateState)
    }

    private var hint: String {
        let untracked = model.result?.apps.filter {
            if case .untracked = $0.management { return true }
            return false
        }.count ?? 0
        if model.tab == .updates, untracked > 0 {
            return "\(untracked) app\(untracked == 1 ? "" : "s") can’t be checked automatically"
        }
        return ""
    }
}

// MARK: - Sponsor

/// A small, quiet link to the project's GitHub Sponsors page. It never prompts or nags.
struct SponsorLink: View {
    var body: some View {
        Button {
            NSWorkspace.shared.open(Engine.sponsorURL)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "heart.fill")
                    .foregroundStyle(Color(red: 0.86, green: 0.24, blue: 0.56))
                Text("Sponsor")
                    .foregroundStyle(.secondary)
            }
            .font(.caption)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
        .help("Support TrueMacUpdater’s development on GitHub Sponsors")
        .accessibilityLabel("Sponsor TrueMacUpdater on GitHub")
    }
}

// MARK: - Version

/// The version in the corner of the window. Normally quiet grey text that opens this version's
/// release page. When a newer TrueMacUpdater exists it becomes a highlighted button that installs
/// it (after asking), or opens the release page if that release can't be installed automatically.
struct VersionBadge: View {
    @Bindable var model: AppModel

    var body: some View {
        Group {
            if case .installing(let status) = model.selfUpdateState {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(status).lineLimit(1)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 260, alignment: .trailing)
            } else if let release = model.newerRelease {
                Button {
                    model.requestSelfUpdate()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.circle.fill")
                        Text("Update to TMU \(release.version)")
                    }
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3.5)
                    .background(
                        LinearGradient(colors: [Color(red: 0.29, green: 0.62, blue: 1.0), Color(red: 0.16, green: 0.36, blue: 0.86)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: Capsule())
                    .shadow(color: Color(red: 0.16, green: 0.36, blue: 0.86).opacity(0.45), radius: 4, y: 1)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(model.isBusy)
                .onHover { Self.setLinkCursor($0) }
                .help("You have \(SelfUpdate.currentVersion). Click to update TrueMacUpdater to \(release.version).")
                .accessibilityLabel("Update TrueMacUpdater to \(release.version). You have \(SelfUpdate.currentVersion).")
                .transition(.scale(scale: 0.9).combined(with: .opacity))
            } else {
                Button {
                    NSWorkspace.shared.open(SelfUpdate.releasePage(for: Engine.version))
                } label: {
                    Text("TMU \(Engine.version)")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { Self.setLinkCursor($0) }
                .help("TrueMacUpdater \(Engine.version). Click to open this release on GitHub.")
                .accessibilityLabel("TrueMacUpdater version \(Engine.version). Opens the release page.")
            }
        }
        .alert(
            "Update TrueMacUpdater?",
            isPresented: Binding(get: { model.selfUpdatePrompt != nil }, set: { if !$0 { model.selfUpdatePrompt = nil } }),
            presenting: model.selfUpdatePrompt
        ) { release in
            Button("Update and Reopen") { model.installSelfUpdate(release) }
                .keyboardShortcut(.defaultAction)
            Button("See What’s New") { NSWorkspace.shared.open(release.page) }
            Button("Not Now", role: .cancel) {}
        } message: { release in
            Text("Version \(release.version) is available; you have \(SelfUpdate.currentVersion). TrueMacUpdater will download it, check that it is genuine, install it, and reopen.")
        }
        .alert(
            "TrueMacUpdater couldn’t update itself",
            isPresented: Binding(get: { Self.failure(model) != nil }, set: { if !$0 { model.dismissSelfUpdateFailure() } })
        ) {
            if let release = model.newerRelease {
                Button("Open Release Page") {
                    NSWorkspace.shared.open(release.page)
                    model.dismissSelfUpdateFailure()
                }
            }
            Button("OK", role: .cancel) { model.dismissSelfUpdateFailure() }
        } message: {
            Text(Self.failure(model) ?? "")
        }
    }

    private static func failure(_ model: AppModel) -> String? {
        if case .failed(let message) = model.selfUpdateState { return message }
        return nil
    }

    private static func setLinkCursor(_ inside: Bool) {
        if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
    }
}

// MARK: - Activity log

struct ActivityView: View {
    let model: AppModel

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if model.activity.isEmpty {
                        Text("Nothing has run yet. When TrueMacUpdater installs updates, every command’s output appears here.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(model.activity) { line in
                        Text(line.text)
                            .fontWeight(line.isHeading ? .semibold : .regular)
                            .foregroundStyle(line.isHeading ? .primary : .secondary)
                            .padding(.top, line.isHeading ? 6 : 0)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(line.id)
                    }
                }
                .font(.system(size: 11.5, design: .monospaced))
                .textSelection(.enabled)
                .padding(.horizontal, 24)
                .padding(.vertical, 10)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .onChange(of: model.activity.last?.id) { _, last in
                if let last { proxy.scrollTo(last, anchor: .bottom) }
            }
            .onAppear {
                if let last = model.activity.last?.id { proxy.scrollTo(last, anchor: .bottom) }
            }
        }
    }
}
