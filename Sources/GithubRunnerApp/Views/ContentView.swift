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
                        Label {
                            HStack {
                                Text(item.rawValue)
                                Spacer()
                                badgeView(for: item)
                            }
                        } icon: {
                            Image(systemName: item.systemImage)
                        }
                        .tag(item)
                    }
                    .listStyle(.sidebar)
                    .transaction { $0.animation = nil }
                    .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 260)
                    .safeAreaInset(edge: .bottom) {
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
                .frame(width: 8, height: 8)
                .opacity(appState.coordinatorSnapshot.isGlobalSwitchEnabled ? 1 : 0)
        case .repositories:
            let managedCount = appState.managedRepositories.count
            if managedCount > 0 {
                Text("\(managedCount)")
                    .font(.caption2.monospacedDigit())
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.secondary.opacity(0.2), in: Capsule())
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
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                Image(systemName: "person.crop.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(appState.currentUser?.login ?? "")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Text(appState.coordinatorSnapshot.isGlobalSwitchEnabled ? "Local Runner ON" : "Cloud Fallback")
                        .font(.caption2)
                        .foregroundStyle(appState.coordinatorSnapshot.isGlobalSwitchEnabled ? .green : .secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button {
                    Task { await appState.signOut() }
                } label: {
                    Image(systemName: "rectangle.portrait.and.arrow.right")
                }
                .buttonStyle(.borderless)
                .help("Sign Out")
            }
            .padding(10)
        }
    }
}
