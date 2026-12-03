import Foundation
import Synchronization
import UniformTypeIdentifiers

/// The shrunk copies of copied image files (#65), on disk while the clipboard refers to them.
/// Each copy has a folder of its own, so it keeps the original file name. The folders are
/// created with mode 0700, and nothing is written outside `directory`.
///
/// A copy is deleted once the clipboard changes to something that does not refer to it, and
/// every copy is deleted at launch. Copies are not deleted by age: a copy still on the clipboard
/// stays.
public final class ShrunkCopyStore: Sendable {
    public let directory: URL
    private let state = Mutex(State())

    private struct State {
        /// Folders saved but not yet on the clipboard: never deleted by `prune`.
        var pending: Set<String> = []
        /// The copy on the clipboard, and the change count right after its write.
        var current: (folder: String, changeCount: Int)?
    }

    public enum Failure: Error, Equatable {
        /// `directory` is not a plain folder: a symbolic link or a file.
        case notADirectory
        case couldNotWrite(Int32)
    }

    /// In the app's caches folder, which the sandbox keeps inside its container.
    public static var defaultDirectory: URL {
        URL.cachesDirectory.appending(path: "Shrunk Copies", directoryHint: .isDirectory)
    }

    public init(directory: URL) {
        self.directory = directory
    }

    /// Writes `data` as a new copy named `name`, in a new folder. A name that holds a path
    /// separator or is `.` or `..` cannot leave that folder. The copy is kept until `commit` or
    /// `discard`.
    public func save(_ data: Data, named name: String) throws(Failure) -> URL {
        try prepareDirectory()
        let folder = UUID().uuidString
        let folderURL = directory.appending(path: folder, directoryHint: .isDirectory)
        // Pending before the folder exists, so a `prune` that lists it always sees it pending.
        state.withLock { _ = $0.pending.insert(folder) }
        // mkdir does not follow a symbolic link and fails when anything is there.
        guard mkdir(folderURL.path(percentEncoded: false), 0o700) == 0 else {
            let error = errno
            discard(folder: folder)
            throw .couldNotWrite(error)
        }
        let file = folderURL.appending(path: Self.fileName(name), directoryHint: .notDirectory)
        guard file.deletingLastPathComponent().standardizedFileURL.pathComponents == folderURL.standardizedFileURL.pathComponents else {
            discard(folder: folder)
            throw .couldNotWrite(EINVAL)
        }
        do {
            // Fails when anything is at that path, a symbolic link included (O_EXCL).
            try data.write(to: file, options: .withoutOverwriting)
        } catch {
            discard(folder: folder)
            throw .couldNotWrite(EIO)
        }
        return file
    }

    /// The copy at `url` is on the clipboard, written at `changeCount`; every other copy that is
    /// not pending is deleted.
    public func commit(_ url: URL, wroteAt changeCount: Int) {
        let folder = url.deletingLastPathComponent().lastPathComponent
        state.withLock {
            $0.pending.remove(folder)
            $0.current = (folder, changeCount)
        }
        prune(changeCount: changeCount)
    }

    /// The copy at `url` never reached the clipboard: deletes it.
    public func discard(_ url: URL) {
        discard(folder: url.deletingLastPathComponent().lastPathComponent)
    }

    private func discard(folder: String) {
        state.withLock { _ = $0.pending.remove(folder) }
        remove(folder)
    }

    /// Deletes every copy the clipboard no longer refers to. Reads the clipboard's types only
    /// once its change count moved past the copy's write, and reads its file URLs only when an
    /// item has both Scrunch's marker and a file URL: a clipboard Scrunch did not write is never
    /// read. When `mayRead` is false (automatic mode paused, or no paste access), it reads only
    /// the change count, so a moved-on clipboard deletes the copy without a read that could bring
    /// up the paste-privacy alert. Runs off the caller's actor. Returns whether any copy is left
    /// on disk.
    @concurrent public func prune(on pasteboard: some Pasteboard, mayRead: Bool = true) async -> Bool {
        let changeCount = await pasteboard.changeCount
        guard mayRead, let current = state.withLock({ $0.current }), changeCount > current.changeCount else {
            prune(changeCount: changeCount)
            return hasCopies
        }
        let (types, typesCount) = await pasteboard.itemTypes()
        let fileURL = UTType.fileURL.identifier
        var referenced: [URL] = []
        if types.contains(where: { $0.contains(ClipboardPolicy.markerType) && $0.contains(fileURL) }) {
            let (urls, urlsCount) = await pasteboard.fileURLs()
            if urlsCount == typesCount { referenced = urls }
        }
        prune(changeCount: typesCount, referencing: referenced)
        return hasCopies
    }

    /// The clipboard's change count is `changeCount`, and it refers to the files `referenced`:
    /// deletes every copy that is not pending and not on the clipboard. A change count older than
    /// the current copy's write was read before that write, so it keeps that copy.
    public func prune(changeCount: Int, referencing referenced: [URL] = []) {
        // Listed before the lock: a folder made after the listing is not deleted, and one made
        // before it was pending first (`save`).
        let onDisk = folders()
        let keep = state.withLock { state in
            if let current = state.current, changeCount > current.changeCount {
                if referenced.contains(where: { folder(of: $0) == current.folder }) {
                    state.current = (current.folder, changeCount)
                } else {
                    state.current = nil
                }
            }
            return state.pending.union(state.current.map { [$0.folder] } ?? [])
        }
        for folder in onDisk where !keep.contains(folder) { remove(folder) }
    }

    /// The copy folder `url` is in, or nil when it is not a copy in `directory`.
    private func folder(of url: URL) -> String? {
        let folder = url.resolvingSymlinksInPath().deletingLastPathComponent()
        guard folder.deletingLastPathComponent().pathComponents == directory.resolvingSymlinksInPath().pathComponents else {
            return nil
        }
        return folder.lastPathComponent
    }

    /// At launch: deletes every copy left from an earlier run.
    public func removeAll() {
        state.withLock { $0 = State() }
        for folder in folders() { remove(folder) }
    }

    /// Whether any copy is on disk.
    public var hasCopies: Bool { !folders().isEmpty }

    /// `name` with path separators replaced; "Image" for a name that is empty, `.` or `..`.
    static func fileName(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: "\0", with: "")
        return ["", ".", ".."].contains(cleaned) ? "Image" : cleaned
    }

    /// Creates `directory` with mode 0700 when it is missing. Refuses one that is a symbolic
    /// link or a file, so nothing is written through it.
    private func prepareDirectory() throws(Failure) {
        let path = directory.path(percentEncoded: false)
        if !isPlainDirectory() {
            var info = stat()
            guard lstat(path, &info) != 0, errno == ENOENT else { throw .notADirectory }
            do {
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
                )
            } catch {
                throw .couldNotWrite(EIO)
            }
            guard isPlainDirectory() else { throw .notADirectory }
        }
        guard chmod(path, 0o700) == 0 else { throw .couldNotWrite(errno) }
    }

    private func isPlainDirectory() -> Bool {
        var info = stat()
        return lstat(directory.path(percentEncoded: false), &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    /// The copy folders on disk; none when `directory` is missing or not a plain folder, so a
    /// symbolic link there is never listed through.
    private func folders() -> [String] {
        guard isPlainDirectory() else { return [] }
        return (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
    }

    /// Deletes one copy folder; `removeItem` deletes a symbolic link, not what it points to.
    private func remove(_ folder: String) {
        guard isPlainDirectory(), !folder.contains("/"), folder != ".", folder != ".." else { return }
        try? FileManager.default.removeItem(at: directory.appending(path: folder))
    }
}
