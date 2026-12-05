import AppKit

/// Whether macOS lets Scrunch read the clipboard, from `NSPasteboard.accessBehavior`, and what
/// the menu and Settings show for it.
///
/// macOS 15.4 and later can ask the user before an app reads the general pasteboard. The
/// AppKit header (macOS 27.2 SDK) says: `.default` until the first alert, then `.ask`; the user
/// can switch to `.alwaysAllow` or `.alwaysDeny` in Privacy & Security > Paste from Other Apps.
/// Only access that is "both user originated and paste related" skips the alert, so automatic
/// mode and the ⌃⇧C hotkey do not. `detectedPatterns` and `detectedMetadata` never alert.
///
/// Measured on macOS 27.2.1 (26B131), 2026-11-28, with a probe app built for each call, a fresh
/// bundle ID per call (ad hoc signed, with and without the App Sandbox), the clipboard holding
/// a PNG and a string written by another process: `accessBehavior` read `.alwaysAllow` before
/// and after every call, no alert appeared, and none of the calls waited for one:
/// `changeCount`, `types`, `pasteboardItems` types, `availableType(from:)`, `detectedPatterns`,
/// `detectedValues`, `detectedMetadata`, `data(forType:)`, `NSPasteboardItem.data(forType:)`.
/// The Paste from Other Apps pane listed no apps. So this Mac did not enforce the alert, and
/// which calls trigger it could not be observed; Scrunch follows the header. Reading
/// `accessBehavior` itself never alerted.
public enum PasteAccessState: Equatable, Sendable {
    /// Always Allow: nothing to show.
    case allowed
    /// Ask, or not asked yet: automatic mode works, but macOS asks before each read.
    case asks
    /// Always Deny: every read fails, so automatic mode does not poll and the hotkey does not read.
    case denied

    public init(_ behavior: NSPasteboard.AccessBehavior) {
        switch behavior {
        case .alwaysAllow: self = .allowed
        case .alwaysDeny: self = .denied
        case .default, .ask: self = .asks
        @unknown default: self = .asks
        }
    }

    /// Whether automatic mode polls and the hotkey reads the clipboard.
    public var canRead: Bool { self != .denied }

    /// The last outcome to keep showing under this state: "can't read" goes once access is back.
    public func outcomeToShow(_ outcome: ClipboardOutcome?) -> ClipboardOutcome? {
        outcome == .accessDenied && canRead ? nil : outcome
    }

    /// The warning row for the menu and Settings, with "Open Privacy Settings…"; nil when allowed.
    public var notice: WarningNotice? {
        switch self {
        case .allowed:
            return nil
        case .asks:
            return WarningNotice(
                title: "macOS asks before Scrunch reads the clipboard",
                detail: "Choose Always Allow. Otherwise macOS asks each time you copy."
            )
        case .denied:
            return WarningNotice(
                title: "Scrunch can't read the clipboard",
                detail: "Choose Always Allow to shrink the images you copy."
            )
        }
    }

    /// System Settings at Privacy & Security > Paste from Other Apps. Checked on macOS 27.2.1:
    /// it opens the window titled "Paste from Other Apps".
    public static let privacySettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Pasteboard"
    )!
}

/// A warning row (`WarningRow` in the app): what is wrong, and how to fix it. Used for paste
/// access, the hotkey and the output folder (#109).
public struct WarningNotice: Equatable, Sendable {
    public let title: String
    public let detail: String

    public init(title: String, detail: String) {
        self.title = title
        self.detail = detail
    }
}
