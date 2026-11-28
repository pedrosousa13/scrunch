import AppKit

/// `Pasteboard` backed by an `NSPasteboard` (the general pasteboard by default).
/// Reads and writes run on a serial queue of their own, never on the main thread: reading an
/// item can wait on the source app's lazy data provider.
public actor SystemPasteboard: Pasteboard {
    private let queue = DispatchSerialQueue(label: "me.pedrosousa.scrunch.pasteboard", qos: .userInitiated)
    private nonisolated(unsafe) let pasteboard: NSPasteboard

    public init(name: NSPasteboard.Name = .general) {
        pasteboard = NSPasteboard(name: name)
    }

    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    /// Cheap enough to poll from any thread.
    public nonisolated var changeCount: Int { pasteboard.changeCount }

    public func itemTypes() -> (types: [[String]], changeCount: Int) {
        let changeCount = pasteboard.changeCount
        let types = (pasteboard.pasteboardItems ?? []).map { $0.types.map(\.rawValue) }
        return (types, changeCount)
    }

    public func readPNG() -> (png: Data, changeCount: Int)? {
        let changeCount = pasteboard.changeCount
        guard let png = pngItem()?.item.data(forType: .png) else { return nil }
        return (png, changeCount)
    }

    public func replacePNG(_ data: Data, ifChangeCountIs changeCount: Int) -> Bool {
        guard pasteboard.changeCount == changeCount, let items = pasteboard.pasteboardItems else {
            return false
        }
        let pngIndex = pngItem()?.index
        let copies = items.enumerated().map { index, item in
            let copy = NSPasteboardItem()
            let isTarget = index == pngIndex
            for type in item.types where !(isTarget && Self.isImageOrMarker(type)) {
                if let value = item.data(forType: type) { copy.setData(value, forType: type) }
            }
            if isTarget {
                copy.setData(data, forType: .png)
                copy.setData(Data(), forType: .init(ClipboardPolicy.markerType))
            }
            return copy
        }
        // Reading the items can run the source app's lazy data providers; check again.
        guard pasteboard.changeCount == changeCount, !Task.isCancelled else { return false }
        pasteboard.clearContents()
        pasteboard.writeObjects(copies)
        return true
    }

    private func pngItem() -> (index: Int, item: NSPasteboardItem)? {
        guard let items = pasteboard.pasteboardItems,
              let index = items.firstIndex(where: { $0.types.contains(.png) })
        else { return nil }
        return (index, items[index])
    }

    private static func isImageOrMarker(_ type: NSPasteboard.PasteboardType) -> Bool {
        type.rawValue == ClipboardPolicy.markerType || ClipboardPolicy.isImage(type.rawValue)
    }
}
