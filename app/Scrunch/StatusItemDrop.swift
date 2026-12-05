import AppKit
import ScrunchCore

/// Makes the menu bar icon accept file drags (#103), and the drop zone (#104) too. Thin glue: it
/// reads the dropped file URLs and hands them to `onDrop`, which returns at once;
/// `DroppedFileShrinker` does the rest. MenuBarExtra gives no status item, so the icon's windows
/// are found by class, one per display's menu bar (#97), and each gets this as its delegate,
/// which NSWindow sends the dragging messages to. While a drag is over an icon, `onIconDrag`
/// gets its events, for the icon's highlight (#104).
@MainActor
final class StatusItemDrop: NSObject, NSWindowDelegate, NSDraggingDestination {
    /// A drag over the menu bar icon.
    enum IconDrag {
        /// `isEligible`: the drag carries a file Scrunch can shrink (`DropZone.isEligible`).
        case entered(isEligible: Bool)
        case exited
        case ended
    }

    private static let statusBarWindowClass = "NSStatusBarWindow"
    private let onDrop: @MainActor ([URL]) -> Void
    private let onIconDrag: @MainActor (IconDrag) -> Void

    init(onDrop: @escaping @MainActor ([URL]) -> Void, onIconDrag: @escaping @MainActor (IconDrag) -> Void) {
        self.onDrop = onDrop
        self.onIconDrag = onIconDrag
    }

    /// The menu bar icon's windows, one per display's menu bar.
    private static var iconWindows: [NSWindow] {
        NSApp.windows.filter { $0.className == statusBarWindowClass }
    }

    /// Registers every menu bar icon window not yet registered. A window with a delegate of its
    /// own is left alone.
    func attach() {
        for window in Self.iconWindows {
            guard window.delegate == nil || window.delegate === self else { continue }
            register(window)
        }
    }

    /// Crossfades every menu bar icon from its current look to the one it is drawn in next
    /// (#104). The label is a bitmap that SwiftUI cannot animate, so the fade is a Core
    /// Animation transition on the icon's window, at the system's default duration.
    func crossfadeIcons() {
        for window in Self.iconWindows {
            guard let view = window.contentView else { continue }
            if !view.wantsLayer { view.wantsLayer = true }
            let fade = CATransition()
            fade.type = .fade
            view.layer?.add(fade, forKey: "iconHighlight")
        }
    }

    /// Makes `window` take file drops the way the menu bar icon does.
    func register(_ window: NSWindow) {
        window.delegate = self
        window.registerForDraggedTypes([.fileURL])
    }

    private static func fileURLs(_ sender: any NSDraggingInfo) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        return sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
    }

    private static func isIcon(_ sender: any NSDraggingInfo) -> Bool {
        sender.draggingDestinationWindow?.className == statusBarWindowClass
    }

    func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let urls = Self.fileURLs(sender)
        if Self.isIcon(sender) { onIconDrag(.entered(isEligible: DropZone.isEligible(fileURLs: urls))) }
        return urls.isEmpty ? [] : .generic
    }

    func draggingExited(_ sender: (any NSDraggingInfo)?) {
        guard let sender, Self.isIcon(sender) else { return }
        onIconDrag(.exited)
    }

    func draggingEnded(_ sender: any NSDraggingInfo) {
        guard Self.isIcon(sender) else { return }
        onIconDrag(.ended)
    }

    func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let urls = Self.fileURLs(sender)
        guard !urls.isEmpty else { return false }
        onDrop(urls)
        return true
    }
}
