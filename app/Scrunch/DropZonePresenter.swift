import AppKit
import ScrunchCore
import SwiftUI

/// The drop zone (#104): a small glass target that shows near the pointer when the user shakes
/// a drag of files Scrunch can shrink, anywhere on screen, or at the pointer on Option. Thin glue
/// around `DropZone`, which decides where it shows, and `ShakeDetector`, which finds the shake.
///
/// No permission prompt: a mouse-drag monitor starts a short poll of the drag pasteboard's
/// change count, and a new count is a new drag; Option is read from the current modifier flags.
/// No key-event monitor, which needs Input Monitoring. Idle costs nothing: the monitors get
/// events only while a mouse button is down, and the poll runs only from a press's first drag
/// event until a drag starts in it or the button goes up. The poll reads the pasteboard on the
/// pasteboard's queue, never on the main thread, and so is deciding from the dragged URLs whether
/// the drag is eligible; only a new count or the button going up hops back. The short timer that
/// samples the pointer for a shake and notices Option and the drag's end runs only during an
/// eligible drag (ADR-0002).
///
/// A drop on the zone takes the menu bar icon's path (#103): `StatusItemDrop`.
@MainActor
final class DropZonePresenter {
    private static let panelSize = CGSize(width: 132, height: 96)
    /// How far the zone sits from the pointer, so it does not cover the drop point.
    private static let pointerGap: CGFloat = 28
    /// How often an eligible drag samples the pointer for a shake, and checks Option and whether
    /// the mouse button is still down: about once a frame, so a quick shake's turns are seen.
    private static let dragCheckInterval = DispatchTimeInterval.milliseconds(16)
    /// How often a press polls the drag pasteboard's change count until a drag starts in it.
    private static let pasteboardCheckInterval = DispatchTimeInterval.milliseconds(50)
    /// `NSEvent.pressedMouseButtons` bit for the left mouse button.
    private static let leftMouseButtonMask = 1 << 0

    private var zone: DropZone
    private let drop: StatusItemDrop
    private let iconHighlight: @MainActor (Bool) -> Void
    /// Read only on its own queue (ADR-0002).
    private let dragPasteboard = SystemPasteboard(name: .drag)
    /// The drag pasteboard's change count when the last drag started: a new count is a new drag.
    /// Nil until `start()` reads it; no drag is noticed before then.
    private var dragChangeCount: Int?
    /// The mouse press being polled for a drag, from its first drag event until a drag starts in
    /// it or the button goes up.
    private var polledPress: Int?
    /// The mouse press a drag started in: its other drag events start no poll.
    private var dragPress: Int?
    /// Changes at each poll's start and end, so a tick from an earlier poll is ignored.
    private var pollGeneration = 0
    /// Ticks on the pasteboard's queue, so no tick reads the pasteboard on the main thread.
    private lazy var pasteboardCheck = DispatchPollTimer(
        interval: Self.pasteboardCheckInterval, leeway: .milliseconds(10), queue: dragPasteboard.queue
    )
    private var wasOptionDown = false
    private var shake = ShakeDetector()
    private let dragCheck = DispatchPollTimer(interval: dragCheckInterval, leeway: .milliseconds(4))
    private var monitors: [Any] = []
    private lazy var panel = makePanel()

    /// - Parameter shakeToShow: the "Shake while dragging to show drop zone" setting.
    init(drop: StatusItemDrop, shakeToShow: Bool, iconHighlight: @escaping @MainActor (Bool) -> Void) {
        zone = DropZone(shakeToShow: shakeToShow)
        self.drop = drop
        self.iconHighlight = iconHighlight
    }

    /// The setting changed: applies from the next drag.
    var shakeToShow: Bool {
        get { zone.shakeToShow }
        set { zone.shakeToShow = newValue }
    }

    /// Starts watching for drags. The panel is made now, so the first drag shows it at once.
    func start() {
        guard monitors.isEmpty else { return }
        drop.register(panel)
        let events: NSEvent.EventTypeMask = [.leftMouseDragged, .leftMouseUp]
        // Global: drags in other apps. Local: drags that start in Scrunch's own windows, which a
        // global monitor does not see.
        monitors = [
            NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] event in
                MainActor.assumeIsolated { self?.mouseEvent(event) }
            },
            NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
                MainActor.assumeIsolated { self?.mouseEvent(event) }
                return event
            },
        ].compactMap { $0 }
        let pasteboard = dragPasteboard
        pasteboard.queue.async {
            let count = pasteboard.changeCountOnQueue()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    if self?.dragChangeCount == nil { self?.dragChangeCount = count }
                }
            }
        }
    }

    private func mouseEvent(_ event: NSEvent) {
        // For mouse events, the event number is the press's: each drag event repeats it.
        let press = event.eventNumber
        switch event.type {
        case .leftMouseDragged:
            guard press != dragPress, press != polledPress, let known = dragChangeCount else { return }
            startPolling(press: press, known: known)
        case .leftMouseUp:
            dragEnded()
        default:
            break
        }
    }

    /// Polls the drag pasteboard's change count on its queue while the left button is down:
    /// once another app's drag session starts, a global monitor may get no more of its events.
    /// Only a new count, or the button going up, hops to the main actor.
    private func startPolling(press: Int, known: Int) {
        polledPress = press
        pollGeneration += 1
        let generation = pollGeneration
        let pasteboard = dragPasteboard
        pasteboardCheck.start { [weak self] in
            let count = pasteboard.changeCountOnQueue()
            let isButtonDown = CGEventSource.buttonState(.combinedSessionState, button: .left)
            guard count != known || !isButtonDown else { return }
            // The types first, which run no data provider: a drag of text or a window reads no
            // item.
            let isEligible = count != known && pasteboard.assumeIsolated {
                $0.hasFileURLs() && DropZone.isEligible(fileURLs: $0.fileURLs().urls)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.pasteboardChanged(count, isEligible: isEligible, isButtonDown: isButtonDown, generation: generation)
                }
            }
        }
    }

    private func stopPolling() {
        pasteboardCheck.stop()
        polledPress = nil
        pollGeneration += 1
    }

    /// A poll saw a new change count, or the button go up.
    private func pasteboardChanged(_ count: Int, isEligible: Bool, isButtonDown: Bool, generation: Int) {
        // A tick from a poll that already ended: the press is over, or a drag started in it.
        guard generation == pollGeneration, let press = polledPress else { return }
        stopPolling()
        guard count != dragChangeCount else { return }
        dragChangeCount = count
        // The button went up before the new count was seen: the drag is over.
        guard isButtonDown else { return }
        dragPress = press
        dragStarted(isEligible: isEligible)
    }

    private func dragStarted(isEligible: Bool) {
        wasOptionDown = NSEvent.modifierFlags.contains(.option)
        shake = ShakeDetector()
        update { $0.dragStarted(isEligible: isEligible) }
        guard isEligible else { return }
        dragCheck.startOnMainActor { [weak self] in
            guard let self else { return }
            if NSEvent.pressedMouseButtons & Self.leftMouseButtonMask == 0 {
                dragEnded()
            } else {
                checkShake()
                checkOption()
            }
        }
    }

    /// Feeds the pointer to the shake detector while the zone may still show on a shake.
    private func checkShake() {
        guard zone.watchesForShake else { return }
        if shake.pointerMoved(to: NSEvent.mouseLocation, at: ProcessInfo.processInfo.systemUptime) {
            update { $0.shaken() }
        }
    }

    /// Option went down since the last check: the user tapped it.
    private func checkOption() {
        let isOptionDown = NSEvent.modifierFlags.contains(.option)
        defer { wasOptionDown = isOptionDown }
        guard isOptionDown, !wasOptionDown else { return }
        if zone.optionTapped() { place(zone.placement) }
    }

    private func dragEnded() {
        dragCheck.stop()
        stopPolling()
        dragPress = nil
        update { $0.dragEnded() }
    }

    /// A drag over the menu bar icon, from `StatusItemDrop`.
    func iconDrag(_ drag: StatusItemDrop.IconDrag) {
        switch drag {
        case let .entered(isEligible): update { $0.dragEnteredIcon(isEligible: isEligible) }
        case .exited: update { $0.dragExitedIcon() }
        case .ended: dragEnded()
        }
    }

    /// Changes the model, then shows what changed.
    private func update(_ change: (inout DropZone) -> Void) {
        let old = zone
        change(&zone)
        if zone.isIconHighlighted != old.isIconHighlighted { iconHighlight(zone.isIconHighlighted) }
        if zone.placement != old.placement { place(zone.placement) }
    }

    private func place(_ placement: DropZone.Placement) {
        let pointer = NSEvent.mouseLocation
        let size = Self.panelSize
        var origin: CGPoint
        switch placement {
        case .hidden:
            panel.orderOut(nil)
            return
        case .nearPointer:
            // Below and to the right of the pointer, clear of the drop point.
            origin = CGPoint(x: pointer.x + Self.pointerGap, y: pointer.y - Self.pointerGap - size.height)
        case .atPointer:
            origin = CGPoint(x: pointer.x - size.width / 2, y: pointer.y - size.height / 2)
        }
        // On the screen with the pointer, whole.
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(pointer, $0.frame, false) }) {
            let visible = screen.visibleFrame
            origin.x = min(max(origin.x, visible.minX), visible.maxX - size.width)
            origin.y = min(max(origin.y, visible.minY), visible.maxY - size.height)
        }
        panel.setFrameOrigin(origin)
        panel.orderFrontRegardless()
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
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
        panel.contentView = NSHostingView(rootView: DropZoneView())
        return panel
    }
}

/// The drop zone's look: the Scrunch glyph and one short label on native glass
/// (docs/design/README.md, "Drop zone").
private struct DropZoneView: View {
    var body: some View {
        VStack(spacing: 8) {
            Image(nsImage: MenuBarGlyph.image(.normal))
                .resizable()
                .frame(width: 32, height: 32)
                .foregroundStyle(.tint)
            Text("Drop to shrink")
                .font(.callout.weight(.medium))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
        .accessibilityElement(children: .combine)
    }
}
