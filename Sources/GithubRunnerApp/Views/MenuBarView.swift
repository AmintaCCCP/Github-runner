import AppKit
import SwiftUI
import GithubRunnerCore

struct MenuBarView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @ScaledMetric(relativeTo: .caption) private var sessionRowHeight: CGFloat = 22

    var body: some View {
        let snapshot = appState.coordinatorSnapshot
        let sessions = snapshot.activeSessions

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                IconBadge(
                    systemImage: snapshot.isGlobalSwitchEnabled ? "bolt.horizontal.circle.fill" : "cloud.fill",
                    tint: snapshot.isGlobalSwitchEnabled ? .green : .indigo,
                    size: 34,
                    iconSize: 16
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text("GithubRunner")
                        .font(.headline)
                        .lineLimit(1)
                    Text(statusSubtitle)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(snapshot.isGlobalSwitchEnabled ? Color.green : Color.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                if appState.isAuthenticated {
                    HStack(spacing: 6) {
                        if snapshot.isGlobalSwitchEnabled && !snapshot.isDraining && !snapshot.isTransitioning {
                            Button("优雅排空") {
                                Task { await appState.drainGracefully() }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .help("新作业立即回切云端，等待在途本地作业完成后自动停止")
                        }

                        Toggle("本地 Mac 运行器", isOn: Binding(
                            get: { snapshot.isGlobalSwitchEnabled },
                            set: { enabled in
                                Task { await appState.setGlobalSwitch(enabled) }
                            }
                        ))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                        .accessibilityLabel("本地 Mac 运行器开关")
                        .disabled(snapshot.isTransitioning)
                    }
                }
            }

            if let alertMessage = snapshot.globalAlertMessage {
                InlineBanner(
                    message: alertMessage,
                    systemImage: "exclamationmark.octagon.fill",
                    tint: .red,
                    actionTitle: "打开窗口",
                    onAction: {
                        NSApp.activate()
                        openWindow(id: "main")
                    },
                    compact: true
                )
            } else if snapshot.isNetworkOffline {
                InlineBanner(
                    message: "网络已断开，本地运行器暂停轮询，恢复后自动重连。",
                    systemImage: "wifi.slash",
                    tint: .orange,
                    compact: true
                )
            } else if snapshot.isDraining {
                InlineBanner(
                    message: "正在优雅排空运行中的作业…",
                    systemImage: "hourglass",
                    tint: .blue,
                    actionTitle: "强制停止",
                    onAction: {
                        Task { await appState.forceStopImmediately() }
                    },
                    compact: true
                )
            } else if let error = appState.globalSwitchError {
                let hasNoManaged = appState.managedRepositories.isEmpty
                let actionTitle: String = hasNoManaged
                    ? "前往仓库接管"
                    : (appState.globalSwitchErrorAction?.buttonTitle ?? "重试")
                InlineBanner(
                    message: error,
                    systemImage: "exclamationmark.triangle.fill",
                    tint: .red,
                    actionTitle: actionTitle,
                    actionDisabled: !hasNoManaged && snapshot.isTransitioning,
                    onAction: {
                        if hasNoManaged {
                            appState.navigateToRepositories(filter: .macOS)
                            NSApp.activate()
                            openWindow(id: "main")
                        } else if let action = appState.globalSwitchErrorAction {
                            appState.handleRecoveryAction(action)
                            switch action {
                            case .reauthenticate, .openStorage, .openLogs:
                                NSApp.activate()
                                openWindow(id: "main")
                            case .retry, .openGitHubTokenPage:
                                break
                            }
                        } else {
                            Task { await appState.setGlobalSwitch(true) }
                        }
                    },
                    onDismiss: {
                        appState.globalSwitchError = nil
                        appState.globalSwitchErrorDetails = []
                        appState.globalSwitchErrorAction = nil
                    },
                    compact: true
                )
            } else if let pausedReason = appState.autoPausedReason {
                InlineBanner(
                    message: pausedReason,
                    systemImage: "battery.25percent",
                    tint: .orange,
                    actionTitle: appState.managedRepositories.isEmpty ? nil : "立即恢复",
                    actionDisabled: snapshot.isTransitioning,
                    onAction: {
                        Task { await appState.setGlobalSwitch(true) }
                    },
                    compact: true
                )
            }

            if let cleanup = appState.lastCleanupResult, !cleanup.errors.isEmpty {
                InlineBanner(
                    message: "磁盘清理遇到 \(cleanup.errors.count) 项失败，请打开存储页面查看详情。",
                    systemImage: "exclamationmark.triangle.fill",
                    tint: .orange,
                    actionTitle: "查看详情",
                    onAction: {
                        appState.navigateToStorage()
                        NSApp.activate()
                        openWindow(id: "main")
                    },
                    onDismiss: {
                        appState.lastCleanupResult = nil
                    },
                    compact: true
                )
            }

            Divider()

            if !sessions.isEmpty {
                let listHeight = min(CGFloat(sessions.count) * (sessionRowHeight + 4), 128)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("活跃运行器")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(sessions.count)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(sessions) { session in
                                let statusLabel = session.currentJobName ?? SemanticCopy.sessionStateTitle(session.state)
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(session.state.statusTint)
                                        .frame(width: 7, height: 7)
                                        .accessibilityHidden(true)
                                    Text(session.repositoryFullName)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: 6)
                                    Text(statusLabel)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .frame(maxWidth: 90, alignment: .trailing)

                                    if let actionsURL = session.actionsURL, GitHubURLSafety.isSafeGitHubURL(actionsURL) {
                                        Button {
                                            appState.openSafeGitHubURL(actionsURL)
                                        } label: {
                                            Image(systemName: "safari")
                                                .font(.caption2)
                                        }
                                        .buttonStyle(.borderless)
                                        .help("打开 GitHub Actions")
                                    }

                                    Button {
                                        Task { await appState.stopSession(runID: session.id, forceKill: false) }
                                    } label: {
                                        Image(systemName: "stop.circle")
                                            .font(.caption2)
                                            .foregroundStyle(.red)
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(session.state == .stopping)
                                    .help("停止当前会话")
                                }
                                .frame(minHeight: sessionRowHeight)
                                .accessibilityElement(children: .combine)
                                .accessibilityLabel("\(session.repositoryFullName)，状态：\(statusLabel)")
                            }
                        }
                    }
                    .frame(height: listHeight)
                }
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "moon.zzz")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(appState.isAuthenticated ? "暂无活跃本地运行器（云端回退中）" : "请先登录 GitHub 账号以启用本地运行器")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.vertical, 2)
            }

            if appState.isAuthenticated && !appState.managedRepositories.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("已接管仓库开关")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(appState.managedRepositories.filter { appState.isRepositoryLocallyEnabled($0.id) }.count)/\(appState.managedRepositories.count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    ForEach(appState.managedRepositories.prefix(5)) { repo in
                        HStack(spacing: 8) {
                            Text(repo.fullName)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            Toggle("", isOn: Binding(
                                get: { appState.isRepositoryLocallyEnabled(repo.id) },
                                set: { enabled in
                                    appState.setRepositoryLocallyEnabled(repo.id, enabled: enabled)
                                }
                            ))
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                            .labelsHidden()
                        }
                    }
                }
            }

            let recentJobs = Array(snapshot.completedJobs.prefix(3))
            if !recentJobs.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("最近作业")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("全部") {
                            appState.navigateToJobHistory()
                            NSApp.activate()
                            openWindow(id: "main")
                        }
                        .buttonStyle(.link)
                        .font(.caption2)
                    }
                    ForEach(recentJobs) { job in
                        HStack(spacing: 6) {
                            Image(systemName: job.status == .succeeded ? "checkmark.circle.fill" : (job.status == .failed ? "xmark.circle.fill" : "stop.circle.fill"))
                                .font(.caption2)
                                .foregroundStyle(job.status == .succeeded ? .green : (job.status == .failed ? .red : .orange))
                            Text(job.repositoryFullName)
                                .font(.caption2)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 4)
                            Button("日志") {
                                appState.navigateToSessionLogs(runID: job.runID)
                                NSApp.activate()
                                openWindow(id: "main")
                            }
                            .buttonStyle(.link)
                            .font(.caption2)
                        }
                    }
                }
            }

            Divider()

            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "internaldrive")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("可回收磁盘")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(StorageManager.formatBytes(appState.storageBreakdown.reclaimableSandboxesBytes))
                    .font(.caption.weight(.medium).monospacedDigit())
                    .lineLimit(1)

                Button {
                    appState.runSafeCleanup()
                } label: {
                    if appState.isCleaningStorage {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Text("清理")
                            .font(.caption2.weight(.semibold))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(appState.isCleaningStorage || appState.storageBreakdown.reclaimableSandboxesBytes == 0)
            }

            Divider()

            HStack(spacing: 8) {
                Button {
                    NSApp.activate()
                    openWindow(id: "main")
                } label: {
                    Label("打开窗口", systemImage: "macwindow")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    NSApp.activate()
                    openSettings()
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("打开设置（⌘,）")
                .accessibilityLabel("打开设置")

                Button {
                    NSApp.terminate(nil)
                } label: {
                    Label("退出", systemImage: "power")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("退出 GithubRunner 并切换回 GitHub 云端运行器")
            }
        }
        .padding(14)
        .frame(width: 320)
        .transaction { $0.animation = nil }
    }

    private var statusSubtitle: String {
        if !appState.isAuthenticated {
            return "未连接账号"
        }
        if appState.coordinatorSnapshot.isTransitioning {
            return "状态切换中…"
        }
        if appState.coordinatorSnapshot.isGlobalSwitchEnabled {
            if appState.isPreventingSleep {
                return "本地构建中 • 防休眠已激活"
            }
            return "本地优先运行中（\(appState.managedRepositories.count) 个仓库）"
        }
        if appState.autoPausedReason != nil {
            return "已自动暂停（云端回退）"
        }
        return "云端回退模式"
    }
}
