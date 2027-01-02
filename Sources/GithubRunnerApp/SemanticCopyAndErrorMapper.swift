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

/// 面向界面的结构化错误展示模型：主文案为自然中文，底层技术信息收拢至可展开诊断明细。
public struct PresentableError: Equatable, Sendable {
    public let message: String
    public let technicalDetails: [String]

    public init(message: String, technicalDetails: [String] = []) {
        self.message = message
        self.technicalDetails = technicalDetails
    }
}

/// 集中式中文语义文案与错误映射层，统一管理全应用术语并消除重复描述。
public enum SemanticCopy {
    // MARK: - 沙盒与权限统一说明文案

    public static let sandboxToggleTitle = "启用系统沙箱隔离保护（推荐）"
    public static let sandboxToggleHelp = "开启后使用 macOS Seatbelt 沙盒隔离应用控制面、偏好设置、敏感凭证与宿主机配置目录。"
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
            return "注册运行器"
        case .listening:
            return "监听任务中"
        case .runningJob:
            return "正在执行作业"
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

    public static func workflowStatusBadgeTitle(_ status: WorkflowStatus) -> String {
        switch status {
        case .unmanaged:
            return "未接管"
        case .prPending(let pr):
            return "PR #\(pr.number) 待合并"
        case .managed:
            return "已接管"
        case .noMacOSJobs:
            return "无 macOS 任务"
        }
    }

    // MARK: - 错误映射

    public static func mapError(_ error: Error, fallback: String = "操作失败，请稍后重试。") -> PresentableError {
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
                technicalDetails: details
            )
        }

        if let ghError = error as? GHCLIAuthError {
            switch ghError {
            case .cliNotFound:
                return PresentableError(
                    message: "未在本机找到 GitHub CLI（gh），请先安装或直接粘贴个人访问令牌。",
                    technicalDetails: [ghError.localizedDescription]
                )
            case .notAuthenticated(let output):
                return PresentableError(
                    message: "本地 GitHub CLI 尚未登录，请先在终端运行登录命令或改用个人访问令牌。",
                    technicalDetails: output.isEmpty ? [] : [output]
                )
            case .emptyToken:
                return PresentableError(
                    message: "未能从本地 GitHub CLI 读取到有效令牌，请重新登录后重试。",
                    technicalDetails: [ghError.localizedDescription]
                )
            }
        }

        let raw = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = raw.lowercased()

        if lower.contains("401") || lower.contains("bad credentials") || lower.contains("unauthorized") {
            return PresentableError(
                message: "GitHub 身份认证失败，访问令牌可能已过期或无效，请重新检查令牌。",
                technicalDetails: raw.isEmpty ? [] : [raw]
            )
        }
        if lower.contains("403") || lower.contains("forbidden") || lower.contains("rate limit") {
            return PresentableError(
                message: "GitHub 接口拒绝访问或触发了速率限制，请检查令牌权限（repo、workflow）或稍后重试。",
                technicalDetails: raw.isEmpty ? [] : [raw]
            )
        }
        if lower.contains("offline") || lower.contains("timed out") || lower.contains("network") || lower.contains("could not connect") {
            return PresentableError(
                message: "网络连接异常，无法连接 GitHub 服务，请检查网络后重试。",
                technicalDetails: raw.isEmpty ? [] : [raw]
            )
        }

        return PresentableError(
            message: raw.isEmpty ? fallback : raw,
            technicalDetails: []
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
