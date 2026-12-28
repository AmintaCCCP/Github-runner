import SwiftUI
import GithubRunnerCore

enum SidebarItem: String, CaseIterable, Identifiable {
    case dashboard = "Dashboard"
    case repositories = "Repositories"
    case storage = "Storage & Sandbox"
    case logs = "Activity & Logs"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .dashboard: return "gauge.with.dots.needle.33percent"
        case .repositories: return "folder.badge.gearshape"
        case .storage: return "internaldrive"
        case .logs: return "terminal"
        }
    }
}

struct ContentView: View {
    @EnvironmentObject private var appState: AppState
    @State private var selectedSection: SidebarItem? = .dashboard

    var body: some View {
        Group {
            if appState.isAuthenticated {
                NavigationSplitView {
                    List(SidebarItem.allCases, selection: $selectedSection) { item in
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
                    switch selectedSection ?? .dashboard {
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
            HStack(spacing: 10) {
                Image(systemName: "person.crop.circle.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)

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
                        Text(isLocalActive ? "Local Runner ON" : "Cloud Fallback")
                            .font(.caption2)
                            .foregroundStyle(isLocalActive ? Color.green : Color.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .layoutPriority(1)

                Spacer(minLength: 4)

                Button {
                    Task { await appState.signOut() }
                } label: {
                    Image(systemName: "rectangle.portrait.and.arrow.right")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Sign Out")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }
}
