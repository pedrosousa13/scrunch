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
    private(set) var isOptimizing = false
    private(set) var hotkeyRegistered = false
    @ObservationIgnored private var hotkey: GlobalHotkey?

    init() {
        let hotkey = GlobalHotkey(GlobalHotkey.optimizeClipboard) { [weak self] in
            self?.optimizeClipboard()
        }
        self.hotkey = hotkey
        hotkeyRegistered = hotkey.isRegistered
    }

    func optimizeClipboard() {
        guard !isOptimizing else { return }
        isOptimizing = true
        Task {
            lastOutcome = await ClipboardOptimizer(pasteboard: SystemPasteboard()).run()
            isOptimizing = false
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
        case .clipboardChanged: return "Clipboard changed while optimizing; left as is"
        case let .failed(reason): return "Could not optimize: \(reason)"
        }
    }
}
