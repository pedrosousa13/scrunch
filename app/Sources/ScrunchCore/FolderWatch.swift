import Foundation

/// What the **Watched folders** run (#108), decided from each folder's listing: a new PNG or JPEG
/// file at a folder's top level runs once it has settled, its size and modification date
/// unchanged for `settleTime`. No file system and no clock of its own: the adapter calls
/// `folderChanged` when the folder's entries change, and `check` at the `next` instant a step
/// returns, so idle costs nothing (ADR-0002).
public final class FolderWatch<Instant: InstantProtocol> where Instant.Duration == Duration {
    /// One entry of a folder's listing.
    public struct Entry: Equatable, Sendable {
        public var name: String
        /// A regular file: not a folder, a link or a package.
        public var isFile: Bool
        public var size: Int64
        public var modified: Date

        public init(name: String, isFile: Bool, size: Int64, modified: Date) {
            self.name = name
            self.isFile = isFile
            self.size = size
            self.modified = modified
        }
    }

    /// What to do now: the files to run, the watched folders that are gone and stopped, and when
    /// to call `check` next; nil when no file is waiting to settle.
    public struct Step: Equatable {
        public var run: [URL] = []
        public var gone: [URL] = []
        public var next: Instant?
    }

    /// How long a new file's size and modification date must stay the same before it runs.
    public static var settleTime: Duration { .seconds(1) }

    /// A new file waiting to settle: how it looked, and when that last changed.
    private struct Pending {
        var size: Int64
        var modified: Date
        var since: Instant
    }

    private struct Folder {
        /// Names that do not run: there when watching started, or already run.
        var known: Set<String>
        var pending: [String: Pending] = [:]
    }

    private let list: (URL) -> [Entry]?
    private let isMarked: (URL) -> Bool
    private var folders: [URL: Folder] = [:]
    public private(set) var isPaused = false

    /// - Parameters:
    ///   - list: the entries at a folder's top level; nil when the folder is gone.
    ///   - isMarked: whether a file has Scrunch's **Shrunk mark** (`ShrunkMark.isMarked`).
    public init(list: @escaping (URL) -> [Entry]?, isMarked: @escaping (URL) -> Bool) {
        self.list = list
        self.isMarked = isMarked
    }

    /// Starts watching `folder`. What is in it now is left alone. A folder that is not there is
    /// gone at once.
    @discardableResult
    public func watch(_ folder: URL, at now: Instant) -> Step {
        var step = Step()
        start(folder, into: &step)
        return finish(step)
    }

    /// Stops watching `folder`, removed from the list by the user.
    public func unwatch(_ folder: URL) {
        folders[folder] = nil
    }

    /// Paused automatic mode: nothing runs, and a file waiting to settle never will.
    public func pause() {
        isPaused = true
    }

    /// Automatic mode is on again. Like a new watch: what came while paused is left alone.
    @discardableResult
    public func resume(at now: Instant) -> Step {
        isPaused = false
        var step = Step()
        for folder in folders.keys.sorted(by: Self.order) { start(folder, into: &step) }
        return finish(step)
    }

    /// The entries of `folder` changed.
    public func folderChanged(_ folder: URL, at now: Instant) -> Step {
        var step = Step()
        look(at: folder, now: now, into: &step)
        return finish(step)
    }

    /// The `next` instant of an earlier step came.
    public func check(at now: Instant) -> Step {
        var step = Step()
        for folder in folders.keys.sorted(by: Self.order) where !(folders[folder]?.pending.isEmpty ?? true) {
            look(at: folder, now: now, into: &step)
        }
        return finish(step)
    }

    private func start(_ folder: URL, into step: inout Step) {
        guard let entries = list(folder) else {
            folders[folder] = nil
            step.gone.append(folder)
            return
        }
        folders[folder] = Folder(known: Set(entries.map(\.name)))
    }

    /// Lists `folder` again: notes new files and changes, and adds the files that settled.
    private func look(at folder: URL, now: Instant, into step: inout Step) {
        guard !isPaused, var state = folders[folder] else { return }
        guard let entries = list(folder) else {
            folders[folder] = nil
            step.gone.append(folder)
            return
        }
        let names = Set(entries.map(\.name))
        // A name that went away runs again when it comes back, as a new file.
        state.known.formIntersection(names)
        state.pending = state.pending.filter { names.contains($0.key) }
        for entry in entries where Self.isImage(entry) && !state.known.contains(entry.name) {
            guard let pending = state.pending[entry.name] else {
                state.pending[entry.name] = Pending(size: entry.size, modified: entry.modified, since: now)
                continue
            }
            if pending.size != entry.size || pending.modified != entry.modified {
                state.pending[entry.name] = Pending(size: entry.size, modified: entry.modified, since: now)
            } else if pending.since.advanced(by: Self.settleTime) <= now {
                state.pending[entry.name] = nil
                state.known.insert(entry.name)
                let file = folder.appending(path: entry.name, directoryHint: .notDirectory)
                // Scrunch wrote it: skipped with no capsule, whatever "Skip files Scrunch already
                // shrank" says, so a watched folder never runs its own writes again.
                if !isMarked(file) { step.run.append(file) }
            }
        }
        folders[folder] = state
    }

    private func finish(_ step: Step) -> Step {
        var step = step
        step.next = nextCheck()
        return step
    }

    private static func order(_ a: URL, _ b: URL) -> Bool { a.path < b.path }

    /// A PNG or JPEG file at the top level, by its name, not hidden. A file still being written
    /// under a temporary name (a screenshot before its rename, a download) does not count.
    private static func isImage(_ entry: Entry) -> Bool {
        guard entry.isFile, !entry.name.hasPrefix(".") else { return false }
        return ["png", "jpg", "jpeg"].contains((entry.name as NSString).pathExtension.lowercased())
    }

    private func nextCheck() -> Instant? {
        guard !isPaused else { return nil }
        return folders.values.flatMap(\.pending.values).map { $0.since.advanced(by: Self.settleTime) }.min()
    }
}
