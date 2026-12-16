import AppKit
import ScrunchCore
import SwiftUI

/// The result capsule (docs/design/README.md): drops from under the menu bar icon, stays about
/// 2 seconds, or while the pointer or VoiceOver focus is on it, then fades. A slow run shows
/// "Shrinking…" first, and its result takes that capsule's place (#64): `ResultCapsuleModel`
/// decides what shows. It lives in its own borderless panel, which takes no focus from the app
/// the user is in, except while the pointer is over a capsule that offers Downscale: then keys
/// 1 to 9 downscale (#117), and focus goes back when the pointer leaves.
@MainActor
final class ResultCapsulePresenter {
    /// Room for the capsule and the drop, centered under the icon: the widest capsule, a
    /// downscaled result (#116) with its pixel dimensions, the minus button, Undo, Compare, Fit
    /// under (#121), Crop (#118) and Convert (#122), is about 675 points.
    private static let panelSize = CGSize(width: 740, height: 56)

    private let state = CapsuleState()
    private let model: ResultCapsuleModel
    private let undo: () -> Void
    /// Shrinking's Cancel (#172): stops the run in progress.
    private let cancel: () -> Void
    /// The minus button (#116) downscales the shown result one step; a number key (#117), to a
    /// share of the original. Nil when it did not.
    private let downscale: (DownscaleRequest) async -> ResultDownscaler.Pressed?
    /// Crop (#118): crops the shown result to a ratio; nil when it did not.
    private let crop: (CropRatio) async -> ResultDownscaler.Pressed?
    /// Fit under (#121): shrinks the clipboard again, to at most this many bytes.
    private let fitUnder: (Int) -> Void
    /// Convert (#122): converts the result to this format.
    private let convert: (ImageType) -> Void
    /// Remove audio (#127): writes the video result again without its audio.
    private let removeAudio: () -> Void
    /// Shrink anyway (#135): shrinks the signed PDF the run left as it is.
    private let shrinkAnyway: () -> Void
    /// The History entry Compare opens for a run, once its write is on disk; nil when it is not
    /// in History: `ResultCapsule.compare`.
    private let compareEntry: (ClipboardOutcome) async -> HistoryEntry.ID?
    /// False when the menu bar icon is hidden (#23): the capsule shows where the icon would be.
    private let underMenuBarIcon: () -> Bool
    private var panel: CapsulePanel?
    /// The pointer is over the capsule.
    private var isHovered = false
    /// How long the capsule stays, and what holds it.
    private let timeout = CapsuleTimeout()
    /// The capsule on screen, as `model` last reported it.
    private var shownID: Int?
    /// The minus button and Crop are a video's (#129). A press runs as a run, which shows its own
    /// result. A press that ends before the run's Shrinking capsule replaces the result, and
    /// writes nothing, leaves the button as it was. After a longer re-encode is cancelled or
    /// fails, the capsule closes, as it does for Remove audio.
    private var isVideoMinus = false

    /// - Parameter isEnabled: the "Show result capsule" setting.
    init(
        isEnabled: @escaping () -> Bool, underMenuBarIcon: @escaping () -> Bool, undo: @escaping () -> Void,
        cancel: @escaping () -> Void, downscale: @escaping (DownscaleRequest) async -> ResultDownscaler.Pressed?,
        crop: @escaping (CropRatio) async -> ResultDownscaler.Pressed?, fitUnder: @escaping (Int) -> Void,
        convert: @escaping (ImageType) -> Void, removeAudio: @escaping () -> Void, shrinkAnyway: @escaping () -> Void,
        compareEntry: @escaping (ClipboardOutcome) async -> HistoryEntry.ID?
    ) {
        model = ResultCapsuleModel(isEnabled: isEnabled)
        self.underMenuBarIcon = underMenuBarIcon
        self.undo = undo
        self.cancel = cancel
        self.downscale = downscale
        self.crop = crop
        self.fitUnder = fitUnder
        self.convert = convert
        self.removeAudio = removeAudio
        self.shrinkAnyway = shrinkAnyway
        self.compareEntry = compareEntry
        model.onChange = { [weak self] in self?.update($0) }
        timeout.onTimeout = { [weak self] in
            guard let self, state.content != .shrinking else { return }
            hide()
        }
        // While the Fit under (#121), Crop (#118) or Convert (#122) menu is open, the capsule
        // stays. SwiftUI's Menu says nothing when it opens, so any menu of this app holds the
        // capsule; another of its menus open while a capsule shows only keeps it a little longer.
        // Other apps' menus post nothing here.
        for (name, isOpen) in [(NSMenu.didBeginTrackingNotification, true), (NSMenu.didEndTrackingNotification, false)] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.menu(isOpen) }
            }
        }
    }

    /// A run started: Shrinking shows if it is still going after the delay.
    func runStarted() { model.runStarted() }

    /// The run ended with `outcome`: shows its result, if it has one, with the minus button, Crop
    /// and Convert when the run's downscaler can downscale it, in `format`, and Fit under when
    /// it also `offersFitUnder` (#116, #121, #118, #122). The run's one `video`, whether it was
    /// shrunk or left as it is, gets what it offers: Convert, to a GIF (#126) or a WebM (#130),
    /// Remove audio (#127), and the minus button and Crop (#129). A drop's one signed PDF, left as
    /// it is, gets Shrink anyway (#135) when it `offersShrinkAnyway`, and its one `pdf` it shrank
    /// or left as it is, already optimal, gets Fit under (#136).
    func show(
        _ outcome: ClipboardOutcome, downscaling format: ImageType?, offersFitUnder: Bool, video: VideoSource? = nil,
        offersShrinkAnyway: Bool = false, pdf: PDFSource? = nil
    ) {
        state.minus = nil
        state.offersFitUnder = false
        state.convertFrom = nil
        state.offersRemoveAudio = false
        state.offersShrinkAnyway = false
        isVideoMinus = video?.offersDownscale == true
        model.show(outcome)
        if let shown = model.shown, shown.outcome == outcome {
            state.offersShrinkAnyway = offersShrinkAnyway
            state.offersRemoveAudio = video?.offersRemoveAudio == true
            if let video, !video.convertFormats.isEmpty {
                state.convertFrom = video.type
                state.videoConvertFormats = video.convertFormats
            } else if let format, case .shrunk = shown.content {
                state.minus = .ready
                state.offersFitUnder = offersFitUnder
                state.convertFrom = format
            } else if ResultCapsule.offersPDFFitUnder(pdf, showing: shown.content) {
                state.offersFitUnder = true
            }
            if isVideoMinus { state.minus = .ready }
        }
        updateKeys()
    }

    /// A Convert run ended (#122): shows what it did, if it did anything. A converted result
    /// keeps the minus button and Crop as they were, offers Convert to the other formats, and
    /// Fit under for a format the engine fits (#246). A conversion that did not happen shows
    /// Skipped, with no controls. When nothing was converted, the capsule keeps its controls.
    func show(_ convert: ConvertResult) {
        showCapsuleAction(offersFitUnder: convert.offersFitUnder, show: { model.show(convert) }) {
            if convert.convertedFormat == nil { state.minus = nil }
            state.convertFrom = convert.convertedFormat
            state.offersRemoveAudio = false
        }
    }

    /// A Remove audio run ended (#127): shows what it did, with Undo and no other control. When
    /// nothing was written, the capsule keeps its controls.
    func show(_ removal: AudioRemovalResult) {
        showCapsuleAction(offersFitUnder: removal == .notRemoved ? nil : false, show: { model.show(removal) }) {
            state.minus = nil
            state.convertFrom = nil
            state.offersRemoveAudio = false
        }
    }

    /// A video's press of the minus button or crop ran as a run (#129): its new size shows with
    /// the minus button and Crop, as after an image's press, and no Convert or Remove audio,
    /// which start from the run's video. When nothing was written, the capsule keeps its
    /// controls.
    func show(_ pressed: ResultDownscaler.Pressed?) {
        showCapsuleAction(offersFitUnder: pressed == nil ? nil : false, show: { model.show(pressed) }) {
            state.minus = pressed?.canDownscale == true ? .ready : .done
            state.convertFrom = nil
            state.offersRemoveAudio = false
        }
    }

    /// A Fit under run ended (#121): shows what it did, if it did anything. A fitted result
    /// offers Fit under again, for another size. When nothing was fitted, the capsule keeps its
    /// minus button and Fit under.
    func show(_ fit: FitResult) {
        showCapsuleAction(offersFitUnder: fit.offersFitUnderAgain, show: { model.show(fit) }) {
            state.minus = nil
            state.convertFrom = nil
            state.offersRemoveAudio = false
        }
    }

    /// An action from the capsule ended, Fit under (#121), Convert (#122), Remove audio (#127) or
    /// a video's press or crop (#129), and `show` shows it.
    /// Nil `offersFitUnder` when it did nothing: the capsule keeps its controls. Otherwise
    /// `setControls` sets them first, and Fit under shows as `offersFitUnder` says.
    private func showCapsuleAction(offersFitUnder: Bool?, show: () -> Void, setControls: () -> Void) {
        guard let offersFitUnder else {
            show()
            return
        }
        setControls()
        show()
        state.offersFitUnder = offersFitUnder
        updateKeys()
    }

    /// Restore Original's confirmation or message (#79).
    func show(_ content: ResultCapsule) {
        state.offersShrinkAnyway = false
        state.minus = nil
        state.offersFitUnder = false
        state.convertFrom = nil
        state.offersRemoveAudio = false
        model.show(content)
        updateKeys()
    }

    /// The minus button (#116): one step smaller. The new size takes the result's place in the
    /// same capsule. The button is off while the step runs, and stays off after the last step
    /// or a step that did not write. The step holds the capsule, which can take seconds on a
    /// large photo, and its time starts again when the step ends, so the user can press again.
    private func pressMinus() {
        guard state.minus == .ready else { return }
        runDownscale(.nextStep)
    }

    /// Downscales the result one step, or to a share of the original (#117), as the minus button
    /// does.
    private func runDownscale(_ request: DownscaleRequest) {
        guard let id = shownID, let minus = state.minus else { return }
        let keepsOnNothing = isVideoMinus
        state.minus = .running
        timeout.hold(.downscale, true)
        Task { [weak self, downscale] in
            let pressed = await downscale(request)
            guard let self else { return }
            timeout.hold(.downscale, false)
            if shownID == id {
                if let pressed { model.replace(ResultCapsule(pressed)) }
                state.minus = MinusButtonState.after(pressed, from: minus, keepsOnNothing: keepsOnNothing)
            }
            // The time of whatever capsule shows now starts again: the step held it.
            if shownID != nil { holdOrHideLater() }
        }
    }

    /// Crop (#118): the result cropped to `ratio`, from its original, at the minus button's
    /// share. The new size takes the result's place in the same capsule, as after a press. The
    /// minus button and Crop are off while it runs; a crop that did not write leaves them as they
    /// were. The crop holds the capsule, as a press does.
    private func pressCrop(_ ratio: CropRatio) {
        guard let minus = state.minus, minus != .running, let id = shownID else { return }
        state.minus = .running
        timeout.hold(.downscale, true)
        Task { [weak self, crop] in
            let cropped = await crop(ratio)
            guard let self else { return }
            timeout.hold(.downscale, false)
            if shownID == id {
                if let cropped { model.replace(ResultCapsule(cropped)) }
                state.minus = MinusButtonState.after(cropped, from: minus, keepsOnNothing: true)
            }
            if shownID != nil { holdOrHideLater() }
        }
    }

    /// Shrink anyway (#135): its run shows its own result, so the button goes at once and cannot
    /// start a second run.
    private func pressShrinkAnyway() {
        guard state.offersShrinkAnyway else { return }
        state.offersShrinkAnyway = false
        shrinkAnyway()
    }

    /// The run is over: Shrinking goes away if no result took its place.
    func runEnded() { model.runEnded() }

    func hide() {
        model.dismiss()
    }

    /// Shows what `model` says. A new capsule drops; a result in the Shrinking capsule's place
    /// changes it where it is, with no second drop.
    private func update(_ shown: ResultCapsuleModel.Shown?) {
        guard let shown else {
            shownID = nil
            timeout.cancel()
            // The capsule goes, so the pointer is no longer over it.
            isHovered = false
            updateKeys()
            guard state.isShown else { return }
            withAnimation {
                state.isShown = false
            } completion: { [weak self] in
                if self?.state.isShown == false { self?.panel?.orderOut(nil) }
            }
            return
        }
        let isNew = shown.id != shownID
        shownID = shown.id
        // An earlier result's timer must not take Shrinking away.
        timeout.cancel()
        if isNew {
            state.content = shown.content
            state.outcome = shown.outcome
            state.compareEntryID = nil
            let panel = panel ?? makePanel()
            self.panel = panel
            panel.setFrameOrigin(Self.origin(underMenuBarIcon: underMenuBarIcon()))
            panel.orderFrontRegardless()
            withAnimation { state.isShown = true }
        } else {
            // The result takes Shrinking's place: the capsule changes size where it is, with
            // the system's default animation.
            withAnimation {
                state.content = shown.content
                state.outcome = shown.outcome
                state.compareEntryID = nil
            }
        }
        // Shrinking stays until the run ends, so it has no timer. Only the result is announced:
        // it says what happened, and Shrinking would only come before it.
        // Shrinking for the next run takes the keyboard back: keys must not downscale the result
        // before it.
        updateKeys()
        guard shown.content != .shrinking else { return }
        checkCompare()
        NSAccessibility.post(
            element: NSApp as Any, notification: .announcementRequested,
            userInfo: [.announcement: shown.content.accessibilityLabel, .priority: NSAccessibilityPriorityLevel.high.rawValue]
        )
        holdOrHideLater()
    }

    /// Shows Compare once the run's entry is in History, and hides it when the entry goes. Called
    /// on show and after each History change while the capsule shows.
    func checkCompare() {
        guard state.isShown, let outcome = state.outcome, outcome.offersCompare else { return }
        Task { [weak self, compareEntry] in
            let id = await compareEntry(outcome)
            guard let self, state.outcome == outcome, state.compareEntryID != id else { return }
            withAnimation { state.compareEntryID = id }
        }
    }

    private func hover(_ isHovered: Bool) {
        self.isHovered = isHovered
        updateKeys()
        timeout.hold(.pointer, isHovered)
        holdOrHideLater()
    }

    /// The minus button (#116) of a Shrunk result on screen, for keys 1 to 9 (#117); nil for any
    /// other capsule, as Shrinking, even while `state.minus` stays for the result after it. While
    /// it is set, the panel takes keys over the capsule; only while it is ready, a key downscales.
    private var keyMinus: MinusButtonState? {
        guard shownID != nil, DownscaleKey.offers(state.content) else { return nil }
        return state.minus
    }

    /// Keys 1 to 9 (#117) come to the capsule only while the pointer is over a capsule that
    /// offers Downscale. The panel is key then, without activating Scrunch, so every key comes to
    /// it and no other app sees it. Otherwise it gives the keyboard back to the app the user is in.
    private func updateKeys() {
        guard let panel else { return }
        let takesKeys = DownscaleKey.takesKeys(hovered: isHovered, offered: keyMinus != nil)
        panel.acceptsKeys = takesKeys
        if takesKeys, !panel.isKeyWindow {
            panel.makeKey()
        } else if !takesKeys, panel.isKeyWindow {
            // A panel of an app that is not active stops being key when it leaves the screen;
            // the active app's window is key again. It comes back at once, where it was.
            panel.orderOut(nil)
            panel.orderFrontRegardless()
        }
    }

    /// A key while the panel is key (#117): 1 to 9 downscale, with no Command, Control or
    /// Option, while the minus button is ready. A held key does not repeat. Any other key does
    /// nothing.
    private func key(_ event: NSEvent) {
        guard isHovered, !event.isARepeat, event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
              let share = DownscaleKey.share(forKeyCode: event.keyCode, minusReady: keyMinus == .ready)
        else { return }
        runDownscale(.share(share))
    }

    /// The Fit under (#121), Crop (#118) or Convert (#122) menu opened or closed: held while it
    /// is open, and its time starts again once it closes.
    private func menu(_ isOpen: Bool) {
        guard shownID != nil || !isOpen else { return }
        timeout.hold(.menu, isOpen)
        if shownID != nil { holdOrHideLater() }
    }

    private func focus(_ isFocused: Bool) {
        timeout.hold(.focus, isFocused)
        holdOrHideLater()
    }

    /// Only a result goes away on its own; Shrinking stays until the run ends. Held, the capsule
    /// waits until it is let go.
    private func holdOrHideLater() {
        if state.content == .shrinking { timeout.cancel() } else { timeout.restart() }
    }

    private func makePanel() -> CapsulePanel {
        let panel = CapsulePanel(
            contentRect: CGRect(origin: .zero, size: Self.panelSize),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.onKeyDown = { [weak self] in self?.key($0) }
        panel.contentView = NSHostingView(
            rootView: ResultCapsuleView(
                state: state, undo: undo, cancel: cancel, downscale: { [weak self] in self?.pressMinus() },
                crop: { [weak self] in self?.pressCrop($0) }, fitUnder: fitUnder, convert: convert,
                removeAudio: removeAudio, shrinkAnyway: { [weak self] in self?.pressShrinkAnyway() },
                dismiss: { [weak self] in self?.hide() },
                hover: { [weak self] in self?.hover($0) }, focus: { [weak self] in self?.focus($0) }
            )
            .scrunchTint()
        )
        return panel
    }

    /// Centered under the menu bar icon; at the top right of the screen with the menu bar when
    /// the icon is hidden or its window is not found. A hidden icon's window stays visible.
    private static func origin(underMenuBarIcon: Bool) -> CGPoint {
        let size = panelSize
        let icon = underMenuBarIcon ? menuBarIcon() : nil
        guard let screen = icon?.screen ?? NSScreen.screens.first else { return .zero }
        let visible = screen.visibleFrame
        let midX = icon?.frame.midX ?? (visible.maxX - size.width / 2)
        let top = icon?.frame.minY ?? visible.maxY
        let x = min(max(midX - size.width / 2, visible.minX), visible.maxX - size.width)
        return CGPoint(x: x, y: top - size.height)
    }

    /// The menu bar icon's window on the screen the user is working on: each display's menu bar
    /// has its own (#97).
    private static func menuBarIcon() -> NSWindow? {
        let windows = NSApp.windows.filter { $0.className == "NSStatusBarWindow" }
        let index = CapsuleScreen.statusItem(
            in: windows.map { StatusItemWindow(frame: $0.frame, screenFrame: $0.screen?.frame) },
            mouse: NSEvent.mouseLocation, mainScreen: NSScreen.main?.frame
        )
        return index.map { windows[$0] }
    }
}

/// The capsule's panel: borderless and non-activating, so it becomes key only while
/// `acceptsKeys` (#117), and then Scrunch stays in the background. While it is key, every key
/// stops here, with no beep and no shortcut of Scrunch's menus: key presses go to `onKeyDown`.
private final class CapsulePanel: NSPanel {
    var acceptsKeys = false
    var onKeyDown: ((NSEvent) -> Void)?

    override var canBecomeKey: Bool { acceptsKeys }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .keyDown: onKeyDown?(event)
        case .keyUp: break
        default: super.sendEvent(event)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        isKeyWindow || super.performKeyEquivalent(with: event)
    }
}

@MainActor
@Observable
private final class CapsuleState {
    var content: ResultCapsule?
    /// The run the capsule shows.
    var outcome: ClipboardOutcome?
    /// The History entry of the run, once found: Compare shows while it is set.
    var compareEntryID: HistoryEntry.ID?
    /// The minus button (#116), for a result it can downscale; nil for no button. Crop (#118)
    /// shows with it, and is off while it is.
    var minus: MinusButtonState?
    /// The capsule has the Fit under control (#121).
    var offersFitUnder = false
    /// The result's format, for the Convert menu (#122), which lists the others; nil for no menu.
    var convertFrom: ImageType?
    /// What the Convert menu lists for a video result: GIF (#126) and WebM (#130), as offered.
    var videoConvertFormats: [ImageType] = []
    /// The capsule has Remove audio (#127), for a video result with audio.
    var offersRemoveAudio = false
    /// The capsule has Shrink anyway (#135), for a drop's one signed PDF left as it is.
    var offersShrinkAnyway = false
    var isShown = false
}

private struct ResultCapsuleView: View {
    let state: CapsuleState
    let undo: () -> Void
    let cancel: () -> Void
    /// The minus button (#116).
    let downscale: () -> Void
    /// Crop (#118).
    let crop: (CropRatio) -> Void
    let fitUnder: (Int) -> Void
    /// Convert (#122).
    let convert: (ImageType) -> Void
    /// Remove audio (#127).
    let removeAudio: () -> Void
    /// Shrink anyway (#135).
    let shrinkAnyway: () -> Void
    /// Hides the capsule.
    let dismiss: () -> Void
    let hover: (Bool) -> Void
    let focus: (Bool) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openWindow) private var openWindow
    @AccessibilityFocusState private var focused: Part?

    /// The parts of the capsule VoiceOver can focus.
    private enum Part { case result, minus, undo, compare, cancel, fitUnder, crop, convert, removeAudio, shrinkAnyway }

    var body: some View {
        VStack {
            if state.isShown, let content = state.content {
                capsule(content)
                    .onHover(perform: hover)
                    .onChange(of: focused != nil) { focus($1) }
                    // With Reduce Motion, the capsule fades in place; it does not drop.
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .padding(.top, 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func capsule(_ content: ResultCapsule) -> some View {
        GlassEffectContainer {
            HStack(spacing: 6) {
                switch content {
                case let .shrunk(before, after, change, formats, dimensions):
                    ShrunkSizes(before: before, after: after, change: change, formats: formats, dimensions: dimensions)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(content.accessibilityLabel)
                        .accessibilityFocused($focused, equals: .result)
                    // Before Undo from the start, so Undo never moves (#116).
                    if let minus = state.minus {
                        MinusButton(action: downscale)
                            .disabled(minus != .ready)
                            .accessibilityFocused($focused, equals: .minus)
                    }
                    CapsuleButton(title: "Undo", action: undo)
                        .accessibilityFocused($focused, equals: .undo)
                    // For a run History records, Compare's room is kept from the start and the
                    // button shows there once its entry is found, so Undo never moves.
                    if state.outcome?.offersCompare == true {
                        let id = state.compareEntryID
                        CapsuleButton(title: "Compare") {
                            guard let id else { return }
                            dismiss()
                            openWindow.compare(id)
                        }
                        .opacity(id == nil ? 0 : 1)
                        .disabled(id == nil)
                        .allowsHitTesting(id != nil)
                        .accessibilityHidden(id == nil)
                        .accessibilityFocused($focused, equals: .compare)
                    }
                    if state.offersFitUnder { fitUnderMenu }
                    if let minus = state.minus { cropMenu.disabled(minus == .running) }
                    if let format = state.convertFrom { convertMenu(from: format).disabled(state.minus == .running) }
                    if state.offersRemoveAudio { removeAudioButton }
                case let .fitted(before, after, change, _, _):
                    // Fit under (#121): the sizes from the original, the limit, Undo, and Fit
                    // under again for another size. No Compare.
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        ShrunkSizes(before: before, after: after, change: change)
                        if let note = content.fitNote { Text(note).font(.callout).foregroundStyle(.secondary) }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(content.accessibilityLabel)
                    .accessibilityFocused($focused, equals: .result)
                    CapsuleButton(title: "Undo", action: undo)
                        .accessibilityFocused($focused, equals: .undo)
                    if state.offersFitUnder { fitUnderMenu }
                case let .alreadyUnder(limit):
                    quiet(content, symbol: "checkmark", symbolStyle: .secondary, text: ResultCapsule.alreadyUnderText(limit: limit))
                case let .doesNotFit(limit):
                    quiet(
                        content, symbol: "exclamationmark.triangle.fill", symbolStyle: .orange,
                        text: ResultCapsule.doesNotFitText(limit: limit)
                    )
                case let .shrunkFiles(shrunk, files, saved):
                    // Several copied files (#73): the total. No Compare; each file is its own
                    // History entry.
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("Shrunk \(shrunk) of \(files)").font(.callout).foregroundStyle(.secondary)
                        Text(saved).font(.title3.bold())
                        Text("saved").font(.callout).foregroundStyle(.secondary)
                    }
                    .monospacedDigit()
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(content.accessibilityLabel)
                    .accessibilityFocused($focused, equals: .result)
                    CapsuleButton(title: "Undo", action: undo)
                        .accessibilityFocused($focused, equals: .undo)
                case let .alreadyOptimal(size):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "checkmark")
                        Text("Already optimal").font(.title3.bold())
                        Text("\(size), no change").font(.callout).foregroundStyle(.secondary).monospacedDigit()
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(content.accessibilityLabel)
                    .accessibilityFocused($focused, equals: .result)
                    // A video left as it is is still made smaller and cropped (#129), converts
                    // to a GIF (#126), and loses its audio (#127).
                    if let minus = state.minus {
                        MinusButton(action: downscale)
                            .disabled(minus != .ready)
                            .accessibilityFocused($focused, equals: .minus)
                        cropMenu.disabled(minus == .running)
                    }
                    if let format = state.convertFrom { convertMenu(from: format).disabled(state.minus == .running) }
                    if state.offersRemoveAudio { removeAudioButton }
                    // A PDF left as it is still fits under a size (#136).
                    if state.offersFitUnder { fitUnderMenu }
                case let .skipped(reason):
                    quiet(content, symbol: "nosign", symbolStyle: .secondary, text: "Skipped: \(reason)")
                    // An HDR video left as it is still converts to a GIF, in SDR (#126), and loses
                    // its audio (#127).
                    if let format = state.convertFrom { convertMenu(from: format) }
                    if state.offersRemoveAudio { removeAudioButton }
                    // A signed PDF left as it is shrinks on request (#135).
                    if state.offersShrinkAnyway {
                        CapsuleButton(title: "Shrink anyway", action: shrinkAnyway)
                            .help(ResultCapsule.shrinkAnywayHelp)
                            .accessibilityHint(ResultCapsule.shrinkAnywayHelp)
                            .accessibilityFocused($focused, equals: .shrinkAnyway)
                    }
                case .shrinking:
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(ResultCapsule.shrinkingText).font(.callout).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(content.accessibilityLabel)
                    .accessibilityFocused($focused, equals: .result)
                    // Stops the run; what is on the clipboard stays (#172).
                    CapsuleButton(title: "Cancel", action: cancel)
                        .accessibilityFocused($focused, equals: .cancel)
                case .hdrLost:
                    // A warning: the system orange with a filled warning symbol.
                    quiet(
                        content, symbol: "exclamationmark.triangle.fill", symbolStyle: .orange,
                        text: ResultCapsule.hdrLostText
                    )
                    // The original, with its HDR, goes back on the clipboard (#13). No Compare:
                    // both images are the same pixels.
                    CapsuleButton(title: "Undo", action: undo)
                        .accessibilityFocused($focused, equals: .undo)
                case .restored:
                    quiet(content, symbol: "checkmark", symbolStyle: .secondary, text: ResultCapsule.restoredText)
                case .restoredInFile:
                    quiet(content, symbol: "checkmark", symbolStyle: .secondary, text: ResultCapsule.restoredInFileText)
                case .restoredCopyKept:
                    quiet(content, symbol: "checkmark", symbolStyle: .secondary, text: ResultCapsule.restoredCopyKeptText)
                case .copyNotDeleted:
                    quiet(
                        content, symbol: "exclamationmark.triangle.fill", symbolStyle: .orange,
                        text: ResultCapsule.copyNotDeletedText
                    )
                case let .copiesNotDeleted(count):
                    quiet(
                        content, symbol: "exclamationmark.triangle.fill", symbolStyle: .orange,
                        text: ResultCapsule.copiesNotDeletedText(count: count)
                    )
                case .restoredAsNewFile:
                    quiet(content, symbol: "checkmark", symbolStyle: .secondary, text: ResultCapsule.restoredAsNewFileText)
                case let .restoredFiles(inFile, onClipboard, lost):
                    quiet(
                        content, symbol: lost > 0 ? "exclamationmark.triangle.fill" : "checkmark",
                        symbolStyle: lost > 0 ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary),
                        text: ResultCapsule.restoredFilesText(inFile: inFile, onClipboard: onClipboard, lost: lost)
                    )
                case .fileChanged:
                    quiet(content, symbol: "checkmark", symbolStyle: .secondary, text: ResultCapsule.fileChangedText)
                case .backupMissing:
                    quiet(content, symbol: "checkmark", symbolStyle: .secondary, text: ResultCapsule.backupMissingText)
                case .fileNotWritten:
                    quiet(
                        content, symbol: "exclamationmark.triangle.fill", symbolStyle: .orange,
                        text: ResultCapsule.fileNotWrittenText
                    )
                case .originalMissing:
                    quiet(
                        content, symbol: "exclamationmark.triangle.fill", symbolStyle: .orange,
                        text: ResultCapsule.originalMissingText
                    )
                }
            }
            .resultCapsuleShape(content)
        }
    }

    /// Fit under (#121): a menu of the sizes, 1, 8, 10 and 25 MB, styled as a capsule button.
    private var fitUnderMenu: some View {
        Menu("Fit under") {
            ForEach(ResultCapsule.fitUnderLimits, id: \.self) { limit in
                Button(FileSize.string(limit)) { fitUnder(limit) }
            }
        }
        .menuIndicator(.hidden)
        .font(.callout.weight(.medium))
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .fixedSize()
        .accessibilityFocused($focused, equals: .fitUnder)
    }

    /// Crop (#118): a menu of the ratios, 16:9, 4:3, 1:1 and 9:16, styled as Fit under.
    private var cropMenu: some View {
        Menu("Crop") {
            ForEach(CropRatio.allCases, id: \.self) { ratio in
                Button(ratio.label) { crop(ratio) }
            }
        }
        .menuIndicator(.hidden)
        .font(.callout.weight(.medium))
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .fixedSize()
        .accessibilityFocused($focused, equals: .crop)
    }

    /// Convert (#122): a menu of WebP, AVIF, JPEG and PNG, without the result's own format, or
    /// for a video GIF (#126) and "WebM (AV1)" (#130), styled as Fit under.
    private func convertMenu(from format: ImageType) -> some View {
        Menu("Convert") {
            let formats = format.isVideo ? state.videoConvertFormats : ResultCapsule.convertFormats(from: format)
            ForEach(formats, id: \.self) { format in
                Button(ResultCapsule.convertMenuTitle(for: format)) { convert(format) }
            }
        }
        .menuIndicator(.hidden)
        .font(.callout.weight(.medium))
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .fixedSize()
        .accessibilityFocused($focused, equals: .convert)
    }

    /// Remove audio (#127): a capsule button, after Convert.
    private var removeAudioButton: some View {
        CapsuleButton(title: "Remove audio", action: removeAudio)
            .accessibilityFocused($focused, equals: .removeAudio)
    }

    /// The smaller, quieter capsule's content: a symbol and one line.
    private func quiet(
        _ content: ResultCapsule, symbol: String, symbolStyle: some ShapeStyle, text: String
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 14)).foregroundStyle(symbolStyle)
            Text(text).font(.callout).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(content.accessibilityLabel)
        .accessibilityFocused($focused, equals: .result)
    }
}

/// The sizes in the Shrunk capsule: "2.4 MB → **380 KB** −84%", then "PNG → WebP" for a file
/// saved in another format (#159), or "1512 × 982" for a downscaled result (#116). Onboarding's
/// preview uses it too.
struct ShrunkSizes: View {
    let before: String
    let after: String
    let change: String
    let formats: FormatChange?
    let dimensions: PixelSize?

    init(before: String, after: String, change: String, formats: FormatChange? = nil, dimensions: PixelSize? = nil) {
        self.before = before
        self.after = after
        self.change = change
        self.formats = formats
        self.dimensions = dimensions
    }

    /// The sizes of a Shrunk capsule; nil for any other capsule.
    init?(_ capsule: ResultCapsule) {
        guard case let .shrunk(before, after, change, formats, dimensions) = capsule else { return nil }
        self.init(before: before, after: after, change: change, formats: formats, dimensions: dimensions)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("\(before) →").font(.callout).foregroundStyle(.secondary)
            Text(after).font(.title3.bold())
            Text(change).font(.callout).foregroundStyle(.secondary)
            if let formats { Text(formats.label).font(.callout).foregroundStyle(.secondary) }
            if let dimensions { Text(dimensions.label).font(.callout).foregroundStyle(.secondary) }
        }
        .monospacedDigit()
    }
}

/// The minus button in the Shrunk capsule (#116): a capsule button like Undo, with a true minus
/// sign in the same font, so it is as tall as the others. VoiceOver reads "Make Smaller".
struct MinusButton: View {
    let action: () -> Void

    var body: some View {
        CapsuleButton(title: "\u{2212}", action: action)
            .help("Make Smaller")
            .accessibilityLabel("Make Smaller")
    }
}

/// A button in the capsule: Undo, Compare or Cancel.
struct CapsuleButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(title, action: action)
            .font(.callout.weight(.medium))
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
    }
}

extension View {
    /// The capsule's padding, height and glass for `content` (docs/design/README.md). A compact
    /// capsule with a button (HDR lost) is as tall as Shrunk, so the button fits inside it;
    /// Shrinking, with Cancel, has Shrunk's form (#172).
    func resultCapsuleShape(_ content: ResultCapsule) -> some View {
        padding(.leading, content.isCompact ? 10 : 14)
            .padding(.trailing, content.hasButtons ? 5 : content.isCompact ? 12 : 14)
            .frame(height: content.isCompact && !content.hasButtons ? 28 : 38)
            .glassEffect(.regular, in: .capsule)
    }
}
