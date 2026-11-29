import AppKit
import Carbon.HIToolbox

/// One key press in the Settings hotkey recorder, and what the recorder does with it.
public enum RecorderKey: Equatable, Sendable {
    /// Use this shortcut.
    case record(Shortcut)
    /// Stop recording and keep the current shortcut.
    case cancel
    /// Keep waiting: the key has no ⌘ or ⌃, so it would fire while the user types. ⌥ and ⌥⇧
    /// alone type accented characters.
    case ignore

    /// Reads a key-down event. Escape cancels; other keys need ⌘ or ⌃.
    public init(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) {
        if keyCode == UInt16(kVK_Escape) {
            self = .cancel
            return
        }
        guard !modifiers.isDisjoint(with: [.command, .control]) else {
            self = .ignore
            return
        }
        var carbon = 0
        if modifiers.contains(.control) { carbon |= controlKey }
        if modifiers.contains(.option) { carbon |= optionKey }
        if modifiers.contains(.shift) { carbon |= shiftKey }
        if modifiers.contains(.command) { carbon |= cmdKey }
        self = .record(Shortcut(keyCode: UInt32(keyCode), modifiers: UInt32(carbon)))
    }
}
