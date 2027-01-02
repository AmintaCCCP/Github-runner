import AppKit
import Foundation
import IOKit.ps
import IOKit.pwr_mgt

/// 当前电源与电池状态快照。
public struct PowerStatus: Equatable, Sendable {
    public let isOnBattery: Bool
    public let batteryLevelPercent: Int?
    public let isLowPowerMode: Bool

    public init(
        isOnBattery: Bool = false,
        batteryLevelPercent: Int? = nil,
        isLowPowerMode: Bool = false
    ) {
        self.isOnBattery = isOnBattery
        self.batteryLevelPercent = batteryLevelPercent
        self.isLowPowerMode = isLowPowerMode
    }

    public var summaryText: String {
        if isLowPowerMode {
            if let percent = batteryLevelPercent {
                return "低电量模式（\(percent)%）"
            }
            return "低电量模式"
        }
        if isOnBattery {
            if let percent = batteryLevelPercent {
                return "电池供电（\(percent)%）"
            }
            return "电池供电"
        }
        return "交流电源"
    }
}

/// 负责在活跃构建期间持有 IOKit 防休眠断言，并监听电源状态与系统休眠/唤醒事件。
/// 在 ad-hoc 签名环境下完全安全容错，任何 IOKit 调用失败均平滑降级而不崩溃。
@MainActor
public final class PowerAssertionManager {
    public private(set) var isPreventingSleep = false
    public private(set) var currentPowerStatus = PowerStatus()

    public var onPowerStatusChanged: ((PowerStatus) -> Void)?
    public var onSystemWillSleep: (() -> Void)?
    public var onSystemDidWake: (() -> Void)?

    private var sleepAssertionID: IOPMAssertionID = 0
    private var powerSourceRunLoopSource: CFRunLoopSource?
    private var lowPowerObserver: NSObjectProtocol?
    private var willSleepObserver: NSObjectProtocol?
    private var didWakeObserver: NSObjectProtocol?
    private var debounceTask: Task<Void, Never>?

    public init() {
        currentPowerStatus = Self.readCurrentPowerStatus()
        startMonitoring()
    }

    deinit {
        if sleepAssertionID != 0 {
            _ = IOPMAssertionRelease(sleepAssertionID)
            sleepAssertionID = 0
        }
        if let source = powerSourceRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
            powerSourceRunLoopSource = nil
        }
        if let lowPowerObserver {
            NotificationCenter.default.removeObserver(lowPowerObserver)
        }
        if let willSleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(willSleepObserver)
        }
        if let didWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(didWakeObserver)
        }
    }

    /// 仅在存在活跃 `.runningJob` 且用户启用了防休眠策略时持有系统防休眠断言；空闲时立即释放。
    public func updateSleepAssertion(hasRunningJobs: Bool, preventSleepEnabled: Bool) {
        let shouldPrevent = hasRunningJobs && preventSleepEnabled
        if shouldPrevent {
            acquireAssertionIfNeeded()
        } else {
            releaseAssertionIfNeeded()
        }
    }

    /// 立即释放当前防休眠断言（用于应用退出或手动关闭开关）。
    public func releaseAssertionIfNeeded() {
        guard isPreventingSleep, sleepAssertionID != 0 else {
            isPreventingSleep = false
            return
        }
        _ = IOPMAssertionRelease(sleepAssertionID)
        sleepAssertionID = 0
        isPreventingSleep = false
    }

    /// 主动刷新一次电源状态。
    public func refreshPowerStatus() {
        let updated = Self.readCurrentPowerStatus()
        if updated != currentPowerStatus {
            currentPowerStatus = updated
            onPowerStatusChanged?(updated)
        }
    }

    private func acquireAssertionIfNeeded() {
        guard !isPreventingSleep else { return }
        var assertionID: IOPMAssertionID = 0
        let reason = "GithubRunner 正在执行本地 macOS 构建作业" as CFString
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason,
            &assertionID
        )
        if result == kIOReturnSuccess {
            sleepAssertionID = assertionID
            isPreventingSleep = true
        } else {
            sleepAssertionID = 0
            isPreventingSleep = false
        }
    }

    private func startMonitoring() {
        // 1. 监听 IOKit 电源来源变化（交流电 / 电池切换与电量变化）
        let context = Unmanaged.passUnretained(self).toOpaque()
        if let unmanagedSource = IOPSNotificationCreateRunLoopSource(
            powerSourceChangedCallback,
            context
        ) {
            let source = unmanagedSource.takeRetainedValue()
            powerSourceRunLoopSource = source
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        }

        // 2. 监听系统低电量模式变化
        lowPowerObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleDebouncedPowerRefresh()
            }
        }

        // 3. 监听系统休眠与唤醒通知
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        willSleepObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.onSystemWillSleep?()
            }
        }

        didWakeObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshPowerStatus()
                self?.onSystemDidWake?()
            }
        }
    }

    fileprivate func scheduleDebouncedPowerRefresh() {
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            self?.refreshPowerStatus()
        }
    }

    private static func readCurrentPowerStatus() -> PowerStatus {
        let isLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef],
              !sources.isEmpty else {
            return PowerStatus(
                isOnBattery: false,
                batteryLevelPercent: nil,
                isLowPowerMode: isLowPower
            )
        }

        var isOnBattery = false
        var batteryPercent: Int?

        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }
            if let state = description[kIOPSPowerSourceStateKey as String] as? String,
               state == (kIOPSBatteryPowerValue as String) {
                isOnBattery = true
            }
            if let current = description[kIOPSCurrentCapacityKey as String] as? Int,
               let maxCap = description[kIOPSMaxCapacityKey as String] as? Int,
               maxCap > 0 {
                let pct = Int((Double(current) / Double(maxCap) * 100.0).rounded())
                batteryPercent = Swift.max(0, Swift.min(100, pct))
            }
        }

        return PowerStatus(
            isOnBattery: isOnBattery,
            batteryLevelPercent: batteryPercent,
            isLowPowerMode: isLowPower
        )
    }
}

private func powerSourceChangedCallback(_ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let manager = Unmanaged<PowerAssertionManager>.fromOpaque(context).takeUnretainedValue()
    Task { @MainActor in
        manager.scheduleDebouncedPowerRefresh()
    }
}
