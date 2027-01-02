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
                    case .jobHistory:
                        JobHistoryView()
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
            Text(SemanticCopy.signOutWarningMessage(snapshot: appState.coordinatorSnapshot))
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
                .accessibilityLabel("本地运行器运行中")
                .accessibilityHidden(!appState.coordinatorSnapshot.isGlobalSwitchEnabled)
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
        case .jobHistory:
            let historyCount = appState.coordinatorSnapshot.completedJobs.count
            if historyCount > 0 {
                Text("\(historyCount)")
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
                    .font(.title2)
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
                            .accessibilityHidden(true)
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
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("打开设置（⌘,）")
                .accessibilityLabel("打开设置")

                Button {
                    showSignOutConfirmation = true
                } label: {
                    Image(systemName: "rectangle.portrait.and.arrow.right")
                        .font(.callout.weight(.medium))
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
}
