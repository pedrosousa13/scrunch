import CryptoKit
import Foundation
import ScrunchServiceProtocol
import UniformTypeIdentifiers
import Synchronization

/// How `BackupStore` reaches a user file: makes and resolves the bookmark to it, and holds
/// access while it is read or written. Injectable, so tests run outside the sandbox.
public protocol BackupFileAccess: Sendable {
    /// A bookmark to `file`, made while Scrunch has access to it.
    func bookmark(for file: URL) throws -> Data
    /// The file `bookmark` points to; nil when it does not resolve, or when the file moved
    /// since the bookmark was made (a moved file restores as a new file, #105).
    func resolve(_ bookmark: Data) -> URL?
    /// What `bookmark` points to, also when the bookmark is stale: it still resolves, but should
    /// be made again. Nil when it does not resolve. For the output folder (#109); a backup's file
    /// uses the stricter `resolve`.
    func resolveAllowingStale(_ bookmark: Data) -> (url: URL, isStale: Bool)?
    /// Runs `body` with access to `file`.
    func withAccess<T>(to file: URL, _ body: () throws -> T) rethrows -> T
    /// Writes `data` into `file` in place, keeping the file (same inode). Called with access.
    func write(_ data: Data, into file: URL) throws
    /// Runs `body` with access to `sibling`, a file in the folder of `file` under its name with
    /// another extension (#159), which the sandbox allows as a related item of `file`: the
    /// app's Info.plist declares the image types as related items (`NSIsRelatedItemType`).
    /// Called with access to `file`.
    func withAccess<T>(toSibling sibling: URL, of file: URL, _ body: () throws -> T) throws -> T
}

public extension BackupFileAccess {
    func resolveAllowingStale(_ bookmark: Data) -> (url: URL, isStale: Bool)? {
        resolve(bookmark).map { ($0, false) }
    }

    func write(_ data: Data, into file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: data)
    }

    func withAccess<T>(toSibling sibling: URL, of file: URL, _ body: () throws -> T) throws -> T {
        try body()
    }
}

/// App-scoped security-scoped bookmarks (`com.apple.security.files.bookmarks.app-scope`).
public struct SecurityScopedFileAccess: BackupFileAccess {
    public init() {}

    public func bookmark(for file: URL) throws -> Data {
        try file.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    public func resolve(_ bookmark: Data) -> URL? {
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, bookmarkDataIsStale: &isStale),
              !isStale else { return nil }
        return url
    }

    public func resolveAllowingStale(_ bookmark: Data) -> (url: URL, isStale: Bool)? {
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, bookmarkDataIsStale: &isStale) else {
            return nil
        }
        return (url, isStale)
    }

    public func withAccess<T>(to file: URL, _ body: () throws -> T) rethrows -> T {
        let started = file.startAccessingSecurityScopedResource()
        defer { if started { file.stopAccessingSecurityScopedResource() } }
        return try body()
    }

    /// With a file presenter whose primary item is `file`, and a coordinated write of `sibling`:
    /// how the sandbox grants a related item.
    public func withAccess<T>(toSibling sibling: URL, of file: URL, _ body: () throws -> T) throws -> T {
        let presenter = RelatedItemPresenter(primary: file, related: sibling)
        NSFileCoordinator.addFilePresenter(presenter)
        defer { NSFileCoordinator.removeFilePresenter(presenter) }
        var coordinationError: NSError?
        var result: Result<T, any Error>?
        NSFileCoordinator(filePresenter: presenter).coordinate(writingItemAt: sibling, options: [], error: &coordinationError) { _ in
            result = Result { try body() }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileWriteNoPermission) }
        return try result.get()
    }
}

/// The file presenter that asks the sandbox for a related item (#159): a file beside `primary`
/// under its name with another extension.
private final class RelatedItemPresenter: NSObject, NSFilePresenter, @unchecked Sendable {
    let primaryPresentedItemURL: URL?
    let presentedItemURL: URL?
    let presentedItemOperationQueue = OperationQueue()

    init(primary: URL, related: URL) {
        primaryPresentedItemURL = primary
        presentedItemURL = related
    }
}

/// The backups of user files Scrunch writes over (#105): before a drop or a watched folder (#103,
/// #108) writes a shrunk file in place, the file's original bytes and a bookmark to it are saved
/// here, so Restore can put the original back in that file. A new file in the output folder
/// (#109) gets a record here too, with no original, so Restore can delete it (`recordCopy`). Each
/// backup has a folder of its own, mode 0700, named by its id; nothing is written outside
/// `directory`. The bookmark is never decoded except to restore.
///
/// A saved backup is pending until History claims it (`claim`), and no `deleteAll` deletes a
/// pending one, so a prune that runs between the save and the History write keeps it.
public final class BackupStore: Sendable {
    public typealias ID = UUID

    public let directory: URL
    private let access: any BackupFileAccess
    private let pending = Mutex<Set<ID>>([])
    /// Lists the names in `directory`, for `deleteAll`. Injectable, so a test can save a backup
    /// while `deleteAll` runs (#192).
    private let list: @Sendable (URL) -> [String]

    public enum Failure: Error, Equatable {
        /// The file could not be read, or no bookmark could be made to it: do not write over it.
        case couldNotReadFile
        case couldNotWrite
        /// The file in another format (#159) could not be written beside its original: its name
        /// is taken, or the sandbox refused it. The original is as it was.
        case convertedFileNotWritten
    }

    /// What `restore` did.
    public enum RestoreResult: Equatable, Sendable {
        /// The original bytes are back in the file; or, for a new file in the output folder
        /// (#109), the original was never changed and the copy is deleted (`recordCopy`).
        case restored
        /// A new file in the output folder (#109) changed since Scrunch wrote it, or its bookmark
        /// no longer finds it, as when the user moved it: it is the user's now, and stays. The
        /// original was never changed.
        case copyKept
        /// Deleting a new file in the output folder (#109) failed: it stays. The original was
        /// never changed.
        case copyNotDeleted
        /// The file is moved, deleted or out of reach: here are its original bytes, for a new file.
        case fileGone(original: Data)
        /// The file changed since Scrunch wrote it, or how Scrunch left it is not known: it is
        /// left as it is. Here are its original bytes, for a new file.
        case fileChanged(original: Data)
        /// Writing into the file failed, maybe part way, so it may be damaged: here are its
        /// original bytes, for a new file. The backup stays.
        case writeFailed(original: Data)
        /// No such backup.
        case backupMissing
    }

    /// In the app's Application Support folder, inside its sandbox container.
    public static var defaultDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "Backups", directoryHint: .isDirectory)
    }

    public convenience init(directory: URL, access: any BackupFileAccess = SecurityScopedFileAccess()) {
        self.init(directory: directory, access: access, list: BackupStore.names)
    }

    init(
        directory: URL, access: any BackupFileAccess = SecurityScopedFileAccess(),
        list: @escaping @Sendable (URL) -> [String]
    ) {
        self.directory = directory
        self.access = access
        self.list = list
    }

    /// The names in `directory`; none when it cannot be read.
    static func names(in directory: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
    }

    /// Backs `file` up, then runs `write`, then records the file as Scrunch left it: what
    /// #103 and #108 call to write over a user file. `write` gets `file` and runs only once
    /// the backup is on disk; it must write over the file in place, keeping the file (same
    /// inode). A file replaced by a new one, as an atomic write does, is a different file: its
    /// bookmark goes stale, and Restore treats it as gone (`RestoreResult.fileGone`). With
    /// `keepFileAttributes` ("Keep file dates and tags", #110), the file keeps its Finder **Tags**
    /// and dates. The written file gets Scrunch's mark (`ShrunkMark`, #115).
    ///
    /// Throws `Failure` when the backup cannot be saved, and `write` does not run. When `write`
    /// throws, puts the original back in the file in place, deletes the backup, and rethrows; when
    /// the original cannot be put back, the backup stays. The returned backup is pending until
    /// History claims it.
    @discardableResult
    public func backUp(_ file: URL, keepFileAttributes: Bool, thenWrite write: (URL) throws -> Void) throws -> ID {
        let id = try save(file)
        try access.withAccess(to: file) {
            let attributes = keepFileAttributes ? FileAttributes.capture(file) : nil
            do {
                try write(file)
            } catch {
                // Put the original back in the file, in place. When that fails too, the backup
                // stays, so the original is not lost.
                if let original = try? Data(contentsOf: originalFile(id)), (try? access.write(original, into: file)) != nil {
                    delete(id)
                }
                attributes?.apply(to: file)
                throw error
            }
            // Before the fingerprint, so Restore finds the file as Scrunch left it.
            attributes?.apply(to: file)
            // After the dates, since the mark records the modification date (#115).
            ShrunkMark.mark(file)
            if let fingerprint = Self.fingerprint(of: file) { try? fingerprint.write(to: fingerprintFile(id)) }
        }
        return id
    }

    /// Backs `file` up, then writes `data`, the file in another format (#159), as a new file
    /// `name` beside it, and removes `file`: what a drop or a watched folder calls to save a
    /// shrunk file in place in another format. The new file is never written over an existing
    /// one. With `keepFileAttributes` (#110), it gets the original's Finder **Tags** and dates,
    /// Date Added included. It gets Scrunch's mark (`ShrunkMark`, #115). The backup records the
    /// new file as Scrunch left it and the original's name, so Restore can put the original back
    /// under its name and remove the new file.
    ///
    /// Throws `Failure` and leaves `file` as it was, with no new file and no backup, when any step
    /// fails: `.convertedFileNotWritten` when the new file cannot be written or `file` removed.
    /// The returned backup is pending until History claims it.
    @discardableResult
    public func backUp(_ file: URL, replacingWith data: Data, named name: String, keepFileAttributes: Bool) throws -> ID {
        let id = try save(file)
        let converted = file.deletingLastPathComponent().appending(path: name, directoryHint: .notDirectory)
        do {
            try access.withAccess(to: file) {
                try access.withAccess(toSibling: converted, of: file) {
                    let attributes = keepFileAttributes ? FileAttributes.capture(file) : nil
                    // Fails when anything is at the name, a symbolic link included.
                    try data.write(to: converted, options: .withoutOverwriting)
                    do {
                        attributes?.apply(to: converted)
                        // After the dates, since the mark records the modification date (#115).
                        ShrunkMark.mark(converted)
                        try access.bookmark(for: converted).write(to: convertedFile(id), options: .withoutOverwriting)
                        try Data(file.lastPathComponent.utf8).write(to: nameFile(id), options: .withoutOverwriting)
                        if let fingerprint = Self.fingerprint(of: converted) { try fingerprint.write(to: fingerprintFile(id)) }
                        try FileManager.default.removeItem(at: file)
                    } catch {
                        try? FileManager.default.removeItem(at: converted)
                        throw error
                    }
                }
            }
        } catch {
            delete(id)
            throw Failure.convertedFileNotWritten
        }
        return id
    }

    /// Records `copy`, a new file Scrunch wrote in the output folder (#109), as Scrunch left it:
    /// a bookmark to it and no original, since the original file was not touched; and
    /// `folderBookmark`, the output folder's bookmark, since deleting a file in the sandbox needs
    /// access to its folder. Restore of this backup deletes the copy. Call with access to `copy`.
    /// The copy gets Scrunch's mark (`ShrunkMark`, #115).
    /// The returned backup is pending until History claims it.
    @discardableResult
    public func recordCopy(_ copy: URL, in folderBookmark: Data) throws -> ID {
        let id = UUID()
        pending.withLock { _ = $0.insert(id) }
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            guard mkdir(folder(id).path(percentEncoded: false), 0o700) == 0 else { throw Failure.couldNotWrite }
            ShrunkMark.mark(copy)
            try access.bookmark(for: copy).write(to: bookmarkFile(id), options: .withoutOverwriting)
            try folderBookmark.write(to: folderBookmarkFile(id), options: .withoutOverwriting)
            if let fingerprint = Self.fingerprint(of: copy) { try fingerprint.write(to: fingerprintFile(id)) }
            try Data().write(to: copyMarkerFile(id), options: .withoutOverwriting)
        } catch {
            delete(id)
            throw Failure.couldNotWrite
        }
        return id
    }

    /// Saves the bytes of `file` and a bookmark to it. Returns once both are on disk; on a throw,
    /// nothing is saved. The bytes are a clone of the file where the disk can clone (APFS), so a
    /// large file costs almost nothing to back up. A symbolic link backs up the file it points to.
    private func save(_ file: URL) throws(Failure) -> ID {
        let id = UUID()
        pending.withLock { _ = $0.insert(id) }
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            guard mkdir(folder(id).path(percentEncoded: false), 0o700) == 0 else { throw Failure.couldNotWrite }
        } catch {
            delete(id)
            throw .couldNotWrite
        }
        do {
            try access.withAccess(to: file) {
                // A symbolic link backs up the file it points to: its bytes and a bookmark to it,
                // since the restore writes through the link into that file.
                let target = file.resolvingSymlinksInPath()
                // Fails when anything is at the destination, a symbolic link included.
                try FileManager.default.copyItem(at: target, to: originalFile(id))
                try access.bookmark(for: target).write(to: bookmarkFile(id), options: .withoutOverwriting)
            }
        } catch {
            delete(id)
            throw .couldNotReadFile
        }
        return id
    }

    /// History recorded the backup, or chose not to keep it: it is no longer pending.
    public func claim(_ id: ID) {
        pending.withLock { _ = $0.remove(id) }
    }

    /// Writes the backup's original bytes back into its file, keeping the file (same inode), when
    /// the file is still as Scrunch left it (`backUp`). With `keepFileAttributes` ("Keep file
    /// dates and tags", #110), the file keeps its Finder **Tags** and dates, and gets the
    /// original's modification date back.
    public func restore(_ id: ID, keepFileAttributes: Bool) -> RestoreResult {
        if FileManager.default.fileExists(atPath: copyMarkerFile(id).path(percentEncoded: false)) { return deleteCopy(id) }
        guard let original = try? Data(contentsOf: originalFile(id)) else { return .backupMissing }
        if FileManager.default.fileExists(atPath: convertedFile(id).path(percentEncoded: false)) {
            return restoreConverted(id, original: original, keepFileAttributes: keepFileAttributes)
        }
        guard let bookmark = try? Data(contentsOf: bookmarkFile(id)), let file = access.resolve(bookmark) else {
            return .fileGone(original: original)
        }
        return access.withAccess(to: file) {
            // The bookmark resolved but the file cannot be opened: out of reach.
            guard FileManager.default.isWritableFile(atPath: file.path(percentEncoded: false)) else {
                return .fileGone(original: original)
            }
            guard let written = try? Data(contentsOf: fingerprintFile(id)), Self.matches(file, fingerprint: written) else {
                return .fileChanged(original: original)
            }
            // The file's tags and dates, with the original's modification date, which the
            // backup's clone kept (#110).
            var attributes: FileAttributes?
            if keepFileAttributes {
                attributes = FileAttributes.capture(file)
                if let saved = FileAttributes.capture(originalFile(id))?.modificationDate { attributes?.modificationDate = saved }
            }
            do {
                try access.write(original, into: file)
                attributes?.apply(to: file)
                // A restored original is not a file Scrunch shrank (#115).
                ShrunkMark.unmark(file)
                return .restored
            } catch {
                return .writeFailed(original: original)
            }
        }
    }

    /// Writes `data` into the file Scrunch wrote for backup `id`, in place, while the file is as
    /// Scrunch left it: the result capsule's minus button (#116). A user file written over, a
    /// new file in the output folder (#109), or a file in another format (#159, #122). With
    /// `keepFileAttributes` (#110), the file keeps its Finder **Tags** and dates. The file gets
    /// Scrunch's mark again (`ShrunkMark`, #115), and the backup records it as Scrunch now left it,
    /// so Restore still puts the original back or deletes the new file. False, and nothing
    /// written, when the file is gone, out of reach or changed since; false too when the write
    /// fails, which may leave the file part-written: Restore then finds it changed and puts the
    /// original on the clipboard as a new file.
    public func rewrite(_ id: ID, with data: Data, keepFileAttributes: Bool) -> Bool {
        (try? rewrite(id, keepFileAttributes: keepFileAttributes) { try access.write(data, into: $0) }) ?? false
    }

    /// `rewrite(_:with:keepFileAttributes:)` with the bytes of the file at `source`, copied from
    /// file to file, never all in memory: Remove audio (#127) writes a video result again. False,
    /// and nothing written, when the file is gone, out of reach or changed since; throws
    /// `Failure.couldNotWrite` when the file cannot be written or the write fails.
    public func rewrite(_ id: ID, withContentsOf source: URL, keepFileAttributes: Bool) throws -> Bool {
        try rewrite(id, keepFileAttributes: keepFileAttributes) { file in
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.truncate(atOffset: 0)
            try DroppedFileShrinker.copy(source, into: handle)
        }
    }

    /// Opens the file Scrunch wrote for backup `id`, to read, while it is as Scrunch left it:
    /// Remove audio (#127) reads a video result to write it again. Nil when the file is gone, out
    /// of reach or changed since.
    public func openWrittenFile(_ id: ID) -> FileHandle? {
        guard let file = currentFile(id) else { return nil }
        return access.withAccess(to: file) {
            guard let written = try? Data(contentsOf: fingerprintFile(id)), Self.matches(file, fingerprint: written) else {
                return nil
            }
            return CopiedFile.openRegularFile(file)?.handle
        }
    }

    /// `write`s into the file Scrunch wrote for backup `id`, as
    /// `rewrite(_:withContentsOf:keepFileAttributes:)` says.
    private func rewrite(_ id: ID, keepFileAttributes: Bool, write: (URL) throws -> Void) throws -> Bool {
        guard let file = currentFile(id) else { return false }
        return try access.withAccess(to: file) {
            guard let written = try? Data(contentsOf: fingerprintFile(id)), Self.matches(file, fingerprint: written) else {
                return false
            }
            guard FileManager.default.isWritableFile(atPath: file.path(percentEncoded: false)) else {
                throw Failure.couldNotWrite
            }
            let attributes = keepFileAttributes ? FileAttributes.capture(file) : nil
            guard (try? write(file)) != nil else { throw Failure.couldNotWrite }
            attributes?.apply(to: file)
            // After the dates, since the mark records the modification date (#115).
            ShrunkMark.mark(file)
            guard let fingerprint = Self.fingerprint(of: file), (try? fingerprint.write(to: fingerprintFile(id))) != nil else {
                throw Failure.couldNotWrite
            }
            return true
        }
    }

    /// Convert (#122): writes `data`, the result in `type`, in place of the file Scrunch wrote for
    /// backup `id`, under its name with `type`'s extension, and removes that file, while it is as
    /// Scrunch left it. In place, the new file goes beside it, as a file saved in another format
    /// does (#159): the backup records it and the original's name, so Restore puts the original
    /// back and removes the new file. In `type`'s own format the original's, it goes back under
    /// the original's name, and the backup is as for a file written over. In the output folder
    /// (#109), the new file gets the first free name there, and Restore deletes it. With
    /// `keepFileAttributes` (#110), the new file gets the old one's Finder **Tags** and dates. It
    /// gets Scrunch's mark (`ShrunkMark`, #115). False, and the file as it was, when it is gone,
    /// out of reach or changed since, or the new file cannot be written.
    public func rewrite(_ id: ID, with data: Data, as type: ImageType, keepFileAttributes: Bool) -> Bool {
        guard let file = currentFile(id) else { return false }
        let isCopy = FileManager.default.fileExists(atPath: copyMarkerFile(id).path(percentEncoded: false))
        let isConverted = self.isConverted(id)
        // In place, the original's name: of a file saved in another format, the one the backup
        // keeps; of a file written over, the file's own.
        let originalName = isConverted
            ? (try? Data(contentsOf: nameFile(id))).map { String(decoding: $0, as: UTF8.self) } : file.lastPathComponent
        guard let originalName else { return false }
        let isBackToOriginal = !isCopy && Self.fileName(originalName, matches: type)
        let stem = (file.lastPathComponent as NSString).deletingPathExtension
        let name = isBackToOriginal ? originalName : "\(stem).\(type.fileExtension)"
        func writeNew() throws -> URL {
            let folder = file.deletingLastPathComponent()
            if isCopy { return try DroppedFileShrinker.writeNew(data, named: name, in: folder) }
            let new = folder.appending(path: name, directoryHint: .notDirectory)
            // Fails when anything is at the name, a symbolic link included.
            try access.withAccess(toSibling: new, of: file) { try data.write(to: new, options: .withoutOverwriting) }
            return new
        }
        func replace() -> Bool {
            access.withAccess(to: file) {
                guard FileManager.default.isWritableFile(atPath: file.path(percentEncoded: false)),
                      let fingerprint = try? Data(contentsOf: fingerprintFile(id)), Self.matches(file, fingerprint: fingerprint),
                      let new = try? writeNew() else { return false }
                do {
                    if keepFileAttributes { FileAttributes.capture(file)?.apply(to: new) }
                    // After the dates, since the mark records the modification date (#115).
                    ShrunkMark.mark(new)
                    let bookmark = try access.bookmark(for: new)
                    guard let fingerprint = Self.fingerprint(of: new) else { throw Failure.couldNotWrite }
                    if isCopy || isBackToOriginal {
                        try bookmark.write(to: bookmarkFile(id), options: .atomic)
                        try? FileManager.default.removeItem(at: convertedFile(id))
                        try? FileManager.default.removeItem(at: nameFile(id))
                    } else {
                        try bookmark.write(to: convertedFile(id), options: .atomic)
                        try Data(originalName.utf8).write(to: nameFile(id), options: .atomic)
                    }
                    try fingerprint.write(to: fingerprintFile(id), options: .atomic)
                } catch {
                    try? FileManager.default.removeItem(at: new)
                    return false
                }
                try? FileManager.default.removeItem(at: file)
                return true
            }
        }
        // Writing a new file in the output folder needs access to the folder (#109).
        guard isCopy, let folderBookmark = try? Data(contentsOf: folderBookmarkFile(id)),
              let folder = access.resolveAllowingStale(folderBookmark)?.url else { return replace() }
        return access.withAccess(to: folder, replace)
    }

    /// The file Scrunch wrote for backup `id`, as its bookmark finds it: the file in another
    /// format (#159, #122), or the file written over, or the new file in the output folder.
    private func currentFile(_ id: ID) -> URL? {
        guard let bookmark = try? Data(contentsOf: isConverted(id) ? convertedFile(id) : bookmarkFile(id)) else { return nil }
        return access.resolve(bookmark)
    }

    /// Whether backup `id`'s file is in another format than its original (#159, #122).
    private func isConverted(_ id: ID) -> Bool {
        FileManager.default.fileExists(atPath: convertedFile(id).path(percentEncoded: false))
    }

    /// Whether the file name `name` is of a file in `type`, by its extension.
    private static func fileName(_ name: String, matches type: ImageType) -> Bool {
        let fileExtension = (name as NSString).pathExtension
        guard let fileType = UTType(filenameExtension: fileExtension) else { return false }
        return fileType.conforms(to: UTType(type.rawValue) ?? .image)
    }

    /// Restore of a file saved in place in another format (#159): the original goes back beside
    /// the new file under its own name, and the new file is removed, when it is still as Scrunch
    /// left it. A new file that is moved or gone, or out of reach, is `.fileGone`; one changed
    /// since is the user's, `.fileChanged`, and stays. When the original's name is taken, or the
    /// original cannot be written, `.writeFailed`; nothing is removed. With `keepFileAttributes`
    /// (#110), the original gets the new file's Finder **Tags** and dates, and its own
    /// modification date back.
    private func restoreConverted(_ id: ID, original: Data, keepFileAttributes: Bool) -> RestoreResult {
        guard let bookmark = try? Data(contentsOf: convertedFile(id)), let converted = access.resolve(bookmark),
              let name = (try? Data(contentsOf: nameFile(id))).map({ String(decoding: $0, as: UTF8.self) }) else {
            return .fileGone(original: original)
        }
        let file = converted.deletingLastPathComponent().appending(path: name, directoryHint: .notDirectory)
        return access.withAccess(to: converted) {
            guard FileManager.default.isWritableFile(atPath: converted.path(percentEncoded: false)) else {
                return .fileGone(original: original)
            }
            guard let written = try? Data(contentsOf: fingerprintFile(id)), Self.matches(converted, fingerprint: written) else {
                return .fileChanged(original: original)
            }
            var attributes: FileAttributes?
            if keepFileAttributes {
                attributes = FileAttributes.capture(converted)
                if let saved = FileAttributes.capture(originalFile(id))?.modificationDate { attributes?.modificationDate = saved }
            }
            do {
                try access.withAccess(toSibling: file, of: converted) {
                    try original.write(to: file, options: .withoutOverwriting)
                    attributes?.apply(to: file)
                    // After the dates, which it records: a watched folder sees the original come
                    // back under its name, and must not convert it again.
                    ShrunkMark.markRestored(file)
                    try? FileManager.default.removeItem(at: converted)
                }
                return .restored
            } catch {
                return .writeFailed(original: original)
            }
        }
    }

    /// Restore of a new file in the output folder (#109): its original was never changed, so
    /// the copy is deleted, when it is still as Scrunch left it (`.restored`). One that changed
    /// since, or that its bookmark no longer finds, is the user's now and stays (`.copyKept`);
    /// one that cannot be deleted stays (`.copyNotDeleted`). The delete runs with
    /// access to the output folder, which the sandbox needs to remove a file from it, and the
    /// copy is checked just before it, under the same access.
    private func deleteCopy(_ id: ID) -> RestoreResult {
        guard let bookmark = try? Data(contentsOf: bookmarkFile(id)), let copy = access.resolve(bookmark) else { return .copyKept }
        func delete() -> RestoreResult {
            access.withAccess(to: copy) { () -> RestoreResult in
                guard let written = try? Data(contentsOf: fingerprintFile(id)), Self.fingerprint(of: copy) == written else {
                    return .copyKept
                }
                do {
                    try FileManager.default.removeItem(at: copy)
                    return .restored
                } catch {
                    return .copyNotDeleted
                }
            }
        }
        guard let folderBookmark = try? Data(contentsOf: folderBookmarkFile(id)),
              let folder = access.resolveAllowingStale(folderBookmark)?.url else { return delete() }
        return access.withAccess(to: folder, delete)
    }

    /// The URL of the backup's copy of the original, to read only: for Convert to GIF (#126),
    /// which converts the original video. Nil for a new file in the output folder (#109), whose
    /// original was never changed, and when there is no such backup.
    public func originalCopyURL(of id: ID) -> URL? {
        let file = originalFile(id)
        return FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) ? file : nil
    }

    /// The size of the backup's original bytes, for Maximum stored; 0 when there is no such backup.
    public func size(of id: ID) -> Int {
        let size = try? FileManager.default.attributesOfItem(atPath: originalFile(id).path(percentEncoded: false))[.size] as? Int
        return size ?? 0
    }

    /// Deletes one backup and its bookmark.
    public func delete(_ id: ID) {
        pending.withLock { _ = $0.remove(id) }
        try? FileManager.default.removeItem(at: folder(id))
    }

    /// Deletes every backup but `kept` and the pending ones.
    public func deleteAll(keeping kept: Set<ID> = []) {
        // The names first, then the pending backups: a save marks its backup pending before it
        // makes the backup's folder, so a listed folder that History has not claimed is pending
        // by then. The other order deletes a backup saved between the two (#192). This relies on
        // `claim` and the `kept` set being serialized on the `HistoryStore` actor: a `claim` from
        // outside that actor could take a backup out of `pending` after `kept` was built, and the
        // backup, in neither set, would be deleted. `HistoryStore.quit` calls it from outside the
        // actor, but keeps nothing and means to delete every backup.
        let names = list(directory)
        let keep = kept.union(pending.withLock { $0 } as Set<ID>)
        for name in names where !(UUID(uuidString: name).map(keep.contains) ?? false) {
            try? FileManager.default.removeItem(at: directory.appending(path: name))
        }
    }

    private func folder(_ id: ID) -> URL {
        directory.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    private func originalFile(_ id: ID) -> URL { folder(id).appending(path: "original") }
    private func bookmarkFile(_ id: ID) -> URL { folder(id).appending(path: "bookmark") }
    private func fingerprintFile(_ id: ID) -> URL { folder(id).appending(path: "fingerprint") }
    /// The output folder's bookmark, for a new file there (#109).
    private func folderBookmarkFile(_ id: ID) -> URL { folder(id).appending(path: "folder") }
    /// Present when the backup is of a new file in the output folder (#109), with no original.
    private func copyMarkerFile(_ id: ID) -> URL { folder(id).appending(path: "copy") }
    /// The bookmark to the file saved in another format in place of the original (#159); present
    /// only for such a backup.
    private func convertedFile(_ id: ID) -> URL { folder(id).appending(path: "converted") }
    /// The original's file name, for Restore of a file saved in another format (#159).
    private func nameFile(_ id: ID) -> URL { folder(id).appending(path: "name") }

    /// The file's size, its modification date to the nanosecond, and a SHA-256 hash of its bytes;
    /// nil when it cannot be read. The hash finds an edit that keeps the size and the modification
    /// date, as "Keep file dates and tags" does (#110): with it on, the date Scrunch leaves is the
    /// user's own.
    private static func fingerprint(of file: URL) -> Data? {
        guard let stamp = sizeAndDate(of: file),
              let bytes = try? Data(contentsOf: file, options: .mappedIfSafe) else { return nil }
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return Data("\(stamp) \(hash)".utf8)
    }

    /// The fingerprint before #110: the size and the modification date only.
    private static func sizeAndDate(of file: URL) -> String? {
        var info = stat()
        guard stat(file.path(percentEncoded: false), &info) == 0 else { return nil }
        let date = info.st_mtimespec
        return "\(info.st_size) \(date.tv_sec) \(date.tv_nsec)"
    }

    /// Whether `file` is as `fingerprint` recorded it. A backup made before #110 recorded only the
    /// size and the modification date, and is checked on those.
    private static func matches(_ file: URL, fingerprint: Data) -> Bool {
        let recorded = String(decoding: fingerprint, as: UTF8.self)
        if recorded.split(separator: " ").count == 3 { return sizeAndDate(of: file) == recorded }
        return Self.fingerprint(of: file) == fingerprint
    }
}
