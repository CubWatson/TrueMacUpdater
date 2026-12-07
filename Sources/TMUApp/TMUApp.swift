import SwiftUI
import TMUCore

@main
struct TMUApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    private let model = AppModel.shared

    var body: some Scene {
        Window("TrueMacUpdater", id: "main") {
            ContentView(model: model)
                .frame(minWidth: 620, minHeight: 480)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 760, height: 700)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .help) {
                Button("TrueMacUpdater on GitHub") { NSWorkspace.shared.open(Engine.homepageURL) }
                Button("Release Notes") { NSWorkspace.shared.open(SelfUpdate.releasePage(for: Engine.version)) }
                Divider()
                Button("Sponsor TrueMacUpdater…") { NSWorkspace.shared.open(Engine.sponsorURL) }
            }
            CommandMenu("Updates") {
                Button("Check for Updates") { model.refresh() }
                    .keyboardShortcut("r")
                    .disabled(model.isBusy)
                Button("Update All") { model.requestUpdateAll() }
                    .keyboardShortcut("u")
                    .disabled(model.isBusy || model.pending.isEmpty)
                Divider()
                Button(model.showActivity ? "Hide Activity" : "Show Activity") { model.showActivity.toggle() }
                    .keyboardShortcut("l")
            }
        }

        SwiftUI.Settings {
            SettingsView(model: model)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !AppModel.shared.isUpdating
    }

    /// Quitting half-way through an install is how apps get broken, so ask first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Mid-way through replacing itself, quitting must wait; the update quits the app when done.
        if case .installing(let status) = AppModel.shared.selfUpdateState, status != "Restarting…" {
            return .terminateCancel
        }
        guard AppModel.shared.isUpdating else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Updates are still being installed"
        alert.informativeText = "Quitting now could leave an app half-installed. It's safer to let TrueMacUpdater finish."
        alert.addButton(withTitle: "Keep Updating")
        alert.addButton(withTitle: "Quit Anyway")
        alert.alertStyle = .warning
        return alert.runModal() == .alertFirstButtonReturn ? .terminateCancel : .terminateNow
    }
}
