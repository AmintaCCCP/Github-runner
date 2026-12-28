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
                Toggle("Seatbelt Sandbox (`sandbox-exec`)", isOn: $appState.settings.useSandboxExec)
                    .help("Optional macOS Seatbelt wrapper protecting sensitive personal/credential folders and core OS directories.")

                Text("Directory & build cache isolation (HOME, TMPDIR, work, and tool caches) is always active. Enabling optional Seatbelt (`sandbox-exec`) blocks `osascript` / Finder AppleEvents used by `create-dmg` and Tauri `bundle_dmg.sh`.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Toggle("Auto-clean ephemeral sandbox after each job", isOn: $appState.settings.autoCleanupAfterJob)
                    .help("Automatically deletes the per-run work, tmp, SwiftPM cache, Clang cache, and DerivedData directories when a job completes.")
            } header: {
                Text("Sandbox & Disk Hygiene")
            }

            Section {
                LabeledContent("Finder Automation") {
                    HStack(spacing: 8) {
                        StatusPill(
                            title: appState.finderAutomationStatus.label,
                            showDot: appState.finderAutomationStatus.isGranted,
                            tint: finderAutomationTint
                        )
                        Button {
                            appState.refreshFinderAutomationStatus()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.borderless)
                        .help("Refresh Finder Automation permission status")
                        .disabled(appState.isRequestingFinderAutomation)
                    }
                }

                Text(appState.finderAutomationStatus.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 10) {
                    Button {
                        appState.requestFinderAutomationPermission()
                    } label: {
                        if appState.isRequestingFinderAutomation {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text("Request Permission")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(appState.isRequestingFinderAutomation || appState.finderAutomationStatus.isGranted)

                    Button("Open Privacy & Security → Automation") {
                        appState.openAutomationPrivacySettings()
                    }
                    .buttonStyle(.bordered)
                }
            } header: {
                Text("macOS Automation Permissions")
            } footer: {
                Text("DMG packaging workflows (such as create-dmg or Tauri's bundle_dmg.sh) use AppleScript to configure Finder on mounted disk images. After replacing an ad-hoc signed GithubRunner.app with a new build, macOS may require re-approving or toggling Finder permission in System Settings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
        .frame(minWidth: 520, maxWidth: 520, minHeight: 460)
        .onAppear {
            appState.refreshFinderAutomationStatus()
        }
    }

    private var finderAutomationTint: Color {
        switch appState.finderAutomationStatus {
        case .granted:
            return .green
        case .notRequested:
            return .orange
        case .denied:
            return .red
        case .unknown, .unavailable:
            return .secondary
        }
    }
}
