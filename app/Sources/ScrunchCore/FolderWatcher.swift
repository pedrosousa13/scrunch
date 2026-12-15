import Foundation
import ScrunchServiceProtocol

/// Watches the **Watched folders** (#108) and says which new files to run: `FolderWatch` on real
/// folders. A dispatch source on each folder wakes it when the folder's entries change; while a
/// new file waits to settle, a sleep until `FolderWatch`'s next check. Idle, nothing runs and
/// nothing polls (ADR-0002). It holds security-scoped access to each folder while it watches it.
@MainActor
public final class FolderWatcher {
    private let clock = ContinuousClock()
    private let model = FolderWatch<ContinuousClock.Instant>(
        list: FolderWatcher.list, isScrunchsOwn: FolderWatcher.isScrunchsOwn, signature: FolderWatcher.signature
    )
    private let onRun: @MainActor ([URL]) -> Void
    private let onGone: @MainActor (URL) -> Void
    private var sources: [URL: any DispatchSourceFileSystemObject] = [:]
    /// The folders whose security-scoped access this watcher started, to stop it once.
    private var scoped: Set<URL> = []
    private var check: Task<Void, Never>?

    /// - Parameters:
    ///   - onRun: gets the files to shrink, each once it settled.
    ///   - onGone: gets a watched folder that is gone, or cannot be opened or listed, once; it is
    ///     no longer watched, and not tried again until the user changes the list.
    public init(onRun: @escaping @MainActor ([URL]) -> Void, onGone: @escaping @MainActor (URL) -> Void) {
        self.onRun = onRun
        self.onGone = onGone
    }

    isolated deinit {
        check?.cancel()
        for folder in Array(sources.keys) { release(folder) }
    }

    /// Watches exactly `folders`, each resolved from its security-scoped bookmark. A folder
    /// already watched keeps its state; a new one starts with what is in it left alone. A folder
    /// that could not be watched is not tried again (`isUnwatchable`), unless `retryingFailed`:
    /// the user changed the list.
    public func watch(_ folders: [URL], retryingFailed: Bool = false) {
        let wanted = Set(folders)
        if retryingFailed { model.retryFailed() }
        for folder in sources.keys where !wanted.contains(folder) { stop(folder) }
        for folder in model.unwatchable where !wanted.contains(folder) { model.unwatch(folder) }
        for folder in folders where sources[folder] == nil && !model.unwatchable.contains(folder) {
            if folder.startAccessingSecurityScopedResource() { scoped.insert(folder) }
            let descriptor = open(folder.path(percentEncoded: false), O_EVTONLY | O_CLOEXEC)
            guard descriptor >= 0 else {
                release(folder)
                handle(model.cannotWatch(folder))
                continue
            }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor, eventMask: [.write, .delete, .rename, .revoke], queue: .main
            )
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.changed(folder) }
            }
            source.setCancelHandler { close(descriptor) }
            source.resume()
            sources[folder] = source
            handle(model.watch(folder))
        }
    }

    /// Whether `folder` could not be watched: it went away, or could not be opened or listed.
    public func isUnwatchable(_ folder: URL) -> Bool {
        model.unwatchable.contains(folder)
    }

    /// Paused automatic mode pauses the watched folders too.
    public func pause() {
        model.pause()
        check?.cancel()
        check = nil
    }

    /// Automatic mode is on again; what came while paused is left alone.
    public func resume() {
        handle(model.resume())
    }

    private func changed(_ folder: URL) {
        handle(model.folderChanged(folder, at: clock.now))
    }

    /// Stops watching `folder`, which the user removed from the list.
    private func stop(_ folder: URL) {
        model.unwatch(folder)
        release(folder)
    }

    /// Cancels `folder`'s dispatch source and stops the security-scoped access this watcher
    /// started for it.
    private func release(_ folder: URL) {
        sources.removeValue(forKey: folder)?.cancel()
        if scoped.remove(folder) != nil { folder.stopAccessingSecurityScopedResource() }
    }

    private func handle(_ step: FolderWatch<ContinuousClock.Instant>.Step) {
        for folder in step.gone {
            // The model already counts it unwatchable; only the source and the access go.
            release(folder)
            onGone(folder)
        }
        if !step.run.isEmpty { onRun(step.run) }
        check?.cancel()
        check = step.next.map { next in
            Task { [weak self, clock] in
                try? await clock.sleep(until: next, tolerance: .milliseconds(100))
                guard !Task.isCancelled, let self else { return }
                handle(model.check(at: clock.now))
            }
        }
    }

    /// Whether Scrunch wrote `file` and it is as Scrunch left it: it has the Shrunk mark, or it
    /// is an original that Restore put back beside a converted file (#159). A watched folder
    /// does not run it.
    nonisolated static func isScrunchsOwn(_ file: URL) -> Bool {
        ShrunkMark.isMarked(file) || ShrunkMark.isRestored(file)
    }

    /// What `file`'s first bytes say it is (#124), as a drop reads them (`CopiedFile`); nil when
    /// it cannot be read or is no format Scrunch knows.
    nonisolated static func signature(_ file: URL) -> ImageType? {
        guard let opened = CopiedFile.openRegularFile(file),
              let head = try? opened.handle.read(upToCount: CopiedFile.signatureLength) else { return nil }
        return ImageType(signatureOf: head)
    }

    /// The entries at `folder`'s top level; nil when it is gone. Reads names, sizes and dates
    /// only, never a file's bytes.
    nonisolated static func list(_ folder: URL) -> [FolderWatch<ContinuousClock.Instant>.Entry]? {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: keys, options: []
        ) else { return nil }
        return urls.map { url in
            let values = try? url.resourceValues(forKeys: Set(keys))
            return .init(
                name: url.lastPathComponent, isFile: values?.isRegularFile ?? false, size: Int64(values?.fileSize ?? 0),
                modified: values?.contentModificationDate ?? .distantPast
            )
        }
    }
}

/// What the menu and Settings say about the **Watched folders** (#108).
public enum WatchedFolders {
    /// The files a watched folder shrinks, for Settings' caption and the "Add…" picker's message.
    public static let newFiles =
        "New PNG, JPEG, HEIC, WebP, AVIF, TIFF and GIF images, PDF files, WAV, AIFF and FLAC sounds, and MOV videos"

    /// The warning row for a watched folder that cannot be found.
    public static let notFoundNotice = WarningNotice(
        title: "Folder not found",
        detail: "New images in it are not shrunk. Remove it, or add the folder again."
    )

    /// The menu's status line while automatic mode is paused and a folder is watched.
    public static let pausedStatus = "Watched folders paused"
}
