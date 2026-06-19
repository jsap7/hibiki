import Foundation
import ServiceManagement

/// Thin wrapper around `SMAppService` for the "launch at login" preference.
/// Registration only takes effect for a properly bundled, signed app (e.g. installed
/// in /Applications); it is a no-op error when run as a loose binary during development.
enum LaunchAtLogin {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    static func setEnabled(_ enabled: Bool) {
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            DebugLogger.shared.error(
                "Failed to update launch-at-login: \(error.localizedDescription)",
                source: "LaunchAtLogin"
            )
        }
    }
}
