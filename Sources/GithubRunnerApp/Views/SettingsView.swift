import SwiftUI
import GithubRunnerCore

struct SettingsView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        Form {
            Section {
                TextField("Runner Label", text: $appState.settings.runnerLabel)
                    .help("Custom label used in workflow routing and actions/runner registration.")
            } header: {
                Text("Runner Identity")
            } footer: {
                Text("Workflows patched by GithubRunner target this label alongside `self-hosted` and `macOS`.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Wrap builds with macOS Seatbelt (`sandbox-exec`)", isOn: $appState.settings.useSandboxExec)
                    .help("Restricts filesystem writes strictly to each job's per-run sandbox directory while allowing system and Xcode reads.")

                Toggle("Auto-clean ephemeral sandbox after each job", isOn: $appState.settings.autoCleanupAfterJob)
                    .help("Automatically deletes the per-run work, tmp, SwiftPM cache, Clang cache, and DerivedData directories when a job completes.")
            } header: {
                Text("Sandbox & Disk Hygiene")
            }

            Section {
                if let user = appState.currentUser {
                    LabeledContent("Signed in as") {
                        Text("@\(user.login)")
                            .font(.body.weight(.medium))
                    }
                    HStack {
                        Spacer()
                        Button("Sign Out & Disable Local Runners", role: .destructive) {
                            Task { await appState.signOut() }
                        }
                    }
                } else {
                    Text("Not signed in to GitHub.")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("GitHub Account")
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 520, maxWidth: 520, minHeight: 340)
    }
}
