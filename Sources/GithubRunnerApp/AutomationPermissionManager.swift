import AppKit
import CoreServices
import Foundation

public enum FinderAutomationStatus: Equatable, Sendable {
    case unknown
    case granted
    case notRequested
    case denied
    case unavailable(OSStatus)

    public var isGranted: Bool {
        self == .granted
    }

    public var label: String {
        switch self {
        case .unknown:
            return "检测中…"
        case .granted:
            return "已授权"
        case .notRequested:
            return "尚未申请"
        case .denied:
            return "已拒绝"
        case .unavailable:
            return "暂不可用"
        }
    }

    public var detail: String {
        switch self {
        case .unknown:
            return "正在检测访达（Finder）自动化控制权限状态。"
        case .granted:
            return "GithubRunner 已获得访达自动化权限，可正常执行磁盘镜像（DMG）打包流程。"
        case .notRequested:
            return "尚未申请权限。点击“申请权限”后，系统将弹出授权确认框，用于支持磁盘镜像（DMG）窗口布局自动化。"
        case .denied:
            return "系统隐私设置已拒绝该权限。请前往“隐私与安全性 → 自动化”为 GithubRunner 开启“访达”开关；若刚替换过新版本应用包，可先关闭再重新开启。"
        case .unavailable(let status):
            if status == OSStatus(procNotFound) {
                return "当前未检测到正在运行的访达进程，请先打开访达后点击刷新重试。"
            }
            return "暂时无法读取访达自动化权限状态，请稍后刷新或前往系统设置手动检查。"
        }
    }

    /// 供技术详情区域折叠展示的底层诊断信息。
    public var diagnosticDetail: String? {
        switch self {
        case .unavailable(let status):
            return "AppleEvents 权限检测返回码：OSStatus \(status)"
        default:
            return nil
        }
    }
}

public enum AutomationPermissionManager {
    public static let finderBundleIdentifier = "com.apple.finder"
    public static let automationPrivacySettingsURLString = "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"

    /// 查询或请求 macOS 访达自动化（AppleEvents）权限。
    /// 当 `askUserIfNeeded` 为 `true` 时必须在后台线程调用，避免阻塞主线程界面。
    public static func determineFinderPermission(askUserIfNeeded: Bool) -> FinderAutomationStatus {
        let targetDescriptor = NSAppleEventDescriptor(bundleIdentifier: finderBundleIdentifier)
        let status: OSStatus = withExtendedLifetime(targetDescriptor) {
            guard let aeDesc = targetDescriptor.aeDesc else {
                return -1
            }
            return AEDeterminePermissionToAutomateTarget(
                aeDesc,
                AEEventClass(typeWildCard),
                AEEventID(typeWildCard),
                askUserIfNeeded
            )
        }

        switch status {
        case OSStatus(noErr):
            return .granted
        case OSStatus(errAEEventWouldRequireUserConsent):
            return .notRequested
        case OSStatus(errAEEventNotPermitted):
            return .denied
        default:
            return .unavailable(status)
        }
    }

    @MainActor
    public static func openAutomationPrivacySettings() {
        guard let url = URL(string: automationPrivacySettingsURLString) else { return }
        NSWorkspace.shared.open(url)
    }
}
