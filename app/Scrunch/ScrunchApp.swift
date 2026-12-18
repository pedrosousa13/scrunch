import AppIntents
import os
import ScrunchCore
import ScrunchServiceProtocol
import SwiftUI
import UniformTypeIdentifiers

@main
struct ScrunchApp: App {
    /// Owns the model, so opening Scrunch again can reach it.
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    private var model: AppModel { delegate.model }

    var body: some Scene {
        // Bound to Show in menu bar: off removes the status item at once (#23). ⌘-dragging the
        // icon out asks first when it is the last icon.
        MenuBarExtra(
            isInserted: Binding(get: { model.icons.showsMenuBarIcon }, set: { model.setIcon(\.showInMenuBar, to: $0, draggedOut: true) })
        ) {
            MenuView(model: model)
                .scrunchTint()
        } label: {
            MenuBarLabel(model: model)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(model: model)
                .scrunchTint()
        }

        Window("History", id: HistoryView.windowID) {
            HistoryView(model: model)
                .scrunchTint()
        }
        .defaultSize(width: 560, height: 520)

        WindowGroup("Compare", id: CompareView.windowID, for: HistoryEntry.ID.self) { $id in
            CompareView(model: model, entryID: id)
                .scrunchTint()
        }
        .windowResizability(.contentSize)
    }
}

/// The menu bar glyph, dimmed while automatic mode is paused, less so with Increase Contrast. It
/// fills from the bottom during a run: `AppModel.glyphFill`.
private struct MenuBarLabel: View {
    let model: AppModel
    @State private var increaseContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast

    var body: some View {
        Image(nsImage: MenuBarGlyph.image(model.glyphAppearance, increaseContrast: increaseContrast))
            .accessibilityLabel("Scrunch")
            // The icon's window exists once the label shows: register it for file drops (#103).
            .onAppear { Task { @MainActor in model.acceptDrops() } }
            .onReceive(
                NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            ) { _ in
                increaseContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            }
    }
}

/// Keeps one Scrunch running at a time (#91), applies Show in Dock at launch, opens onboarding on
/// first launch (#38), and opens Settings when the user opens Scrunch again or launches it with
/// both icons hidden; not at login (#23).
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    /// Static, so a test can see whether the delegate SwiftUI made registered it (#180).
    private(set) static var quitRequestObserver: NSObjectProtocol?
    private lazy var shrinkService = ShrinkService(
        title: ShrinkService.title(),
        isOn: { [model] in model.shrinkWithScrunchService },
        shrinkFiles: { [model] in model.shrinkFiles($0) }
    )

    /// Only one Scrunch runs at a time (#91), settled before the menu bar item is set up: listen
    /// for quit requests first, so a newer Scrunch that misses this one's list still reaches it.
    /// Then quit if a newer Scrunch already runs, or else ask every other Scrunch to quit. An
    /// XCTest host skips all of it (#180): `SingleInstance.takesPart(environment:)`.
    func applicationWillFinishLaunching(_ notification: Notification) {
        // The Shortcuts actions (#142), before any of them runs.
        let runner = model.shortcutsRunner()
        AppDependencyManager.shared.add(dependency: runner)
        // URL actions (#147). Here, so a URL that launches Scrunch is handled too. Scrunch's own
        // handler takes the event from SwiftUI, which would open a window for the URL. A build
        // with no URL scheme in its Info.plist has none: no guessed scheme, so a Debug build never
        // answers the Release app's (#7).
        if urlActions != nil {
            NSAppleEventManager.shared().setEventHandler(
                self, andSelector: #selector(openURL(_:withReplyEvent:)),
                forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL)
            )
        }
        guard SingleInstance.takesPart(environment: ProcessInfo.processInfo.environment) else { return }
        let own = Self.runningApp(.current)
        let center = DistributedNotificationCenter.default()
        Self.quitRequestObserver = center.addObserver(
            forName: SingleInstance.quitRequest, object: nil, queue: .main
        ) { request in
            guard let senderPID = SingleInstance.quitRequestSender(request.object, for: own.pid)
            else { return }
            MainActor.assumeIsolated {
                // The sender itself, not NSWorkspace's list, which can lag behind a new launch.
                let sender = NSRunningApplication(processIdentifier: senderPID).map(Self.runningApp)
                guard SingleInstance.shouldObeyQuitRequest(from: sender, own: own) else { return }
                NSApp.terminate(nil)
            }
        }
        let running = NSWorkspace.shared.runningApplications.map(Self.runningApp)
        if SingleInstance.newerInstanceRuns(in: running, own: own) {
            NSApp.terminate(nil)
            return
        }
        SingleInstance.quitOthers(running: running, ownPID: own.pid) { app in
            center.postNotificationName(
                SingleInstance.quitRequest,
                object: SingleInstance.quitRequestObject(target: app.pid, sender: own.pid),
                userInfo: nil, deliverImmediately: true
            )
        }
    }

    /// Runs the URL action of a `scrunch://` URL another app or a script opened (#147).
    @objc private func openURL(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        guard let string = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: string)
        else {
            Self.urlLog.notice("Ignored an open-URL event with no URL")
            return
        }
        urlActions?.open(url)
    }

    private static let urlLog = Logger(subsystem: "me.pedrosousa.scrunch", category: "url-actions")
    /// The menu's commands: Optimize Clipboard, Pause Automatic Mode and Settings….
    /// Nil when Info.plist declares no URL scheme.
    private lazy var urlActions: URLActionDispatcher? = URLAction.scheme().map { [model] scheme in
        URLActionDispatcher(
            scheme: scheme,
            shrinkClipboard: { model.optimizeClipboard() },
            setAutomaticMode: { model.automaticMode = $0 },
            showSettings: { model.showSettings() },
            // The URL may name a file of the user's: private in the log.
            ignored: { Self.urlLog.notice("Ignored \($0.absoluteString, privacy: .private): not a URL action") }
        )
    }

    private static func runningApp(_ app: NSRunningApplication) -> RunningApp {
        RunningApp(bundleID: app.bundleIdentifier, pid: app.processIdentifier, launchDate: app.launchDate)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.icons.applyActivationPolicy()
        // Shrink with Scrunch (#107). Set here, so a launch that macOS makes to run the
        // Service gets its request. AppKit registers the provider under the bundle ID, the
        // only name the App Sandbox lets it register, so Info.plist's NSPortName is the bundle
        // ID too.
        NSApp.servicesProvider = shrinkService
        // The scrunch command (#141). Not in a test host, which would register the broker of a
        // build that is gone when the test ends.
        if SingleInstance.takesPart(environment: ProcessInfo.processInfo.environment) {
            model.startLocalInterface()
        }
        model.watchDrags()
        // The open-application event is the current one while launching finishes.
        let atLogin = AppPresence.launchedAtLogin(NSAppleEventManager.shared().currentAppleEvent)
        if model.shouldShowOnboarding {
            model.showOnboarding()
        } else if model.updates.shouldAsk {
            // Onboarding closed before it asked about update checks: ask once, on its own.
            model.askAboutUpdateChecks()
        } else if model.icons.presence.launchOpensSettings(launchedAtLogin: atLogin) {
            model.showSettings()
        }
    }

    /// Finder, Spotlight, Launchpad, `open -a` and a Dock click all land here.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        switch model.icons.presence.reopenAction(onboardingOpen: model.icons.isOnboardingOpen) {
        case .showOnboarding: model.showOnboarding()
        case .showSettings: model.showSettings()
        }
        return false
    }
}

@MainActor
@Observable
final class AppModel {
    private(set) var lastOutcome: ClipboardOutcome?
    /// True during any run, from the hotkey or automatic mode.
    var isOptimizing: Bool { gate.isRunning }
    /// True during any run: the hotkey's, automatic mode's or a drop's. The menu shows Cancel
    /// Shrinking while it is (#172).
    var isShrinking: Bool { runs.isRunning }
    /// Dimmed while automatic mode is paused; filled from the bottom during any run (#72), and
    /// full while a file drag is over the icon (#104).
    var glyphAppearance: MenuBarGlyph.Appearance {
        MenuBarGlyph.Appearance(automaticMode: automaticMode, fill: isIconDragHighlighted ? 1 : runs.fill)
    }
    /// A file drag is over the menu bar icon (#104).
    private var isIconDragHighlighted = false
    /// The Optimize Clipboard hotkey, from Settings > General.
    let hotkey: HotkeyController
    /// The Settings pane on show. "Choose Another Hotkey…" opens General.
    var settingsPane: SettingsView.Pane? = .general
    /// Turning automatic mode off stops it at once; a run in progress writes nothing more.
    var automaticMode: Bool {
        didSet {
            settings.automaticMode = automaticMode
            updateWatcher()
            // Pause Automatic Mode pauses the watched folders too (#108).
            if automaticMode { folderWatcher.resume() } else { folderWatcher.pause() }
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
    /// Settings > Advanced: Maximum size (#119), the longest side of every image Scrunch shrinks;
    /// nil is Off. Applies from the next copy or drop.
    var maximumSize: MaximumSize? {
        didSet { settings.maximumSize = maximumSize }
    }
    /// Settings > Formats: give each app the best format it accepts. Applies from the next copy.
    var pasteTargetFormats: Bool {
        didSet { settings.pasteTargetFormats = pasteTargetFormats }
    }
    /// Settings > Formats > "When you shrink files" (#159): the output format per preset.
    /// Applies from the next file.
    var outputFormats: [QualityPreset: OutputFormat] {
        didSet { for (preset, format) in outputFormats { settings.setOutputFormat(format, for: preset) } }
    }
    /// Settings > Apps: the app rules, "Copied from" and "Pasted into" (#21). Applies from the
    /// next copy.
    var appRules: [AppRule] {
        didSet { settings.appRules = appRules }
    }
    /// Settings > General: show the result capsule after a run.
    var showResultCapsule: Bool {
        didSet { settings.showResultCapsule = showResultCapsule }
    }
    /// Settings > General: shrink a copied image file into a new copy (#65). Applies from the
    /// next copy.
    var shrinkCopiedFiles: Bool {
        didSet { settings.shrinkCopiedFiles = shrinkCopiedFiles }
    }
    /// Settings > General: the "Shrink with Scrunch" Service shrinks the Finder selection (#107).
    var shrinkWithScrunchService: Bool {
        didSet { settings.shrinkWithScrunchService = shrinkWithScrunchService }
    }
    /// Settings > General: Save shrunk files (#109): in place, or in a folder the user chose.
    /// Applies from the next drop or Shrink with Scrunch.
    var destination: ShrunkFileDestination {
        didSet {
            settings.destination = destination
            if !savingRefreshedBookmark { refreshOutputFolder() }
        }
    }
    /// Set while `refreshOutputFolder` or `refreshWatchedFolders` saves a new bookmark for a stale
    /// one, so the save does not look the folder up again, and is not taken for the user's change.
    @ObservationIgnored private var savingRefreshedBookmark = false
    /// The name of the output folder last chosen, also while files are saved in place (#209); nil
    /// when none was chosen, or when the folder cannot be found (`OutputFolder.find`).
    private(set) var outputFolderName: String?
    /// A folder is chosen but cannot be found: Settings warns. Saving to the folder, drops are
    /// skipped; saving in place, ⌘ while dropping changes nothing (#209).
    var outputFolderMissing: Bool { settings.outputFolder != nil && outputFolderName == nil }
    /// Settings > General: Watched folders (#108), each as its bookmark with its preset and
    /// output format (#144), in the order added.
    var watchedFolders: [WatchedFolder] {
        didSet {
            settings.watchedFolders = watchedFolders
            // The user changed the list: a folder that could not be watched is tried again.
            if !savingRefreshedBookmark { refreshWatchedFolders(retryingFailed: true) }
        }
    }
    /// One row of Watched folders: the folder's name and location, nil when it cannot be found,
    /// and its preset and output format (#144).
    struct WatchedFolderRow: Identifiable {
        let folder: WatchedFolder
        let name: String?
        let url: URL?
        var bookmark: Data { folder.bookmark }
        var id: Data { bookmark }
    }
    private(set) var watchedFolderRows: [WatchedFolderRow] = []
    /// The watched folders found, at their locations, for the preset and format of each new file
    /// (#144).
    @ObservationIgnored private var watchedFolderLocations: [(url: URL, folder: WatchedFolder)] = []
    /// The folder last confirmed through "Watch Screenshots Folder…" (#124), for onboarding.
    private var pickedScreenshotsFolder: URL?
    /// Settings > General: shake while dragging to show the drop zone (#104). Applies at once.
    var shakeToShowDropZone: Bool {
        didSet {
            settings.shakeToShowDropZone = shakeToShowDropZone
            dropZone.shakeToShow = shakeToShowDropZone
        }
    }
    /// Settings > General: Option while dragging shows the drop zone (#104). Applies at once.
    var optionShowsDropZone: Bool {
        didSet {
            settings.optionShowsDropZone = optionShowsDropZone
            dropZone.optionShows = optionShowsDropZone
        }
    }
    /// Settings > General: files dropped on the menu bar icon shrink (#103, #104). Off, the icon
    /// takes no drop and shows no highlight. Applies at once.
    var shrinkFilesDroppedOnIcon: Bool {
        didSet {
            settings.shrinkFilesDroppedOnIcon = shrinkFilesDroppedOnIcon
            statusItemDrop.acceptsIconDrops = shrinkFilesDroppedOnIcon
        }
    }
    /// Onboarding's "Open Scrunch at login": checked unless the user unchecks it. Applies when the
    /// onboarding window closes, by any route.
    var onboardingOpensAtLogin = Onboarding.defaultOpenAtLogin
    /// Onboarding's "Check for updates": unchecked unless the user checks it. Applies when the
    /// onboarding window closes, by any route.
    var onboardingChecksForUpdates = false
    /// Onboarding reached the step with "Check for updates", so closing it answers the question.
    var onboardingAskedAboutUpdates = false
    /// Settings > Advanced: check for updates (#4). Off until the user turns it on; the only
    /// network traffic Scrunch makes.
    let updates: UpdateCheckSetting
    /// Settings > General: the menu bar icon and the Dock icon. Changes apply at once; automatic
    /// mode and the hotkey need neither icon.
    let icons: PresenceController
    /// Settings > General: open Scrunch at login. Shows the real login item status, read again
    /// when the pane appears.
    let launchAtLogin: LaunchAtLoginSetting
    /// Settings > Advanced: let the scrunch command reach Scrunch (#141). Off until the user turns
    /// it on; on registers the broker's launch agent.
    let commandLine = CommandLineSetting(agent: SystemBrokerAgent())
    /// Settings > Advanced: let AI agents use Scrunch through `scrunch mcp` (#146). Off until the
    /// user turns it on. The local interface reads it for each request.
    let agents = AgentsSetting()
    /// `agents`, for the switch in Settings.
    var allowAgents: Bool {
        didSet { agents.isOn = allowAgents }
    }
    /// Settings > Advanced: remove where a photo was taken. Applies from the next copy.
    var removeLocation: Bool {
        didSet { settings.removeLocation = removeLocation }
    }
    /// Settings > Advanced: keep the rest of the metadata. Applies from the next copy.
    var keepOtherMetadata: Bool {
        didSet { settings.keepOtherMetadata = keepOtherMetadata }
    }
    /// Settings > Advanced: shrink an HDR image and keep it HDR (#171). Applies from the next copy.
    var shrinkHDRImages: Bool {
        didSet { settings.shrinkHDRImages = shrinkHDRImages }
    }
    /// Settings > Advanced: compress PNGs with zenflate, in Rust, in place of libdeflate (#183).
    /// Applies from the next copy or drop.
    var pureRustPNGCompression: Bool {
        didSet { settings.pureRustPNGCompression = pureRustPNGCompression }
    }
    /// Settings > Advanced: lossy PNG palettes from Scrunch's own quantizer instead of
    /// libimagequant (#184). Applies from the next copy or drop.
    var ownPNGQuantizer: Bool {
        didSet { settings.ownPNGQuantizer = ownPNGQuantizer }
    }
    /// Settings > Advanced: a file Scrunch writes keeps its Finder tags and dates (#110). Applies
    /// from the next write.
    var keepFileDatesAndTags: Bool {
        didSet { settings.keepFileDatesAndTags = keepFileDatesAndTags }
    }
    /// Settings > Advanced: "Skip files Scrunch already shrank" (#115). Off, a file Scrunch
    /// marked shrinks again. Applies from the next copy or drop.
    var skipShrunkFiles: Bool {
        didSet { settings.skipShrunkFiles = skipShrunkFiles }
    }
    /// Settings > Advanced: encode lossy WebP with zenwebp (#185). Applies from the next copy.
    var pureRustWebP: Bool {
        didSet { settings.pureRustWebP = pureRustWebP }
    }
    /// Settings > Advanced: encode JPEG with zenjpeg instead of jpegli and mozjpeg (#186).
    /// Applies from the next copy or drop.
    var pureRustJPEG: Bool {
        didSet { settings.pureRustJPEG = pureRustJPEG }
    }
    /// Whether Restore Original can put the last original back: only until the next copy.
    /// Checked after each run and when the menu opens.
    private(set) var canRestore = false
    /// Settings > Advanced: how long History keeps an entry. Applies at once, deleting what expired.
    var historyRetention: HistoryRetention {
        didSet {
            settings.historyRetention = historyRetention
            applyHistoryLimits()
        }
    }
    /// Settings > Advanced: how much image data History keeps. Applies at once, oldest first.
    var historyMaximumSize: HistoryMaximumSize {
        didSet {
            settings.historyMaximumSize = historyMaximumSize
            applyHistoryLimits()
        }
    }
    /// History, newest first. Recent shows the first three.
    private(set) var historyEntries: [HistoryEntry] = []
    /// Lifetime totals, from `Statistics`.
    private(set) var imagesOptimized = 0
    private(set) var bytesSaved = 0
    @ObservationIgnored private let settings = ScrunchCore.Settings()
    @ObservationIgnored private let statistics = Statistics()
    /// Its start and end drive the glyph fill and the Shrinking capsule (#64, #72).
    @ObservationIgnored private lazy var gate = RunGate(
        onStart: { [weak self] in self?.runs.start() }, onEnd: { [weak self] in self?.runs.end() }
    )
    /// The menu bar glyph's working state. With the menu bar icon hidden, it has nothing to fill.
    @ObservationIgnored private let glyphFill = GlyphFill()
    /// On disk in the app's sandbox container; never uploaded, synced or logged.
    @ObservationIgnored private let history: HistoryStore
    /// The last History change or read. Each one waits for the one before, so a stale list
    /// never overwrites a newer one (a deleted row never comes back).
    @ObservationIgnored private var historyUpdate: Task<Void, Never>?
    /// Prunes History every hour, so expired images leave the disk on a quiet day too.
    @ObservationIgnored private let historyPruneTimer = DispatchPollTimer(interval: .seconds(3_600), leeway: .seconds(60))
    @ObservationIgnored private let pasteboard = SystemPasteboard()
    /// Clipboard bytes are parsed only in the sandboxed decoder helper, never in the app.
    @ObservationIgnored private let engine = XPCEngine()
    /// The original of the last shrunk image, in memory only, for Restore Original.
    @ObservationIgnored private lazy var original = OriginalKeeper(pasteboard: pasteboard)
    /// While an original is kept, checks the change count, even with automatic mode paused, so
    /// the original leaves memory soon after the next copy.
    @ObservationIgnored private let originalTimer = DispatchPollTimer(interval: .seconds(1), leeway: .milliseconds(500))
    /// The check `dropOriginalIfCopied()` started, while it is pending; a tick meanwhile does nothing.
    @ObservationIgnored private var originalCheck: Task<Void, Never>?
    /// The shrunk copies of copied files (#65), in the app's caches folder.
    @ObservationIgnored private let copies = ShrunkCopyStore(directory: ShrunkCopyStore.defaultDirectory)
    /// The backups of user files Scrunch writes over (#105), pruned with History.
    @ObservationIgnored private let backups = BackupStore(directory: BackupStore.defaultDirectory)
    /// The last run's user files it wrote over (#105), every file of a drop (#103): the
    /// capsule's Undo restores them. Empty after a clipboard run.
    @ObservationIgnored private var lastUserFileRuns: [HistoryStore.UserFileRun] = []
    /// The capsule's minus button for the last run's result (#116); nil when it has none.
    @ObservationIgnored private var downscaler: ResultDownscaler?
    /// The capsule's Convert to GIF (#126), Remove audio (#127), minus button and Crop (#129)
    /// for the last run's one video; nil when it has none.
    @ObservationIgnored private var videoConverter: VideoConverter?
    /// The signed PDF the last drop left as it is (#135), for the capsule's Shrink anyway.
    @ObservationIgnored private var signedPDF: DroppedFileShrinker.SignedPDF?
    /// The capsule's Fit under (#136) for the last drop's one PDF it shrank or left as it is; nil
    /// when it has none.
    @ObservationIgnored private var pdfFitter: PDFFitter?
    /// Shrinks the files the user sent, by a drop on the menu bar icon or the drop zone (#103,
    /// #104) or Shrink with Scrunch (#107), one request after another, in place or into the
    /// output folder (#109).
    @ObservationIgnored private lazy var sentFileShrinker = DroppedFileShrinker(engine: engine, backups: backups, history: history)
    /// The drag destination on the menu bar icon.
    @ObservationIgnored private lazy var statusItemDrop: StatusItemDrop = {
        let drop = StatusItemDrop(
            onDrop: { [weak self] in self?.shrinkDroppedFiles($0, commandHeld: $1) }, onIconDrag: { [weak self] in self?.dropZone.iconDrag($0) }
        )
        drop.acceptsIconDrops = shrinkFilesDroppedOnIcon
        return drop
    }()
    /// The drop zone that shows when the user shakes a drag of files Scrunch can shrink, or taps
    /// Option (#104). A drop on it takes the icon's path.
    @ObservationIgnored private lazy var dropZone: DropZonePresenter = DropZonePresenter(
        drop: statusItemDrop,
        zone: DropZone(shakeToShow: shakeToShowDropZone, optionShows: optionShowsDropZone),
        iconHighlight: { [weak self] in self?.highlightIcon($0) },
        caption: { [weak self] in self?.dropZoneCaption(commandHeld: $0) }
    )
    /// Runs in progress: the gate's, and each drop queued or running. The glyph fills while any
    /// is, and the menu shows Cancel Shrinking.
    @ObservationIgnored private lazy var runs = RunsInProgress(
        onStart: { [weak self] in self?.runStarted() }, onEnd: { [weak self] in self?.runEnded() }
    )
    /// While a shrunk copy is on disk, checks the change count, even with automatic mode paused,
    /// so the copy is deleted soon after the clipboard changes to something that does not refer
    /// to it. Reads only a clipboard that Scrunch wrote (`ShrunkCopyStore.prune(on:)`).
    @ObservationIgnored private let copiesTimer = DispatchPollTimer(interval: .seconds(1), leeway: .milliseconds(500))
    @ObservationIgnored private var isWatchingCopies = false
    /// The check `pruneCopies()` started, while it is pending; a tick meanwhile does nothing.
    @ObservationIgnored private var copiesCheck: Task<Void, Never>?
    @ObservationIgnored private lazy var capsule = ResultCapsulePresenter(
        isEnabled: { [weak self] in self?.showResultCapsule ?? false },
        underMenuBarIcon: { [weak self] in self?.icons.showsMenuBarIcon ?? true },
        undo: { [weak self] in self?.restoreOriginal() },
        cancel: { [weak self] in self?.cancelShrinking() },
        downscale: { [weak self] in await self?.downscaleResult($0) },
        crop: { [weak self] in await self?.cropResult(to: $0) },
        fitUnder: { [weak self] in self?.fitUnder($0) },
        convert: { [weak self] in self?.convertResult(to: $0) },
        removeAudio: { [weak self] in self?.removeAudio() },
        shrinkAnyway: { [weak self] in self?.shrinkSignedPDFAnyway() },
        compareEntry: { [history] in await ResultCapsule.compare($0, in: history) }
    )
    @ObservationIgnored private var watcher: ClipboardWatcher?
    /// Watches the watched folders (#108): a new image in one takes the drop's path, and a folder
    /// that is gone shows "Folder not found" in Settings.
    @ObservationIgnored private lazy var folderWatcher = FolderWatcher(
        onRun: { [weak self] in self?.shrinkWatchedFiles($0) },
        onGone: { [weak self] _ in
            // After the watcher's own step: finding the folders again may watch one again.
            Task { @MainActor [weak self] in self?.refreshWatchedFolders() }
        }
    )
    @ObservationIgnored private weak var settingsWindow: NSWindow?
    @ObservationIgnored private var settingsWindowObservers: [any NSObjectProtocol] = []
    @ObservationIgnored private var accessMonitor: PasteAccessMonitor?
    /// Makes `accessMonitor` at launch; done once the first read of the permission is back.
    @ObservationIgnored private var accessMonitorSetup: Task<Void, Never>?
    @ObservationIgnored private let onboarding: Onboarding
    @ObservationIgnored private var onboardingWindow: NSWindow?
    @ObservationIgnored private var onboardingCloseObserver: (any NSObjectProtocol)?
    @ObservationIgnored private let application = SystemApplication()
    /// Brings onboarding to the front at first launch, even when macOS refuses the first try.
    @ObservationIgnored private lazy var onboardingActivation = FrontActivation(app: application)

    init() {
        automaticMode = settings.automaticMode
        quality = settings.quality
        maximumSize = settings.maximumSize
        pasteTargetFormats = settings.pasteTargetFormats
        outputFormats = settings.outputFormats
        appRules = settings.appRules
        showResultCapsule = settings.showResultCapsule
        shrinkCopiedFiles = settings.shrinkCopiedFiles
        shrinkWithScrunchService = settings.shrinkWithScrunchService
        destination = settings.destination
        watchedFolders = settings.watchedFolders
        shakeToShowDropZone = settings.shakeToShowDropZone
        optionShowsDropZone = settings.optionShowsDropZone
        shrinkFilesDroppedOnIcon = settings.shrinkFilesDroppedOnIcon
        // Copies left from an earlier run.
        copies.removeAll()
        // One login item, for onboarding and Settings.
        let loginItem = SystemLaunchAtLogin()
        onboarding = Onboarding(launchAtLogin: loginItem)
        launchAtLogin = LaunchAtLoginSetting(launchAtLogin: loginItem)
        // The user's choice reaches Sparkle before Sparkle starts.
        let updater = SparkleUpdater()
        updates = UpdateCheckSetting(updater: updater)
        updater.start()
        // The one place the activation policy is set.
        icons = PresenceController(settings: settings) { [application] policy in
            application.setActivationPolicy(policy)
        }
        allowAgents = agents.isOn
        removeLocation = settings.removeLocation
        keepOtherMetadata = settings.keepOtherMetadata
        shrinkHDRImages = settings.shrinkHDRImages
        pureRustPNGCompression = settings.pureRustPNGCompression
        ownPNGQuantizer = settings.ownPNGQuantizer
        keepFileDatesAndTags = settings.keepFileDatesAndTags
        skipShrunkFiles = settings.skipShrunkFiles
        pureRustWebP = settings.pureRustWebP
        pureRustJPEG = settings.pureRustJPEG
        historyRetention = settings.historyRetention
        historyMaximumSize = settings.historyMaximumSize
        history = HistoryStore(
            directory: URL.applicationSupportDirectory.appending(path: "History", directoryHint: .isDirectory),
            limits: HistoryLimits(retention: settings.historyRetention, maximumSize: settings.historyMaximumSize),
            backups: backups, copies: copies
        )
        imagesOptimized = statistics.imagesOptimized
        bytesSaved = statistics.bytesSaved
        let registrar = GlobalHotkey()
        hotkey = HotkeyController(settings: settings, registrar: registrar)
        registrar.action = { [weak self] in self?.optimizeClipboard() }

        let watcher = ClipboardWatcher(
            // Ticks on the pasteboard's queue: an idle poll wakes no other thread.
            timer: DispatchPollTimer(queue: pasteboard.queue),
            gate: gate,
            changeCount: { [pasteboard] in pasteboard.changeCountOnQueue() },
            canRead: { [weak self] in
                await self?.accessMonitor?.refresh()
                return self?.pasteAccess.canRead ?? false
            },
            frontmostApp: { NSWorkspace.shared.frontmostApplication?.bundleIdentifier },
            run: { [pasteboard, engine, settings, original, history, copies] sourceApp in
                // The source app picks the rule only; it never reaches History.
                await Self.optimizer(pasteboard, engine, settings, original, history, copies)
                    .runAutomatic(sourceApp: sourceApp, rules: ClipboardRules(apps: settings.appRules), quality: settings.quality)
            },
            onOutcome: { [weak self] outcome in
                if case let .skipped(reason) = outcome, reason.isQuiet {
                    self?.dropOriginalIfCopied()
                    return
                }
                // A copied video's Remove audio (#127) comes from the run, as the keeper holds it.
                self?.finish(outcome, videoSource: self?.original.videoSource)
            }
        )
        self.watcher = watcher
        // Promised formats live in this process: put them on the clipboard before it exits.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [pasteboard, history] _ in
            pasteboard.resolvePromises()
            // With Keep history Off, the backup kept for Undo goes at quit (#105).
            history.quit()
        }
        // The permission is read on the pasteboard's queue; automatic mode starts once it is known.
        accessMonitorSetup = Task { [weak self, pasteboard] in
            let accessMonitor = await PasteAccessMonitor(
                accessBehavior: { [pasteboard] in await pasteboard.accessBehavior },
                onChange: { [weak self] access in
                    guard let self else { return }
                    pasteAccess = access
                    lastOutcome = access.outcomeToShow(lastOutcome)
                    updateWatcher()
                }
            )
            guard let self else { return }
            self.accessMonitor = accessMonitor
            pasteAccess = accessMonitor.state
            updateWatcher()
        }
        // The app becoming active, and any of its windows becoming key: the menu's window and
        // Settings become key each time they open, which `onAppear` does not promise. These
        // observers live as long as the app, so their tokens are not kept.
        for name in [NSApplication.didBecomeActiveNotification, NSWindow.didBecomeKeyNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshPasteAccess()
                    self?.refreshRestore()
                    // A change in System Settings > General > Login Items shows when Scrunch
                    // comes back.
                    self?.launchAtLogin.refresh()
                    self?.commandLine.refresh()
                }
            }
        }
        // A paste rule's warm-up (#21): when an app with a "Pasted into" rule comes to the front
        // while Scrunch's promise is on the clipboard, its conversion starts before the paste.
        // A notification, never a poll; the app's bundle ID stays in memory. Lives as long as
        // the app, so its token is not kept.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self, pasteboard] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard let target = app?.bundleIdentifier else { return }
            MainActor.assumeIsolated {
                guard self?.appRules.contains(where: { $0.kind == .pastedInto && $0.bundleID == target }) == true else {
                    return
                }
                Task { await pasteboard.warmPromise(for: target) }
            }
        }
        // The first look at History applies retention: expired entries go at launch.
        refreshHistory()
        historyPruneTimer.startOnMainActor { [weak self] in self?.refreshHistory() }
        // A stale bookmark to the output folder is made again at launch (#109).
        refreshOutputFolder()
        // The watch survives a relaunch (#108); paused automatic mode pauses it.
        if !automaticMode { folderWatcher.pause() }
        refreshWatchedFolders()
    }

    /// Shows or hides one icon. Hiding the last one waits for the confirmation in Settings,
    /// which opens to show it. `draggedOut`: the menu bar icon was ⌘-dragged out.
    func setIcon(_ icon: WritableKeyPath<AppPresence, Bool>, to isOn: Bool, draggedOut: Bool = false) {
        var new = icons.presence
        new[keyPath: icon] = isOn
        guard new != icons.presence else { return }
        icons.request(new, draggedOut: draggedOut)
        if icons.pendingConfirmation != nil {
            settingsPane = .general
            showSettings()
        }
    }

    /// With Show in Dock off, the Dock icon shows only while Settings is open: from the window
    /// showing until it closes. Each occlusion event reads the window again, so a late one cannot
    /// mark a closed window open. The observers go with the window they watch.
    func trackSettingsWindow(_ window: NSWindow) {
        guard window !== settingsWindow else { return }
        settingsWindowObservers.forEach(NotificationCenter.default.removeObserver)
        settingsWindow = window
        let center = NotificationCenter.default
        settingsWindowObservers = [
            center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reportSettingsWindow() }
            },
            center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.icons.settingsWindowClosed() }
            },
        ]
        reportSettingsWindow()
    }

    /// When Settings opens, the policy turns regular after `NSApp.activate()` ran as an accessory
    /// app, so the window may have gone behind: bring it to the front again.
    private func reportSettingsWindow() {
        guard let settingsWindow else { return }
        let wasOpen = icons.isSettingsOpen
        if settingsWindow.isVisible { icons.settingsWindowShown() }
        if !wasOpen && icons.isSettingsOpen {
            NSApp.activate()
            settingsWindow.makeKeyAndOrderFront(nil)
        }
    }

    /// Opens Settings and brings it to the front: from the menu, a reopen, a launch, or a ⌘-drag.
    func showSettings() {
        // A menu bar app is not active; bring the Settings window to the front. Only a SwiftUI
        // view can open the Settings scene (`showSettingsWindow:` does nothing on macOS 26), and
        // with the menu bar icon hidden there may be none. A hidden helper window to hold
        // `openSettings` stayed on screen as a sliver, so use the Settings… item that SwiftUI
        // puts in the app menu for the scene: the one item there with exactly ⌘,. The window
        // reports itself open (`trackSettingsWindow`).
        NSApp.activate()
        guard let menu = NSApp.mainMenu?.items.first?.submenu,
              let index = menu.items.firstIndex(where: {
                  $0.keyEquivalent == "," && $0.keyEquivalentModifierMask == .command && $0.action != nil
              }) else {
            icons.settingsFailedToOpen()
            return
        }
        menu.performActionForItem(at: index)
    }

    /// True until the onboarding window has closed once: on first launch, and after a crash
    /// while it was open.
    var shouldShowOnboarding: Bool { onboarding.shouldShow }

    /// Opens the onboarding window, with a Dock icon while it is open.
    func showOnboarding() {
        let window = onboardingWindow ?? makeOnboardingWindow()
        // Regular before activating, so the window does not go behind.
        onboardingActivation.bringToFront(window) { icons.onboardingWindowShown() }
    }

    private func makeOnboardingWindow() -> NSWindow {
        let window = OnboardingView.makeWindow(model: self)
        onboardingWindow = window
        onboardingCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.onboardingClosed() }
        }
        return window
    }

    /// Done or the close button: the preset and hotkey are already saved; apply open at login.
    /// A refused login item does not stop onboarding from finishing.
    private func onboardingClosed() {
        onboarding.finish(openAtLogin: onboardingOpensAtLogin)
        if updates.shouldAsk {
            if onboardingAskedAboutUpdates {
                updates.set(onboardingChecksForUpdates)
            } else {
                // Closed before the question showed: ask now, once the window is gone.
                Task { @MainActor [weak self] in self?.askAboutUpdateChecks() }
            }
        }
        icons.onboardingWindowClosed()
        onboardingCloseObserver.map(NotificationCenter.default.removeObserver)
        onboardingCloseObserver = nil
        onboardingWindow = nil
    }

    /// Asks once whether to check for updates, for a user who finished onboarding before it
    /// asked. Either answer is final; Settings > Advanced changes it.
    func askAboutUpdateChecks() {
        let alert = NSAlert()
        alert.messageText = "Check for updates automatically?"
        alert.informativeText = """
            Scrunch can check scrunch.pedrosousa.me for a new version about once a day. \
            It sends nothing about you or your images. You can change this in Settings > Advanced.
            """
        alert.addButton(withTitle: "Check Automatically")
        alert.addButton(withTitle: "Don't Check")
        NSApp.activate()
        updates.set(alert.runModal() == .alertFirstButtonReturn)
    }

    /// Reads the paste permission again. With Always Deny, automatic mode stops polling
    /// instead of failing on every copy; it starts again when access comes back.
    func refreshPasteAccess() {
        Task { await accessMonitor?.refresh() }
    }

    func openPrivacySettings() {
        NSWorkspace.shared.open(PasteAccessState.privacySettingsURL)
    }

    private func updateWatcher() {
        if automaticMode && accessMonitor != nil && pasteAccess.canRead {
            watcher?.start()
        } else {
            watcher?.stop()
        }
    }

    /// Made for each run, so a change in Settings applies from the next copy.
    private nonisolated static func optimizer(
        _ pasteboard: SystemPasteboard, _ engine: XPCEngine, _ settings: ScrunchCore.Settings, _ original: OriginalKeeper,
        _ history: HistoryStore, _ copies: ShrunkCopyStore
    ) -> ClipboardOptimizer {
        // At paste time the frontmost app is the paste target; macOS does not say which app asked.
        // Nil with "Give each app the best format it accepts" off. Carries the paste rules (#21).
        let context = PasteContext(settings: settings) {
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        }
        return ClipboardOptimizer(
            pasteboard: pasteboard, engine: engine, pasteContext: context, original: original,
            metadata: settings.metadata, history: history, copies: settings.shrinkCopiedFiles ? copies : nil,
            encoders: settings.encoderSwitches(), skipShrunkFiles: settings.skipShrunkFiles,
            maximumSize: settings.maximumSize
        )
    }

    func optimizeClipboard() {
        let optimizer = Self.optimizer(pasteboard, engine, settings, original, history, copies)
        let quality = quality
        // The gate is taken at the press, so a press during a run does nothing, and a poll cannot
        // start a run while the permission is read. A press at launch waits for its first read.
        gate.start { [weak self] in
            guard let self else { return }
            await accessMonitorSetup?.value
            await accessMonitor?.refresh()
            guard pasteAccess.canRead else {
                lastOutcome = .accessDenied
                return
            }
            let outcome = await optimizer.run(quality: quality)
            finish(outcome, videoSource: original.videoSource)
        }
    }

    /// The capsule's Fit under (#121): shrinks the last run's result again from its original, to
    /// at most `limit` bytes, where the run put it, as a run: Shrinking shows, and Cancel stops
    /// it. The capsule says what it did; Undo then puts the original back. The totals counted
    /// the image at its first shrink. A PDF's (#136) runs the helper's ladder the same way; Undo
    /// of a PDF the run left as it is puts back the fitted file's own backup.
    func fitUnder(_ limit: Int) {
        if let downscaler {
            gate.start { [weak self] in
                let result = await downscaler.fit(under: limit)
                guard let self else { return }
                capsule.show(result)
                if case .fitted = result { refreshHistory() }
            }
        } else if let pdfFitter {
            gate.start { [weak self] in
                let result = await pdfFitter.fit(under: limit)
                let run = await pdfFitter.userFileRun
                guard let self else { return }
                capsule.show(result)
                guard case .fitted = result else { return }
                if let run { lastUserFileRuns = [run] }
                refreshHistory()
                refreshRestore()
            }
        }
    }

    /// The capsule's Convert (#122): converts the last run's original to `format`, at the run's
    /// preset, where the run put its result, as a run: Shrinking shows, and Cancel stops it, as
    /// for Fit under. The capsule says what it did; Undo then puts the original back. For a
    /// video, Convert to GIF (#126) or to WebM (#130), the same way; Undo of a video the run left
    /// as it is puts back the new file's own backup.
    func convertResult(to format: ImageType) {
        if let downscaler {
            gate.start { [weak self] in
                let result = await downscaler.convert(to: format)
                self?.showConverted(result)
            }
        } else if let videoConverter {
            gate.start { [weak self] in
                let result = await videoConverter.convert(to: format)
                let run = await videoConverter.userFileRun
                guard let self else { return }
                if case .converted = result, let run { lastUserFileRuns = [run] }
                showConverted(result)
            }
        }
    }

    /// The capsule's Shrink anyway (#135): shrinks the signed PDF the last drop left as it is, as
    /// a run, as a drop of it would without its signature: in place after a backup, or in the
    /// output folder, with Undo. Its signature becomes invalid.
    func shrinkSignedPDFAnyway() {
        guard let signedPDF else { return }
        self.signedPDF = nil
        finishWhenDone(sentFileShrinker.shrinkAnyway(signedPDF))
    }

    /// The capsule's Remove audio (#127): writes the last run's one video again without its
    /// audio, where the run put it, as a run: Shrinking shows, and Cancel stops it, as for
    /// Convert. The capsule says what it did; Undo then puts the original back: from the backup,
    /// or, for a copied video, the original clipboard.
    func removeAudio() {
        guard let videoConverter else { return }
        startVideoRun(
            of: videoConverter, { await videoConverter.removeAudio() },
            wrote: { if case .removed = $0 { true } else { false } }, show: { $0.show($1) }
        )
    }

    private func showConverted(_ result: ConvertResult) {
        capsule.show(result)
        if case .converted = result { refreshHistory() }
    }

    /// Settings > General > Save shrunk files (#109): a folder picker with read-write access for
    /// the output folder, kept as an app-scoped bookmark. Cancel keeps the current choice.
    /// `saveThere` ("In a folder you choose…"): Save shrunk files becomes that folder. Otherwise
    /// ("Choose…" or "Change…" in the Folder row) the choice stays; while files are saved in place,
    /// the folder is the one ⌘ while dropping saves to (#209).
    func chooseOutputFolder(saveThere: Bool) {
        let asSetting = saveThere || destination != .inPlace
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = asSetting
            ? "Shrunk files are saved in this folder. The originals stay as they are."
            : "Holding ⌘ while dropping saves shrunk files in this folder. The originals stay as they are."
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url,
              let bookmark = try? SecurityScopedFileAccess().bookmark(for: url) else { return }
        storeOutputFolder(bookmark, asSetting: asSetting)
        // Setting `destination` finds the folder itself.
        if !asSetting { refreshOutputFolder() }
    }

    /// Keeps `bookmark` as the output folder: as Save shrunk files' folder when `asSetting`, or
    /// else only as the folder ⌘ while dropping saves to (#209).
    private func storeOutputFolder(_ bookmark: Data, asSetting: Bool) {
        if asSetting { destination = .folder(bookmark: bookmark) } else { settings.outputFolder = bookmark }
    }

    /// Finds the output folder again from its bookmark: at launch, when Settings opens, after a
    /// choice, and after a drop found the folder gone. A stale bookmark to a folder that is
    /// still there is made again and saved. The folder is found also while files are saved in
    /// place, for ⌘ while dropping (#209).
    func refreshOutputFolder() {
        guard let bookmark = settings.outputFolder else {
            outputFolderName = nil
            return
        }
        let found = OutputFolder.find(bookmark)
        outputFolderName = found?.name
        if let fresh = found?.refreshedBookmark {
            savingRefreshedBookmark = true
            storeOutputFolder(fresh, asSetting: destination != .inPlace)
            savingRefreshedBookmark = false
        }
    }

    /// Settings > General > Watched folders > Add… (#108), or "Watch Screenshots Folder…" in
    /// Settings and onboarding (`.screenshots`, #124): a folder picker with read-write access, at
    /// the Desktop, where screenshots go unless the user moved them; nothing is watched until the
    /// user confirms a folder. The folder is kept as an app-scoped bookmark.
    func addWatchedFolder(_ kind: WatchedFolderPicker.Request.Kind) {
        guard let home = Self.home else { return }
        let picker = WatchedFolderPicker(
            pick: { [weak self] request in
                let panel = NSOpenPanel()
                panel.canChooseFiles = false
                panel.canChooseDirectories = true
                panel.canCreateDirectories = true
                panel.allowsMultipleSelection = false
                panel.prompt = "Watch"
                panel.message = request.message
                panel.directoryURL = request.directory
                NSApp.activate()
                guard panel.runModal() == .OK, let url = panel.url else { return nil }
                if request.kind == .screenshots { self?.pickedScreenshotsFolder = url }
                return url
            },
            bookmark: { try? SecurityScopedFileAccess().bookmark(for: $0) }
        )
        let found = watchedFolderRows.compactMap { row in OutputFolder.find(row.bookmark)?.url }
        if let folders = picker.add(.init(kind, home: home), to: watchedFolders, watching: found) { watchedFolders = folders }
    }

    /// The name of the watched folder onboarding's Screenshots row shows (#124): the one picked
    /// through "Watch Screenshots Folder…", or the Desktop; nil when neither is watched.
    var watchedScreenshotsFolderName: String? {
        let watching = watchedFolderRows.filter { $0.name != nil }
        guard let home = Self.home,
              let folder = WatchedFolderPicker.screenshotsFolder(
                  in: watching.compactMap(\.url), picked: pickedScreenshotsFolder, home: home
              ) else { return nil }
        return watching.first { $0.url == folder }?.name
    }

    /// The real home folder, not the sandbox container's.
    private static var home: URL? {
        guard let home = getpwuid(getuid())?.pointee.pw_dir else { return nil }
        return URL(filePath: String(cString: home), directoryHint: .isDirectory)
    }

    func removeWatchedFolder(_ bookmark: Data) {
        watchedFolders.removeAll { $0.bookmark == bookmark }
    }

    /// A watched folder's preset or output format changed in its row (#144). Applies from the
    /// next new file in it.
    func setWatchedFolder(_ bookmark: Data, preset: QualityPreset?, format: OutputFormat?) {
        guard let index = watchedFolders.firstIndex(where: { $0.bookmark == bookmark }) else { return }
        // One change, so the list is saved and watched again once.
        var folder = watchedFolders[index]
        folder.preset = preset
        folder.format = format
        watchedFolders[index] = folder
    }

    /// Finds the watched folders again from their bookmarks and watches the ones found: at
    /// launch, when Settings opens, after a change, and after a folder went away. A stale
    /// bookmark to a folder that is still there is made again and saved. A folder that could not
    /// be watched shows "Folder not found", and is tried again only after a relaunch or, with
    /// `retryingFailed`, when the user changed the list, so a failure never loops.
    func refreshWatchedFolders(retryingFailed: Bool = false) {
        var folders = watchedFolders
        let found = folders.map { OutputFolder.find($0.bookmark) }
        for (index, folder) in found.enumerated() {
            if let fresh = folder?.refreshedBookmark { folders[index].bookmark = fresh }
        }
        if folders != watchedFolders {
            savingRefreshedBookmark = true
            watchedFolders = folders
            savingRefreshedBookmark = false
        }
        folderWatcher.watch(found.compactMap { $0?.url }, retryingFailed: retryingFailed)
        watchedFolderLocations = zip(folders, found).compactMap { folder, location in
            location.map { ($0.url, folder) }
        }
        watchedFolderRows = zip(folders, found).map { record, folder in
            let watchable = folder.map { !folderWatcher.isUnwatchable($0.url) } ?? false
            return WatchedFolderRow(folder: record, name: watchable ? folder?.name : nil, url: folder?.url)
        }
    }

    /// An imported settings file waiting for the user to confirm it, with what it changes (#148).
    struct PendingSettingsImport {
        let imported: SettingsFile
        /// What the confirmation says: the settings that change, and the folders when it asks.
        let message: String
    }
    var pendingSettingsImport: PendingSettingsImport?
    /// What Export or Import has to say: a refused file, a failed write, skipped folders.
    struct SettingsFileNotice: Identifiable {
        let title: String
        let message: String
        let id = UUID()
    }
    var settingsFileNotice: SettingsFileNotice?

    /// The settings as Export writes them; folders by path, found from their bookmarks.
    private func currentSettingsFile() -> SettingsFile {
        SettingsFile(settings) { OutputFolder.find($0)?.url.path(percentEncoded: false) }
    }

    /// Settings > Advanced > Export Settings… (#148): a save panel, then one settings file.
    func exportSettings() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.scrunchSettings]
        panel.nameFieldStringValue = "Scrunch Settings.\(SettingsFile.fileExtension)"
        panel.message = "History, backups and totals stay on this Mac."
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try currentSettingsFile().fileData().write(to: url, options: .atomic)
        } catch {
            settingsFileNotice = SettingsFileNotice(title: "Couldn't export settings", message: error.localizedDescription)
        }
    }

    /// Settings > Advanced > Import Settings… (#148): an open panel, then the confirmation that
    /// names what changes. A refused file changes nothing.
    func importSettings() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.scrunchSettings]
        panel.allowsMultipleSelection = false
        panel.prompt = "Import"
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            // A permission problem or a file not yet downloaded from iCloud, not a damaged file.
            settingsFileNotice = SettingsFileNotice(title: "Couldn't import settings", message: error.localizedDescription)
            return
        }
        do {
            let imported = try SettingsFile(fileData: data)
            let changes = imported.changes(from: currentSettingsFile())
            if changes.isEmpty {
                settingsFileNotice = SettingsFileNotice(
                    title: "Nothing to import", message: "These settings are the same as yours."
                )
            } else {
                let message = SettingsFile.confirmationMessage(
                    changes: changes, folderPlan: imported.folderPlan(folderExists: Self.folderExists)
                )
                pendingSettingsImport = PendingSettingsImport(imported: imported, message: message)
            }
        } catch {
            settingsFileNotice = SettingsFileNotice(title: "Couldn't import settings", message: error.message)
        }
    }

    /// The user confirmed the import: each folder that is on this Mac is asked for again, then
    /// the imported settings replace the current ones and apply at once.
    func confirmSettingsImport(_ pending: PendingSettingsImport) {
        pendingSettingsImport = nil
        let currentHotkey = hotkey.shortcut
        let currentPresence = icons.presence
        let skipped = pending.imported.apply(
            to: settings, folderExists: Self.folderExists, grantAccess: grantFolderAccess
        )
        reloadSettings(hotkeyBefore: currentHotkey, presenceBefore: currentPresence)
        if !skipped.isEmpty {
            let lines = skipped.map { folder in
                let name = URL(filePath: folder.path).lastPathComponent
                return switch folder.reason {
                case .notFound: "\(name): not on this Mac"
                case .notGranted: "\(name): not allowed"
                }
            }
            settingsFileNotice = SettingsFileNotice(
                title: "Settings imported", message: "Some folders were skipped:\n" + lines.joined(separator: "\n")
            )
        }
    }

    private static func folderExists(_ path: String) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) && isFolder.boolValue
    }

    /// The open panel that grants a folder from an imported file again: the sandbox needs the
    /// user to pick it. Nil when the user cancels.
    private func grantFolderAccess(_ path: String) -> Data? {
        let folder = URL(filePath: path, directoryHint: .isDirectory)
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = folder
        panel.prompt = "Allow"
        panel.message = "The imported settings use the folder “\(folder.lastPathComponent)”. Choose it to let Scrunch use it."
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return try? SecurityScopedFileAccess().bookmark(for: url)
    }

    /// Reads every setting again after an import, so each applies at once, as a change in
    /// Settings does. The hotkey and the icons go through their controllers: a refused hotkey
    /// keeps the current one, and hiding both icons asks first.
    private func reloadSettings(hotkeyBefore: Shortcut, presenceBefore: AppPresence) {
        let importedHotkey = settings.hotkey
        settings.hotkey = hotkeyBefore
        hotkey.change(to: importedHotkey)
        let importedPresence = AppPresence(showInMenuBar: settings.showInMenuBar, showInDock: settings.showInDock)
        settings.showInMenuBar = presenceBefore.showInMenuBar
        settings.showInDock = presenceBefore.showInDock
        if importedPresence != presenceBefore { icons.request(importedPresence) }
        automaticMode = settings.automaticMode
        quality = settings.quality
        maximumSize = settings.maximumSize
        pasteTargetFormats = settings.pasteTargetFormats
        outputFormats = settings.outputFormats
        appRules = settings.appRules
        showResultCapsule = settings.showResultCapsule
        shrinkCopiedFiles = settings.shrinkCopiedFiles
        shrinkWithScrunchService = settings.shrinkWithScrunchService
        destination = settings.destination
        watchedFolders = settings.watchedFolders
        shakeToShowDropZone = settings.shakeToShowDropZone
        optionShowsDropZone = settings.optionShowsDropZone
        shrinkFilesDroppedOnIcon = settings.shrinkFilesDroppedOnIcon
        removeLocation = settings.removeLocation
        keepOtherMetadata = settings.keepOtherMetadata
        shrinkHDRImages = settings.shrinkHDRImages
        pureRustPNGCompression = settings.pureRustPNGCompression
        ownPNGQuantizer = settings.ownPNGQuantizer
        keepFileDatesAndTags = settings.keepFileDatesAndTags
        skipShrunkFiles = settings.skipShrunkFiles
        pureRustWebP = settings.pureRustWebP
        pureRustJPEG = settings.pureRustJPEG
        historyRetention = settings.historyRetention
        historyMaximumSize = settings.historyMaximumSize
    }

    /// Makes the menu bar icon accept file drags (#103).
    func acceptDrops() {
        statusItemDrop.attach()
    }

    /// Starts watching mouse drags for the drop zone (#104).
    func watchDrags() {
        dropZone.start()
    }

    /// The icon's highlight while a file drag is over it (#104): the glyph fills, crossfading at
    /// the system's default duration; with Reduce Motion, at once. The new image is drawn in the
    /// same run loop pass, so the fade added now animates it.
    private func highlightIcon(_ isOn: Bool) {
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { statusItemDrop.crossfadeIcons() }
        isIconDragHighlighted = isOn
    }

    /// Files the user sent Scrunch, by Shrink with Scrunch (#107), or by a drop through
    /// `shrinkDroppedFiles(_:commandHeld:)` (#103): queued behind any earlier such request, at the
    /// same settings for both (`DroppedFileShrinker.enqueue(_:settings:)`). Paused automatic mode
    /// does not stop them: it is the user's own action. Returns at once; the engine and the file
    /// writes run off the main actor.
    func shrinkFiles(_ urls: [URL]) {
        finishWhenDone(sentFileShrinker.enqueue(urls, settings: settings))
    }

    /// Files dropped on the menu bar icon or the drop zone (#103, #104), as `shrinkFiles(_:)`,
    /// saved in the other destination with ⌘ held at the drop (#209). Shrink with Scrunch never
    /// comes here. The shrinker looks the output folder up at the drop; with ⌘ held, so does
    /// Settings, so its name and warning are current.
    func shrinkDroppedFiles(_ urls: [URL], commandHeld: Bool) {
        if commandHeld { refreshOutputFolder() }
        finishWhenDone(
            sentFileShrinker.enqueue(urls, settings: settings, commandHeld: commandHeld, outputFolder: settings.outputFolder)
        )
    }

    /// The output folder last chosen, when it was last found (`refreshOutputFolder()`): what the
    /// drop zone's label shows ⌘ saving to while dragging (#209), with no lookup on each check.
    /// Nil when there is none or it was not found.
    private var foundOutputFolder: Data? {
        outputFolderName == nil ? nil : settings.outputFolder
    }

    /// The drop zone's label (#209), with ⌘ held or not.
    private func dropZoneCaption(commandHeld: Bool) -> String {
        DropZone.caption(setting: destination, commandHeld: commandHeld, outputFolder: foundOutputFolder)
    }

    /// Shows `run`'s result once it ends; the run is in progress until then, whatever its end.
    private func finishWhenDone(_ run: Task<DroppedFileShrinker.Result, Never>) {
        runs.track(run) { [weak self] result in
            guard let self else { return }
            finish(
                result.outcome, userFileRuns: result.userFileRuns, downscaleSource: result.downscaleSource,
                videoSource: result.videoSource, signedPDF: result.signedPDF, pdfSource: result.pdfSource,
                showsCapsule: result.showsCapsule
            )
            if result.outcome == .skipped(.outputFolderNotFound) { refreshOutputFolder() }
        }
    }

    /// New files of the watched folders (#108), each run at its folder's preset and output format
    /// (#144), in place. A file whose folder is no longer in the list follows Settings.
    func shrinkWatchedFiles(_ urls: [URL]) {
        for (folder, files) in WatchedFolder.group(urls, in: watchedFolderLocations) {
            finishWhenDone(sentFileShrinker.enqueue(files, settings: settings, watchedFolder: folder))
        }
    }

    /// The Shortcuts actions' runner (#142): their files take the drop's queue, at the drop's
    /// settings, and History shows them once each action ends.
    func shortcutsRunner() -> ShortcutsRunner {
        ShortcutsRunner(shrinker: sentFileShrinker) { [settings] in
            .init(settings: settings)
        } afterRun: { [weak self] in
            await self?.refreshHistory()
        }
    }

    /// At launch: registers the broker's launch agent again while the command line is on (#141),
    /// and serves the local interface if so.
    func startLocalInterface() {
        commandLine.interface = makeLocalInterface()
        commandLine.start()
    }

    /// Settings > Advanced: the command line switch (#141). On registers the broker's launch
    /// agent, which macOS lists in System Settings > General > Login Items, and serves the local
    /// interface; off unregisters the agent and stops it, so no caller reaches the app.
    func setCommandLine(_ on: Bool) {
        commandLine.set(on)
    }

    /// The local interface (#141): the scrunch command's files take the drop's queue, at the
    /// drop's settings (`ShrinkRequestHandler`), and History shows them once each request ends.
    /// The command line setting starts and stops it.
    private func makeLocalInterface() -> LocalInterfaceHost? {
        guard let group = LocalInterface.appGroup() else { return nil }
        let handler = ShrinkRequestHandler(
            shrinker: sentFileShrinker, allowsAgents: { [agents] in agents.isOn },
            outputFormat: { [settings] in settings.outputFormat(for: $0) },
            commandLineBackups: { [history] in await history.commandLineBackups() }
        ) { [settings] in
            .init(settings: settings, alwaysInPlace: true)
        }
        return LocalInterfaceHost(handler: RefreshingHistory(handler: handler) { [weak self] in
            await self?.refreshHistory()
        }) {
            NSXPCConnection(machServiceName: LocalInterface.appServiceName(appGroup: group))
        }
    }

    /// The first run from the hotkey, automatic mode or a drop started: the glyph fills, and a
    /// slow run shows Shrinking.
    private func runStarted() {
        if icons.showsMenuBarIcon {
            glyphFill.start { [weak self] in self?.runs.setFill($0) }
        }
        capsule.runStarted()
    }

    /// The last run is over, whatever its end: cancelled, a quiet skip, or after `finish`.
    private func runEnded() {
        glyphFill.stop()
        capsule.runEnded()
    }

    /// The Shrinking capsule's Cancel and the menu's Cancel Shrinking (#172): stops every run in
    /// progress, and the drops queued. What a run already wrote stays; each run then ends as
    /// usual, and the glyph and the capsule go back to idle.
    func cancelShrinking() {
        gate.cancel()
        sentFileShrinker.cancel()
    }

    /// A run from the hotkey, automatic mode or a drop ended: show it, count it, and offer
    /// Restore. `userFileRuns` are the user files the run wrote over (#103, #108, #109), and
    /// `downscaleSource` the drop's one file, for the minus button (#116), and `videoSource` its
    /// one video, for Convert to GIF (#126). `signedPDF` its one signed PDF left as it is, for
    /// Shrink anyway (#135), and `pdfSource` its one PDF it shrank or left as it is, for Fit
    /// under (#136). With `showsCapsule` false, a watched folder's signed PDF, no capsule.
    private func finish(
        _ outcome: ClipboardOutcome, userFileRuns: [HistoryStore.UserFileRun] = [], downscaleSource: DownscaleSource? = nil,
        videoSource: VideoSource? = nil, signedPDF: DroppedFileShrinker.SignedPDF? = nil, pdfSource: PDFSource? = nil,
        showsCapsule: Bool = true
    ) {
        lastOutcome = outcome
        lastUserFileRuns = userFileRuns
        downscaler = makeDownscaler(for: outcome, userFileRuns: userFileRuns, fileSource: downscaleSource)
        videoConverter = videoSource.map {
            VideoConverter(
                source: $0, backups: backups, engine: engine, keepFileAttributes: settings.keepFileDatesAndTags,
                history: history
            )
        }
        self.signedPDF = signedPDF
        pdfFitter = pdfSource.map {
            PDFFitter(
                source: $0, backups: backups, engine: engine, keepFileAttributes: settings.keepFileDatesAndTags, history: history
            )
        }
        statistics.record(outcome)
        imagesOptimized = statistics.imagesOptimized
        bytesSaved = statistics.bytesSaved
        if showsCapsule {
            capsule.show(
                outcome, downscaling: downscaler?.runResultFormat, offersFitUnder: downscaler?.offersFitUnder ?? false,
                video: videoSource, offersShrinkAnyway: signedPDF != nil, pdf: pdfSource
            )
        }
        refreshRestore()
        switch outcome {
        // A watched folder's signed PDF (#135) is in History, with no capsule.
        case .replaced, .filesReplaced, .skipped(.signedPDF): refreshHistory()
        default: break
        }
        Task { [weak self] in
            guard let self, await original.canRestore else { return }
            originalTimer.startOnMainActor { [weak self] in self?.dropOriginalIfCopied() }
        }
        pruneCopies()
    }

    /// The minus button's, Crop's, Fit under's and Convert's downscaler for a run's result (#116,
    /// #118, #121, #122): `ResultDownscaler.init(for:...)` says which results have one.
    private func makeDownscaler(
        for outcome: ClipboardOutcome, userFileRuns: [HistoryStore.UserFileRun], fileSource: DownscaleSource?
    ) -> ResultDownscaler? {
        let settings = ResultDownscaler.Settings(
            metadata: settings.metadata, encoders: settings.encoderSwitches(),
            keepFileAttributes: settings.keepFileDatesAndTags
        )
        return ResultDownscaler(
            for: outcome, userFileRuns: userFileRuns, fileSource: fileSource, clipboard: original, backups: backups,
            engine: engine, settings: settings, history: history
        )
    }

    /// The capsule's minus button (#116), one step smaller, or a number key (#117), to a share
    /// of the original; then Recent and History show it. A video's runs as a run (#129).
    private func downscaleResult(_ request: DownscaleRequest) async -> ResultDownscaler.Pressed? {
        if downscaler == nil, let videoConverter {
            await runVideoStep(of: videoConverter) {
                switch request {
                case .nextStep: await videoConverter.press()
                case let .share(share): await videoConverter.downscale(toShare: share)
                }
            }
            return nil
        }
        let pressed: ResultDownscaler.Pressed?
        switch request {
        case .nextStep: pressed = await downscaler?.press()
        case let .share(share): pressed = await downscaler?.downscale(toShare: share)
        }
        guard let pressed else { return nil }
        refreshHistory()
        return pressed
    }

    /// The capsule's Crop (#118): the result cropped to `ratio`, then Recent and History show it.
    /// A video's runs as a run (#129).
    private func cropResult(to ratio: CropRatio) async -> ResultDownscaler.Pressed? {
        if downscaler == nil, let videoConverter {
            await runVideoStep(of: videoConverter) { await videoConverter.crop(to: ratio) }
            return nil
        }
        guard let cropped = await downscaler?.crop(to: ratio) else { return nil }
        refreshHistory()
        return cropped
    }

    /// A video's press of the minus button, number key or crop (#129): the helper encodes the
    /// video again, as a run: Shrinking shows, and Cancel stops it and leaves the last result,
    /// as for Remove audio. The capsule shows the new size itself (`ResultCapsulePresenter.show`),
    /// so the presenter is given nothing back. Undo then puts the original back: from the backup,
    /// or, for a copied video, the original clipboard.
    private func runVideoStep(
        of videoConverter: VideoConverter, _ step: @escaping @MainActor () async -> ResultDownscaler.Pressed?
    ) async {
        await startVideoRun(of: videoConverter, step, wrote: { $0 != nil }, show: { $0.show($1) })?.value
    }

    /// Runs a video's Remove audio (#127), press or crop (#129) as a run: `step` does the work,
    /// and `show` puts its outcome in the capsule. When `wrote` says the step wrote a new result,
    /// Undo is for that run, and History and Restore are refreshed.
    @discardableResult
    private func startVideoRun<Outcome>(
        of videoConverter: VideoConverter, _ step: @escaping @MainActor () async -> Outcome,
        wrote: @escaping @MainActor (Outcome) -> Bool,
        show: @escaping @MainActor (ResultCapsulePresenter, Outcome) -> Void
    ) -> Task<Void, Never>? {
        gate.start { [weak self] in
            let outcome = await step()
            let run = await videoConverter.userFileRun
            guard let self else { return }
            let didWrite = wrote(outcome)
            if didWrite, let run { lastUserFileRuns = [run] }
            show(capsule, outcome)
            guard didWrite else { return }
            refreshHistory()
            refreshRestore()
            // A copied video's new copy is on the clipboard: Restore holds the original until
            // the next copy, and the run's copy goes.
            Task { [weak self] in
                guard let self, await original.canRestore else { return }
                originalTimer.startOnMainActor { [weak self] in self?.dropOriginalIfCopied() }
            }
            pruneCopies()
        }
    }

    /// Deletes the shrunk copies the clipboard no longer refers to, off the main actor. Checks
    /// every second while a copy is left; stops when none is.
    private func pruneCopies() {
        guard copiesCheck == nil else { return }
        let mayRead = automaticMode && pasteAccess.canRead
        copiesCheck = Task { [weak self, pasteboard, copies] in
            let left = await copies.prune(on: pasteboard, mayRead: mayRead)
            guard let self else { return }
            if left && !isWatchingCopies {
                copiesTimer.startOnMainActor { [weak self] in self?.pruneCopies() }
            } else if !left && isWatchingCopies {
                copiesTimer.stop()
            }
            isWatchingCopies = left
            copiesCheck = nil
        }
    }

    /// Drops the kept original once the clipboard moved past Scrunch's write.
    private func dropOriginalIfCopied() {
        guard originalCheck == nil else { return }
        originalCheck = Task {
            if await !original.holdsOriginal {
                originalTimer.stop()
                canRestore = false
            }
            originalCheck = nil
        }
    }

    func refreshRestore() {
        Task { canRestore = await original.canRestore }
    }

    /// Restore Original, and the capsule's Undo: the original goes back on the clipboard, and a
    /// capsule says so (#79); after a run that wrote over a user file, back in that file (#105).
    /// After a newer copy nothing is written and no capsule shows; the row is disabled.
    func restoreOriginal() {
        capsule.hide()
        downscaler = nil
        videoConverter = nil
        pdfFitter = nil
        let runs = lastUserFileRuns
        lastUserFileRuns = []
        let keepFileAttributes = settings.keepFileDatesAndTags
        Task { [original] in
            let result = await history.undo(runs, keepFileAttributes: keepFileAttributes, to: pasteboard) {
                await original.restore()
            }
            canRestore = false
            if result == .restored || result.putsNewFile { lastOutcome = nil }
            if result.putsNewFile { pruneCopies() }
            if let content = ResultCapsule(result) { capsule.show(content) }
        }
    }

    // MARK: - History

    /// Runs `change` on the store after every earlier change, and shows the list it returns.
    private func updateHistory(_ change: @escaping @Sendable (HistoryStore) async -> [HistoryEntry]) {
        let previous = historyUpdate
        historyUpdate = Task { [history] in
            await previous?.value
            historyEntries = await change(history)
            // A deleted, cleared or pruned entry takes Compare off the capsule.
            capsule.checkCompare()
        }
    }

    /// Waits for the last run's write, deletes what expired, then shows the rest.
    func refreshHistory() {
        updateHistory { history in
            await history.finishWrites()
            return await history.pruneAndList()
        }
    }

    private func applyHistoryLimits() {
        let limits = HistoryLimits(retention: historyRetention, maximumSize: historyMaximumSize)
        updateHistory { await $0.apply(limits) }
    }

    /// History > Restore, Recent's Restore Original and Compare > Restore Original: the entry's
    /// original goes on the clipboard, and a capsule says so, or says the original is gone (#79).
    func restoreFromHistory(_ entry: HistoryEntry) {
        capsule.hide()
        let keepFileAttributes = settings.keepFileDatesAndTags
        Task {
            let result = await history.copyOriginal(of: entry, keepFileAttributes: keepFileAttributes, to: pasteboard)
            if case let .restoreWithCommand(command) = result {
                showRestoreCommand(command)
                return
            }
            if result == .restored || result.putsNewFile { lastOutcome = nil }
            // A user file's original put on the clipboard as a new file is a shrunk copy (#105).
            if result.putsNewFile { pruneCopies() }
            refreshRestore()
            if let content = ResultCapsule(result) { capsule.show(content) }
        }
    }

    /// Restore of a command-line entry (#256): the app cannot reach the scrunch command's backup,
    /// so it shows the command that puts the original back, with Copy Command, which puts it on
    /// the clipboard as text. Nothing else changes.
    private func showRestoreCommand(_ command: String) {
        let alert = NSAlert()
        alert.messageText = "Restore with the scrunch command"
        alert.informativeText = """
            The scrunch command keeps this file's backup. To put the original back, run this \
            in Terminal:

            \(command)
            """
        alert.addButton(withTitle: "Copy Command")
        alert.addButton(withTitle: "Close")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { [pasteboard] in
            let text = [PasteboardEntry(type: UTType.utf8PlainText.identifier, data: Data(command.utf8))]
            _ = await pasteboard.writeContents([text], ifChangeCountIs: await pasteboard.changeCount)
        }
    }

    /// History > Copy Again and Recent > Copy: the entry's optimized image goes on the clipboard.
    func copyAgain(_ entry: HistoryEntry) {
        Task {
            _ = await history.copyOptimized(of: entry, to: pasteboard)
            refreshRestore()
        }
    }

    func deleteFromHistory(_ entry: HistoryEntry) {
        historyEntries.removeAll { $0.id == entry.id }
        updateHistory { await $0.delete(entry) }
    }

    func clearHistory() {
        historyEntries = []
        updateHistory { await $0.clear() }
    }

    /// The entry's thumbnail, made from pixels the decoder helper returns. Off the main actor
    /// except for wrapping the small bitmap.
    func thumbnail(of entry: HistoryEntry) async -> CGImage? {
        let pixels = await history.thumbnail(of: entry) { [engine] data in try await engine.decode(data) }
        return pixels.flatMap(PixelImage.make)
    }

    /// Compare: the original and the optimized image, decoded in the helper. Nil when the entry
    /// or its data is gone, or the helper cannot decode it.
    func comparison(of entry: HistoryEntry) async -> Comparison? {
        guard let original = await history.originalData(of: entry),
              let optimized = await history.optimizedData(of: entry) else { return nil }
        return await Comparison.decode(original: original, optimized: optimized, engine: engine)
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
    @Environment(\.openWindow) private var openWindow
    /// The menu's one selected row, as in a native menu (#16).
    @State private var highlight = MenuHighlight<String>()
    @FocusState private var focusedRow: String?

    var body: some View {
        // The window-style MenuBarExtra panel is already glass on macOS 26; rows add none (#16).
        // Rows sit flush, as native menu items do; only separators add space.
        VStack(alignment: .leading, spacing: 0) {
            // The name, only to carry the beta badge (#80). From 1.0 the menu has no name row.
            if BetaBadge.isShown {
                sectionHeader(HStack(spacing: 6) {
                    Text("Scrunch")
                    BetaBadge()
                })
                .accessibilityElement(children: .combine)
            }
            row(
                "Optimize Clipboard",
                shortcut: model.hotkey.isRegistered ? model.hotkey.shortcut.displayString : ""
            ) {
                model.optimizeClipboard()
            }
            .disabled(model.isOptimizing)
            if let unavailable = model.hotkey.unavailable {
                WarningRow(notice: unavailable.notice).padding(.horizontal, 10).padding(.vertical, 3)
                row("Choose Another Hotkey…", shortcut: "") {
                    model.settingsPane = .general
                    model.showSettings()
                }
            }
            if let notice = model.pasteAccess.notice {
                WarningRow(notice: notice).padding(.horizontal, 10).padding(.vertical, 3)
                row("Open Privacy Settings…", shortcut: "") { model.openPrivacySettings() }
            }
            Toggle(isOn: Binding(get: { !model.automaticMode }, set: { model.automaticMode = !$0 })) {
                Text("Pause Automatic Mode")
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            if !model.automaticMode && !model.watchedFolders.isEmpty {
                status(WatchedFolders.pausedStatus)
            }
            if model.isOptimizing {
                status("Optimizing…")
            } else if let outcome = model.lastOutcome,
                      !(outcome == .accessDenied && model.pasteAccess.notice != nil) {
                status(outcome.summary)
            }
            if model.isShrinking {
                row("Cancel Shrinking", shortcut: "") { model.cancelShrinking() }
            }
            row("Restore Original", shortcut: "") { model.restoreOriginal() }
                .disabled(!model.canRestore)
            status(model.totals)
            separator
            if !model.historyEntries.isEmpty {
                recent
            }
            row("History…", shortcut: "⌘Y") { openWindow.history() }
            .keyboardShortcut("y")
            separator
            row("Check for Updates…", shortcut: "") { model.updates.checkNow() }
                .disabled(!model.updates.canCheckNow)
            row("Settings…", shortcut: "⌘,", action: model.showSettings)
                .keyboardShortcut(",")
            row("Quit Scrunch", shortcut: "⌘Q") { NSApplication.shared.terminate(nil) }
                .keyboardShortcut("q")
        }
        .padding(5)
        .frame(width: 292)
        .onAppear {
            highlight.menuOpened(focusedRow: focusedRow)
            applyFocus()
            model.refreshPasteAccess()
            model.refreshRestore()
            model.refreshHistory()
        }
        .onChange(of: focusedRow) { _, row in highlight.focusMoved(to: row) }
        .onChange(of: highlight) { applyFocus() }
    }

    /// Keyboard focus follows the highlight, so Return and Space act only on the row the user sees
    /// selected, and on none when no row is selected.
    private func applyFocus() {
        if focusedRow != highlight.focusedRow { focusedRow = highlight.focusedRow }
    }

    /// The menu section header style ("Recent" and the beta name row): 11.5 pt semibold, secondary.
    private func sectionHeader(_ content: some View) -> some View {
        content
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
    }

    /// The last three results, each with Copy, which puts the shrunk image on the clipboard
    /// again, and Restore Original in its right-click menu (#173). A run that wrote a file, in
    /// place or to the output folder, also gets Restore before Copy, which undoes the write (#178).
    private var recent: some View {
        VStack(alignment: .leading, spacing: 2) {
            sectionHeader(Text("Recent"))
            ForEach(model.historyEntries.prefix(3)) { entry in
                // 8 between the label and the buttons, and between Restore and Copy: with both
                // buttons, "2.4 MB → 380 KB" still fits on one line at the menu's width.
                HStack(spacing: 8) {
                    EntryRowLabel(entry: entry, model: model, showsFormat: false)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if entry.restoresFile {
                        recentButton("Restore") { model.restoreFromHistory(entry) }
                            .accessibilityLabel("Restore original, \(entry.accessibilityLabel)")
                    }
                    // A skip (#135) changed nothing: nothing to copy or restore.
                    if entry.skipped == nil {
                        recentButton("Copy") { model.copyAgain(entry) }
                            .accessibilityLabel("Copy shrunk image, \(entry.accessibilityLabel)")
                    }
                }
                .padding(4)
                .padding(.horizontal, 6)
                .contentShape(.rect)
                .contextMenu {
                    if entry.skipped == nil { Button("Restore Original") { model.restoreFromHistory(entry) } }
                }
                // One container element carries the action; its children stay separate, so
                // Restore and Copy keep their own labels and are still activatable on their own.
                .accessibilityElement(children: .contain)
                .accessibilityActions {
                    if entry.skipped == nil {
                        Button("Restore Original") { model.restoreFromHistory(entry) }
                    }
                }
            }
        }
    }

    /// A Recent row's button. Plain tint text: the menu panel is the only glass
    /// (docs/design/README.md). It keeps its width, so its title never truncates.
    private func recentButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.callout.weight(.medium))
            .buttonStyle(.borderless)
            .foregroundStyle(.tint)
            .controlSize(.small)
            .fixedSize()
    }

    /// docs/design/README.md: 1 pt, inset 10 left and right, 4 above and below.
    private var separator: some View {
        Divider()
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
    }

    private func status(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
    }

    private func row(_ title: String, shortcut: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                MenuShortcut(text: shortcut)
            }
        }
        .buttonStyle(MenuRowButtonStyle(row: title, highlight: $highlight))
        .focused($focusedRow, equals: title)
        // The highlight shows keyboard focus, as in a native menu.
        .focusEffectDisabled()
    }
}

extension AppModel {
    /// "12 images optimized, 48 MB saved".
    var totals: String {
        let images = "\(imagesOptimized.formatted()) \(Statistics.imagesOptimizedLabel(imagesOptimized))"
        return "\(images), \(FileSize.string(bytesSaved)) saved"
    }
}

extension UTType {
    /// An exported settings file (#148): JSON inside, declared in Info.plist.
    static let scrunchSettings = UTType(exportedAs: "me.pedrosousa.scrunch.settings", conformingTo: .json)
}

/// A request over the local interface (#141), then History refreshed, so the files it shrank show.
private struct RefreshingHistory: ShrinkRequestHandling {
    let handler: any ShrinkRequestHandling
    let refresh: @Sendable () async -> Void

    func handle(_ request: ShrinkRequest, handles: [FileHandle]) async -> ShrinkResponse {
        let response = await handler.handle(request, handles: handles)
        await refresh()
        return response
    }

    func settings() async -> SettingsResponse {
        await handler.settings()
    }

    func backupsInUse() async -> Set<UUID> {
        await handler.backupsInUse()
    }
}
