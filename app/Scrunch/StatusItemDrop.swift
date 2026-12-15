import AppKit
import ScrunchCore

/// Makes the menu bar icon accept file drags (#103), and the drop zone (#104) too. Thin glue: on a
/// drop it reads the dropped file URLs, and whether ⌘ is held (#209), from the current modifier
/// flags, not the drag operation, and hands them to `onDrop`, which returns at once;
/// `DroppedFileShrinker` does the rest. MenuBarExtra gives no status item, so the icon's windows
/// are found by class, one per display's menu bar (#97), and each gets this as its delegate,
/// which NSWindow sends the dragging messages to. While a drag is over an icon, `onIconDrag`
/// gets its events, for the icon's highlight (#104). A window registered with a drag-over handler,
/// the drop zone, gets whether a drag is over it, for its hover response. With "Shrink files
/// dropped on the menu bar icon" off, the icon's windows take no drag at all.
@MainActor
final class StatusItemDrop: NSObject, NSWindowDelegate, NSDraggingDestination {
    /// A drag over the menu bar icon.
    enum IconDrag {
        /// `readEligibility` reads the dragged URLs, on the main thread, and returns whether one
        /// is a file Scrunch can shrink (`DropZone.isEligible`). Call it only when the drag's
        /// eligibility is not known yet (ADR-0002).
        case entered(readEligibility: @MainActor () -> Bool)
        case exited
        case ended
    }

    private static let statusBarWindowClass = "NSStatusBarWindow"
    /// The dropped files, and whether ⌘ is held at the drop (#209).
    private let onDrop: @MainActor ([URL], Bool) -> Void
    private let onIconDrag: @MainActor (IconDrag) -> Void
    /// Drag-over handlers of the windows registered with one, by window.
    private var onDragOver: [ObjectIdentifier: @MainActor (Bool) -> Void] = [:]

    /// Settings > General: "Shrink files dropped on the menu bar icon". Applies at once.
    var acceptsIconDrops = true {
        didSet {
            guard acceptsIconDrops != oldValue else { return }
            for window in Self.iconWindows where window.delegate === self {
                registerTypes(window, acceptsIconDrops)
            }
        }
    }

    init(onDrop: @escaping @MainActor ([URL], Bool) -> Void, onIconDrag: @escaping @MainActor (IconDrag) -> Void) {
        self.onDrop = onDrop
        self.onIconDrag = onIconDrag
    }

    /// The menu bar icon's windows, one per display's menu bar.
    private static var iconWindows: [NSWindow] {
        NSApp.windows.filter { $0.className == statusBarWindowClass }
    }

    /// Registers every menu bar icon window not yet registered. A window with a delegate of its
    /// own is left alone. With icon drops off, a window gets this as its delegate but takes no
    /// drag until they are turned on.
    func attach() {
        for window in Self.iconWindows {
            guard window.delegate == nil || window.delegate === self else { continue }
            window.delegate = self
            registerTypes(window, acceptsIconDrops)
        }
    }

    /// Crossfades every menu bar icon from its current look to the one it is drawn in next
    /// (#104). The label is a bitmap that SwiftUI cannot animate, so the fade is a Core
    /// Animation transition on the icon's window, at the system's default duration. Only a view
    /// with a layer already fades: turning on a layer for the menu bar's own view during a drag
    /// can cost the icon its drop.
    func crossfadeIcons() {
        for window in Self.iconWindows {
            guard let layer = window.contentView?.layer else { continue }
            let fade = CATransition()
            fade.type = .fade
            layer.add(fade, forKey: "iconHighlight")
        }
    }

    /// Makes `window` take file drops the way the menu bar icon does. `onDragOver`, if given, gets
    /// true when a drag enters the window and false when it leaves.
    func register(_ window: NSWindow, onDragOver: (@MainActor (Bool) -> Void)? = nil) {
        window.delegate = self
        registerTypes(window, true)
        self.onDragOver[ObjectIdentifier(window)] = onDragOver
    }

    private func registerTypes(_ window: NSWindow, _ takesDrops: Bool) {
        if takesDrops {
            window.registerForDraggedTypes([.fileURL])
        } else {
            window.unregisterDraggedTypes()
        }
    }

    private func dragOver(_ sender: any NSDraggingInfo, _ isOver: Bool) {
        guard let window = sender.draggingDestinationWindow else { return }
        onDragOver[ObjectIdentifier(window)]?(isOver)
    }

    private static func fileURLs(_ sender: any NSDraggingInfo) -> [URL] {
        FileURLPasteboard.fileURLs(on: sender.draggingPasteboard)
    }

    private static func isIcon(_ sender: any NSDraggingInfo) -> Bool {
        sender.draggingDestinationWindow?.className == statusBarWindowClass
    }

    /// Reads nothing from the drag pasteboard itself: AppKit sends this only for a drag that
    /// carries a file URL, the one type the windows are registered for. The icon reads the URLs
    /// only when its handler asks (ADR-0002). `draggingUpdated` is left to AppKit, which repeats
    /// this answer.
    func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if Self.isIcon(sender) {
            onIconDrag(.entered { DropZone.isEligible(fileURLs: Self.fileURLs(sender)) })
        }
        dragOver(sender, true)
        return .generic
    }

    func draggingExited(_ sender: (any NSDraggingInfo)?) {
        guard let sender else { return }
        dragOver(sender, false)
        if Self.isIcon(sender) { onIconDrag(.exited) }
    }

    func draggingEnded(_ sender: any NSDraggingInfo) {
        guard Self.isIcon(sender) else { return }
        onIconDrag(.ended)
    }

    func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let urls = Self.fileURLs(sender)
        guard !urls.isEmpty else { return false }
        // In a Finder drag ⌘ means move: the drag operation says nothing Scrunch can use.
        onDrop(urls, NSEvent.modifierFlags.contains(.command))
        return true
    }
}
