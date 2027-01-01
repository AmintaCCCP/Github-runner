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
        // 启动阶段即触发会话恢复，避免仅以菜单栏模式启动时无法恢复登录态
        Task { @MainActor in
            await state.restoreSessionOnLaunch()
        }
    }

    var body: some Scene {
        WindowGroup("GithubRunner", id: "main") {
            ContentView()
                .environmentObject(appState)
                .environmentObject(appState.logStore)
                .frame(minWidth: 860, minHeight: 580)
                .onAppear {
                    appDelegate.appState = appState
                }
        }
        .defaultSize(width: 1040, height: 700)
        .windowResizability(.contentMinSize)

        MenuBarExtra {
            MenuBarView()
                .environmentObject(appState)
                .onAppear {
                    appDelegate.appState = appState
                }
        } label: {
            Label("GithubRunner", systemImage: menuBarSymbolName)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .environmentObject(appState)
                .onAppear {
                    appDelegate.appState = appState
                }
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
}
