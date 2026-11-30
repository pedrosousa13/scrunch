import ScrunchCore

/// A login item that only records its status, for onboarding and Settings tests.
final class FakeLaunchAtLogin: LaunchAtLogin {
    var isEnabled = false
    /// Thrown by `enable` and `disable`, as macOS does when it refuses the login item.
    var failure: (any Error)?

    func enable() throws {
        if let failure { throw failure }
        isEnabled = true
    }

    func disable() throws {
        if let failure { throw failure }
        isEnabled = false
    }
}
