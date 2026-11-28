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

    public func readImage() -> ClipboardImage? {
        let changeCount = pasteboard.changeCount
        guard let (_, item, type) = imageItem(), let data = item.data(forType: .init(type.rawValue)) else {
            return nil
        }
        return ClipboardImage(data: data, type: type, changeCount: changeCount)
    }

    public func replaceImage(_ data: Data, type: ImageType, ifChangeCountIs changeCount: Int) -> Bool {
        guard pasteboard.changeCount == changeCount, let items = pasteboard.pasteboardItems else {
            return false
        }
        let imageIndex = imageItem()?.index
        let copies = items.enumerated().map { index, item in
            let copy = NSPasteboardItem()
            let isTarget = index == imageIndex
            for itemType in item.types where !(isTarget && Self.isImageOrMarker(itemType)) {
                if let value = item.data(forType: itemType) { copy.setData(value, forType: itemType) }
            }
            if isTarget {
                copy.setData(data, forType: .init(type.rawValue))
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

    /// The first item with a PNG or a JPEG, and which one it has (PNG when it has both).
    private func imageItem() -> (index: Int, item: NSPasteboardItem, type: ImageType)? {
        guard let items = pasteboard.pasteboardItems else { return nil }
        for (index, item) in items.enumerated() {
            let types = Set(item.types.map(\.rawValue))
            if types.contains(ImageType.png.rawValue) { return (index, item, .png) }
            if types.contains(ImageType.jpeg.rawValue) { return (index, item, .jpeg) }
        }
        return nil
    }

    private static func isImageOrMarker(_ type: NSPasteboard.PasteboardType) -> Bool {
        type.rawValue == ClipboardPolicy.markerType || ClipboardPolicy.isImage(type.rawValue)
    }
}
