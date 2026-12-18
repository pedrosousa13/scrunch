import AppKit
import Synchronization

/// `Pasteboard` backed by an `NSPasteboard` (the general pasteboard by default).
/// Reads and writes run on a serial queue of their own, never on the main thread: reading an
/// item can wait on the source app's lazy data provider.
public actor SystemPasteboard: Pasteboard {
    /// This actor's executor. A poll timer ticks here, so it reads the change count without
    /// waking another thread (`changeCountOnQueue()`). Run nothing slow on it.
    public nonisolated let queue = DispatchSerialQueue(label: "me.pedrosousa.scrunch.pasteboard", qos: .userInitiated)
    private nonisolated(unsafe) let pasteboard: NSPasteboard
    /// The promises Scrunch last wrote, while they are still on the clipboard. Behind a lock,
    /// so `resolvePromises()` can run on the main thread as the app quits.
    private let lastWrite = Mutex<LastWrite?>(nil)

    #if DEBUG
    private var afterClearing: @Sendable () -> Void = {}

    /// Runs `body` right after a write clears the pasteboard, before it writes the items.
    public func afterClearingForTesting(_ body: @escaping @Sendable () -> Void) {
        afterClearing = body
    }
    #endif

    private struct LastWrite {
        let promise: PromisedFormats
        /// The change count right after the write.
        let changeCount: Int
    }

    public init(name: NSPasteboard.Name = .general) {
        pasteboard = NSPasteboard(name: name)
    }

    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    /// Cheap enough to poll. Read on this actor's queue, like every other use of the pasteboard,
    /// so a poll during a write waits for that write instead of reading from a second thread.
    public var changeCount: Int { pasteboard.changeCount }

    /// `changeCount`, for code already running on `queue`, such as a tick of a timer on it.
    /// Traps on any other thread.
    public nonisolated func changeCountOnQueue() -> Int {
        assumeIsolated { $0.pasteboard.changeCount }
    }

    /// Whether the pasteboard holds at least one file URL. Checks the types only: reads no item,
    /// so it runs no data provider. For the drag pasteboard during a drag (#104).
    public func hasFileURLs() -> Bool {
        pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    /// Whether macOS asks, allows or denies reading this pasteboard. Reading it never alerts.
    /// Read on this actor's queue, like `changeCount`.
    public var accessBehavior: NSPasteboard.AccessBehavior { pasteboard.accessBehavior }

    public func itemTypes() -> (types: [[String]], changeCount: Int) {
        let changeCount = pasteboard.changeCount
        let types = (pasteboard.pasteboardItems ?? []).map { $0.types.map(\.rawValue) }
        return (types, changeCount)
    }

    /// A paste rule's warm-up (#21): `target` has just become frontmost. While Scrunch's promise
    /// is on the clipboard, starts the conversion `target`'s paste rule asks for; otherwise does
    /// nothing. `target` is used only in memory.
    public func warmPromise(for target: String?) {
        currentWrite()?.promise.warm(for: target)
    }

    /// On a clipboard Scrunch wrote with promises, the original copy from memory: reading the
    /// pasteboard would wait on Scrunch's own promise.
    public func readImage() -> ClipboardImage? {
        let changeCount = pasteboard.changeCount
        if let current = currentWrite(), let original = current.promise.original {
            return ClipboardImage(data: original, type: current.promise.copied, changeCount: changeCount)
        }
        guard let (_, item, type) = imageItem(), let data = item.data(forType: .init(type.rawValue)) else {
            return nil
        }
        return ClipboardImage(data: data, type: type, changeCount: changeCount)
    }

    public func replaceImage(
        _ data: Data, type: ImageType, promising promise: PromisedFormats?, ifChangeCountIs changeCount: Int
    ) -> Int? {
        guard pasteboard.changeCount == changeCount, let items = pasteboard.pasteboardItems else {
            return nil
        }
        let imageIndex = imageItem()?.index
        let copies = items.enumerated().map { index, item in
            let copy = NSPasteboardItem()
            let isTarget = index == imageIndex
            for itemType in item.types where !(isTarget && Self.isImageOrMarker(itemType)) {
                if let value = item.data(forType: itemType) { copy.setData(value, forType: itemType) }
            }
            if isTarget {
                // Every image type is promised, the copied type too, so its data lives only in
                // this process until an app pastes. A crash or a force-quit before the first
                // paste loses the image types; a normal quit resolves them (`resolvePromises`).
                // A clipboard manager that reads every type right after this write locks in the
                // formats for the app that is frontmost then: AppKit keeps the first bytes it
                // gets. Each type that is not ready can block the reader up to
                // `PasteContext.defaultWaitBudget`; warming starts before this write.
                if let promise {
                    copy.setDataProvider(promise, forTypes: promise.promisedTypes.map { .init($0.rawValue) })
                } else {
                    copy.setData(data, forType: .init(type.rawValue))
                }
                copy.setData(Data(), forType: .init(ClipboardPolicy.markerType))
            }
            return copy
        }
        // Reading the items can run the source app's lazy data providers; check again.
        guard pasteboard.changeCount == changeCount, !Task.isCancelled else { return nil }
        let written = pasteboard.clearContents()
        #if DEBUG
        afterClearing()
        #endif
        pasteboard.writeObjects(copies)
        // Kept while on the clipboard, so the promises outlive this call. The change count is
        // the one `clearContents()` returned (`writeObjects` does not change it), so a copy made
        // by another app in between is never taken for this write.
        lastWrite.withLock { $0 = promise.map { LastWrite(promise: $0, changeCount: written) } }
        return written
    }

    public func readContents() -> PasteboardContents? {
        let changeCount = pasteboard.changeCount
        // Reading Scrunch's own promises here would wait on this actor.
        guard currentWrite() == nil, let items = pasteboard.pasteboardItems else { return nil }
        var contents: [[PasteboardEntry]] = []
        for item in items {
            var entries: [PasteboardEntry] = []
            for type in item.types {
                // A type with no data means the original cannot be put back as it was.
                guard let data = item.data(forType: type) else { return nil }
                entries.append(PasteboardEntry(type: type.rawValue, data: data))
            }
            contents.append(entries)
        }
        // Reading the items can run the source app's lazy data providers; check again.
        guard pasteboard.changeCount == changeCount else { return nil }
        return PasteboardContents(items: contents, changeCount: changeCount)
    }

    public func writeContents(_ items: [[PasteboardEntry]], ifChangeCountIs changeCount: Int) -> Int? {
        guard pasteboard.changeCount == changeCount, !Task.isCancelled else { return nil }
        let copies = items.map { entries in
            let copy = NSPasteboardItem()
            for entry in entries { copy.setData(entry.data, forType: .init(entry.type)) }
            copy.setData(Data(), forType: .init(ClipboardPolicy.markerType))
            return copy
        }
        let written = pasteboard.clearContents()
        pasteboard.writeObjects(copies)
        lastWrite.withLock { $0 = nil }
        return written
    }

    /// Reading the URLs as `NSURL` objects, not as raw data, is what lets the sandboxed app
    /// read the copied files.
    public func fileURLs() -> (urls: [URL], changeCount: Int) {
        let changeCount = pasteboard.changeCount
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        // Reading the items can run the source app's lazy data providers; check again.
        guard pasteboard.changeCount == changeCount else { return ([], pasteboard.changeCount) }
        return (urls ?? [], changeCount)
    }

    public func writeFiles(_ copies: [Int: ShrunkFile], ifChangeCountIs changeCount: Int) -> Int? {
        guard pasteboard.changeCount == changeCount, let items = pasteboard.pasteboardItems else { return nil }
        let rewritten = items.enumerated().map { index, item in
            let copy = NSPasteboardItem()
            if let file = copies[index] {
                copy.setString(file.url.absoluteString, forType: .fileURL)
                if !file.type.isVideo { copy.setData(file.image, forType: .init(file.type.rawValue)) }
                copy.setData(Data(), forType: .init(ClipboardPolicy.markerType))
            } else {
                for type in item.types {
                    if let value = item.data(forType: type) { copy.setData(value, forType: type) }
                }
            }
            return copy
        }
        // Reading the items can run the source app's lazy data providers; check again.
        guard pasteboard.changeCount == changeCount, !Task.isCancelled else { return nil }
        let written = pasteboard.clearContents()
        pasteboard.writeObjects(rewritten)
        lastWrite.withLock { $0 = nil }
        return written
    }

    /// For quitting: puts every type Scrunch promised on the clipboard, with what is ready and
    /// without waiting (the optimized bytes for the copied type at worst), so nothing is lost
    /// when the app exits. Reading a promised type in this process makes AppKit ask the
    /// provider now and keep its answer.
    ///
    /// Called on the main thread, but it touches the pasteboard only on this actor's queue.
    /// `NSPasteboard` is not documented as thread-safe: Apple's guidance for such objects is one
    /// thread at a time, and a run of the optimizer can be writing on the queue as the app
    /// quits. So this waits for whatever runs on the queue, then resolves what was promised.
    /// That wait is usually short, but not always: `readImage` and `replaceImage` read the
    /// source app's items, and an app that makes its data lazily can keep the queue waiting for
    /// as long as it takes to answer, so quitting waits too. That is acceptable: a slow quit
    /// only happens when another app is slow, and it is better than using the pasteboard from
    /// two threads at once or exiting with the image types still promised. It cannot deadlock:
    /// nothing that runs on the queue waits for the main thread. A promised type read on the
    /// queue waits only on conversions in detached tasks, and Scrunch never reads its own
    /// promises there (`readImage` and `readContents` check `currentWrite()`).
    public nonisolated func resolvePromises() {
        dispatchPrecondition(condition: .notOnQueue(queue))
        queue.sync {
            guard let current = currentWrite() else { return }
            current.promise.resolveWithWhatIsReady()
            for item in pasteboard.pasteboardItems ?? [] where item.types.contains(.init(ClipboardPolicy.markerType)) {
                for type in current.promise.promisedTypes {
                    _ = item.data(forType: .init(type.rawValue))
                }
            }
        }
    }

    /// The last write, while the clipboard still holds it; forgotten once it moves on. Runs only
    /// on this actor's queue: from the actor, or inside `resolvePromises()`'s `queue.sync`.
    private nonisolated func currentWrite() -> LastWrite? {
        dispatchPrecondition(condition: .onQueue(queue))
        let changeCount = pasteboard.changeCount
        return lastWrite.withLock { last in
            if let current = last, current.changeCount != changeCount { last = nil }
            return last
        }
    }

    /// The first item with a PNG, a JPEG, a HEIC or an AVIF (#114), and which one it has: the
    /// first in `ClipboardPolicy.imageTypes` when it has several.
    private func imageItem() -> (index: Int, item: NSPasteboardItem, type: ImageType)? {
        guard let items = pasteboard.pasteboardItems else { return nil }
        for (index, item) in items.enumerated() {
            let types = Set(item.types.map(\.rawValue))
            if let type = ClipboardPolicy.imageTypes.first(where: { types.contains($0.rawValue) }) {
                return (index, item, type)
            }
        }
        return nil
    }

    private static func isImageOrMarker(_ type: NSPasteboard.PasteboardType) -> Bool {
        type.rawValue == ClipboardPolicy.markerType || ClipboardPolicy.isImage(type.rawValue)
    }
}
