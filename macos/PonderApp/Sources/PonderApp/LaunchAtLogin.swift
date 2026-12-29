import Foundation
import ServiceManagement

/// Decides whether Ponder turns "Open at login" on by itself. This happens once per Mac; after that
/// the toggle in Settings and System Settings -> Login Items are the only things that change it.
enum LaunchAtLoginDefault {
    static let appliedKey = "ponder.didApplyLaunchAtLoginDefault"

    /// Set by 0.2.1 to 0.3.2, which mistook `.notFound` for "already configured" and so saved this
    /// without registering anything.
    static let legacyKey = "ponder.didConfigureLaunchAtLogin"

    /// macOS reports `.notFound` for an app that has never been registered, and `.notRegistered` once
    /// it has been registered and then turned off.
    static func shouldRegister(status: SMAppService.Status, hasLegacyKey: Bool) -> Bool {
        switch status {
        case .notFound: return true
        case .notRegistered: return !hasLegacyKey
        case .enabled, .requiresApproval: return false
        @unknown default: return false
        }
    }

    /// False for a bare `swift run` binary, and for a quarantined app opened before it was moved to
    /// /Applications: macOS runs that from a temporary path that is gone after a restart.
    static func canRegister(bundleURL: URL) -> Bool {
        bundleURL.pathExtension == "app" && !bundleURL.pathComponents.contains("AppTranslocation")
    }
}
