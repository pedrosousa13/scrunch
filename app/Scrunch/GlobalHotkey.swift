import Carbon.HIToolbox
import ScrunchCore

/// System-wide hotkeys registered with Carbon's `RegisterEventHotKey`.
/// This works inside the App Sandbox and needs no Accessibility permission.
///
/// A shortcut another app already holds through its own hotkey may never reach the Settings
/// recorder: that app gets the key press first, so the user cannot record it at all.
@MainActor
final class GlobalHotkey: HotkeyRegistrar {
    /// Runs when any registered shortcut is pressed.
    var action: @MainActor () -> Void = {}

    private var hotKeyRefs: [Shortcut: EventHotKeyRef] = [:]
    private var handlerRef: EventHandlerRef?

    init() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, userData in
                guard let userData else { return OSStatus(eventNotHandledErr) }
                let hotkey = Unmanaged<GlobalHotkey>.fromOpaque(userData).takeUnretainedValue()
                MainActor.assumeIsolated { hotkey.action() }
                return noErr
            },
            1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &handlerRef
        )
    }

    /// The turned-on shortcuts in System Settings > Keyboard > Keyboard Shortcuts, such as ⌘Space
    /// and ⌘⇧4. Read on each call, so a change there counts at once.
    var systemShortcuts: Set<Shortcut> {
        var unmanaged: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&unmanaged) == noErr,
              let hotkeys = unmanaged?.takeRetainedValue() as? [[String: Any]] else { return [] }
        let modifierMask = UInt32(controlKey | optionKey | shiftKey | cmdKey)
        return Set(hotkeys.compactMap { hotkey in
            guard hotkey[kHISymbolicHotKeyEnabled] as? Bool == true,
                  let code = hotkey[kHISymbolicHotKeyCode] as? Int,
                  let modifiers = hotkey[kHISymbolicHotKeyModifiers] as? Int else { return nil }
            return Shortcut(keyCode: UInt32(code), modifiers: UInt32(modifiers) & modifierMask)
        })
    }

    func register(_ shortcut: Shortcut) -> Bool {
        guard handlerRef != nil, hotKeyRefs[shortcut] == nil else { return false }
        let id = EventHotKeyID(signature: OSType(0x5343_524E), id: 1)  // "SCRN"
        var ref: EventHotKeyRef?
        let registered = RegisterEventHotKey(
            shortcut.keyCode, shortcut.modifiers, id,
            GetApplicationEventTarget(), 0, &ref
        )
        guard registered == noErr, let ref else { return false }
        hotKeyRefs[shortcut] = ref
        return true
    }

    func unregister(_ shortcut: Shortcut) {
        if let ref = hotKeyRefs.removeValue(forKey: shortcut) { UnregisterEventHotKey(ref) }
    }

    isolated deinit {
        for ref in hotKeyRefs.values { UnregisterEventHotKey(ref) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }
}
