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
            return "Checking…"
        case .granted:
            return "Granted"
        case .notRequested:
            return "Not Requested"
        case .denied:
            return "Denied"
        case .unavailable:
            return "Unavailable"
        }
    }

    public var detail: String {
        switch self {
        case .unknown:
            return "Checking macOS Automation permission for Finder."
        case .granted:
            return "GithubRunner is authorized to automate Finder for DMG packaging workflows."
        case .notRequested:
            return "Not requested yet. Click Request Permission so DMG packaging scripts (create-dmg / Tauri bundle_dmg.sh) can automate Finder."
        case .denied:
            return "Denied in macOS Privacy & Security. Open Automation settings to enable Finder for GithubRunner (or toggle it off and back on after replacing an ad-hoc build)."
        case .unavailable(let status):
            if status == OSStatus(procNotFound) {
                return "Finder is not currently running (status \(status)). Launch Finder and refresh."
            }
            return "Unable to determine Finder Automation status (OSStatus \(status))."
        }
    }
}

public enum AutomationPermissionManager {
    public static let finderBundleIdentifier = "com.apple.finder"
    public static let automationPrivacySettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"
    )!

    /// Queries or requests macOS Automation (AppleEvents) permission for Finder.
    /// Must be called off the main thread when `askUserIfNeeded` is `true` because
    /// `AEDeterminePermissionToAutomateTarget` blocks while the system consent dialog is open.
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
        NSWorkspace.shared.open(automationPrivacySettingsURL)
    }
}
