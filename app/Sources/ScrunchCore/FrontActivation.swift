import AppKit

/// The calls to `NSApplication` that bringing a window to the front makes.
@MainActor
public protocol ActivatingApplication: AnyObject {
    associatedtype Window: AnyObject
    var isActive: Bool { get }
    func setActivationPolicy(_ policy: NSApplication.ActivationPolicy)
    func activate()
    func orderFront(_ window: Window)
    /// Runs `body` on the next pass of the main run loop.
    func onNextPass(_ body: @escaping @MainActor () -> Void)
}

/// Brings a window to the front with focus, for onboarding at first launch (#210). The app turns
/// regular first, then activates. macOS can refuse the activation, as while the Gatekeeper
/// prompt or Finder is active, or apply it before the policy switch takes effect: an app still
/// inactive on the next pass activates and orders the window front once more, and only once.
@MainActor
public final class FrontActivation<App: ActivatingApplication> {
    private let app: App

    public init(app: App) {
        self.app = app
    }

    /// `makeRegular` makes the activation policy regular, through `PresenceController`.
    public func bringToFront(_ window: App.Window, makeRegular: () -> Void) {
        makeRegular()
        let wasActive = app.isActive
        if !wasActive { app.activate() }
        app.orderFront(window)
        guard !wasActive else { return }
        app.onNextPass { [app, weak window] in
            guard let window, !app.isActive else { return }
            app.activate()
            app.orderFront(window)
        }
    }
}

/// `NSApplication.shared`, for `FrontActivation` and `PresenceController`.
@MainActor
public final class SystemApplication: ActivatingApplication {
    public init() {}

    public var isActive: Bool { NSApp.isActive }

    public func setActivationPolicy(_ policy: NSApplication.ActivationPolicy) {
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }

    public func activate() { NSApp.activate() }

    public func orderFront(_ window: NSWindow) { window.makeKeyAndOrderFront(nil) }

    public func onNextPass(_ body: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated(body) }
    }
}
