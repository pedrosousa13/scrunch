import Carbon.HIToolbox

/// A system-wide hotkey registered with Carbon's `RegisterEventHotKey`.
/// This works inside the App Sandbox and needs no Accessibility permission.
@MainActor
final class GlobalHotkey {
    struct Shortcut {
        let keyCode: UInt32
        let modifiers: UInt32
        /// How the menu shows the shortcut.
        let label: String
    }

    /// ⌃⌥⌘C: "compress" the clipboard.
    static let optimizeClipboard = Shortcut(
        keyCode: UInt32(kVK_ANSI_C),
        modifiers: UInt32(controlKey | optionKey | cmdKey),
        label: "⌃⌥⌘C"
    )

    /// False when the system refused the hotkey, for example because another app owns it.
    private(set) var isRegistered = false

    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let action: @MainActor () -> Void

    init(_ shortcut: Shortcut, action: @escaping @MainActor () -> Void) {
        self.action = action
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let installed = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, userData in
                guard let userData else { return OSStatus(eventNotHandledErr) }
                let hotkey = Unmanaged<GlobalHotkey>.fromOpaque(userData).takeUnretainedValue()
                MainActor.assumeIsolated { hotkey.action() }
                return noErr
            },
            1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &handlerRef
        )
        guard installed == noErr else { return }

        let id = EventHotKeyID(signature: OSType(0x5343_524E), id: 1)  // "SCRN"
        let registered = RegisterEventHotKey(
            shortcut.keyCode, shortcut.modifiers, id,
            GetApplicationEventTarget(), 0, &hotKeyRef
        )
        isRegistered = registered == noErr
    }

    isolated deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }
}
