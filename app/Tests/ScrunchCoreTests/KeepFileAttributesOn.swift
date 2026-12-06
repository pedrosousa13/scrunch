import Foundation
import ScrunchCore

// The app always passes the user's "Keep file dates and tags" setting (#110); these let tests
// that are not about it leave it at its default, on.

extension BackupStore {
    /// `backUp` with "Keep file dates and tags" on.
    @discardableResult
    func backUp(_ file: URL, thenWrite write: (URL) throws -> Void) throws -> ID {
        try backUp(file, keepFileAttributes: true, thenWrite: write)
    }

    /// `restore` with "Keep file dates and tags" on.
    func restore(_ id: ID) -> RestoreResult {
        restore(id, keepFileAttributes: true)
    }
}

extension HistoryStore {
    /// `undo` with "Keep file dates and tags" on.
    func undo(
        _ runs: [UserFileRun], to pasteboard: any Pasteboard, orElse restoreClipboard: @Sendable () async -> Bool
    ) async -> RestoreResult {
        await undo(runs, keepFileAttributes: true, to: pasteboard, orElse: restoreClipboard)
    }

    /// `copyOriginal` with "Keep file dates and tags" on.
    func copyOriginal(of entry: HistoryEntry, to pasteboard: any Pasteboard) async -> RestoreResult {
        await copyOriginal(of: entry, keepFileAttributes: true, to: pasteboard)
    }

    /// `restore(backup:)` with "Keep file dates and tags" on.
    func restore(backup: BackupStore.ID, originalType: ImageType, to pasteboard: any Pasteboard) async -> RestoreResult {
        await restore(backup: backup, originalType: originalType, keepFileAttributes: true, to: pasteboard)
    }
}

extension DroppedFileShrinker.Options {
    /// Options with "Keep file dates and tags" on.
    init(
        quality: QualityPreset, metadata: MetadataPolicy, shrinkHDR: Bool, pureRustPNG: Bool, ownPNGQuantizer: Bool,
        pureRustJPEG: Bool, destination: ShrunkFileDestination
    ) {
        self.init(
            quality: quality, metadata: metadata, shrinkHDR: shrinkHDR, pureRustPNG: pureRustPNG,
            ownPNGQuantizer: ownPNGQuantizer, pureRustJPEG: pureRustJPEG, keepFileAttributes: true, destination: destination
        )
    }
}

extension DroppedFileShrinker {
    /// `enqueue` writing in place, the default "Save shrunk files" (#109).
    @discardableResult
    func enqueue(
        _ urls: [URL], quality: QualityPreset, metadata: MetadataPolicy, shrinkHDR: Bool, pureRustPNG: Bool,
        keepFileAttributes: Bool
    ) -> Task<Result, Never> {
        enqueue(urls, options: Options(
            quality: quality, metadata: metadata, shrinkHDR: shrinkHDR, pureRustPNG: pureRustPNG,
            ownPNGQuantizer: false, pureRustJPEG: false, keepFileAttributes: keepFileAttributes, destination: .inPlace
        ))
    }
}
