import AppKit

/// The calls to `NSApplication` that bringing a window to the front makes.
@MainActor
public protocol ActivatingApplication: AnyObject {
    associatedtype Window: AnyObject
    var isActive: Bool { get }
    func setActivationPolicy(_ policy: NSApplication.ActivationPolicy)
    func activate()
    func orderFront(_ window: Window)
    func isKey(_ window: Window) -> Bool
    /// Runs `body` on the next pass of the main run loop.
    func onNextPass(_ body: @escaping @MainActor () -> Void)
}

/// Brings a window to the front with focus, for onboarding at first launch (#210). The app turns
/// regular first, then activates. macOS can refuse the activation, as while the Gatekeeper
/// prompt or Finder is active, or apply it before the policy switch takes effect: if on the next
/// pass the app is not active or the window is not key, the app activates and orders the window
/// front once more, and only once.
@MainActor
public final class FrontActivation<App: ActivatingApplication> {
    private let app: App

    public init(app: App) {
        self.app = app
    }

    /// `makeRegular` makes the activation policy regular; the caller sets the policy.
    public func bringToFront(_ window: App.Window, makeRegular: () -> Void) {
        makeRegular()
        if !app.isActive { app.activate() }
        app.orderFront(window)
        app.onNextPass { [app, weak window] in
            guard let window, !(app.isActive && app.isKey(window)) else { return }
            app.activate()
            app.orderFront(window)
        }
    }
}

/// `NSApplication.shared`, for `FrontActivation` and for `AppModel`'s activation policy closure.
@MainActor
public final class SystemApplication: ActivatingApplication {
    public init() {}

    public var isActive: Bool { NSApp.isActive }

    public func setActivationPolicy(_ policy: NSApplication.ActivationPolicy) {
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }

    public func activate() { NSApp.activate() }

    public func orderFront(_ window: NSWindow) { window.makeKeyAndOrderFront(nil) }

    public func isKey(_ window: NSWindow) -> Bool { window.isKeyWindow }

    public func onNextPass(_ body: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated(body) }
    }
}
