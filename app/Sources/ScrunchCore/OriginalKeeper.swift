import Foundation
import Synchronization

/// Restore Original: keeps, in memory only, the original clipboard of the last run that shrank
/// it (every item, with every type and its bytes), until the next copy. Never written to disk (History is #24).
public final class OriginalKeeper: Sendable {
    private let pasteboard: any Pasteboard
    private let kept = Mutex<Kept?>(nil)

    private struct Kept {
        let items: [[PasteboardEntry]]
        /// The change count right after Scrunch's last write of the shrunk image.
        let changeCount: Int
    }

    public init(pasteboard: any Pasteboard) {
        self.pasteboard = pasteboard
    }

    /// Whether the clipboard still holds what Scrunch wrote, so the original can go back.
    public var canRestore: Bool {
        get async { await current() != nil }
    }

    /// Puts the original clipboard back exactly as copied: every item, every type, the same
    /// bytes. The one deliberate difference is Scrunch's marker type, added so automatic mode
    /// does not optimize the restored clipboard again. Returns false, and writes nothing, after
    /// a new copy.
    public func restore() async -> Bool {
        guard let original = await current() else { return false }
        kept.withLock { $0 = nil }
        return await pasteboard.writeContents(original.items, ifChangeCountIs: original.changeCount) != nil
    }

    /// What to keep before the optimizer writes over the clipboard it saw at `changeCount`: the
    /// kept original when that clipboard is Scrunch's own last write, or else every item on it now.
    /// Nil when the clipboard changed since.
    func original(before changeCount: Int) async -> [[PasteboardEntry]]? {
        if let own = kept.withLock({ $0 }), own.changeCount == changeCount { return own.items }
        guard let contents = await pasteboard.readContents(), contents.changeCount == changeCount else { return nil }
        return contents.items
    }

    /// The optimizer wrote a shrunk image over `items`; the clipboard's change count is now `changeCount`.
    func keep(_ items: [[PasteboardEntry]], wroteAt changeCount: Int) {
        kept.withLock { $0 = Kept(items: items, changeCount: changeCount) }
    }

    /// Cheap enough to poll: whether an original is still kept with the clipboard at
    /// `changeCount`. Drops it, and frees its memory, as soon as the count moves past Scrunch's write.
    public func keepsOriginal(atChangeCount changeCount: Int) -> Bool {
        kept(at: changeCount) != nil
    }

    /// The kept original while the clipboard holds Scrunch's write; forgotten after a new copy.
    private func current() async -> Kept? {
        kept(at: await pasteboard.changeCount)
    }

    private func kept(at changeCount: Int) -> Kept? {
        kept.withLock { kept in
            if let current = kept, current.changeCount != changeCount { kept = nil }
            return kept
        }
    }
}
