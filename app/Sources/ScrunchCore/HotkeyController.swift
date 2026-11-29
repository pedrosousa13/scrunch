import Observation

/// Registers system-wide hotkeys. The app's registrar wraps Carbon's `RegisterEventHotKey`.
@MainActor
public protocol HotkeyRegistrar: AnyObject {
    /// The shortcuts macOS uses and has turned on. Carbon registers these anyway, but the
    /// hotkey never fires.
    var systemShortcuts: Set<Shortcut> { get }
    /// False when the system refuses the shortcut, for example because another app owns it.
    func register(_ shortcut: Shortcut) -> Bool
    func unregister(_ shortcut: Shortcut)
}

/// The Optimize Clipboard hotkey: registers the stored shortcut at launch, and switches to a
/// new one only once the system accepts it.
@MainActor
@Observable
public final class HotkeyController {
    /// The current hotkey, which the menu and Settings show.
    public private(set) var shortcut: Shortcut
    /// Why the current hotkey does not work, for the menu's warning row. Nil when it works.
    public private(set) var unavailable: HotkeyRefusal?
    /// The last new shortcut refused, and why, for the error in Settings. Nil once a change works.
    public private(set) var refused: HotkeyRefusal?
    @ObservationIgnored private let settings: Settings
    @ObservationIgnored private let registrar: HotkeyRegistrar

    /// True when the current hotkey works.
    public var isRegistered: Bool { unavailable == nil }

    /// True when ⌃⇧C is the hotkey and works, so Restore Default has nothing to do.
    public var isDefault: Bool { shortcut == .optimizeClipboard && isRegistered }

    public init(settings: Settings, registrar: HotkeyRegistrar) {
        self.settings = settings
        self.registrar = registrar
        let stored = settings.hotkey
        shortcut = stored
        unavailable = Self.register(stored, with: registrar)
    }

    /// Switches to `new` once the system accepts it, then frees the old shortcut. Returns false
    /// when `new` is refused; the current hotkey stays.
    @discardableResult
    public func change(to new: Shortcut) -> Bool {
        if isRegistered && new == shortcut {
            refused = nil
            return true
        }
        if let refusal = Self.register(new, with: registrar) {
            refused = refusal
            return false
        }
        if isRegistered { registrar.unregister(shortcut) }
        shortcut = new
        unavailable = nil
        refused = nil
        settings.hotkey = new
        return true
    }

    /// Clears the Settings error, when the user records again or opens Settings > General.
    public func dismissRefusal() {
        refused = nil
    }

    /// Settings > General > Restore Default: ⌃⇧C, through the same checks as a recorded shortcut.
    public func restoreDefault() {
        change(to: .optimizeClipboard)
    }

    /// Registers `shortcut` unless it is taken. Returns why it is taken, or nil once registered.
    private static func register(_ shortcut: Shortcut, with registrar: HotkeyRegistrar) -> HotkeyRefusal? {
        // macOS first: some shortcuts, such as ⌘Tab, are on both lists, and macOS is the one that
        // takes them.
        if registrar.systemShortcuts.contains(shortcut) { return HotkeyRefusal(shortcut: shortcut, problem: .macOS) }
        if shortcut.isStandardAppCommand { return HotkeyRefusal(shortcut: shortcut, problem: .everyApp) }
        if !registrar.register(shortcut) { return HotkeyRefusal(shortcut: shortcut, problem: .anotherApp) }
        return nil
    }
}
