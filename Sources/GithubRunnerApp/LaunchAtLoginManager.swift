import AppKit
import Foundation
import ServiceManagement

/// 登录时启动状态。
public enum LaunchAtLoginStatus: Equatable, Sendable {
    case enabled
    case requiresApproval
    case notRegistered
    case notFound
    case unavailable(String)

    public var isEnabled: Bool {
        self == .enabled
    }

    public var label: String {
        switch self {
        case .enabled:
            return "已启用"
        case .requiresApproval:
            return "需系统批准"
        case .notRegistered:
            return "未启用"
        case .notFound:
            return "未找到服务"
        case .unavailable:
            return "当前环境不可用"
        }
    }

    public var detail: String {
        switch self {
        case .enabled:
            return "登录 macOS 时将自动启动 GithubRunner。"
        case .requiresApproval:
            return "已在系统注册，但需要前往“系统设置 → 通用 → 登录项”手动批准启用。"
        case .notRegistered:
            return "开启后可在登录 macOS 时自动驻留菜单栏，无需每次手动打开。"
        case .notFound:
            return "系统未能定位当前应用包，建议将 GithubRunner.app 移至“应用程序”文件夹后重试。"
        case .unavailable(let reason):
            return reason
        }
    }
}

/// 封装 macOS 14+ `SMAppService.mainApp`，在非 `.app` 或 ad-hoc 签名环境下安全降级。
public enum LaunchAtLoginManager {
    public static var isPackagedAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    public static func currentStatus() -> LaunchAtLoginStatus {
        guard isPackagedAppBundle else {
            return .unavailable("当前以开发命令行模式运行（非 .app 应用包），无法注册登录时启动。")
        }
        switch SMAppService.mainApp.status {
        case .enabled:
            return .enabled
        case .requiresApproval:
            return .requiresApproval
        case .notRegistered:
            return .notRegistered
        case .notFound:
            return .notFound
        @unknown default:
            return .unavailable("无法识别当前登录项状态，请前往系统设置查看。")
        }
    }

    public static func setEnabled(_ enabled: Bool) -> (status: LaunchAtLoginStatus, error: PresentableError?) {
        guard isPackagedAppBundle else {
            let reason = "当前未以 .app 应用包运行，请打包为 GithubRunner.app 后再启用登录时启动。"
            return (.unavailable(reason), PresentableError(message: reason))
        }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            return (currentStatus(), nil)
        } catch {
            let status = currentStatus()
            let message = enabled
                ? "无法开启登录时启动。若应用位于临时目录或使用本地临时签名，请先将其移至“应用程序”文件夹，或在系统设置中手动添加。"
                : "关闭登录时启动失败，可前往“系统设置 → 通用 → 登录项”手动管理。"
            let raw = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            return (status, PresentableError(message: message, technicalDetails: raw.isEmpty ? [] : [raw]))
        }
    }

    @MainActor
    public static func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
