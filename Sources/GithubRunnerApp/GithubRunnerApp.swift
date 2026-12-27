import AppKit
import SwiftUI
import GithubRunnerCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var appState: AppState?
    private var isShuttingDown = false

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
                // Safety timeout so app termination never hangs indefinitely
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
    @StateObject private var appState = AppState()

    var body: some Scene {
        WindowGroup("GithubRunner", id: "main") {
            ContentView()
                .environmentObject(appState)
                .environmentObject(appState.logStore)
                .frame(minWidth: 860, minHeight: 580)
                .onAppear {
                    appDelegate.appState = appState
                }
                .task {
                    await appState.restoreSessionOnLaunch()
                }
        }
        .defaultSize(width: 1040, height: 700)
        .windowResizability(.contentMinSize)

        MenuBarExtra {
            MenuBarView()
                .environmentObject(appState)
        } label: {
            Label("GithubRunner", systemImage: menuBarSymbolName)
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
}
