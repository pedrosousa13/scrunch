import AppKit

/// Makes the menu bar icon accept file drags (#103). Thin glue: it reads the dropped file URLs
/// and hands them to `onDrop`, which returns at once; `DroppedFileShrinker` does the rest.
/// MenuBarExtra gives no status item, so the icon's windows are found by class, one per
/// display's menu bar (#97), and each gets this as its delegate, which NSWindow sends the
/// dragging messages to.
@MainActor
final class StatusItemDrop: NSObject, NSWindowDelegate, NSDraggingDestination {
    private let onDrop: @MainActor ([URL]) -> Void

    init(onDrop: @escaping @MainActor ([URL]) -> Void) {
        self.onDrop = onDrop
    }

    /// Registers every menu bar icon window not yet registered. A window with a delegate of its
    /// own is left alone.
    func attach() {
        for window in NSApp.windows where window.className == "NSStatusBarWindow" {
            guard window.delegate == nil || window.delegate === self else { continue }
            window.delegate = self
            window.registerForDraggedTypes([.fileURL])
        }
    }

    private static func fileURLs(_ sender: any NSDraggingInfo) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        return sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
    }

    func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        Self.fileURLs(sender).isEmpty ? [] : .generic
    }

    func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let urls = Self.fileURLs(sender)
        guard !urls.isEmpty else { return false }
        onDrop(urls)
        return true
    }
}
