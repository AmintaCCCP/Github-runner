import SwiftUI
import GithubRunnerCore

struct OnboardingAuthView: View {
    @EnvironmentObject private var appState: AppState
    @State private var tokenInput = ""

    var body: some View {
        VStack(spacing: 24) {
            VStack(spacing: 12) {
                IconBadge(
                    systemImage: "bolt.horizontal.circle.fill",
                    tint: .indigo,
                    size: 64,
                    iconSize: 30
                )

                Text("GithubRunner for macOS")
                    .font(.largeTitle.weight(.bold))

                Text("Run macOS GitHub Actions jobs locally on your Mac with automatic zero-touch fallback to GitHub cloud runners.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 480)
            }

            SurfaceCard(padding: 20) {
                VStack(alignment: .leading, spacing: 14) {
                    SectionHeader(
                        "Connect with GitHub",
                        subtitle: "Stored securely in your macOS Keychain."
                    )

                    SecureField("Paste GitHub Personal Access Token (ghp_...)", text: $tokenInput)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            Task { await appState.authenticate(token: tokenInput) }
                        }

                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "key.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.top, 1)
                        Text("Required classic PAT scopes: `repo` and `workflow`. Or import directly from your local `gh` CLI session.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let error = appState.authError {
                        InlineBanner(
                            message: error,
                            systemImage: "exclamationmark.triangle.fill",
                            tint: .red
                        )
                    }

                    Divider()

                    HStack(spacing: 10) {
                        Button {
                            Task { await appState.importFromGHCLI() }
                        } label: {
                            Label("Import from `gh` CLI", systemImage: "terminal")
                        }
                        .buttonStyle(.bordered)
                        .disabled(appState.isAuthenticating)

                        Spacer()

                        Button {
                            Task { await appState.authenticate(token: tokenInput) }
                        } label: {
                            if appState.isAuthenticating {
                                ProgressView()
                                    .controlSize(.small)
                                    .padding(.horizontal, 12)
                            } else {
                                Text("Connect")
                                    .padding(.horizontal, 8)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || appState.isAuthenticating)
                    }
                }
            }
            .frame(maxWidth: 520)

            HStack(spacing: 14) {
                stepBadge(number: "1", title: "Authenticate", subtitle: "PAT or gh CLI")
                stepBadge(number: "2", title: "Take Over", subtitle: "One-time workflow PR")
                stepBadge(number: "3", title: "Flip Switch", subtitle: "Local-first + fallback")
            }
            .frame(maxWidth: 520)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppSurface.windowBackground)
    }

    private func stepBadge(number: String, title: String, subtitle: String) -> some View {
        SurfaceCard(padding: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(number)
                    .font(.caption.weight(.bold).monospacedDigit())
                    .frame(width: 22, height: 22)
                    .background(Color.accentColor.opacity(0.15), in: Circle())
                    .foregroundStyle(Color.accentColor)
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}
