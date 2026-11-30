import ScrunchCore
import ServiceManagement

/// Open Scrunch at login, as the app's login item (`SMAppService.mainApp`). macOS lists it in
/// System Settings > General > Login Items, where the user can turn it off too.
final class SystemLaunchAtLogin: LaunchAtLogin {
    private var service: SMAppService { .mainApp }

    /// Registered, including when macOS waits for the user to approve it in Login Items.
    var isEnabled: Bool {
        service.status == .enabled || service.status == .requiresApproval
    }

    func enable() throws {
        try service.register()
    }

    func disable() throws {
        try service.unregister()
    }
}
