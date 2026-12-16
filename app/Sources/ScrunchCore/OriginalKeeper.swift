import Foundation
import Synchronization

/// Makes the promised formats for a downscale (#116) of the run's image, in its type: its bytes
/// are both the copy the formats convert from and that type's data. The type is the run's own,
/// or the one Convert chose (#122).
typealias DownscalePromise = @Sendable (Data, ImageType) -> PromisedFormats?

/// Restore Original: keeps, in memory only, the original clipboard of the last run that shrank
/// it (every item, with every type and its bytes), until the next copy. Never written to disk (History is #24).
public final class OriginalKeeper: Sendable {
    private let pasteboard: any Pasteboard
    private let kept = Mutex<Kept?>(nil)
    private let video = Mutex<VideoSource?>(nil)

    private struct Kept {
        let items: [[PasteboardEntry]]
        /// The change count right after Scrunch's last write of the shrunk image.
        var changeCount: Int
        /// The image the run shrank, for the capsule's minus button (#116); nil for copied files.
        let source: DownscaleSource?
        /// The formats a downscale of `source` is promised in on the clipboard, as the run's own
        /// result was: nil when the run promised none.
        let promise: DownscalePromise?
    }

    public init(pasteboard: any Pasteboard) {
        self.pasteboard = pasteboard
    }

    /// Whether the clipboard still holds what Scrunch wrote, so the original can go back.
    public var canRestore: Bool {
        get async { await current() != nil }
    }

    /// Whether an original is still kept: false once the clipboard moved past Scrunch's write,
    /// which drops it. Unlike `canRestore`, a change count read before Scrunch's last write
    /// answers true, so a slow read never hides Restore for an original kept since.
    public var holdsOriginal: Bool {
        get async {
            let changeCount = await pasteboard.changeCount
            return kept.withLock { kept in
                Self.drop(&kept, ifMovedPast: changeCount)
                return kept != nil
            }
        }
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

    /// The optimizer wrote a shrunk image over `items`; the clipboard's change count is now
    /// `changeCount`. `source` is the image it shrank, when the minus button can downscale it,
    /// and `promise` makes the formats its downscale is promised in.
    func keep(
        _ items: [[PasteboardEntry]], wroteAt changeCount: Int, source: DownscaleSource? = nil, promise: DownscalePromise? = nil
    ) {
        kept.withLock { $0 = Kept(items: items, changeCount: changeCount, source: source, promise: promise) }
    }

    /// The image the last run shrank on the clipboard, for the capsule's minus button (#116): nil
    /// when no original is kept, or the run shrank copied files. Read right after the run; a
    /// later copy makes `replaceShrunk` refuse.
    public var downscaleSource: DownscaleSource? {
        kept.withLock { $0?.source }
    }

    /// The last run's one copied video, for the capsule's Remove audio (#127), minus button and
    /// Crop (#129): nil when the last run had none. The optimizer sets it at each run; a new
    /// copy since makes them write nothing.
    public var videoSource: VideoSource? {
        video.withLock { $0 }
    }

    func offerVideo(_ source: VideoSource?) {
        video.withLock { $0 = source }
    }

    /// Writes `image`, a downscale of `downscaleSource`, over Scrunch's last write (#116), promised
    /// in the paste target formats as the run's result was, each made from `image`, and keeps the
    /// original for Restore. `type` is the image's type when Convert (#122) changed it; nil for
    /// the run's own. False, and nothing written, after a new copy.
    func replaceShrunk(with image: Data, type: ImageType? = nil) async -> Bool {
        guard let own = await current(), let source = own.source else { return false }
        let type = type ?? source.type
        let promise = own.promise?(image, type)
        promise?.prepare()
        guard let written = await pasteboard.replaceImage(image, type: type, promising: promise, ifChangeCountIs: own.changeCount)
        else {
            promise?.finish()
            return false
        }
        kept.withLock { kept in
            if kept?.changeCount == own.changeCount { kept?.changeCount = written }
        }
        return true
    }

    /// The kept original while the clipboard holds Scrunch's write; forgotten after a new copy.
    private func current() async -> Kept? {
        kept(at: await pasteboard.changeCount)
    }

    /// The kept original when the clipboard is at `changeCount`. Drops it, and frees its memory,
    /// once the count moved past Scrunch's write. A count from before that write was read before
    /// `keep` ran, so it finds nothing but drops nothing: the change count only goes up.
    private func kept(at changeCount: Int) -> Kept? {
        kept.withLock { kept in
            Self.drop(&kept, ifMovedPast: changeCount)
            return kept?.changeCount == changeCount ? kept : nil
        }
    }

    private static func drop(_ kept: inout Kept?, ifMovedPast changeCount: Int) {
        if let current = kept, changeCount > current.changeCount { kept = nil }
    }
}
