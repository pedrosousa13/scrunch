import Foundation
import Synchronization

/// The shrunk copies of copied image files (#65), on disk while the clipboard refers to them.
/// Each copy has a folder of its own, so it keeps the original file name. The folders are
/// created with mode 0700, and nothing is written outside `directory`.
///
/// A copy is deleted once the clipboard moves past the write that put it there, and every copy
/// is deleted at launch. There is no timer: a copy still on the clipboard stays.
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
        // mkdir does not follow a symbolic link and fails when anything is there.
        guard mkdir(folderURL.path(percentEncoded: false), 0o700) == 0 else { throw .couldNotWrite(errno) }
        state.withLock { _ = $0.pending.insert(folder) }
        let file = folderURL.appending(path: Self.fileName(name), directoryHint: .notDirectory)
        guard file.deletingLastPathComponent().standardizedFileURL.pathComponents == folderURL.standardizedFileURL.pathComponents else {
            discard(file)
            throw .couldNotWrite(EINVAL)
        }
        do {
            // Fails when anything is at that path, a symbolic link included (O_EXCL).
            try data.write(to: file, options: .withoutOverwriting)
        } catch {
            discard(file)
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
        let folder = url.deletingLastPathComponent().lastPathComponent
        state.withLock { _ = $0.pending.remove(folder) }
        remove(folder)
    }

    /// The clipboard's change count is `changeCount`: deletes every copy it no longer refers to.
    public func prune(changeCount: Int) {
        let keep = state.withLock { state in
            if let current = state.current, current.changeCount != changeCount { state.current = nil }
            return state.pending.union(state.current.map { [$0.folder] } ?? [])
        }
        for folder in folders() where !keep.contains(folder) { remove(folder) }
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
