import AppKit
import ScrunchCore
import SwiftUI

/// The drop zone (#104): a small glass target that shows near the pointer while the user drags
/// files anywhere on screen. Thin glue around `DropZone`, which decides where it shows.
///
/// No permission prompt: a global monitor for mouse drags notices a new drag when the drag
/// pasteboard's change count moves, and Option is read from the current modifier flags. No
/// key-event monitor, which needs Input Monitoring. Idle costs nothing: the monitor gets events
/// only while a mouse button is down, and reads the change count at most once per check
/// interval, and not again in a press once a drag started in it. The short timer that notices
/// Option and the drag's end runs only during a file drag (ADR-0002).
///
/// A drop on the zone takes the menu bar icon's path (#103): `StatusItemDrop`.
@MainActor
final class DropZonePresenter {
    private static let panelSize = CGSize(width: 132, height: 96)
    /// How far the zone sits from the pointer, so it does not cover the drop point.
    private static let pointerGap: CGFloat = 28
    /// How often a file drag checks Option and whether the mouse button is still down.
    private static let dragCheckInterval = DispatchTimeInterval.milliseconds(50)
    /// The shortest time between two reads of the drag pasteboard's change count in one press.
    private static let pasteboardCheckInterval: TimeInterval = 0.05
    /// `NSEvent.pressedMouseButtons` bit for the left mouse button.
    private static let leftMouseButtonMask = 1 << 0

    private var zone: DropZone
    private let drop: StatusItemDrop
    private let iconHighlight: @MainActor (Bool) -> Void
    private let dragPasteboard = NSPasteboard(name: .drag)
    /// The drag pasteboard's change count when the last drag started: a new count is a new drag.
    private var dragChangeCount: Int
    /// The mouse press a drag started in: its other drag events do not read the pasteboard.
    private var dragPress: Int?
    /// When the drag pasteboard's change count was last read.
    private var lastPasteboardCheck: TimeInterval = 0
    private var wasOptionDown = false
    private let dragCheck = DispatchPollTimer(interval: dragCheckInterval, leeway: .milliseconds(10))
    private var monitor: Any?
    private lazy var panel = makePanel()

    /// - Parameter showsWhileDragging: the "Show drop zone while dragging files" setting.
    init(drop: StatusItemDrop, showsWhileDragging: Bool, iconHighlight: @escaping @MainActor (Bool) -> Void) {
        zone = DropZone(showsWhileDragging: showsWhileDragging)
        self.drop = drop
        self.iconHighlight = iconHighlight
        dragChangeCount = dragPasteboard.changeCount
        drop.onIconDrag = { [weak self] in self?.iconDrag($0) }
    }

    /// The setting changed: applies from the next drag.
    var showsWhileDragging: Bool {
        get { zone.showsWhileDragging }
        set { zone.showsWhileDragging = newValue }
    }

    /// Starts watching for drags. The panel is made now, so the first drag shows it at once.
    func start() {
        guard monitor == nil else { return }
        drop.register(panel)
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { [weak self] event in
            // For mouse events, the event number is the press's: each drag event repeats it.
            let (type, press, time) = (event.type, event.eventNumber, event.timestamp)
            MainActor.assumeIsolated { self?.mouseEvent(type, press: press, time: time) }
        }
    }

    private func mouseEvent(_ type: NSEvent.EventType, press: Int, time: TimeInterval) {
        switch type {
        case .leftMouseDragged:
            // Cheap guards first: the change count is a call to the pasteboard server.
            guard press != dragPress, time - lastPasteboardCheck >= Self.pasteboardCheckInterval else { return }
            lastPasteboardCheck = time
            let count = dragPasteboard.changeCount
            guard count != dragChangeCount else { return }
            dragChangeCount = count
            dragPress = press
            dragStarted()
        case .leftMouseUp:
            dragEnded()
        default:
            break
        }
    }

    private func dragStarted() {
        let carriesFiles = dragPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        wasOptionDown = NSEvent.modifierFlags.contains(.option)
        update { $0.dragStarted(carriesFiles: carriesFiles) }
        guard carriesFiles else { return }
        dragCheck.startOnMainActor { [weak self] in
            guard let self else { return }
            if NSEvent.pressedMouseButtons & Self.leftMouseButtonMask == 0 {
                dragEnded()
            } else {
                checkOption()
            }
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
        dragPress = nil
        update { $0.dragEnded() }
    }

    private func iconDrag(_ drag: StatusItemDrop.IconDrag) {
        switch drag {
        case let .entered(carriesFiles): update { $0.dragEnteredIcon(carriesFiles: carriesFiles) }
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
