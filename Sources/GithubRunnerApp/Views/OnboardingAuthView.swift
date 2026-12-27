import SwiftUI
import GithubRunnerCore

struct OnboardingAuthView: View {
    @EnvironmentObject private var appState: AppState
    @State private var tokenInput = ""

    var body: some View {
        VStack(spacing: 24) {
            VStack(spacing: 10) {
                Image(systemName: "bolt.horizontal.circle.fill")
                    .font(.system(size: 52))
                    .foregroundStyle(.tint)
                Text("GithubRunner for macOS")
                    .font(.largeTitle.weight(.bold))
                Text("Run macOS GitHub Actions jobs locally on your Mac with zero-touch fallback to GitHub cloud runners.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 480)
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Connect with GitHub")
                        .font(.headline)

                    SecureField("Paste GitHub Personal Access Token (ghp_...)", text: $tokenInput)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            Task { await appState.authenticate(token: tokenInput) }
                        }

                    HStack(spacing: 6) {
                        Image(systemName: "key.fill")
                            .foregroundStyle(.secondary)
                        Text("Required classic PAT scopes: `repo` and `workflow`. Stored securely in your macOS Keychain.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if let error = appState.authError {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    HStack {
                        Button {
                            Task { await appState.importFromGHCLI() }
                        } label: {
                            Label("Import from `gh` CLI", systemImage: "terminal")
                        }
                        .disabled(appState.isAuthenticating)

                        Spacer()

                        Button {
                            Task { await appState.authenticate(token: tokenInput) }
                        } label: {
                            if appState.isAuthenticating {
                                ProgressView()
                                    .controlSize(.small)
                                    .padding(.horizontal, 8)
                            } else {
                                Text("Connect")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || appState.isAuthenticating)
                    }
                }
                .padding(8)
            }
            .frame(maxWidth: 500)

            HStack(spacing: 24) {
                stepBadge(number: "1", title: "Authenticate", subtitle: "PAT or gh CLI")
                stepBadge(number: "2", title: "Take Over", subtitle: "One-time workflow PR")
                stepBadge(number: "3", title: "Flip Switch", subtitle: "Local-first + Cloud fallback")
            }
            .padding(.top, 4)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func stepBadge(number: String, title: String, subtitle: String) -> some View {
        VStack(spacing: 4) {
            Text(number)
                .font(.caption.weight(.bold))
                .frame(width: 24, height: 24)
                .background(.tint.opacity(0.15), in: Circle())
                .foregroundStyle(.tint)
            Text(title)
                .font(.subheadline.weight(.semibold))
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
