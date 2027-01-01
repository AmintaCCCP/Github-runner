import SwiftUI
import GithubRunnerCore

struct ContentView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.openSettings) private var openSettings
    @State private var showSignOutConfirmation = false

    var body: some View {
        Group {
            if appState.isRestoringSession {
                sessionRestoringView
            } else if appState.isAuthenticated {
                NavigationSplitView {
                    List(SidebarItem.allCases, selection: $appState.selectedSection) { item in
                        HStack(spacing: 8) {
                            Label(item.rawValue, systemImage: item.systemImage)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 4)
                            badgeView(for: item)
                        }
                        .tag(item)
                    }
                    .listStyle(.sidebar)
                    .transaction { $0.animation = nil }
                    .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 250)
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        sidebarAccountFooter
                    }
                } detail: {
                    switch appState.selectedSection ?? .dashboard {
                    case .dashboard:
                        DashboardView()
                    case .repositories:
                        RepositoriesView()
                    case .storage:
                        StorageSandboxView()
                    case .logs:
                        LogsView()
                    }
                }
                .sheet(item: $appState.takeoverPreview) { preview in
                    TakeoverDiffSheet(preview: preview)
                        .environmentObject(appState)
                }
            } else {
                OnboardingAuthView()
            }
        }
        .alert("确认退出登录？", isPresented: $showSignOutConfirmation) {
            Button("取消", role: .cancel) {}
            Button("退出并停用本地运行器", role: .destructive) {
                Task { await appState.signOut() }
            }
        } message: {
            Text(signOutWarningMessage)
        }
    }

    private var sessionRestoringView: some View {
        VStack(spacing: 14) {
            IconBadge(
                systemImage: "bolt.horizontal.circle.fill",
                tint: .indigo,
                size: 52,
                iconSize: 24
            )
            ProgressView()
                .controlSize(.regular)
            Text("正在恢复 GitHub 会话…")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppSurface.windowBackground)
    }

    @ViewBuilder
    private func badgeView(for item: SidebarItem) -> some View {
        switch item {
        case .dashboard:
            Circle()
                .fill(.green)
                .frame(width: 7, height: 7)
                .opacity(appState.coordinatorSnapshot.isGlobalSwitchEnabled ? 1 : 0)
        case .repositories:
            let managedCount = appState.managedRepositories.count
            if managedCount > 0 {
                Text("\(managedCount)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.16), in: Capsule())
            }
        case .storage:
            if appState.storageBreakdown.reclaimableSandboxesBytes > 0 {
                Text(StorageManager.formatBytes(appState.storageBreakdown.reclaimableSandboxesBytes))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
        case .logs:
            EmptyView()
        }
    }

    private var sidebarAccountFooter: some View {
        let isLocalActive = appState.coordinatorSnapshot.isGlobalSwitchEnabled
        return VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                Image(systemName: "person.crop.circle.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(appState.currentUser.map { "@\($0.login)" } ?? "")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    HStack(spacing: 5) {
                        Circle()
                            .fill(isLocalActive ? Color.green : Color.secondary.opacity(0.55))
                            .frame(width: 6, height: 6)
                        Text(isLocalActive ? "本地运行已开启" : "云端回退模式")
                            .font(.caption2)
                            .foregroundStyle(isLocalActive ? Color.green : Color.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .layoutPriority(1)

                Spacer(minLength: 4)

                Button {
                    openSettings()
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("打开设置（⌘,）")
                .accessibilityLabel("打开设置")

                Button {
                    showSignOutConfirmation = true
                } label: {
                    Image(systemName: "rectangle.portrait.and.arrow.right")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("退出登录")
                .accessibilityLabel("退出登录")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }

    private var signOutWarningMessage: String {
        let snapshot = appState.coordinatorSnapshot
        let activeCount = snapshot.activeSessions.count
        if snapshot.isGlobalSwitchEnabled && activeCount > 0 {
            return "当前本地运行器已开启，并有 \(activeCount) 个活跃会话。退出登录将立即停止所有本地运行器、将托管仓库切回 GitHub 云端运行器，并从钥匙串移除访问令牌。"
        }
        if snapshot.isGlobalSwitchEnabled {
            return "当前本地运行器已开启。退出登录将关闭本地接管、切回 GitHub 云端运行器，并从钥匙串移除访问令牌。"
        }
        return "退出登录将从 macOS 钥匙串移除已保存的 GitHub 访问令牌并清空当前会话数据。"
    }
}
