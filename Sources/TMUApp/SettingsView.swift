import SwiftUI
import TMUCore

struct SettingsView: View {
    @Bindable var model: AppModel

    var body: some View {
        Form {
            Section {
                Picker("When an app is open", selection: $model.settings.runningApps) {
                    ForEach(RunningAppPolicy.allCases, id: \.self) { policy in
                        Text(policy.title).tag(policy)
                    }
                }
                Text(runningAppsExplanation)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                Toggle("Include apps matched by name only in Update All", isOn: $model.settings.includeNameOnlyMatches)
                Text("TrueMacUpdater identifies apps you installed yourself by looking them up in Homebrew’s catalog. When only the name matches, it normally asks you to review the update first.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Ignored Updates") {
                if model.settings.ignored.isEmpty {
                    Text("Nothing is ignored. Right-click an update to ignore it.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.settings.ignored.sorted(), id: \.self) { id in
                        HStack {
                            Text(model.name(forIgnored: id))
                            Spacer()
                            Button("Stop Ignoring") { model.stopIgnoring(id) }
                                .controlSize(.small)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 500)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var runningAppsExplanation: String {
        switch model.settings.runningApps {
        case .quitAndReopen:
            return "TrueMacUpdater asks first, then quits the app normally (so it can prompt you to save), updates it and reopens it."
        case .skip:
            return "Open apps are left alone and reported as skipped. Quit them and update again when you’re ready."
        case .updateInPlace:
            return "The new version is installed underneath the running app and takes effect the next time you open it. A few apps misbehave until they’re reopened."
        }
    }
}
