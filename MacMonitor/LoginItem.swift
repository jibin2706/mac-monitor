import ServiceManagement

/// Whether macOS opens MacMonitor at login: the app's own entry under
/// System Settings → General → Login Items, where it can also be turned off.
enum LoginItem {
    static var isOn: Bool { SMAppService.mainApp.status == .enabled }

    /// Returns what to tell the user if it didn't take, nil if it did.
    static func set(_ on: Bool) -> String? {
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            // Turned off in System Settings, which only the user can undo.
            if on, SMAppService.mainApp.status == .requiresApproval {
                return "Allow MacMonitor under Login Items in System Settings"
            }
            return "Couldn't change the login item: \(error.localizedDescription)"
        }
        return nil
    }
}
