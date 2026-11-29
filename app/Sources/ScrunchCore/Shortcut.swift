import Carbon.HIToolbox

/// A key with modifiers, as Carbon's `RegisterEventHotKey` takes it: a virtual key code and
/// Carbon modifier flags (`controlKey`, `optionKey`, `shiftKey`, `cmdKey`).
public struct Shortcut: Codable, Equatable, Hashable, Sendable {
    public let keyCode: UInt32
    public let modifiers: UInt32

    public init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    /// ⌃⇧C: "compress" the clipboard. The default Optimize Clipboard hotkey.
    public static let optimizeClipboard = Shortcut(
        keyCode: UInt32(kVK_ANSI_C),
        modifiers: UInt32(controlKey | shiftKey)
    )

    /// How the menu and Settings show the shortcut: "⌃⇧C". Modifiers in the macOS order
    /// ⌃⌥⇧⌘. Keys are named by their position on a US keyboard.
    public var displayString: String {
        var text = ""
        if modifiers & UInt32(controlKey) != 0 { text += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { text += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { text += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { text += "⌘" }
        return text + (Self.keyNames[Int(keyCode)] ?? "Key \(keyCode)")
    }

    /// True for the commands every app uses, such as ⌘C and ⌘Q. As a hotkey, one would take
    /// that command from every app.
    public var isStandardAppCommand: Bool {
        switch modifiers {
        case UInt32(cmdKey): return Self.standardCommandKeys.contains(Int(keyCode))
        case UInt32(cmdKey | shiftKey): return keyCode == UInt32(kVK_ANSI_Z)  // Redo
        default: return false
        }
    }

    private static let standardCommandKeys: Set<Int> = [
        kVK_ANSI_C, kVK_ANSI_V, kVK_ANSI_X, kVK_ANSI_Z, kVK_ANSI_A, kVK_ANSI_Q, kVK_ANSI_W, kVK_ANSI_H,
        kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_S, kVK_ANSI_P, kVK_ANSI_F, kVK_ANSI_T, kVK_ANSI_Comma,
        kVK_Tab,
    ]

    private static let keyNames: [Int: String] = [
        kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D", kVK_ANSI_E: "E",
        kVK_ANSI_F: "F", kVK_ANSI_G: "G", kVK_ANSI_H: "H", kVK_ANSI_I: "I", kVK_ANSI_J: "J",
        kVK_ANSI_K: "K", kVK_ANSI_L: "L", kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O",
        kVK_ANSI_P: "P", kVK_ANSI_Q: "Q", kVK_ANSI_R: "R", kVK_ANSI_S: "S", kVK_ANSI_T: "T",
        kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X", kVK_ANSI_Y: "Y",
        kVK_ANSI_Z: "Z",
        kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3", kVK_ANSI_4: "4",
        kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7", kVK_ANSI_8: "8", kVK_ANSI_9: "9",
        kVK_ANSI_Minus: "-", kVK_ANSI_Equal: "=", kVK_ANSI_LeftBracket: "[",
        kVK_ANSI_RightBracket: "]", kVK_ANSI_Backslash: "\\", kVK_ANSI_Semicolon: ";",
        kVK_ANSI_Quote: "'", kVK_ANSI_Comma: ",", kVK_ANSI_Period: ".", kVK_ANSI_Slash: "/",
        kVK_ANSI_Grave: "`",
        kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫",
        kVK_ForwardDelete: "⌦", kVK_Escape: "⎋", kVK_Home: "↖", kVK_End: "↘",
        kVK_PageUp: "⇞", kVK_PageDown: "⇟",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11",
        kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16",
        kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
    ]
}

/// Who keeps a shortcut from working as the hotkey.
public enum HotkeyProblem: Equatable, Sendable {
    /// The system refused it: another app registered it first.
    case anotherApp
    /// macOS uses it, as set in System Settings > Keyboard > Keyboard Shortcuts.
    case macOS
    /// A command every app uses, such as ⌘C.
    case everyApp
}

/// A shortcut that cannot be the hotkey, and why.
public struct HotkeyRefusal: Equatable, Sendable {
    public let shortcut: Shortcut
    public let problem: HotkeyProblem

    public init(shortcut: Shortcut, problem: HotkeyProblem) {
        self.shortcut = shortcut
        self.problem = problem
    }

    /// The menu's warning row when the hotkey does not work, and the Settings error for a
    /// refused new one. It shares the form of the paste-permission warning.
    public var notice: PasteAccessNotice {
        let detail = switch problem {
        case .anotherApp: "Another app uses this shortcut."
        case .macOS: "macOS uses this shortcut."
        case .everyApp: "Every app uses this shortcut."
        }
        return PasteAccessNotice(title: "Hotkey \(shortcut.displayString) unavailable", detail: detail)
    }
}
