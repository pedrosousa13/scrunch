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
    @ObservationIgnored private let settings = Settings()
    @ObservationIgnored private let gate = RunGate()
    @ObservationIgnored private let pasteboard = SystemPasteboard()
    /// Clipboard bytes are parsed only in the sandboxed decoder helper, never in the app.
    @ObservationIgnored private let engine = XPCEngine()
    @ObservationIgnored private var hotkey: GlobalHotkey?
    @ObservationIgnored private var watcher: ClipboardWatcher?

    init() {
        automaticMode = settings.automaticMode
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
            run: { sourceApp in
                await optimizer.runAutomatic(sourceApp: sourceApp, rules: ClipboardRules())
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
        gate.start { [weak self] in
            let outcome = await optimizer.run()
            self?.lastOutcome = outcome
        }
    }
}

struct MenuView: View {
    let model: AppModel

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

private extension ClipboardOutcome {
    var summary: String {
        switch self {
        case let .replaced(before, after):
            let format = { (bytes: Int) in ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }
            return "Shrunk \(format(before)) to \(format(after))"
        case .notSmaller: return "Already optimal; clipboard left as is"
        case .noPNG: return "No PNG on the clipboard"
        case let .skipped(reason): return "Skipped: \(reason.summary)"
        case .cancelled: return "Paused; clipboard left as is"
        case .clipboardChanged: return "Clipboard changed while optimizing; left as is"
        case let .failed(reason): return "Could not optimize: \(reason)"
        }
    }
}

private extension SkipReason {
    var summary: String {
        switch self {
        case .noImage: return "no image on the clipboard"
        case .unsupportedImage: return "only PNG images are supported for now"
        case .multipleItems: return "more than one item was copied"
        case .fileURL: return "a file was copied"
        case .concealed: return "the source app marked it as private"
        case .transient: return "the source app marked it as temporary"
        case .autoGenerated: return "the source app generated it"
        case .optimizedByScrunch: return "already optimized"
        case let .ignoredSourceApp(bundleID): return "\(bundleID) is ignored"
        }
    }
}
