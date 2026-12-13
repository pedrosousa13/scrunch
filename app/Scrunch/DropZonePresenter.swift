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
/// event until a drag starts in it or the button goes up, and never with both the shake and
/// Option turned off. The poll reads the pasteboard on the
/// pasteboard's queue, never on the main thread, and so is deciding from the dragged URLs whether
/// the drag is eligible; only a new count or the button going up hops back. The short timer that
/// samples the pointer for a shake and notices Option and the drag's end runs only during an
/// eligible drag (ADR-0002).
///
/// A drop on the zone takes the menu bar icon's path (#103): `StatusItemDrop`.
///
/// Motion is the system's Liquid Glass (#104, docs/design/README.md, "Drop zone"): the panel
/// shows first and the glass then materializes in it; on hide the glass goes, and the panel is
/// ordered out once it has. The SwiftUI view stays mounted in the panel, so both transitions
/// play.
@MainActor
final class DropZonePresenter {
    /// The glass's size. The panel is larger by `hoverRoom` on each side, so the glass can grow
    /// on hover without being clipped.
    fileprivate static let zoneSize = CGSize(width: 132, height: 96)
    fileprivate static let hoverRoom: CGFloat = 8
    private static let panelSize = CGSize(
        width: zoneSize.width + 2 * hoverRoom, height: zoneSize.height + 2 * hoverRoom
    )
    /// The system spring every drop zone change animates with: appear, disappear, the Option move
    /// and the hover response.
    fileprivate static let motion = Animation.smooth
    /// How far the zone sits from the pointer, so it does not cover the drop point.
    private static let pointerGap: CGFloat = 28
    /// How often an eligible drag samples the pointer for a shake, and checks Option and whether
    /// the mouse button is still down: about once a frame, so a quick shake's turns are seen.
    private static let dragCheckInterval = DispatchTimeInterval.milliseconds(16)
    /// How often a press polls the drag pasteboard's change count until a drag starts in it.
    private static let pasteboardCheckInterval = DispatchTimeInterval.milliseconds(50)

    private var zone: DropZone
    private let drop: StatusItemDrop
    private let iconHighlight: @MainActor (Bool) -> Void
    /// The zone's label with ⌘ held or not (#209); nil keeps it.
    private let caption: @MainActor (Bool) -> String?
    /// Read only on its own queue (ADR-0002).
    private let dragPasteboard = SystemPasteboard(name: .drag)
    /// The drag pasteboard's change count when the last drag started: a new count is a new drag.
    /// Nil until `start()` reads it; no drag is noticed before then.
    private var dragChangeCount: Int?
    /// Whether the current mouse press polls for a drag, and which poll is current.
    private var press = DragPress()
    /// Ticks on the pasteboard's queue, so no tick reads the pasteboard on the main thread.
    private lazy var pasteboardCheck = DispatchPollTimer(
        interval: Self.pasteboardCheckInterval, leeway: .milliseconds(10), queue: dragPasteboard.queue
    )
    private var wasOptionDown = false
    private var shake = ShakeDetector()
    private let dragCheck = DispatchPollTimer(interval: dragCheckInterval, leeway: .milliseconds(4))
    private var monitors: [Any] = []
    private let look = DropZoneLook()
    private lazy var panel = makePanel()

    /// - Parameter zone: the drop zone model, made with the settings that turn its parts on.
    init(
        drop: StatusItemDrop, zone: DropZone, iconHighlight: @escaping @MainActor (Bool) -> Void,
        caption: @escaping @MainActor (Bool) -> String?
    ) {
        self.zone = zone
        self.drop = drop
        self.iconHighlight = iconHighlight
        self.caption = caption
    }

    /// "Shake while dragging to show drop zone" changed: applies at once.
    var shakeToShow: Bool {
        get { zone.shakeToShow }
        set { zone.shakeToShow = newValue }
    }

    /// "Option shows the drop zone while dragging" changed: applies at once.
    var optionShows: Bool {
        get { zone.optionShows }
        set { zone.optionShows = newValue }
    }

    /// Starts watching for drags. The panel is made now, so the first drag shows it at once.
    func start() {
        guard monitors.isEmpty else { return }
        drop.register(panel) { [weak self] isOver in
            self?.update { isOver ? $0.dragEnteredZone() : $0.dragExitedZone() }
        }
        // The button going down ends any press whose end went unseen: another app's drag session
        // can swallow the button going up.
        let events: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        // Global: drags in other apps. Local: drags that start in Scrunch's own windows, which a
        // global monitor does not see.
        monitors = [
            NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] event in
                MainActor.assumeIsolated { self?.pressEvent(event) }
            },
            NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
                MainActor.assumeIsolated { self?.pressEvent(event) }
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

    /// The left button went down or up, or the press dragged. With neither trigger on, a drag
    /// polls nothing: the icon's highlight comes from `StatusItemDrop`.
    private func pressEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .leftMouseUp:
            endPress()
        case .leftMouseDragged:
            guard zone.watchesDrags, let known = dragChangeCount, let poll = press.dragged() else { return }
            startPolling(poll, known: known)
        default:
            break
        }
    }

    /// Polls the drag pasteboard's change count on its queue while the left button is down:
    /// once another app's drag session starts, a global monitor may get no more of its events.
    /// Only a new count, or the button going up, hops to the main actor, once per poll: the
    /// ticks until the main actor stops the poll read nothing.
    private func startPolling(_ poll: Int, known: Int) {
        let pasteboard = dragPasteboard
        let reported = PollReported()
        pasteboardCheck.start { [weak self] in
            guard !reported.value else { return }
            let count = pasteboard.changeCountOnQueue()
            let isButtonDown = Self.isLeftButtonDown
            guard count != known || !isButtonDown else { return }
            reported.value = true
            // The types first, which run no data provider: a drag of text or a window reads no
            // item.
            let isEligible = count != known && pasteboard.assumeIsolated {
                $0.hasFileURLs() && DropZone.isEligible(fileURLs: $0.fileURLs().urls)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.pasteboardChanged(count, isEligible: isEligible, isButtonDown: isButtonDown, poll: poll)
                }
            }
        }
    }

    /// A poll saw a new change count, or the button go up.
    private func pasteboardChanged(_ count: Int, isEligible: Bool, isButtonDown: Bool, poll: Int) {
        let isNew = count != dragChangeCount
        // The button went up before the new count was seen: the drag is over.
        let isDrag = isNew && isButtonDown
        // A tick from a poll that already ended: the press is over, or a drag started in it.
        guard press.pollEnded(poll, dragStarted: isDrag) else { return }
        pasteboardCheck.stop()
        if isNew { dragChangeCount = count }
        if isDrag { dragStarted(isEligible: isEligible) }
    }

    private func dragStarted(isEligible: Bool) {
        wasOptionDown = NSEvent.modifierFlags.contains(.option)
        shake = ShakeDetector()
        checkCommand()
        update { $0.dragStarted(isEligible: isEligible) }
        guard isEligible else { return }
        dragCheck.startOnMainActor { [weak self] in
            guard let self else { return }
            if !Self.isLeftButtonDown {
                endPress()
            } else {
                checkShake()
                checkOption()
                checkCommand()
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

    /// Shows the destination a drop now uses in the label: ⌘ held picks the other one (#209).
    private func checkCommand() {
        if let text = caption(NSEvent.modifierFlags.contains(.command)), text != look.caption { look.caption = text }
    }

    /// Whether the left mouse button is down now. Safe on any thread.
    private nonisolated static var isLeftButtonDown: Bool {
        CGEventSource.buttonState(.combinedSessionState, button: .left)
    }

    /// The press ended, or a new one started: any drag in it is over.
    private func endPress() {
        dragCheck.stop()
        pasteboardCheck.stop()
        press.buttonChanged()
        update { $0.dragEnded() }
    }

    /// A drag over the menu bar icon, from `StatusItemDrop`.
    func iconDrag(_ drag: StatusItemDrop.IconDrag) {
        switch drag {
        case let .entered(readEligibility): update { $0.dragEnteredIcon { readEligibility() } }
        case .exited: update { $0.dragExitedIcon() }
        case .ended: endPress()
        }
    }

    /// Changes the model, then shows what changed.
    private func update(_ change: (inout DropZone) -> Void) {
        let old = zone
        change(&zone)
        if zone.isIconHighlighted != old.isIconHighlighted { iconHighlight(zone.isIconHighlighted) }
        if zone.isHovered != old.isHovered { look.isHovered = zone.isHovered }
        if zone.placement != old.placement { place(zone.placement) }
    }

    private func place(_ placement: DropZone.Placement) {
        let pointer = NSEvent.mouseLocation
        let size = Self.panelSize
        var origin: CGPoint
        switch placement {
        case .hidden:
            hide()
            return
        case .nearPointer:
            // Below and to the right of the pointer, clear of the drop point. The glass, not the
            // panel, keeps the gap.
            origin = CGPoint(
                x: pointer.x + Self.pointerGap - Self.hoverRoom,
                y: pointer.y - Self.pointerGap - size.height + Self.hoverRoom
            )
        case .atPointer:
            origin = CGPoint(x: pointer.x - size.width / 2, y: pointer.y - size.height / 2)
        }
        // On the screen with the pointer, whole.
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(pointer, $0.frame, false) }) {
            let visible = screen.visibleFrame
            origin.x = min(max(origin.x, visible.minX), visible.maxX - size.width)
            origin.y = min(max(origin.y, visible.minY), visible.maxY - size.height)
        }
        show(at: origin)
    }

    /// Shows the panel at `origin`, then materializes the glass in it. A zone already showing
    /// moves there with the same spring; with Reduce Motion it moves at once.
    private func show(at origin: CGPoint) {
        guard !look.isShown || !panel.isVisible else {
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                panel.setFrameOrigin(origin)
            } else {
                NSAnimationContext.animate(Self.motion) { panel.animator().setFrameOrigin(origin) }
            }
            return
        }
        panel.setFrameOrigin(origin)
        panel.orderFrontRegardless()
        withAnimation(Self.motion) { look.isShown = true }
    }

    /// Removes the glass, then orders the panel out once the removal is over, unless the zone
    /// showed again in the meantime.
    private func hide() {
        guard look.isShown else { return }
        withAnimation(Self.motion, completionCriteria: .removed) {
            look.isShown = false
        } completion: { [weak self] in
            guard let self, !look.isShown else { return }
            panel.orderOut(nil)
        }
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
        panel.contentView = NSHostingView(rootView: DropZoneView(look: look).scrunchTint())
        return panel
    }
}

/// Whether a poll of the drag pasteboard already hopped to the main actor. Read and written only
/// on the pasteboard's queue, where the poll's ticks run one after another.
private final class PollReported: @unchecked Sendable {
    var value = false
}

/// What the drop zone view shows, set by `DropZonePresenter` inside its animations.
@MainActor @Observable
private final class DropZoneLook {
    var isShown = false
    var isHovered = false
    var caption = DropZone.defaultCaption
}

/// The drop zone's look: the Scrunch glyph and one short label on interactive Liquid Glass
/// (docs/design/README.md, "Drop zone"); while ⌘ is held, the label names the other destination
/// (#209). The glass materializes in and out
/// (`glassEffectTransition(.materialize)`) in a `GlassEffectContainer`. While a drag is over it,
/// the glass takes the Scrunch tint (#173) and grows a little. With Reduce Motion the glass
/// appears and goes without the materialize effect, and does not grow.
private struct DropZoneView: View {
    let look: DropZoneLook
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GlassEffectContainer {
            if look.isShown {
                VStack(spacing: 8) {
                    Image(nsImage: MenuBarGlyph.image(.normal))
                        .resizable()
                        .frame(width: 32, height: 32)
                        // On the tinted glass, the tinted glyph would not stand out.
                        .foregroundStyle(look.isHovered ? AnyShapeStyle(.primary) : AnyShapeStyle(.tint))
                    Text(look.caption)
                        .font(.callout.weight(.medium))
                }
                .frame(width: DropZonePresenter.zoneSize.width, height: DropZonePresenter.zoneSize.height)
                .glassEffect(
                    .regular.tint(look.isHovered ? Color(nsColor: ScrunchTint.color) : nil).interactive(),
                    in: .rect(cornerRadius: 20)
                )
                .glassEffectTransition(reduceMotion ? .identity : .materialize)
                .scaleEffect(look.isHovered && !reduceMotion ? 1.06 : 1)
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(DropZonePresenter.motion, value: look.isHovered)
    }
}
