import ScrunchCore
import SwiftUI

@main
struct ScrunchApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        MenuBarExtra("Scrunch", systemImage: "arrow.down.right.and.arrow.up.left") {
            MenuView(model: model)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(model: model)
        }
    }
}

@MainActor
@Observable
final class AppModel {
    private(set) var lastOutcome: ClipboardOutcome?
    /// True during any run, from the hotkey or automatic mode.
    var isOptimizing: Bool { gate.isRunning }
    private(set) var hotkeyRegistered = false
    /// Turning automatic mode off stops it at once; a run in progress writes nothing.
    var automaticMode: Bool {
        didSet {
            settings.automaticMode = automaticMode
            if automaticMode {
                watcher?.start()
            } else {
                watcher?.stop()
            }
        }
    }
    /// The preset every optimization uses, from Settings > Quality. Read at the start of each run.
    var quality: QualityPreset {
        didSet { settings.quality = quality }
    }
    @ObservationIgnored private let settings = ScrunchCore.Settings()
    @ObservationIgnored private let gate = RunGate()
    @ObservationIgnored private let pasteboard = SystemPasteboard()
    /// Clipboard bytes are parsed only in the sandboxed decoder helper, never in the app.
    @ObservationIgnored private let engine = XPCEngine()
    @ObservationIgnored private var hotkey: GlobalHotkey?
    @ObservationIgnored private var watcher: ClipboardWatcher?

    init() {
        automaticMode = settings.automaticMode
        quality = settings.quality
        let hotkey = GlobalHotkey(GlobalHotkey.optimizeClipboard) { [weak self] in
            self?.optimizeClipboard()
        }
        self.hotkey = hotkey
        hotkeyRegistered = hotkey.isRegistered

        let optimizer = ClipboardOptimizer(pasteboard: pasteboard, engine: engine)
        let watcher = ClipboardWatcher(
            timer: DispatchPollTimer(),
            gate: gate,
            changeCount: { [pasteboard] in pasteboard.changeCount },
            frontmostApp: { NSWorkspace.shared.frontmostApplication?.bundleIdentifier },
            run: { [settings] sourceApp in
                await optimizer.runAutomatic(sourceApp: sourceApp, rules: ClipboardRules(), quality: settings.quality)
            },
            onOutcome: { [weak self] outcome in
                if case let .skipped(reason) = outcome, reason.isQuiet { return }
                self?.lastOutcome = outcome
            }
        )
        self.watcher = watcher
        if automaticMode { watcher.start() }
    }

    func optimizeClipboard() {
        let optimizer = ClipboardOptimizer(pasteboard: pasteboard, engine: engine)
        let quality = quality
        gate.start { [weak self] in
            let outcome = await optimizer.run(quality: quality)
            self?.lastOutcome = outcome
        }
    }
}

struct MenuView: View {
    let model: AppModel
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        GlassEffectContainer {
            VStack(alignment: .leading, spacing: 8) {
                row(
                    "Optimize Clipboard",
                    shortcut: model.hotkeyRegistered ? GlobalHotkey.optimizeClipboard.label : ""
                ) {
                    model.optimizeClipboard()
                }
                .disabled(model.isOptimizing)
                if !model.hotkeyRegistered {
                    status("Hotkey \(GlobalHotkey.optimizeClipboard.label) unavailable: another app may be using it")
                }
                Toggle(isOn: Binding(get: { !model.automaticMode }, set: { model.automaticMode = !$0 })) {
                    Text("Pause Automatic Mode")
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                if model.isOptimizing {
                    status("Optimizing…")
                } else if let outcome = model.lastOutcome {
                    status(outcome.summary)
                }
                Divider()
                row("Settings…", shortcut: "⌘,") {
                    // A menu bar app is not active; bring the Settings window to the front.
                    NSApplication.shared.activate()
                    openSettings()
                }
                .keyboardShortcut(",")
                row("Quit Scrunch", shortcut: "⌘Q") { NSApplication.shared.terminate(nil) }
                    .keyboardShortcut("q")
            }
            .padding(10)
        }
        .frame(width: 260)
    }

    private func status(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
    }

    private func row(_ title: String, shortcut: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                Text(shortcut).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 8))
    }
}
