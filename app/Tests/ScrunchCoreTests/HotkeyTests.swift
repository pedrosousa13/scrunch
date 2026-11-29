import AppKit
import Carbon.HIToolbox
import ScrunchCore
import Testing

@Suite struct ShortcutTests {
    @Test func theDefaultHotkeyIsControlShiftC() {
        #expect(Shortcut.optimizeClipboard.displayString == "⌃⇧C")
    }

    @Test func modifiersShowInTheMacOSOrder() {
        let shortcut = Shortcut(keyCode: UInt32(kVK_F5), modifiers: UInt32(cmdKey | shiftKey | optionKey | controlKey))

        #expect(shortcut.displayString == "⌃⌥⇧⌘F5")
    }

    @Test(arguments: [
        (HotkeyProblem.anotherApp, "Another app uses this shortcut."),
        (.macOS, "macOS uses this shortcut."),
        (.everyApp, "Every app uses this shortcut."),
    ])
    func theUnavailableNoticeNamesTheShortcutAndWhoUsesIt(problem: HotkeyProblem, detail: String) {
        let shortcut = Shortcut(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(cmdKey | optionKey))

        #expect(HotkeyRefusal(shortcut: shortcut, problem: problem).notice == PasteAccessNotice(
            title: "Hotkey ⌥⌘K unavailable", detail: detail
        ))
    }
}

@Suite struct StandardAppCommandTests {
    private let command = UInt32(cmdKey)

    @Test(arguments: [
        kVK_ANSI_C, kVK_ANSI_V, kVK_ANSI_X, kVK_ANSI_Z, kVK_ANSI_A, kVK_ANSI_Q, kVK_ANSI_W, kVK_ANSI_H,
        kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_S, kVK_ANSI_P, kVK_ANSI_F, kVK_ANSI_T, kVK_ANSI_Comma,
        kVK_Tab,
    ])
    func commandWithAStandardKeyIsAStandardAppCommand(key: Int) {
        #expect(Shortcut(keyCode: UInt32(key), modifiers: command).isStandardAppCommand)
    }

    @Test func redoIsAStandardAppCommand() {
        #expect(Shortcut(keyCode: UInt32(kVK_ANSI_Z), modifiers: UInt32(cmdKey | shiftKey)).isStandardAppCommand)
    }

    @Test func otherShortcutsAreNot() {
        #expect(!Shortcut.optimizeClipboard.isStandardAppCommand)
        #expect(!Shortcut(keyCode: UInt32(kVK_ANSI_K), modifiers: command).isStandardAppCommand)
        #expect(!Shortcut(keyCode: UInt32(kVK_ANSI_C), modifiers: UInt32(cmdKey | optionKey)).isStandardAppCommand)
    }
}

@Suite struct RecorderKeyTests {
    @Test func aKeyWithModifiersIsRecorded() {
        let key = RecorderKey(keyCode: UInt16(kVK_ANSI_K), modifiers: [.command, .option, .function])

        #expect(key == .record(Shortcut(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(cmdKey | optionKey))))
    }

    @Test func aPlainKeyIsNotRecorded() {
        #expect(RecorderKey(keyCode: UInt16(kVK_ANSI_K), modifiers: []) == .ignore)
    }

    @Test func optionAloneIsNotEnough() {
        // ⌥ and ⌥⇧ type accented characters.
        #expect(RecorderKey(keyCode: UInt16(kVK_ANSI_E), modifiers: [.option]) == .ignore)
        #expect(RecorderKey(keyCode: UInt16(kVK_ANSI_E), modifiers: [.option, .shift]) == .ignore)
    }

    @Test func controlIsEnough() {
        let key = RecorderKey(keyCode: UInt16(kVK_ANSI_E), modifiers: [.control, .option])

        #expect(key == .record(Shortcut(keyCode: UInt32(kVK_ANSI_E), modifiers: UInt32(controlKey | optionKey))))
    }

    @Test func shiftAloneIsNotEnough() {
        #expect(RecorderKey(keyCode: UInt16(kVK_ANSI_K), modifiers: [.shift]) == .ignore)
    }

    @Test func escapeCancels() {
        #expect(RecorderKey(keyCode: UInt16(kVK_Escape), modifiers: []) == .cancel)
    }
}

/// Stands in for Carbon: shortcuts in `taken` belong to another app, and those in
/// `systemShortcuts` to macOS. Like Carbon, it registers a shortcut macOS uses.
@MainActor
private final class FakeRegistrar: HotkeyRegistrar {
    var taken: Set<Shortcut> = []
    var systemShortcuts: Set<Shortcut> = []
    private(set) var registered: Set<Shortcut> = []

    func register(_ shortcut: Shortcut) -> Bool {
        guard !taken.contains(shortcut), !registered.contains(shortcut) else { return false }
        registered.insert(shortcut)
        return true
    }

    func unregister(_ shortcut: Shortcut) {
        registered.remove(shortcut)
    }
}

@MainActor
@Suite final class HotkeyControllerTests {
    private let defaultsName = "scrunch-test-\(UUID().uuidString)"
    private var settings: Settings { Settings(defaults: UserDefaults(suiteName: defaultsName)!) }
    private let optionCommandK = Shortcut(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(cmdKey | optionKey))

    @Test func theStoredHotkeyIsRegisteredAtLaunch() {
        let registrar = FakeRegistrar()
        let controller = HotkeyController(settings: settings, registrar: registrar)

        #expect(controller.shortcut == .optimizeClipboard)
        #expect(controller.isRegistered)
        #expect(registrar.registered == [.optimizeClipboard])
    }

    @Test func aNewHotkeyReplacesTheOldOneAndIsRemembered() {
        let registrar = FakeRegistrar()
        let controller = HotkeyController(settings: settings, registrar: registrar)

        #expect(controller.change(to: optionCommandK))

        #expect(controller.shortcut == optionCommandK)
        #expect(registrar.registered == [optionCommandK])
        #expect(HotkeyController(settings: settings, registrar: FakeRegistrar()).shortcut == optionCommandK)
    }

    @Test func aTakenHotkeyKeepsThePreviousOneAndSaysSo() {
        let registrar = FakeRegistrar()
        registrar.taken = [optionCommandK]
        let controller = HotkeyController(settings: settings, registrar: registrar)

        #expect(!controller.change(to: optionCommandK))

        #expect(controller.shortcut == .optimizeClipboard)
        #expect(registrar.registered == [.optimizeClipboard])
        #expect(controller.refused == HotkeyRefusal(shortcut: optionCommandK, problem: .anotherApp))
        #expect(settings.hotkey == .optimizeClipboard)
    }

    @Test func aCommandEveryAppUsesIsRefused() {
        let registrar = FakeRegistrar()
        let controller = HotkeyController(settings: settings, registrar: registrar)
        let copy = Shortcut(keyCode: UInt32(kVK_ANSI_C), modifiers: UInt32(cmdKey))

        #expect(!controller.change(to: copy))

        #expect(controller.shortcut == .optimizeClipboard)
        #expect(registrar.registered == [.optimizeClipboard])
        #expect(controller.refused == HotkeyRefusal(shortcut: copy, problem: .everyApp))
    }

    @Test func aShortcutMacOSUsesIsRefused() {
        let registrar = FakeRegistrar()
        registrar.systemShortcuts = [optionCommandK]
        let controller = HotkeyController(settings: settings, registrar: registrar)

        #expect(!controller.change(to: optionCommandK))

        #expect(controller.shortcut == .optimizeClipboard)
        #expect(registrar.registered == [.optimizeClipboard])
        #expect(controller.refused == HotkeyRefusal(shortcut: optionCommandK, problem: .macOS))
    }

    @Test func aShortcutMacOSUsesIsBlamedOnMacOSEvenWhenEveryAppUsesIt() {
        let commandTab = Shortcut(keyCode: UInt32(kVK_Tab), modifiers: UInt32(cmdKey))
        let registrar = FakeRegistrar()
        registrar.systemShortcuts = [commandTab]
        let controller = HotkeyController(settings: settings, registrar: registrar)

        controller.change(to: commandTab)

        #expect(controller.refused == HotkeyRefusal(shortcut: commandTab, problem: .macOS))
    }

    @Test func aStoredHotkeyMacOSNowUsesIsUnavailableAtLaunch() {
        settings.hotkey = optionCommandK
        let registrar = FakeRegistrar()
        registrar.systemShortcuts = [optionCommandK]
        let controller = HotkeyController(settings: settings, registrar: registrar)

        #expect(controller.unavailable == HotkeyRefusal(shortcut: optionCommandK, problem: .macOS))
        #expect(registrar.registered == [])
    }

    @Test func aWorkingHotkeyClearsTheRefusal() {
        let registrar = FakeRegistrar()
        registrar.taken = [optionCommandK]
        let controller = HotkeyController(settings: settings, registrar: registrar)
        controller.change(to: optionCommandK)

        controller.change(to: Shortcut(keyCode: UInt32(kVK_ANSI_J), modifiers: UInt32(cmdKey | optionKey)))

        #expect(controller.refused == nil)
    }

    @Test func anOldRefusalCanBeDismissed() {
        let registrar = FakeRegistrar()
        registrar.taken = [optionCommandK]
        let controller = HotkeyController(settings: settings, registrar: registrar)
        controller.change(to: optionCommandK)

        controller.dismissRefusal()

        #expect(controller.refused == nil)
        #expect(controller.shortcut == .optimizeClipboard)
    }

    @Test func restoreDefaultClearsAnOldRefusal() {
        let registrar = FakeRegistrar()
        registrar.taken = [optionCommandK]
        let controller = HotkeyController(settings: settings, registrar: registrar)
        controller.change(to: optionCommandK)

        controller.restoreDefault()

        #expect(controller.refused == nil)
    }

    @Test func recordingTheCurrentHotkeyAgainKeepsIt() {
        let registrar = FakeRegistrar()
        let controller = HotkeyController(settings: settings, registrar: registrar)

        #expect(controller.change(to: .optimizeClipboard))

        #expect(controller.refused == nil)
        #expect(registrar.registered == [.optimizeClipboard])
    }

    @Test func restoreDefaultSetsControlShiftCAgain() {
        let registrar = FakeRegistrar()
        let controller = HotkeyController(settings: settings, registrar: registrar)
        controller.change(to: optionCommandK)

        controller.restoreDefault()

        #expect(controller.shortcut == .optimizeClipboard)
        #expect(registrar.registered == [.optimizeClipboard])
        #expect(settings.hotkey == .optimizeClipboard)
    }

    @Test func theWorkingDefaultIsTheDefault() {
        let controller = HotkeyController(settings: settings, registrar: FakeRegistrar())
        #expect(controller.isDefault)

        controller.change(to: optionCommandK)

        #expect(!controller.isDefault)
    }

    @Test func anUnavailableDefaultIsNotTheDefaultSoRestoreDefaultCanTryAgain() {
        let registrar = FakeRegistrar()
        registrar.taken = [.optimizeClipboard]

        #expect(!HotkeyController(settings: settings, registrar: registrar).isDefault)
    }

    @Test func restoreDefaultKeepsTheCurrentHotkeyWhenControlShiftCIsTaken() {
        let registrar = FakeRegistrar()
        let controller = HotkeyController(settings: settings, registrar: registrar)
        controller.change(to: optionCommandK)
        registrar.taken = [.optimizeClipboard]

        controller.restoreDefault()

        #expect(controller.shortcut == optionCommandK)
        #expect(controller.refused == HotkeyRefusal(shortcut: .optimizeClipboard, problem: .anotherApp))
    }

    @Test func aHotkeyTakenAtLaunchIsUnavailableUntilTheUserChoosesAnother() {
        let registrar = FakeRegistrar()
        registrar.taken = [.optimizeClipboard]
        let controller = HotkeyController(settings: settings, registrar: registrar)
        #expect(controller.unavailable == HotkeyRefusal(shortcut: .optimizeClipboard, problem: .anotherApp))

        controller.change(to: optionCommandK)

        #expect(controller.unavailable == nil)
        #expect(registrar.registered == [optionCommandK])
    }

    deinit {
        UserDefaults().removePersistentDomain(forName: defaultsName)
    }
}
