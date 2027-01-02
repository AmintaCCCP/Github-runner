import AppKit
import SwiftUI
import GithubRunnerCore

struct OnboardingAuthView: View {
    @EnvironmentObject private var appState: AppState
    @State private var tokenInput = ""
    @State private var showFineGrainedGuide = false
    @State private var copiedDeviceCode = false
    @FocusState private var isTokenFieldFocused: Bool

    private static let classicPATCreationURL = URL(
        string: "https://github.com/settings/tokens/new?scopes=repo,workflow&description=GithubRunner"
    )

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 12) {
                    IconBadge(
                        systemImage: "bolt.horizontal.circle.fill",
                        tint: .indigo,
                        size: 64,
                        iconSize: 30
                    )

                    Text("GithubRunner 本地运行器")
                        .font(.largeTitle.weight(.bold))

                    Text("在本地 Mac 上高速执行 macOS GitHub Actions 构建作业，闲置或离线时自动无缝回退至 GitHub 云端运行器。")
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

                        if appState.hasSavedToken {
                            InlineBanner(
                                message: "检测到钥匙串中已保存 GitHub 访问令牌，上次自动恢复会话未成功，可直接重试连接。",
                                systemImage: "key.fill",
                                tint: .blue,
                                actionTitle: "重试恢复会话",
                                actionDisabled: appState.isAuthenticating || appState.isRestoringSession,
                                onAction: {
                                    Task { await appState.retryRestoreSession() }
                                },
                                compact: true
                            )
                        }

                        if appState.isOAuthDeviceFlowAvailable {
                            oauthDeviceFlowSection
                            Divider()
                        }

                        VStack(alignment: .leading, spacing: 10) {
                            SecureField("粘贴 GitHub 个人访问令牌（ghp_... 或 github_pat_...）", text: $tokenInput)
                                .textFieldStyle(.roundedBorder)
                                .focused($isTokenFieldFocused)
                                .accessibilityLabel("GitHub 个人访问令牌")
                                .onSubmit {
                                    Task { await appState.authenticate(token: tokenInput) }
                                }

                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "key.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(.top, 1)
                                    .accessibilityHidden(true)
                                Text("经典 PAT 需包含 repo 与 workflow 权限；也可直接从本机已登录的 GitHub CLI（gh）一键导入。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            HStack(spacing: 10) {
                                if let createURL = Self.classicPATCreationURL {
                                    Button {
                                        appState.openSafeGitHubURL(createURL)
                                    } label: {
                                        Label("快速创建 Classic PAT（预填 repo, workflow）", systemImage: "safari")
                                    }
                                    .buttonStyle(.link)
                                    .font(.caption)
                                }
                                Spacer()
                            }

                            DisclosureGroup("Fine-Grained PAT 最小权限清单", isExpanded: $showFineGrainedGuide) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("如使用 Fine-Grained PAT，请为目标仓库授予以下 Repository permissions：")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    permissionRow("Actions", level: "Read and write")
                                    permissionRow("Administration", level: "Read and write（注册临时自托管运行器）")
                                    permissionRow("Contents", level: "Read and write（读写工作流文件）")
                                    permissionRow("Pull requests", level: "Read and write（创建接管/回滚 PR）")
                                    permissionRow("Variables", level: "Read and write（切换 LOCAL_RUNNER_ENABLED）")
                                    permissionRow("Workflows", level: "Read and write（更新 .github/workflows）")
                                }
                                .padding(.top, 4)
                            }
                            .font(.caption)
                        }

                        if let error = appState.authError {
                            InlineBanner(
                                message: error,
                                systemImage: "exclamationmark.triangle.fill",
                                tint: .red,
                                actionTitle: appState.authErrorAction?.buttonTitle,
                                onAction: appState.authErrorAction.map { action in
                                    { appState.handleRecoveryAction(action) }
                                },
                                details: appState.authErrorDetails,
                                onDismiss: {
                                    appState.authError = nil
                                    appState.authErrorDetails = []
                                    appState.authErrorAction = nil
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
                                if appState.isAuthenticating && !appState.isPollingDeviceFlow {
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
                .frame(maxWidth: 540)

                HStack(spacing: 14) {
                    stepBadge(number: "1", title: "连接账号", subtitle: "浏览器 / PAT / gh")
                    stepBadge(number: "2", title: "接管工作流", subtitle: "一次性路由 PR")
                    stepBadge(number: "3", title: "开启开关", subtitle: "本地优先 + 云端回退")
                }
                .frame(maxWidth: 540)
            }
            .padding(36)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppSurface.windowBackground)
        .onAppear {
            guard !appState.isAuthenticating, appState.authError == nil, !appState.isOAuthDeviceFlowAvailable else { return }
            isTokenFieldFocused = true
        }
    }

    @ViewBuilder
    private var oauthDeviceFlowSection: some View {
        if let code = appState.deviceFlowCode {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("等待浏览器完成 GitHub OAuth 授权…")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    if let expiresAt = appState.deviceFlowExpiresAt, expiresAt > Date() {
                        HStack(spacing: 4) {
                            Text("剩余")
                            Text(expiresAt, style: .timer)
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 12) {
                    Text(code.userCode)
                        .font(.title2.weight(.bold).monospaced())
                        .textSelection(.enabled)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(AppSurface.windowBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(code.userCode, forType: .string)
                        copiedDeviceCode = true
                    } label: {
                        Label(copiedDeviceCode ? "已复制授权码" : "复制授权码", systemImage: copiedDeviceCode ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        appState.openSafeGitHubURL(code.verificationURI)
                    } label: {
                        Label("打开授权页面", systemImage: "safari")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Spacer()

                    Button("取消") {
                        copiedDeviceCode = false
                        appState.cancelOAuthDeviceFlow()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Text("授权码已自动复制到剪贴板，请在浏览器打开的 GitHub 页面粘贴并确认授权。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        } else {
            HStack(spacing: 12) {
                Button {
                    copiedDeviceCode = false
                    Task { await appState.startOAuthDeviceFlow() }
                } label: {
                    Label("通过浏览器登录 GitHub（推荐）", systemImage: "safari.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(appState.isAuthenticating)
            }
        }
    }

    private func permissionRow(_ name: String, level: String) -> some View {
        HStack(spacing: 6) {
            Text("• \(name):")
                .font(.caption2.monospaced().weight(.medium))
            Text(level)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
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
