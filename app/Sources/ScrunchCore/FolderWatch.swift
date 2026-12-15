import Foundation
import ScrunchServiceProtocol

/// What the **Watched folders** run (#108), decided from each folder's listing: a new PNG, JPEG,
/// HEIC, WebP, AVIF, TIFF, GIF or PDF (#134) file, WAV, AIFF or FLAC sound (#139), or MOV (#124),
/// at a folder's top level runs once it has settled, its size and modification date unchanged for
/// a while (`SettlingFile`). No file system and no clock of its own: the adapter calls
/// `folderChanged` when the folder's entries change, and `check` at the `next` instant a step
/// returns, so idle costs nothing (ADR-0002) beyond one check a minute while a given-up file stays.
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

    /// How long a MOV's size and modification date must stay the same before it runs, where an
    /// image waits `SettlingFile.settleTime`. A screen recorder writes in place and can stop
    /// writing for a second or more mid-recording; a MOV run then would be cut short.
    public static var movSettleTime: Duration { .seconds(5) }

    private struct Folder {
        /// Names that do not run: there when watching started, or already run.
        var known: Set<String>
        var pending: [String: SettlingFile<Instant>] = [:]
    }

    private let list: (URL) -> [Entry]?
    private let isScrunchsOwn: (URL) -> Bool
    private let signature: (URL) -> ImageType?
    private var folders: [URL: Folder] = [:]
    public private(set) var isPaused = false
    /// Folders that could not be listed or opened, or went away. Each was reported once, in a
    /// step's `gone`, and is not tried again until the user changes the list (`unwatch`,
    /// `retryFailed`), so nothing loops.
    public private(set) var unwatchable: Set<URL> = []

    /// - Parameters:
    ///   - list: the entries at a folder's top level; nil when the folder is gone.
    ///   - isScrunchsOwn: whether Scrunch wrote a file or Restore put it back
    ///     (`FolderWatcher.isScrunchsOwn`).
    ///   - signature: what a settled file's first bytes say it is (`ImageType(signatureOf:)`),
    ///     asked only of a ".mov" file (`FolderWatcher.signature`); nil while they cannot be read
    ///     or say nothing Scrunch knows.
    public init(
        list: @escaping (URL) -> [Entry]?, isScrunchsOwn: @escaping (URL) -> Bool,
        signature: @escaping (URL) -> ImageType?
    ) {
        self.list = list
        self.isScrunchsOwn = isScrunchsOwn
        self.signature = signature
    }

    /// Starts watching `folder`. What is in it now is left alone. A folder that is not there is
    /// gone at once; one that is `unwatchable` is left as it is.
    @discardableResult
    public func watch(_ folder: URL) -> Step {
        var step = Step()
        if !unwatchable.contains(folder) { start(folder, into: &step) }
        return finish(step)
    }

    /// The adapter cannot watch `folder` (it cannot be opened): gone, once, and not tried again.
    public func cannotWatch(_ folder: URL) -> Step {
        var step = Step()
        fail(folder, into: &step)
        return finish(step)
    }

    /// Stops watching `folder`, removed from the list by the user. Added again, it is tried again.
    public func unwatch(_ folder: URL) {
        folders[folder] = nil
        unwatchable.remove(folder)
    }

    /// The user changed the list: every `unwatchable` folder is tried again at its next `watch`.
    public func retryFailed() {
        unwatchable.removeAll()
    }

    /// Paused automatic mode: nothing runs, and a file waiting to settle never will.
    public func pause() {
        isPaused = true
    }

    /// Automatic mode is on again. Like a new watch: what came while paused is left alone.
    @discardableResult
    public func resume() -> Step {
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
        guard let entries = list(folder) else { return fail(folder, into: &step) }
        folders[folder] = Folder(known: Set(entries.map(\.name)))
    }

    private func fail(_ folder: URL, into step: inout Step) {
        folders[folder] = nil
        if unwatchable.insert(folder).inserted { step.gone.append(folder) }
    }

    /// Lists `folder` again: notes new files and changes, and adds the files that settled.
    private func look(at folder: URL, now: Instant, into step: inout Step) {
        guard !isPaused, var state = folders[folder] else { return }
        guard let entries = list(folder) else { return fail(folder, into: &step) }
        let names = Set(entries.map(\.name))
        // A name that went away runs again when it comes back, as a new file.
        state.known.formIntersection(names)
        state.pending = state.pending.filter { names.contains($0.key) }
        for entry in entries where Self.isWatchable(entry) && !state.known.contains(entry.name) {
            guard var pending = state.pending[entry.name] else {
                let settleTime = Self.isMOVName(entry.name) ? Self.movSettleTime : SettlingFile<Instant>.settleTime
                state.pending[entry.name] = SettlingFile(
                    size: entry.size, modified: entry.modified, at: now, settleTime: settleTime
                )
                continue
            }
            guard pending.isComplete(size: entry.size, modified: entry.modified, at: now) else {
                state.pending[entry.name] = pending
                continue
            }
            let file = folder.appending(path: entry.name, directoryHint: .notDirectory)
            switch runs(file) {
            case nil:
                pending.notReady(at: now)
                state.pending[entry.name] = pending
            case let runs?:
                state.pending[entry.name] = nil
                state.known.insert(entry.name)
                if runs { step.run.append(file) }
            }
        }
        folders[folder] = state
    }

    /// Whether a complete `file` runs; nil while its first bytes cannot say yet. Scrunch's own
    /// file is skipped with no capsule, whatever "Skip files Scrunch already shrank" says, so a
    /// watched folder never runs its own writes again. A ".mov" runs only when its first bytes
    /// say MOV; while they cannot be read or say nothing Scrunch knows, it waits.
    private func runs(_ file: URL) -> Bool? {
        if isScrunchsOwn(file) { return false }
        guard Self.isMOVName(file.lastPathComponent) else { return true }
        return signature(file).map { $0 == .mov }
    }

    private func finish(_ step: Step) -> Step {
        var step = step
        step.next = nextCheck()
        return step
    }

    private static func order(_ a: URL, _ b: URL) -> Bool { a.path < b.path }

    /// A PNG, JPEG, HEIC (#161), WebP (#162), AVIF (#163), TIFF (#164), GIF (#131) or PDF (#134)
    /// file, a WAV, AIFF or FLAC sound (#139), or a MOV (#124), at the top level, by its name, not
    /// hidden. The MP3 or M4A a sound becomes is not one, so it is not shrunk again. A file still
    /// being written under a temporary name (a screenshot before its rename, a download) does not
    /// count. Other videos, such as MP4, do not either: a MOV runs only when its first bytes say
    /// MOV too.
    private static func isWatchable(_ entry: Entry) -> Bool {
        guard entry.isFile, !entry.name.hasPrefix(".") else { return false }
        return isMOVName(entry.name) || ["png", "jpg", "jpeg", "heic", "heif", "webp", "avif", "tiff", "tif", "gif", "pdf", "wav", "aiff", "aif", "aifc", "flac"].contains((entry.name as NSString).pathExtension.lowercased())
    }

    private static func isMOVName(_ name: String) -> Bool {
        (name as NSString).pathExtension.lowercased() == "mov"
    }

    private func nextCheck() -> Instant? {
        guard !isPaused else { return nil }
        return folders.values.flatMap(\.pending.values).map(\.next).min()
    }
}
