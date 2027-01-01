import AppKit
import Foundation
import UserNotifications

/// 系统通知授权状态。
public enum NotificationPermissionStatus: Equatable, Sendable {
    case unknown
    case authorized
    case denied
    case notDetermined
    case unavailable(String)

    public var isAuthorized: Bool {
        self == .authorized
    }

    public var label: String {
        switch self {
        case .unknown:
            return "检测中…"
        case .authorized:
            return "已允许"
        case .denied:
            return "已关闭"
        case .notDetermined:
            return "尚未授权"
        case .unavailable:
            return "当前环境不可用"
        }
    }

    public var detail: String {
        switch self {
        case .unknown:
            return "正在检测系统通知权限状态。"
        case .authorized:
            return "已允许发送桌面通知，可在作业完成、失败或运行器异常时及时提醒。"
        case .denied:
            return "系统通知权限已关闭，请前往“系统设置 → 通知”为 GithubRunner 开启允许通知。"
        case .notDetermined:
            return "点击“申请通知权限”后，系统将弹出通知授权提示。"
        case .unavailable(let reason):
            return reason
        }
    }
}

/// 封装 `UNUserNotificationCenter`，在非 `.app` Bundle 环境下严格跳过调用以避免崩溃。
@MainActor
public final class NotificationManager: NSObject, UNUserNotificationCenterDelegate {
    public static let shared = NotificationManager()

    private static let notificationSettingsURLString = "x-apple.systempreferences:com.apple.Notifications-Settings.extension"

    public var isSupportedEnvironment: Bool {
        let isAppBundle = Bundle.main.bundleURL.pathExtension == "app"
        let hasBundleID = !(Bundle.main.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return isAppBundle && hasBundleID
    }

    private override init() {
        super.init()
        if isSupportedEnvironment {
            UNUserNotificationCenter.current().delegate = self
        }
    }

    public func refreshAuthorizationStatus() async -> NotificationPermissionStatus {
        guard isSupportedEnvironment else {
            return .unavailable("当前以非应用包模式运行，系统通知已自动安全降级为关闭。")
        }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return .authorized
        case .denied:
            return .denied
        case .notDetermined:
            return .notDetermined
        @unknown default:
            return .unavailable("无法识别当前通知权限状态，请前往系统设置检查。")
        }
    }

    public func requestAuthorization() async -> NotificationPermissionStatus {
        guard isSupportedEnvironment else {
            return .unavailable("当前以非应用包模式运行，请打包为 GithubRunner.app 后启用通知。")
        }
        do {
            _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        } catch {
            // 忽略异常并回读最新状态
        }
        return await refreshAuthorizationStatus()
    }

    public func postNotification(title: String, body: String, identifier: String = UUID().uuidString) {
        guard isSupportedEnvironment else { return }
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        center.add(request) { _ in }
    }

    public func openNotificationSettings() {
        guard let url = URL(string: Self.notificationSettingsURLString) else { return }
        NSWorkspace.shared.open(url)
    }

    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
}
