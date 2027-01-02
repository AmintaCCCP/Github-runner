import AppKit
import SwiftUI
import GithubRunnerCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var appState: AppState?
    private var isShuttingDown = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let appState else { return }
        Task { @MainActor in
            await appState.restoreSessionOnLaunch()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let appState, !isShuttingDown else {
            return .terminateNow
        }
        isShuttingDown = true

        Task { @MainActor in
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    await appState.shutdownForAppTermination()
                }
                // 退出安全超时，防止网络异常导致应用长时间挂起
                group.addTask {
                    try? await Task.sleep(nanoseconds: 10_000_000_000)
                }
                await group.next()
                group.cancelAll()
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct GithubRunnerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var appState: AppState

    init() {
        let state = AppState()
        _appState = StateObject(wrappedValue: state)
        appDelegate.appState = state
        // 启动阶段即触发会话恢复，避免仅以菜单栏模式启动时无法恢复登录态
        Task { @MainActor in
            await state.restoreSessionOnLaunch()
        }
    }

    var body: some Scene {
        Window("GithubRunner", id: "main") {
            ContentView()
                .environmentObject(appState)
                .environmentObject(appState.logStore)
                .frame(minWidth: 860, minHeight: 580)
        }
        .defaultSize(width: 1040, height: 700)
        .windowResizability(.contentMinSize)

        MenuBarExtra {
            MenuBarView()
                .environmentObject(appState)
        } label: {
            Label("GithubRunner", systemImage: menuBarSymbolName)
                .accessibilityLabel("GithubRunner 本地运行器")
                .accessibilityValue(menuBarAccessibilityValue)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .environmentObject(appState)
        }
    }

    private var menuBarSymbolName: String {
        let snapshot = appState.coordinatorSnapshot
        if snapshot.activeSessions.contains(where: { $0.state == .runningJob }) {
            return "gearshape.2.fill"
        }
        if snapshot.isGlobalSwitchEnabled {
            return "bolt.horizontal.circle.fill"
        }
        return "bolt.horizontal.circle"
    }

    private var menuBarAccessibilityValue: String {
        let snapshot = appState.coordinatorSnapshot
        let runningCount = snapshot.activeSessions.filter { $0.state == .runningJob }.count
        let queuedCount = snapshot.repositoryStatuses.values.filter { $0.lifecycleState == .queued }.count
        return AccessibilityCopyFormatter.menuBarStatusValue(
            isAuthenticated: appState.isAuthenticated,
            isGlobalSwitchEnabled: snapshot.isGlobalSwitchEnabled,
            isDraining: snapshot.isDraining,
            isNetworkOffline: snapshot.isNetworkOffline,
            activeSessionCount: snapshot.activeSessions.count,
            runningJobCount: runningCount,
            queuedRepositoryCount: queuedCount,
            hasGlobalAlert: snapshot.globalAlertMessage != nil,
            downloadProgress: snapshot.downloadProgress
        )
    }
}
