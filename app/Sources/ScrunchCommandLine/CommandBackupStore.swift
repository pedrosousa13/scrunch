import CryptoKit
import Foundation

/// The scrunch command's own backups (#256, ADR-0001 amendment 2026-12-16): before the app shrinks
/// a file in place, the command copies the original here, in a folder of the command's own. No
/// entitlement: the command is not sandboxed, and the app-group container is closed to it. Each
/// backup has a folder of its own, mode 0700, named by its id, with the original bytes
/// (`original`) and a record (`record.json`, `Record`). The app gets only the id and the path, for
/// History; `scrunch restore` reads the rest, with no app.
///
/// A backup is in use while the run that made it goes on: the run holds a shared lock on the
/// backup's `lock` file until it exits, and `prune` never deletes a locked backup.
public final class CommandBackupStore: @unchecked Sendable {
    public typealias ID = UUID

    /// What a backup knows of its file.
    public struct Record: Codable, Equatable, Sendable {
        /// The original's path, with no link in its folder's path.
        public let path: String
        /// When the backup was made: the newest backup of a file is the one `scrunch restore`
        /// puts back.
        public let date: Date
        /// The name of the new file beside the original, after a format change; nil when the file
        /// kept its name.
        public var newName: String?
        /// The size, modification date and SHA-256 hash of the file as the command left it; nil
        /// until the command put the result in place.
        public var left: String?

        /// The original's name.
        public var name: String { (path as NSString).lastPathComponent }

        /// Where the command left the result: under `newName` beside the original, or the
        /// original's path.
        public var currentPath: String {
            newName.map { ((path as NSString).deletingLastPathComponent as NSString).appendingPathComponent($0) } ?? path
        }
    }

    public let directory: URL
    private let lock = NSLock()
    /// The lock files this process holds, by backup.
    private var locks: [ID: Int32] = [:]

    /// `~/Library/Application Support/Scrunch/CommandBackups/<appGroup>`: one folder per
    /// build's application group, so the Debug command never prunes the backups the Release
    /// app's History uses.
    public static func directory(appGroup: String) -> URL {
        URL.applicationSupportDirectory.appending(path: "Scrunch/CommandBackups/\(appGroup)", directoryHint: .isDirectory)
    }

    public init(directory: URL) {
        self.directory = directory
    }

    /// The run is over: its backups are no longer in progress, and a prune may delete them.
    deinit {
        for descriptor in locks.values { close(descriptor) }
    }

    public struct Failure: Error, Equatable {
        public let reason: String
    }

    /// Copies the file at `path` into a new backup, a clone where the disk can clone (APFS), and
    /// records its path. The backup stays locked until this store goes, at the end of the run.
    /// It is made under a hidden name and renamed to its id once whole, so a prune never sees a
    /// backup half made. Throws, and keeps nothing, when the file cannot be copied.
    public func backUp(_ path: String) throws -> ID {
        let id = UUID()
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw Failure(reason: "could not make the backup folder")
        }
        let new = directory.appending(path: ".new-\(id.uuidString)", directoryHint: .isDirectory)
        let newPath = new.path(percentEncoded: false)
        guard mkdir(newPath, 0o700) == 0 else { throw Failure(reason: "could not make the backup") }
        let descriptor = open("\(newPath)/lock", O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0, flock(descriptor, LOCK_SH) == 0 else {
            if descriptor >= 0 { close(descriptor) }
            try? FileManager.default.removeItem(at: new)
            throw Failure(reason: "could not make the backup")
        }
        do {
            guard copyfile(path, "\(newPath)/original", nil, copyfile_flags_t(COPYFILE_CLONE)) == 0 else {
                throw Failure(reason: "could not back up the file: \(String(cString: strerror(errno)))")
            }
            try JSONEncoder().encode(Record(path: Self.canonical(path), date: Date()))
                .write(to: new.appending(path: "record.json"), options: .withoutOverwriting)
            guard rename(newPath, folder(id).path(percentEncoded: false)) == 0 else {
                throw Failure(reason: "could not make the backup")
            }
        } catch {
            close(descriptor)
            try? FileManager.default.removeItem(at: new)
            throw (error as? Failure) ?? Failure(reason: "could not back up the file")
        }
        lock.withLock { locks[id] = descriptor }
        return id
    }

    /// Deletes every backup but `kept`, and but those of a run in progress, this one's included:
    /// a run holds a lock on each backup it made until it ends. A backup half made and left by a
    /// run that stopped goes too.
    public func prune(keeping kept: Set<ID>) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        for name in names {
            let id = UUID(uuidString: name) ?? (name.hasPrefix(".new-") ? UUID(uuidString: String(name.dropFirst(5))) : nil)
            guard let id, !kept.contains(id), lock.withLock({ locks[id] }) == nil else { continue }
            let folder = directory.appending(path: name, directoryHint: .isDirectory)
            let descriptor = open(folder.appending(path: "lock").path(percentEncoded: false), O_RDONLY | O_CLOEXEC)
            if descriptor >= 0 {
                defer { close(descriptor) }
                // Another run holds it: in progress.
                guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { continue }
            }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// The backup's record; nil when there is no such backup.
    public func record(of id: ID) -> Record? {
        guard let data = FileManager.default.contents(atPath: file(id, "record.json")) else { return nil }
        return try? JSONDecoder().decode(Record.self, from: data)
    }

    /// The backup's copy of the original.
    public func originalURL(of id: ID) -> URL {
        folder(id).appending(path: "original")
    }

    /// Records how the command left the file: under `newName` after a format change, and its
    /// size, modification date and hash now. Call after the dates and the **Shrunk mark**.
    public func recordLeft(_ id: ID, newName: String?) {
        guard var record = record(of: id) else { return }
        record.newName = newName
        record.left = Self.fingerprint(of: record.currentPath)
        try? write(record, of: id)
    }

    /// Whether the file is as the command left it: same size, modification date and hash.
    public func isAsLeft(_ id: ID) -> Bool {
        guard let record = record(of: id), let left = record.left else { return false }
        return Self.fingerprint(of: record.currentPath) == left
    }

    /// The newest backup of the file at `path`, by its original name or by its name after a
    /// format change; nil when there is none.
    public func newest(for path: String) -> ID? {
        let path = Self.canonical(path)
        return ids()
            .compactMap { id in record(of: id).map { (id, $0) } }
            .filter { $0.1.path == path || ($0.1.newName != nil && $0.1.currentPath == path) }
            .max { $0.1.date < $1.1.date }?.0
    }

    /// Every backup in the folder.
    public func ids() -> [ID] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        return names.compactMap(UUID.init(uuidString:))
    }

    /// Deletes the backup.
    public func delete(_ id: ID) {
        if let descriptor = lock.withLock({ locks.removeValue(forKey: id) }) { close(descriptor) }
        try? FileManager.default.removeItem(at: folder(id))
    }

    private func write(_ record: Record, of id: ID) throws {
        try JSONEncoder().encode(record).write(to: URL(filePath: file(id, "record.json")), options: .atomic)
    }

    private func folder(_ id: ID) -> URL {
        directory.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    private func file(_ id: ID, _ name: String) -> String {
        folder(id).appending(path: name).path(percentEncoded: false)
    }

    /// `path` with no link in its folder's path, so `/var/x` and `/private/var/x` are one file.
    /// The name itself is kept: the file may be gone.
    static func canonical(_ path: String) -> String {
        let folder = (path as NSString).deletingLastPathComponent
        guard let real = realpath(folder, nil) else { return path }
        defer { free(real) }
        return (String(cString: real) as NSString).appendingPathComponent((path as NSString).lastPathComponent)
    }

    /// The file's size, its modification date to the nanosecond and a SHA-256 hash of its bytes,
    /// as the app's backups record a file (`BackupStore`); nil when it cannot be read.
    static func fingerprint(of path: String) -> String? {
        var info = stat()
        guard stat(path, &info) == 0,
            let bytes = try? Data(contentsOf: URL(filePath: path), options: .mappedIfSafe)
        else { return nil }
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return "\(info.st_size) \(info.st_mtimespec.tv_sec) \(info.st_mtimespec.tv_nsec) \(hash)"
    }
}
