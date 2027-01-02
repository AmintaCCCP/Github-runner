import Foundation
import GithubRunnerCore

/// 应用层系统集成偏好设置（独立持久化于 UserDefaults，不改动 GithubRunnerCore.AppSettings）。
public struct AppIntegrationPreferences: Codable, Equatable, Sendable {
    public var preventSleepWhileRunning: Bool
    public var pauseOnBatteryPower: Bool
    public var pauseOnLowPowerMode: Bool
    public var lowBatteryThresholdPercent: Int
    public var autoResumeOnACPower: Bool
    public var autoEnableRunnersOnLaunch: Bool
    public var notificationsEnabled: Bool
    public var notifyOnJobStart: Bool
    public var notifyOnJobCompletion: Bool
    public var notifyOnRunnerError: Bool

    public static let userDefaultsKey = "com.amintacccp.github-runner.integration-preferences"

    public init(
        preventSleepWhileRunning: Bool = true,
        pauseOnBatteryPower: Bool = false,
        pauseOnLowPowerMode: Bool = true,
        lowBatteryThresholdPercent: Int = 20,
        autoResumeOnACPower: Bool = true,
        autoEnableRunnersOnLaunch: Bool = false,
        notificationsEnabled: Bool = true,
        notifyOnJobStart: Bool = false,
        notifyOnJobCompletion: Bool = true,
        notifyOnRunnerError: Bool = true
    ) {
        self.preventSleepWhileRunning = preventSleepWhileRunning
        self.pauseOnBatteryPower = pauseOnBatteryPower
        self.pauseOnLowPowerMode = pauseOnLowPowerMode
        self.lowBatteryThresholdPercent = lowBatteryThresholdPercent
        self.autoResumeOnACPower = autoResumeOnACPower
        self.autoEnableRunnersOnLaunch = autoEnableRunnersOnLaunch
        self.notificationsEnabled = notificationsEnabled
        self.notifyOnJobStart = notifyOnJobStart
        self.notifyOnJobCompletion = notifyOnJobCompletion
        self.notifyOnRunnerError = notifyOnRunnerError
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.preventSleepWhileRunning = try container.decodeIfPresent(Bool.self, forKey: .preventSleepWhileRunning) ?? true
        self.pauseOnBatteryPower = try container.decodeIfPresent(Bool.self, forKey: .pauseOnBatteryPower) ?? false
        self.pauseOnLowPowerMode = try container.decodeIfPresent(Bool.self, forKey: .pauseOnLowPowerMode) ?? true
        self.lowBatteryThresholdPercent = try container.decodeIfPresent(Int.self, forKey: .lowBatteryThresholdPercent) ?? 20
        self.autoResumeOnACPower = try container.decodeIfPresent(Bool.self, forKey: .autoResumeOnACPower) ?? true
        self.autoEnableRunnersOnLaunch = try container.decodeIfPresent(Bool.self, forKey: .autoEnableRunnersOnLaunch) ?? false
        self.notificationsEnabled = try container.decodeIfPresent(Bool.self, forKey: .notificationsEnabled) ?? true
        self.notifyOnJobStart = try container.decodeIfPresent(Bool.self, forKey: .notifyOnJobStart) ?? false
        self.notifyOnJobCompletion = try container.decodeIfPresent(Bool.self, forKey: .notifyOnJobCompletion) ?? true
        self.notifyOnRunnerError = try container.decodeIfPresent(Bool.self, forKey: .notifyOnRunnerError) ?? true
    }

    public static func load(
        from defaults: UserDefaults = .standard,
        key: String = AppIntegrationPreferences.userDefaultsKey
    ) -> AppIntegrationPreferences {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode(AppIntegrationPreferences.self, from: data) else {
            return AppIntegrationPreferences()
        }
        return decoded
    }

    public func save(
        to defaults: UserDefaults = .standard,
        key: String = AppIntegrationPreferences.userDefaultsKey
    ) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: key)
        }
    }
}

/// 运行器标签合法性校验器，避免按键即时写入导致非法标签破坏 GitHub Actions 路由。
public enum RunnerLabelValidator {
    public static let minLength = 1
    public static let maxLength = 64

    public static func validate(_ rawValue: String) -> String? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return "运行器标签不能为空。"
        }
        if rawValue != trimmed {
            return "运行器标签首尾不能包含空格。"
        }
        if trimmed.count > maxLength {
            return "运行器标签长度不能超过 \(maxLength) 个字符。"
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        if trimmed.unicodeScalars.contains(where: { !allowed.contains($0) }) {
            return "仅允许使用英文字母、数字、连字符（-）、下划线（_）与点号（.）。"
        }
        return nil
    }
}

/// 错误恢复操作动作，用于引导用户在错误横幅中一键恢复。
public enum ErrorRecoveryAction: Equatable, Sendable {
    case reauthenticate
    case retry
    case openSettings
    case openStorage
    case openLogs
    case openGitHubTokenPage

    public var buttonTitle: String {
        switch self {
        case .reauthenticate: return "重新登录"
        case .retry: return "重试"
        case .openSettings: return "打开设置"
        case .openStorage: return "前往存储与沙箱"
        case .openLogs: return "查看日志"
        case .openGitHubTokenPage: return "生成新令牌"
        }
    }
}

/// 面向界面的结构化错误展示模型：主文案为自然中文，底层技术信息收拢至可展开诊断明细。
public struct PresentableError: Equatable, Sendable {
    public let message: String
    public let technicalDetails: [String]
    public let recoveryAction: ErrorRecoveryAction?

    public init(
        message: String,
        technicalDetails: [String] = [],
        recoveryAction: ErrorRecoveryAction? = nil
    ) {
        self.message = message
        self.technicalDetails = technicalDetails
        self.recoveryAction = recoveryAction
    }
}

/// 集中式中文语义文案与错误映射层，统一管理全应用术语（沙箱、已接管仓库、作业）并消除重复描述。
public enum SemanticCopy {
    // MARK: - 沙箱与权限统一说明文案

    public static let sandboxToggleTitle = "启用系统沙箱隔离保护（推荐）"
    public static let sandboxToggleHelp = "开启后使用 macOS Seatbelt 沙箱隔离应用控制面、偏好设置、敏感凭证与宿主机配置目录。"
    public static let sandboxSummaryDescription = "独立运行目录与构建缓存隔离始终生效。开启 Seatbelt 沙箱保护后，会阻止作业读写应用控制面与其他并发沙箱、拦截读取和写入常见敏感凭证及本应用偏好设置，并禁止写入个人目录、偏好设置目录、Shell/Git 配置与系统核心目录；同时可能影响需要控制访达的磁盘镜像（DMG）打包流程。"
    public static let sandboxBoundaryHonestNotice = "保护边界说明：当前策略基于宽松黑名单模型，拒绝读写应用数据根目录（~/Library/Caches/GithubRunner，仅放行当前运行沙箱读写与运行器二进制只读）、敏感凭证与配置（~/.ssh、~/.gnupg、~/.aws、~/.kube、~/Library/Keychains、~/.config/gh、~/.config/git、~/.config/gcloud、~/.docker、~/.azure、~/.netrc、~/.git-credentials、~/.npmrc、~/.pypirc、~/.cargo/credentials.toml、~/.gem/credentials、~/.m2/settings.xml、~/.gradle/gradle.properties 及 ~/Library/Preferences/com.amintacccp.github-runner.plist），并拒绝写入个人目录、~/Library/Preferences、~/Library/LaunchAgents、~/.gitconfig、Shell 启动脚本及系统核心目录，同时限制跨进程信息探测；保留系统编译与签名工具链的正常只读访问。"
    public static let sandboxTechnicalDisclosureTitle = "技术详情与策略预览"
    public static let sandboxTechnicalNote = "底层通过 macOS Seatbelt（sandbox-exec）执行隔离策略，包含控制面与同级沙箱隔离、敏感凭证读写拦截、策略与运行器脚本防篡改及跨进程信息隔离；开启后系统会拦截 AppleScript（osascript）与访达 AppleEvents 调用，从而影响 create-dmg 或 Tauri bundle_dmg.sh 等镜像打包脚本。"
    public static let automationPermissionFooter = "部分磁盘镜像（DMG）打包流程需要通过系统自动化控制访达来配置安装窗口布局。使用本地临时签名重新打包替换应用后，macOS 可能需要您在系统设置中重新勾选授权。"
    public static let automationTechnicalNote = "底层依赖 macOS 自动化（AppleEvents）授权，供 create-dmg、Tauri bundle_dmg.sh 等脚本调用访达完成镜像外观设置。"

    // MARK: - 状态语义文案映射

    public static func variableStateTitle(_ state: LocalRunnerVariableState) -> String {
        switch state {
        case .enabled:
            return "本地优先"
        case .disabled:
            return "云端回退"
        case .unset:
            return "未配置"
        case .unknown:
            return "状态未知"
        }
    }

    public static func variableStateHelp(_ state: LocalRunnerVariableState) -> String {
        switch state {
        case .enabled:
            return "当前仓库已启用本地 Mac 运行器优先路由（仓库变量 \(AppSettings.actionsVariableName)=true）。"
        case .disabled:
            return "当前仓库已切换为 GitHub 云端运行器模式（仓库变量 \(AppSettings.actionsVariableName)=false）。"
        case .unset:
            return "尚未设置仓库路由变量（\(AppSettings.actionsVariableName)），将默认使用云端运行器。"
        case .unknown:
            return "未能读取仓库路由变量（\(AppSettings.actionsVariableName)），请检查令牌权限或刷新重试。"
        }
    }

    public static func sessionStateTitle(_ state: RunnerSessionState) -> String {
        switch state {
        case .preparing:
            return "准备沙箱"
        case .registering:
            return "运行器启动中"
        case .listening:
            return "运行器启动中"
        case .runningJob:
            return "执行作业中"
        case .cleaningUp:
            return "清理沙箱中"
        case .stopping:
            return "正在停止"
        case .stopped:
            return "已停止"
        case .failed:
            return "运行异常"
        }
    }

    public static func lifecycleStateTitle(_ state: RepositoryLifecycleState) -> String {
        switch state {
        case .active:
            return "运行中"
        case .standby:
            return "按需待命"
        case .queued:
            return "排队等待槽位"
        case .backingOff:
            return "自动退避中"
        case .draining:
            return "优雅排空中"
        case .paused:
            return "已暂停"
        case .stopped:
            return "已停止"
        }
    }

    public static func workflowStatusBadgeTitle(_ status: WorkflowStatus) -> String {
        switch status {
        case .unmanaged:
            return "未接管"
        case .prPending(let pr):
            return "PR #\(pr.number) 待合并"
        case .managed:
            return "已接管"
        case .noMacOSJobs:
            return "无 macOS 作业"
        }
    }

    /// 退出登录前的动态风险提示文案（复用至侧边栏与设置页）。
    public static func signOutWarningMessage(snapshot: RunnerCoordinatorSnapshot) -> String {
        let runningCount = snapshot.activeSessions.filter { $0.state == .runningJob }.count
        if runningCount > 0 {
            return "当前有 \(runningCount) 个本地作业正在执行。退出登录将立即停止全部运行器、将已接管仓库切回云端运行器，并从本机钥匙串清除保存的令牌。确定要继续吗？"
        }
        if snapshot.isGlobalSwitchEnabled || snapshot.isDraining {
            return "退出登录将关闭本地运行器总开关、将已接管仓库切回云端运行器，并清除本机钥匙串中的个人访问令牌。确定要退出吗？"
        }
        return "退出登录后将清除本机钥匙串中保存的个人访问令牌，下次需要重新认证。确定要退出吗？"
    }

    /// 将底层存储清理报错统一格式化为带中文前缀的可读明细。
    public static func formatCleanupError(_ rawError: String) -> String {
        let trimmed = rawError.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "清理失败：未知文件系统错误" }
        if trimmed.hasPrefix("清理") || trimmed.hasPrefix("删除") || trimmed.hasPrefix("无法") {
            return trimmed
        }
        return "清理失败：\(trimmed)"
    }

    // MARK: - 错误映射

    public static func mapError(_ error: Error, fallback: String = "操作失败，请稍后重试。") -> PresentableError {
        if error is CancellationError {
            return PresentableError(
                message: "操作已取消。",
                technicalDetails: [],
                recoveryAction: nil
            )
        }

        if let apiError = error as? GitHubAPIError {
            switch apiError {
            case .unauthorized:
                return PresentableError(
                    message: "GitHub 身份认证失败，个人访问令牌可能已过期或无效，请重新登录并检查权限。",
                    technicalDetails: [apiError.localizedDescription],
                    recoveryAction: .reauthenticate
                )
            case .missingRequiredScopes(let scopes):
                let list = scopes.joined(separator: "、")
                return PresentableError(
                    message: "当前个人访问令牌缺少必需权限（\(list)），请重新生成包含 repo 与 workflow 权限的令牌。",
                    technicalDetails: [apiError.localizedDescription],
                    recoveryAction: .openGitHubTokenPage
                )
            case .rateLimited(_, let message, let retryAfter, let resetAt):
                let waitHint: String
                if let retryAfter {
                    waitHint = "请在约 \(max(1, Int(retryAfter.rounded()))) 秒后重试。"
                } else if let resetAt {
                    waitHint = "预计约 \(max(1, Int(resetAt.timeIntervalSinceNow.rounded()))) 秒后恢复。"
                } else {
                    waitHint = "请稍后重试。"
                }
                return PresentableError(
                    message: "GitHub API 触发速率限制，\(waitHint)",
                    technicalDetails: message.isEmpty ? [] : [message],
                    recoveryAction: .retry
                )
            case .notFound(let resource):
                return PresentableError(
                    message: "未找到对应的 GitHub 仓库或资源，请确认名称无误且当前账号有访问权限。",
                    technicalDetails: [resource],
                    recoveryAction: .retry
                )
            case .httpError(let statusCode, let message):
                if statusCode == 403 {
                    return PresentableError(
                        message: "GitHub 拒绝了当前操作，请检查令牌是否具备目标仓库的写入与 Actions 变量权限。",
                        technicalDetails: ["HTTP 403: \(message)"],
                        recoveryAction: .openGitHubTokenPage
                    )
                }
                if statusCode == 422 {
                    return PresentableError(
                        message: "GitHub 返回参数校验失败，目标分支或文件可能已被更新，请刷新后重试。",
                        technicalDetails: ["HTTP 422: \(message)"],
                        recoveryAction: .retry
                    )
                }
                return PresentableError(
                    message: "GitHub 服务暂时返回异常（状态码 \(statusCode)），请稍后重试。",
                    technicalDetails: message.isEmpty ? ["HTTP \(statusCode)"] : ["HTTP \(statusCode): \(message)"],
                    recoveryAction: .retry
                )
            case .invalidURL(let path):
                return PresentableError(
                    message: "请求地址格式无效，请检查仓库名称或网络配置。",
                    technicalDetails: [path],
                    recoveryAction: .retry
                )
            case .decodingError(let details):
                return PresentableError(
                    message: "解析 GitHub 返回数据时发生异常，请稍后重试。",
                    technicalDetails: [details],
                    recoveryAction: .retry
                )
            }
        }

        if let binaryError = error as? RunnerBinaryError {
            switch binaryError {
            case .matchingAssetNotFound(let arch):
                return PresentableError(
                    message: "未在官方发布版本中找到适配 \(arch.rawValue) 架构的 macOS 运行器安装包，请稍后重试。",
                    technicalDetails: [binaryError.localizedDescription],
                    recoveryAction: .retry
                )
            case .missingChecksum:
                return PresentableError(
                    message: "官方运行器发布信息缺少 SHA-256 校验和，为保障安全已停止安装。",
                    technicalDetails: [binaryError.localizedDescription],
                    recoveryAction: .retry
                )
            case .untrustedDownloadURL(let url):
                return PresentableError(
                    message: "检测到不受信任的下载地址，已自动拦截运行器下载。",
                    technicalDetails: [url.absoluteString],
                    recoveryAction: .openLogs
                )
            case .invalidReleaseMetadata(let details):
                return PresentableError(
                    message: "运行器版本元数据校验未通过，请稍后重试。",
                    technicalDetails: [details],
                    recoveryAction: .retry
                )
            case .checksumMismatch(let expected, let actual):
                return PresentableError(
                    message: "运行器安装包完整性校验未通过，可能因网络传输损坏，请重新下载。",
                    technicalDetails: ["期望：\(expected)", "实际：\(actual)"],
                    recoveryAction: .retry
                )
            case .extractionFailed(let details):
                return PresentableError(
                    message: "解压运行器安装包失败，请检查磁盘剩余空间后重试。",
                    technicalDetails: details.isEmpty ? [] : [details],
                    recoveryAction: .openStorage
                )
            }
        }

        if let takeoverError = error as? WorkflowTakeoverError {
            switch takeoverError {
            case .noChangesNeeded:
                return PresentableError(
                    message: "该工作流已完成本地优先路由配置，或不包含 macOS 作业，无需再次创建 PR。",
                    technicalDetails: [],
                    recoveryAction: nil
                )
            case .invalidRepositoryName(let name):
                return PresentableError(
                    message: "仓库名称格式无效，请输入“所有者/仓库名”格式（例如 owner/repo）。",
                    technicalDetails: [name],
                    recoveryAction: nil
                )
            }
        }

        if let tokenError = error as? TokenStoreError {
            var details: [String] = []
            if let suggestion = tokenError.recoverySuggestion {
                details.append("建议：\(suggestion)")
            }
            if let code = tokenError.diagnosticCode {
                details.append("诊断码：\(code)")
            }
            return PresentableError(
                message: tokenError.errorDescription ?? fallback,
                technicalDetails: details,
                recoveryAction: .reauthenticate
            )
        }

        if let ghError = error as? GHCLIAuthError {
            switch ghError {
            case .cliNotFound:
                return PresentableError(
                    message: "未在本机找到 GitHub CLI（gh），请先安装或直接粘贴个人访问令牌。",
                    technicalDetails: [ghError.localizedDescription],
                    recoveryAction: .openGitHubTokenPage
                )
            case .notAuthenticated(let output):
                return PresentableError(
                    message: "本地 GitHub CLI 尚未登录，请先在终端运行登录命令或改用个人访问令牌。",
                    technicalDetails: output.isEmpty ? [] : [output],
                    recoveryAction: .openGitHubTokenPage
                )
            case .emptyToken:
                return PresentableError(
                    message: "未能从本地 GitHub CLI 读取到有效令牌，请重新登录后重试。",
                    technicalDetails: [ghError.localizedDescription],
                    recoveryAction: .retry
                )
            }
        }

        if let urlError = error as? URLError {
            return PresentableError(
                message: "网络连接异常，无法连接 GitHub 服务，请检查网络或代理设置后重试。",
                technicalDetails: ["URLError(\(urlError.code.rawValue)): \(urlError.localizedDescription)"],
                recoveryAction: .retry
            )
        }

        let raw = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = raw.lowercased()

        if lower.contains("401") || lower.contains("bad credentials") || lower.contains("unauthorized") {
            return PresentableError(
                message: "GitHub 身份认证失败，个人访问令牌可能已过期或无效，请重新检查令牌。",
                technicalDetails: raw.isEmpty ? [] : [raw],
                recoveryAction: .reauthenticate
            )
        }
        if lower.contains("403") || lower.contains("forbidden") || lower.contains("rate limit") {
            return PresentableError(
                message: "GitHub 接口拒绝访问或触发了速率限制，请检查令牌权限（repo、workflow）或稍后重试。",
                technicalDetails: raw.isEmpty ? [] : [raw],
                recoveryAction: .retry
            )
        }
        if lower.contains("offline") || lower.contains("timed out") || lower.contains("network") || lower.contains("could not connect") {
            return PresentableError(
                message: "网络连接异常，无法连接 GitHub 服务，请检查网络后重试。",
                technicalDetails: raw.isEmpty ? [] : [raw],
                recoveryAction: .retry
            )
        }
        if lower.contains("disk") || lower.contains("no space") || raw.contains("磁盘") {
            return PresentableError(
                message: "磁盘剩余空间不足，请先清理无用沙箱释放空间后重试。",
                technicalDetails: raw.isEmpty ? [] : [raw],
                recoveryAction: .openStorage
            )
        }

        return PresentableError(
            message: fallback,
            technicalDetails: raw.isEmpty ? [] : [raw],
            recoveryAction: .retry
        )
    }

    // MARK: - 日志格式化导出

    public static func formatLogsForExport(_ entries: [RunnerLogEntry]) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return entries.map { entry in
            let ts = formatter.string(from: entry.timestamp)
            return "[\(ts)] [\(entry.level.rawValue.uppercased())] [\(entry.source)] \(entry.message)"
        }.joined(separator: "\n")
    }
}
