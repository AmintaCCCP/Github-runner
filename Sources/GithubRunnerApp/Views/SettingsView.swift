import SwiftUI
import GithubRunnerCore

struct SettingsView: View {
    @EnvironmentObject private var appState: AppState

    @State private var runnerLabelDraft = ""
    @State private var showLabelChangeConfirmation = false
    @State private var showSignOutConfirmation = false
    @State private var showSandboxTechnicalDetails = false
    @State private var showAutomationTechnicalDetails = false

    private var labelValidationError: String? {
        RunnerLabelValidator.validate(runnerLabelDraft)
    }

    private var isLabelDirty: Bool {
        runnerLabelDraft != appState.settings.runnerLabel
    }

    var body: some View {
        Form {
            runnerIdentitySection
            sandboxAndHygieneSection
            powerAndSleepSection
            startupAndNotificationsSection
            automationPermissionsSection
            githubAccountSection
        }
        .formStyle(.grouped)
        .frame(minWidth: 560, maxWidth: 560, minHeight: 560)
        .onAppear {
            runnerLabelDraft = appState.settings.runnerLabel
            appState.refreshFinderAutomationStatus()
            appState.refreshLaunchAtLoginStatus()
            Task { await appState.refreshNotificationStatus() }
        }
        .alert("确认修改运行器标签？", isPresented: $showLabelChangeConfirmation) {
            Button("取消", role: .cancel) {}
            Button("确认保存") {
                commitRunnerLabelChange()
            }
        } message: {
            Text("当前已有 \(appState.managedRepositories.count) 个已接管仓库的工作流指向旧标签“\(appState.settings.runnerLabel)”。修改为“\(runnerLabelDraft)”后，这些工作流将无法匹配新的本地运行器，需要手动更新或重新接管。")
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

    // MARK: - 运行器标识

    private var runnerIdentitySection: some View {
        Section {
            HStack(spacing: 8) {
                TextField("运行器标签", text: $runnerLabelDraft)
                    .help("用于工作流路由与本地运行器注册的自定义标签。")
                    .onSubmit {
                        attemptSaveRunnerLabel()
                    }

                Button("保存") {
                    attemptSaveRunnerLabel()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!isLabelDirty || labelValidationError != nil)

                Button("重置") {
                    runnerLabelDraft = appState.settings.runnerLabel
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!isLabelDirty)
            }

            if let error = labelValidationError {
                Label(error, systemImage: "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("运行器标识")
        } footer: {
            Text("GithubRunner 接管的工作流会将任务路由至该标签（同时配合 self-hosted 与 macOS）。修改后需点击“保存”才会生效。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 沙箱隔离与磁盘清理

    private var sandboxAndHygieneSection: some View {
        Section {
            Toggle(SemanticCopy.sandboxToggleTitle, isOn: $appState.settings.useSandboxExec)
                .help(SemanticCopy.sandboxToggleHelp)

            Text(SemanticCopy.sandboxSummaryDescription)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text(SemanticCopy.sandboxBoundaryHonestNotice)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            DisclosureGroup("技术详情", isExpanded: $showSandboxTechnicalDetails) {
                Text(SemanticCopy.sandboxTechnicalNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
            }
            .font(.caption)

            Toggle("每次作业完成后自动清理临时沙箱", isOn: $appState.settings.autoCleanupAfterJob)
                .help("作业完成后自动删除对应的工作目录、临时文件、SwiftPM/Clang 缓存与 DerivedData。")
        } header: {
            Text("沙箱保护与磁盘维护")
        }
    }

    // MARK: - 电源与防休眠

    private var powerAndSleepSection: some View {
        Section {
            LabeledContent("当前电源状态") {
                HStack(spacing: 8) {
                    StatusPill(
                        title: appState.powerStatus.summaryText,
                        systemImage: appState.powerStatus.isOnBattery ? "battery.75percent" : "powerplug.fill",
                        tint: appState.powerStatus.isLowPowerMode ? .orange : (appState.powerStatus.isOnBattery ? .blue : .green)
                    )
                    if appState.isPreventingSleep {
                        StatusPill(
                            title: "防休眠已激活",
                            systemImage: "bolt.shield.fill",
                            tint: .orange
                        )
                    }
                }
            }

            Toggle("执行构建任务期间防止系统休眠", isOn: $appState.integrationPreferences.preventSleepWhileRunning)
                .help("仅在有活跃本地构建作业时持有防休眠断言，闲置监听时自动释放以节省电量。")

            Toggle("切换为电池供电时自动暂停并切回云端", isOn: $appState.integrationPreferences.pauseOnBatteryPower)

            Toggle("系统开启低电量模式时自动暂停", isOn: $appState.integrationPreferences.pauseOnLowPowerMode)

            Stepper(
                value: $appState.integrationPreferences.lowBatteryThresholdPercent,
                in: 0...50,
                step: 5
            ) {
                if appState.integrationPreferences.lowBatteryThresholdPercent == 0 {
                    Text("低电量自动暂停阈值：已关闭")
                } else {
                    Text("电池电量低于 \(appState.integrationPreferences.lowBatteryThresholdPercent)% 时自动暂停")
                }
            }

            Toggle("插电或系统唤醒后自动恢复本地运行器", isOn: $appState.integrationPreferences.autoResumeOnACPower)
                .help("仅当此前由休眠或电源策略自动暂停时生效，不会覆盖用户手动关闭的开关。")
        } header: {
            Text("电源守卫与防休眠")
        } footer: {
            Text("合盖或进入休眠前会自动将受管仓库切换回 GitHub 云端运行器，避免构建任务在云端无限排队。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 启动与系统通知

    private var startupAndNotificationsSection: some View {
        Section {
            LabeledContent("登录时自动启动") {
                HStack(spacing: 8) {
                    StatusPill(
                        title: appState.launchAtLoginStatus.label,
                        showDot: appState.launchAtLoginStatus.isEnabled,
                        tint: launchAtLoginTint
                    )
                    Toggle("登录时自动启动", isOn: Binding(
                        get: { appState.launchAtLoginStatus.isEnabled },
                        set: { newValue in
                            appState.setLaunchAtLogin(newValue)
                        }
                    ))
                    .labelsHidden()
                    .accessibilityLabel("登录时自动启动开关")
                    .disabled(!LaunchAtLoginManager.isPackagedAppBundle)
                }
            }

            Text(appState.launchAtLoginStatus.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let error = appState.launchAtLoginError {
                InlineBanner(
                    message: error,
                    systemImage: "exclamationmark.triangle.fill",
                    tint: .orange,
                    onDismiss: {
                        appState.launchAtLoginError = nil
                    },
                    compact: true
                )
            }

            HStack {
                Button("打开系统登录项设置") {
                    appState.openLoginItemsSettings()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Spacer()
            }

            Toggle("启动应用并恢复登录后自动开启本地运行器", isOn: $appState.integrationPreferences.autoEnableRunnersOnLaunch)
                .help("仅在已登录且存在已接管仓库、且当前电源条件满足时自动开启。")

            Divider()

            LabeledContent("系统桌面通知") {
                HStack(spacing: 8) {
                    StatusPill(
                        title: appState.notificationPermissionStatus.label,
                        showDot: appState.notificationPermissionStatus.isAuthorized,
                        tint: notificationStatusTint
                    )
                    if !appState.notificationPermissionStatus.isAuthorized {
                        Button("申请通知权限") {
                            Task { await appState.requestNotificationPermission() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!NotificationManager.shared.isSupportedEnvironment)
                    }
                    Button("打开通知设置") {
                        appState.openNotificationSettings()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            Text(appState.notificationPermissionStatus.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Toggle("启用构建状态桌面通知", isOn: $appState.integrationPreferences.notificationsEnabled)

            if appState.integrationPreferences.notificationsEnabled {
                Toggle("本地作业开始时通知", isOn: $appState.integrationPreferences.notifyOnJobStart)
                Toggle("本地作业完成时通知", isOn: $appState.integrationPreferences.notifyOnJobCompletion)
                Toggle("运行器异常或自动切换云端时通知", isOn: $appState.integrationPreferences.notifyOnRunnerError)
            }
        } header: {
            Text("启动与系统通知")
        }
    }

    // MARK: - 访达自动化权限

    private var automationPermissionsSection: some View {
        Section {
            LabeledContent("访达自动化权限") {
                HStack(spacing: 8) {
                    StatusPill(
                        title: appState.finderAutomationStatus.label,
                        showDot: appState.finderAutomationStatus.isGranted,
                        tint: appState.finderAutomationStatus.tint
                    )
                    Button {
                        appState.refreshFinderAutomationStatus()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help("刷新访达自动化权限状态")
                    .accessibilityLabel("刷新访达自动化权限状态")
                    .disabled(appState.isRequestingFinderAutomation)
                }
            }

            Text(appState.finderAutomationStatus.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            FinderAutomationActionButtons(
                status: appState.finderAutomationStatus,
                isRequesting: appState.isRequestingFinderAutomation,
                controlSize: .regular,
                hideWhenGranted: false,
                onRequestPermission: {
                    appState.requestFinderAutomationPermission()
                },
                onOpenSettings: {
                    appState.openAutomationPrivacySettings()
                }
            )

            DisclosureGroup("技术详情", isExpanded: $showAutomationTechnicalDetails) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(SemanticCopy.automationTechnicalNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let diagnostic = appState.finderAutomationStatus.diagnosticDetail {
                        Text(diagnostic)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)
                            .textSelection(.enabled)
                    }
                }
                .padding(.top, 4)
            }
            .font(.caption)
        } header: {
            Text("macOS 自动化权限")
        } footer: {
            Text(SemanticCopy.automationPermissionFooter)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - GitHub 账号

    private var githubAccountSection: some View {
        Section {
            if let user = appState.currentUser {
                LabeledContent("当前登录账号") {
                    Text("@\(user.login)")
                        .font(.body.weight(.medium))
                }
                HStack {
                    Spacer()
                    Button("退出登录并停用本地运行器", role: .destructive) {
                        showSignOutConfirmation = true
                    }
                }
            } else {
                Text("尚未登录 GitHub 账号。")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("GitHub 账号")
        }
    }

    // MARK: - 辅助方法

    private func attemptSaveRunnerLabel() {
        guard isLabelDirty, labelValidationError == nil else { return }
        if !appState.managedRepositories.isEmpty {
            showLabelChangeConfirmation = true
        } else {
            commitRunnerLabelChange()
        }
    }

    private func commitRunnerLabelChange() {
        let trimmed = runnerLabelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard RunnerLabelValidator.validate(trimmed) == nil else { return }
        appState.settings.runnerLabel = trimmed
        runnerLabelDraft = trimmed
    }

    private var launchAtLoginTint: Color {
        switch appState.launchAtLoginStatus {
        case .enabled:
            return .green
        case .requiresApproval:
            return .orange
        case .notRegistered, .notFound, .unavailable:
            return .secondary
        }
    }

    private var notificationStatusTint: Color {
        switch appState.notificationPermissionStatus {
        case .authorized:
            return .green
        case .denied:
            return .red
        case .notDetermined:
            return .orange
        case .unknown, .unavailable:
            return .secondary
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
