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

                Text("在本地 Mac 上高速执行 macOS GitHub Actions 构建任务，闲置或离线时自动无缝回退至 GitHub 云端运行器。")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 480)
            }

            SurfaceCard(padding: 20) {
                VStack(alignment: .leading, spacing: 14) {
                    SectionHeader(
                        "连接 GitHub 账号",
                        subtitle: "访问令牌将安全保存在 macOS 登录钥匙串中。"
                    )

                    SecureField("粘贴 GitHub 个人访问令牌（ghp_...）", text: $tokenInput)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            Task { await appState.authenticate(token: tokenInput) }
                        }

                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "key.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.top, 1)
                        Text("经典 PAT 需包含 repo 与 workflow 权限；也可直接从本机已登录的 GitHub CLI（gh）一键导入。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let error = appState.authError {
                        InlineBanner(
                            message: error,
                            systemImage: "exclamationmark.triangle.fill",
                            tint: .red,
                            details: appState.authErrorDetails,
                            onDismiss: {
                                appState.authError = nil
                                appState.authErrorDetails = []
                            }
                        )
                    }

                    Divider()

                    HStack(spacing: 10) {
                        Button {
                            Task { await appState.importFromGHCLI() }
                        } label: {
                            Label("从 gh CLI 导入", systemImage: "terminal")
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
                                Text("连接账号")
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
                stepBadge(number: "1", title: "连接账号", subtitle: "PAT 或 gh CLI")
                stepBadge(number: "2", title: "接管工作流", subtitle: "一次性路由 PR")
                stepBadge(number: "3", title: "开启开关", subtitle: "本地优先 + 云端回退")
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
