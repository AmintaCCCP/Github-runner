import SwiftUI
import GithubRunnerCore

struct SettingsView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        Form {
            Section("Runner Execution") {
                TextField("Runner Label", text: $appState.settings.runnerLabel)
                    .help("Custom label used in workflow routing and actions/runner registration.")

                Toggle("Wrap builds with macOS Seatbelt (`sandbox-exec`)", isOn: $appState.settings.useSandboxExec)
                    .help("Restricts filesystem writes strictly to each job's per-run sandbox directory while allowing system and Xcode reads.")

                Toggle("Auto-clean ephemeral sandbox after each job", isOn: $appState.settings.autoCleanupAfterJob)
                    .help("Automatically deletes the per-run work, tmp, SwiftPM cache, Clang cache, and DerivedData directories when a job completes.")
            }

            Section("GitHub Account") {
                if let user = appState.currentUser {
                    LabeledContent("Signed in as", value: "@\(user.login)")
                    Button("Sign Out & Disable Local Runners", role: .destructive) {
                        Task { await appState.signOut() }
                    }
                } else {
                    Text("Not signed in.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .padding(16)
        .frame(width: 460, height: 300)
    }
}
