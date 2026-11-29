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
    /// Turning automatic mode off stops it at once; a run in progress writes nothing more.
    var automaticMode: Bool {
        didSet {
            settings.automaticMode = automaticMode
            updateWatcher()
        }
    }
    /// The macOS paste permission. Checked when the menu or Settings opens, when the app
    /// becomes active, before each hotkey run, when the clipboard changes, and every few seconds
    /// while denied (`PasteAccessMonitor`); never on a poll that finds no change.
    private(set) var pasteAccess: PasteAccessState = .asks
    /// The preset every optimization uses, from Settings > Quality. Read at the start of each run.
    var quality: QualityPreset {
        didSet { settings.quality = quality }
    }
    /// Settings > Formats: give each app the best format it accepts. Applies from the next copy.
    var pasteTargetFormats: Bool {
        didSet { settings.pasteTargetFormats = pasteTargetFormats }
    }
    /// Settings > Apps: a rule per source app. Applies from the next copy.
    var appRules: [AppRule] {
        didSet { settings.appRules = appRules }
    }
    /// Settings > General: show the result capsule after a run.
    var showResultCapsule: Bool {
        didSet { settings.showResultCapsule = showResultCapsule }
    }
    /// Whether Restore Original can put the last original back: only until the next copy.
    /// Checked after each run and when the menu opens.
    private(set) var canRestore = false
    /// Lifetime totals, from `Statistics`.
    private(set) var imagesOptimized = 0
    private(set) var bytesSaved = 0
    @ObservationIgnored private let settings = ScrunchCore.Settings()
    @ObservationIgnored private let statistics = Statistics()
    @ObservationIgnored private let gate = RunGate()
    @ObservationIgnored private let pasteboard = SystemPasteboard()
    /// Clipboard bytes are parsed only in the sandboxed decoder helper, never in the app.
    @ObservationIgnored private let engine = XPCEngine()
    /// The original of the last shrunk image, in memory only, for Restore Original.
    @ObservationIgnored private lazy var original = OriginalKeeper(pasteboard: pasteboard)
    /// While an original is kept, checks the change count, even with automatic mode paused, so
    /// the original leaves memory soon after the next copy.
    @ObservationIgnored private let originalTimer = DispatchPollTimer(interval: .seconds(1), leeway: .milliseconds(500))
    @ObservationIgnored private lazy var capsule = ResultCapsulePresenter { [weak self] in self?.restoreOriginal() }
    @ObservationIgnored private var hotkey: GlobalHotkey?
    @ObservationIgnored private var watcher: ClipboardWatcher?
    @ObservationIgnored private var accessMonitor: PasteAccessMonitor?

    init() {
        automaticMode = settings.automaticMode
        quality = settings.quality
        pasteTargetFormats = settings.pasteTargetFormats
        appRules = settings.appRules
        showResultCapsule = settings.showResultCapsule
        imagesOptimized = statistics.imagesOptimized
        bytesSaved = statistics.bytesSaved
        let hotkey = GlobalHotkey(GlobalHotkey.optimizeClipboard) { [weak self] in
            self?.optimizeClipboard()
        }
        self.hotkey = hotkey
        hotkeyRegistered = hotkey.isRegistered

        let watcher = ClipboardWatcher(
            timer: DispatchPollTimer(),
            gate: gate,
            changeCount: { [pasteboard] in pasteboard.changeCount },
            canRead: { [weak self] in
                self?.refreshPasteAccess()
                return self?.pasteAccess.canRead ?? false
            },
            frontmostApp: { NSWorkspace.shared.frontmostApplication?.bundleIdentifier },
            run: { [pasteboard, engine, settings, original] sourceApp in
                await Self.optimizer(pasteboard, engine, settings, original)
                    .runAutomatic(sourceApp: sourceApp, rules: ClipboardRules(apps: settings.appRules), quality: settings.quality)
            },
            onOutcome: { [weak self] outcome in
                if case let .skipped(reason) = outcome, reason.isQuiet {
                    self?.dropOriginalIfCopied()
                    return
                }
                self?.finish(outcome)
            }
        )
        self.watcher = watcher
        // Promised formats live in this process: put them on the clipboard before it exits.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [pasteboard] _ in
            pasteboard.resolvePromises()
        }
        let accessMonitor = PasteAccessMonitor(
            accessBehavior: { [pasteboard] in pasteboard.accessBehavior },
            onChange: { [weak self] access in
                guard let self else { return }
                pasteAccess = access
                lastOutcome = access.outcomeToShow(lastOutcome)
                updateWatcher()
            }
        )
        self.accessMonitor = accessMonitor
        pasteAccess = accessMonitor.state
        // The app becoming active, and any of its windows becoming key: the menu's window
        // becomes key each time it opens, which `onAppear` does not promise. These observers
        // live as long as the app, so their tokens are not kept.
        for name in [NSApplication.didBecomeActiveNotification, NSWindow.didBecomeKeyNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshPasteAccess()
                    self?.refreshRestore()
                }
            }
        }
        updateWatcher()
    }

    /// Reads the paste permission again. With Always Deny, automatic mode stops polling
    /// instead of failing on every copy; it starts again when access comes back.
    func refreshPasteAccess() {
        accessMonitor?.refresh()
    }

    func openPrivacySettings() {
        NSWorkspace.shared.open(PasteAccessState.privacySettingsURL)
    }

    private func updateWatcher() {
        if automaticMode && pasteAccess.canRead {
            watcher?.start()
        } else {
            watcher?.stop()
        }
    }

    /// Made for each run, so a change in Settings applies from the next copy.
    private nonisolated static func optimizer(
        _ pasteboard: SystemPasteboard, _ engine: XPCEngine, _ settings: ScrunchCore.Settings, _ original: OriginalKeeper
    ) -> ClipboardOptimizer {
        // At paste time the frontmost app is the paste target; macOS does not say which app asked.
        let context = PasteContext { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }
        return ClipboardOptimizer(
            pasteboard: pasteboard, engine: engine, pasteContext: settings.pasteTargetFormats ? context : nil, original: original
        )
    }

    func optimizeClipboard() {
        refreshPasteAccess()
        guard pasteAccess.canRead else {
            lastOutcome = .accessDenied
            return
        }
        let optimizer = Self.optimizer(pasteboard, engine, settings, original)
        let quality = quality
        gate.start { [weak self] in
            let outcome = await optimizer.run(quality: quality)
            self?.finish(outcome)
        }
    }

    /// A run from the hotkey or automatic mode ended: show it, count it, and offer Restore.
    private func finish(_ outcome: ClipboardOutcome) {
        lastOutcome = outcome
        statistics.record(outcome)
        imagesOptimized = statistics.imagesOptimized
        bytesSaved = statistics.bytesSaved
        if showResultCapsule, let content = ResultCapsule(outcome) {
            capsule.show(content)
        }
        refreshRestore()
        if original.keepsOriginal(atChangeCount: pasteboard.changeCount) {
            originalTimer.start { [weak self] in self?.dropOriginalIfCopied() }
        }
    }

    /// Drops the kept original once the clipboard moved past Scrunch's write.
    private func dropOriginalIfCopied() {
        guard !original.keepsOriginal(atChangeCount: pasteboard.changeCount) else { return }
        originalTimer.stop()
        canRestore = false
    }

    func refreshRestore() {
        Task { canRestore = await original.canRestore }
    }

    /// Restore Original, and the capsule's Undo: the original goes back on the clipboard.
    func restoreOriginal() {
        capsule.hide()
        Task {
            if await original.restore() { lastOutcome = nil }
            canRestore = false
        }
    }

    /// Settings > General > Reset.
    func resetStatistics() {
        statistics.reset()
        imagesOptimized = 0
        bytesSaved = 0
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
                if let notice = model.pasteAccess.notice {
                    warning(notice)
                    row("Open Privacy Settings…", shortcut: "") { model.openPrivacySettings() }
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
                } else if let outcome = model.lastOutcome,
                          !(outcome == .accessDenied && model.pasteAccess.notice != nil) {
                    status(outcome.summary)
                }
                row("Restore Original", shortcut: "") { model.restoreOriginal() }
                    .disabled(!model.canRestore)
                status(model.totals)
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
        .onAppear {
            model.refreshPasteAccess()
            model.refreshRestore()
        }
    }

    /// The warning row form from docs/design: a title, and one line on how to fix it.
    private func warning(_ notice: PasteAccessNotice) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(notice.title).font(.callout.weight(.semibold))
                Text(notice.detail).font(.caption).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .accessibilityElement(children: .combine)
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

extension AppModel {
    /// "12 images optimized, 48 MB saved".
    var totals: String {
        let images = "\(imagesOptimized.formatted()) \(Statistics.imagesOptimizedLabel(imagesOptimized))"
        return "\(images), \(FileSize.string(bytesSaved)) saved"
    }
}
