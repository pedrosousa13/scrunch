import Foundation
import ScrunchCore
import Synchronization
import Testing

/// A wall clock that moves only when a test sets it.
final class TestDate: Sendable {
    private let current = Mutex(Date(timeIntervalSinceReferenceDate: 800_000_000))

    var now: Date { current.withLock { $0 } }
    func advance(by seconds: TimeInterval) { current.withLock { $0 += seconds } }
}

/// A history directory in a fresh temporary folder, removed after the test.
private func withHistoryDirectory(_ body: (URL) async throws -> Void) async rethrows {
    let parent = FileManager.default.temporaryDirectory.appending(path: "scrunch-history-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: parent) }
    try await body(parent.appending(path: "History"))
}

/// Every file under `directory`, by name; empty when the directory is absent.
private func files(in directory: URL) -> Set<String> {
    Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
}

private let original = Data(repeating: 7, count: 1_000)
private let optimized = Data(repeating: 3, count: 200)

@Suite struct HistoryStoreTests {
    private let date = TestDate()

    private func store(
        _ directory: URL, retention: HistoryRetention = .sevenDays, maximumSize: Int = 500_000_000
    ) -> HistoryStore {
        HistoryStore(directory: directory, limits: HistoryLimits(retention: retention, maximumSize: maximumSize)) { [date] in date.now }
    }

    /// History with shrunk copies next to it, as the app keeps them (#88): `copies` is where a
    /// copied file's original is rebuilt.
    private func storeWithCopies(_ directory: URL) -> (history: HistoryStore, copies: ShrunkCopyStore) {
        let copies = ShrunkCopyStore(directory: directory.deletingLastPathComponent().appending(path: "Copies"))
        let history = HistoryStore(
            directory: directory, limits: HistoryLimits(retention: .sevenDays, maximumSize: 500_000_000), copies: copies
        ) { [date] in date.now }
        return (history, copies)
    }

    /// Writes `original` to "Screenshot.png" next to the History folder, as a copied image file.
    private func writeCopiedFile(nextTo directory: URL) throws -> URL {
        let file = directory.deletingLastPathComponent().appending(path: "Screenshot.png")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try original.write(to: file)
        return file
    }

    /// Records a run that shrank the copied image file `file`.
    private func recordCopiedFile(_ store: HistoryStore, _ file: URL) async -> HistoryEntry? {
        await store.record(
            original: original, originalType: .png, optimized: optimized, optimizedType: .png, preset: .balanced, originalFile: file
        )
    }

    @discardableResult
    private func record(_ store: HistoryStore, preset: QualityPreset = .balanced) async -> HistoryEntry? {
        await store.record(original: original, originalType: .png, optimized: optimized, optimizedType: .png, preset: preset)
    }

    /// Writes an index from before entries knew about HDR (#13), with one entry and its data.
    @discardableResult
    private func writeIndexFromBeforeHDR(in directory: URL) throws -> UUID {
        let id = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!
        let index = """
        [{"id":"\(id.uuidString)","date":800000000,"preset":"balanced","originalType":"public.png",\
        "originalSize":1000,"optimizedType":"public.png","optimizedSize":200}]
        """
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(index.utf8).write(to: directory.appending(path: "index.json"))
        try original.write(to: directory.appending(path: "\(id.uuidString).original"))
        try optimized.write(to: directory.appending(path: "\(id.uuidString).optimized"))
        return id
    }

    @Test func aRecordedEntrySurvivesAReload() async throws {
        try await withHistoryDirectory { directory in
            let entry = try #require(await record(store(directory), preset: .smallest))

            let reloaded = store(directory)

            #expect(await reloaded.pruneAndList() == [entry])
            #expect(entry.originalSize == 1_000)
            #expect(entry.optimizedSize == 200)
            #expect(entry.preset == .smallest)
            #expect(entry.date == date.now)
            #expect(await reloaded.originalData(of: entry) == original)
            #expect(await reloaded.optimizedData(of: entry) == optimized)
        }
    }

    /// An index written before entries knew about HDR (#13) still lists every entry, unchanged.
    @Test func anIndexWrittenBeforeTheHDRFieldListsItsEntriesUnchanged() async throws {
        try await withHistoryDirectory { directory in
            let id = try writeIndexFromBeforeHDR(in: directory)

            let entries = await store(directory).pruneAndList()

            #expect(entries == [HistoryEntry(
                id: id, date: Date(timeIntervalSinceReferenceDate: 800_000_000), preset: .balanced, originalType: .png,
                originalSize: 1_000, optimizedType: .png, optimizedSize: 200
            )])
            #expect(entries.first?.hdr == nil)
            #expect(entries.first?.backup == nil)
            #expect(entries.first?.isFromCopiedFile == false)
        }
    }

    /// An entry from an index written before the copied-file flag (#88) is an image entry, so
    /// Restore puts its image back, even with copies.
    @Test func anOldIndexEntryRestoresItsImage() async throws {
        try await withHistoryDirectory { directory in
            try writeIndexFromBeforeHDR(in: directory)
            let (history, _) = storeWithCopies(directory)
            let entry = try #require(await history.pruneAndList().first)
            let pasteboard = FakePasteboard(png: Fixture.minimal)

            #expect(await history.copyOriginal(of: entry, to: pasteboard) == .restored)
            #expect(await pasteboard.contents?.first?.first == PasteboardEntry(type: "public.png", data: original))
        }
    }

    /// A HEIC entry (#161) is stored under its type identifier and survives a reload.
    @Test func aHEICEntrySurvivesAReloadUnderItsTypeIdentifier() async throws {
        try await withHistoryDirectory { directory in
            let recorded = try #require(await store(directory).record(
                original: original, originalType: .heic, optimized: optimized, optimizedType: .heic, preset: .balanced
            ))

            #expect(await store(directory).pruneAndList() == [recorded])
            let index = try String(decoding: Data(contentsOf: directory.appending(path: "index.json")), as: UTF8.self)
            #expect(index.contains(#""originalType":"public.heic""#))
        }
    }

    /// A TIFF entry (#164) is stored under its type identifier and survives a reload.
    @Test func aTIFFEntrySurvivesAReloadUnderItsTypeIdentifier() async throws {
        try await withHistoryDirectory { directory in
            let recorded = try #require(await store(directory).record(
                original: original, originalType: .tiff, optimized: optimized, optimizedType: .tiff, preset: .lossless
            ))

            #expect(await store(directory).pruneAndList() == [recorded])
            let index = try String(decoding: Data(contentsOf: directory.appending(path: "index.json")), as: UTF8.self)
            #expect(index.contains(#""originalType":"public.tiff""#))
        }
    }

    /// An entry of a type this version does not know, as a later version may write (#161), does
    /// not take the other entries with it: they are still listed.
    @Test func anEntryOfAnUnknownTypeLeavesTheOtherEntriesListed() async throws {
        try await withHistoryDirectory { directory in
            let (known, unknown) = (UUID(), UUID())
            let index = """
            [{"id":"\(unknown.uuidString)","date":800000000,"preset":"balanced","originalType":"public.jpeg-xl",\
            "originalSize":1000,"optimizedType":"public.jpeg-xl","optimizedSize":200},\
            {"id":"\(known.uuidString)","date":800000000,"preset":"balanced","originalType":"public.png",\
            "originalSize":1000,"optimizedType":"public.png","optimizedSize":200}]
            """
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(index.utf8).write(to: directory.appending(path: "index.json"))
            for id in [known, unknown] {
                try original.write(to: directory.appending(path: "\(id.uuidString).original"))
                try optimized.write(to: directory.appending(path: "\(id.uuidString).optimized"))
            }

            let entries = await store(directory).pruneAndList()

            #expect(entries.map(\.id) == [known])
        }
    }

    @Test func anHDREntryKeepsItsHDROutcomeAcrossAReload() async throws {
        try await withHistoryDirectory { directory in
            let recorded = try #require(await store(directory).record(
                original: original, originalType: .jpeg, optimized: original, optimizedType: .jpeg, preset: .balanced, hdr: .lost
            ))

            #expect(await store(directory).pruneAndList() == [recorded])
            #expect(recorded.hdr == .lost)
        }
    }

    /// Compare's line (#153) reads the score of the result from History.
    @Test func anEntryKeepsItsScoreAcrossAReload() async throws {
        try await withHistoryDirectory { directory in
            let recorded = try #require(await store(directory).record(
                original: original, originalType: .png, optimized: optimized, optimizedType: .png, preset: .balanced, score: 84.2
            ))

            #expect(await store(directory).pruneAndList() == [recorded])
            #expect(recorded.score == 84.2)
        }
    }

    /// An index written before entries had a score (#153), with every field it had then, still
    /// lists its entries, with no score: Compare shows the preset's verdict for them.
    @Test func anIndexWrittenBeforeTheScoreListsItsEntriesWithNoScore() async throws {
        try await withHistoryDirectory { directory in
            let id = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!
            let index = """
            [{"id":"\(id.uuidString)","date":800000000,"preset":"smallest","originalType":"public.png",\
            "originalSize":1000,"optimizedType":"public.png","optimizedSize":200,"hdr":"kept","copiedFile":true}]
            """
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(index.utf8).write(to: directory.appending(path: "index.json"))

            let entries = await store(directory).pruneAndList()

            #expect(entries == [HistoryEntry(
                id: id, date: Date(timeIntervalSinceReferenceDate: 800_000_000), preset: .smallest, originalType: .png,
                originalSize: 1_000, optimizedType: .png, optimizedSize: 200, hdr: .kept, isFromCopiedFile: true
            )])
            #expect(entries.first?.score == nil)
        }
    }

    @Test func atLaunchExpiredEntriesAreDeletedFromDisk() async throws {
        try await withHistoryDirectory { directory in
            let old = try #require(await record(store(directory, retention: .oneDay)))
            date.advance(by: 20 * 3_600)
            let recent = try #require(await record(store(directory, retention: .oneDay)))
            date.advance(by: 5 * 3_600)

            let relaunched = store(directory, retention: .oneDay)

            #expect(await relaunched.pruneAndList() == [recent])
            #expect(files(in: directory) == ["index.json", "\(recent.id).original", "\(recent.id).optimized"])
            #expect(await relaunched.originalData(of: old) == nil)
        }
    }

    @Test func aShorterRetentionDeletesExpiredEntriesFromDiskAtOnce() async throws {
        try await withHistoryDirectory { directory in
            let history = store(directory, retention: .thirtyDays)
            await record(history)
            date.advance(by: 3 * 86_400)
            let recent = try #require(await record(history))

            await history.apply(HistoryLimits(retention: .oneDay, maximumSize: 500_000_000))

            #expect(await history.pruneAndList() == [recent])
            #expect(files(in: directory) == ["index.json", "\(recent.id).original", "\(recent.id).optimized"])
        }
    }

    @Test func whileTheAppRunsAPruneDeletesWhatExpiredFromDisk() async throws {
        try await withHistoryDirectory { directory in
            let history = store(directory, retention: .oneDay)
            let old = try #require(await record(history))
            date.advance(by: 20 * 3_600)
            let recent = try #require(await record(history))
            date.advance(by: 5 * 3_600)

            // The same store, with no new run and no settings change: the hourly prune.
            #expect(await history.pruneAndList() == [recent])
            #expect(files(in: directory) == ["index.json", "\(recent.id).original", "\(recent.id).optimized"])
            #expect(await history.originalData(of: old) == nil)
        }
    }

    @Test func untilIClearItKeepsOldEntries() async throws {
        try await withHistoryDirectory { directory in
            let entry = try #require(await record(store(directory, retention: .untilCleared)))
            date.advance(by: 400 * 86_400)

            #expect(await store(directory, retention: .untilCleared).pruneAndList() == [entry])
        }
    }

    @Test func overTheMaximumSizeTheOldestEntriesAreDeletedFromDiskFirst() async throws {
        try await withHistoryDirectory { directory in
            // Each entry keeps 1,200 bytes; three fit in 3,000 only after the oldest goes.
            let history = store(directory, maximumSize: 3_000)
            let oldest = try #require(await record(history))
            date.advance(by: 60)
            let middle = try #require(await record(history))
            date.advance(by: 60)
            let newest = try #require(await record(history))

            #expect(await history.pruneAndList() == [newest, middle])
            #expect(!files(in: directory).contains("\(oldest.id).original"))
            #expect(!files(in: directory).contains("\(oldest.id).optimized"))
            #expect(await history.originalData(of: middle) == original)
        }
    }

    @Test func aSmallerMaximumSizeDeletesTheOldestFromDiskAtOnce() async throws {
        try await withHistoryDirectory { directory in
            let history = store(directory)
            await record(history)
            date.advance(by: 60)
            let newest = try #require(await record(history))

            await history.apply(HistoryLimits(retention: .sevenDays, maximumSize: 1_500))

            #expect(await history.pruneAndList() == [newest])
            #expect(files(in: directory) == ["index.json", "\(newest.id).original", "\(newest.id).optimized"])
        }
    }

    @Test func theMaximumSizeAlsoAppliesAtLaunch() async throws {
        try await withHistoryDirectory { directory in
            await record(store(directory))
            date.advance(by: 60)
            let newest = try #require(await record(store(directory)))

            let relaunched = store(directory, maximumSize: 1_500)

            #expect(await relaunched.pruneAndList() == [newest])
            #expect(files(in: directory) == ["index.json", "\(newest.id).original", "\(newest.id).optimized"])
        }
    }

    @Test func withHistoryOffARunStoresNothingOnDisk() async {
        await withHistoryDirectory { directory in
            let history = store(directory, retention: .off)

            let entry = await record(history)

            #expect(entry == nil)
            #expect(await history.pruneAndList() == [])
            #expect(!FileManager.default.fileExists(atPath: directory.path))
        }
    }

    @Test func turningHistoryOffDeletesEverythingAlreadyStored() async {
        await withHistoryDirectory { directory in
            let history = store(directory)
            await record(history)
            await record(history)

            await history.apply(HistoryLimits(retention: .off, maximumSize: 500_000_000))

            #expect(await history.pruneAndList() == [])
            #expect(!FileManager.default.fileExists(atPath: directory.path))
            // Also at launch: a store that starts with Off deletes what an older run left.
            await record(store(directory))
            _ = await store(directory, retention: .off).pruneAndList()
            #expect(!FileManager.default.fileExists(atPath: directory.path))
        }
    }

    @Test func deleteRemovesTheEntryAndItsFiles() async throws {
        try await withHistoryDirectory { directory in
            let history = store(directory)
            let kept = try #require(await record(history))
            let deleted = try #require(await record(history))

            await history.delete(deleted)

            #expect(await history.pruneAndList() == [kept])
            #expect(files(in: directory) == ["index.json", "\(kept.id).original", "\(kept.id).optimized"])
            #expect(await store(directory).pruneAndList() == [kept])
        }
    }

    @Test func clearRemovesEveryEntryAndEveryFile() async {
        await withHistoryDirectory { directory in
            let history = store(directory)
            await record(history)
            await record(history)

            await history.clear()

            #expect(await history.pruneAndList() == [])
            #expect(files(in: directory).isEmpty)
            #expect(await store(directory).pruneAndList() == [])
        }
    }

    @Test func anEntryStoresNoSourceAppFileNamePathOrText() async throws {
        try await withHistoryDirectory { directory in
            let entry = try #require(await record(store(directory)))

            let fields = Set(Mirror(reflecting: entry).children.compactMap(\.label))

            // Sizes, formats, the preset, the time, which HDR outcome it was (#13), the result's
            // quality score (#153), the id that names its data files, the id of the backup that
            // holds a user file's bookmark (#105), whether it came from a copied file, a flag
            // only (#88), and why a run left a file as it is, a reason only (#135). The one path: a
            // run of the scrunch command keeps its backup's id and the file's path, nil here, for
            // the command its Restore shows (#256). Nothing else.
            #expect(fields == [
                "id", "date", "preset", "originalType", "originalSize", "optimizedType", "optimizedSize", "score", "hdr",
                "backup", "copiedFile", "skipped", "commandLine",
            ])
            #expect(entry.commandLine == nil)
        }
    }

    @Test func restorePutsTheOriginalOnTheClipboardWithScrunchsMarker() async throws {
        try await withHistoryDirectory { directory in
            let history = store(directory)
            let entry = try #require(
                await history.record(original: original, originalType: .jpeg, optimized: optimized, optimizedType: .jpeg, preset: .balanced)
            )
            let pasteboard = FakePasteboard(png: Fixture.minimal)

            #expect(await history.copyOriginal(of: entry, to: pasteboard) == .restored)

            #expect(await pasteboard.contents == [[
                PasteboardEntry(type: "public.jpeg", data: original),
                PasteboardEntry(type: ClipboardPolicy.markerType, data: Data()),
            ]])
        }
    }

    @Test func copyAgainPutsTheOptimizedImageOnTheClipboardWithScrunchsMarker() async throws {
        try await withHistoryDirectory { directory in
            let history = store(directory)
            let entry = try #require(await record(history))
            let pasteboard = FakePasteboard(png: Fixture.minimal)

            #expect(await history.copyOptimized(of: entry, to: pasteboard))

            #expect(await pasteboard.contents == [[
                PasteboardEntry(type: "public.png", data: optimized),
                PasteboardEntry(type: ClipboardPolicy.markerType, data: Data()),
            ]])
        }
    }

    @Test func aDeletedEntryPutsNothingOnTheClipboard() async throws {
        try await withHistoryDirectory { directory in
            let history = store(directory)
            let entry = try #require(await record(history))
            await history.delete(entry)
            let pasteboard = FakePasteboard(png: Fixture.minimal)

            #expect(await history.copyOriginal(of: entry, to: pasteboard) == .originalMissing)
            #expect(await pasteboard.writeCount == 0)
        }
    }

    /// An entry from a copied image file (#71, #79): Restore puts the original file back, so
    /// pasting in Finder makes the file, as the menu's Restore Original does.
    @Test func restoreOfACopiedFilePutsTheOriginalFileURLOnTheClipboardWithScrunchsMarker() async throws {
        try await withHistoryDirectory { directory in
            let file = try writeCopiedFile(nextTo: directory)
            let history = store(directory)
            let entry = try #require(
                await history.record(
                    original: original, originalType: .png, optimized: optimized, optimizedType: .png, preset: .balanced, originalFile: file
                )
            )
            let pasteboard = FakePasteboard(png: Fixture.minimal)

            #expect(await history.copyOriginal(of: entry, to: pasteboard) == .restored)

            #expect(await pasteboard.contents == [[
                PasteboardEntry(type: "public.file-url", data: Data(file.absoluteString.utf8)),
                PasteboardEntry(type: ClipboardPolicy.markerType, data: Data()),
            ]])
        }
    }

    /// The copied file was moved or deleted since, and there is no shrunk copies' folder to
    /// rebuild it in (#88): its image, kept in History, goes back instead.
    @Test func restoreOfACopiedFileThatIsGonePutsTheOriginalImageBack() async throws {
        try await withHistoryDirectory { directory in
            let file = directory.deletingLastPathComponent().appending(path: "Screenshot.png")
            let history = store(directory)
            let entry = try #require(
                await history.record(
                    original: original, originalType: .png, optimized: optimized, optimizedType: .png, preset: .balanced, originalFile: file
                )
            )
            let pasteboard = FakePasteboard(png: Fixture.minimal)

            #expect(await history.copyOriginal(of: entry, to: pasteboard) == .restored)

            #expect(await pasteboard.contents == [[
                PasteboardEntry(type: "public.png", data: original),
                PasteboardEntry(type: ClipboardPolicy.markerType, data: Data()),
            ]])
        }
    }

    /// After a relaunch, a copied file's entry (#88) puts its original back as a file, rebuilt
    /// from History's copy under a generic name, so pasting in Finder still makes a file.
    @Test func afterARelaunchACopiedFilesEntryRestoresAsANewFileWithTheOriginalData() async throws {
        try await withHistoryDirectory { directory in
            let file = try writeCopiedFile(nextTo: directory)
            _ = try #require(await recordCopiedFile(storeWithCopies(directory).history, file))
            let (relaunched, copies) = storeWithCopies(directory)
            let entry = try #require(await relaunched.pruneAndList().first)
            let pasteboard = FakePasteboard(png: Fixture.minimal)

            #expect(entry.isFromCopiedFile)
            #expect(await relaunched.copyOriginal(of: entry, to: pasteboard) == .restoredAsNewFile)

            let item = try #require(await pasteboard.contents?.first)
            #expect(item.map(\.type) == ["public.file-url", ClipboardPolicy.markerType])
            let rebuilt = try #require(URL(string: String(decoding: item[0].data, as: UTF8.self)))
            #expect(rebuilt != file)
            #expect(rebuilt.lastPathComponent == "Original.png")
            #expect(rebuilt.path(percentEncoded: false).hasPrefix(copies.directory.path(percentEncoded: false)))
            #expect(try Data(contentsOf: rebuilt) == original)
        }
    }

    /// The copied file was moved or deleted while Scrunch runs (#88): its original is rebuilt
    /// as a new file, as after a relaunch.
    @Test func aCopiedFileThatIsGoneRestoresAsANewFileWithTheOriginalData() async throws {
        try await withHistoryDirectory { directory in
            let file = directory.deletingLastPathComponent().appending(path: "Screenshot.png")
            let history = storeWithCopies(directory).history
            let entry = try #require(await recordCopiedFile(history, file))
            let pasteboard = FakePasteboard(png: Fixture.minimal)

            #expect(await history.copyOriginal(of: entry, to: pasteboard) == .restoredAsNewFile)

            let item = try #require(await pasteboard.contents?.first)
            let rebuilt = try #require(URL(string: String(decoding: item[0].data, as: UTF8.self)))
            #expect(rebuilt.lastPathComponent == "Original.png")
            #expect(try Data(contentsOf: rebuilt) == original)
        }
    }

    /// While the copied file is still there, Restore puts that file back, not a rebuilt one.
    @Test func aCopiedFileStillThereRestoresAsItselfEvenWithCopies() async throws {
        try await withHistoryDirectory { directory in
            let file = try writeCopiedFile(nextTo: directory)
            let (history, copies) = storeWithCopies(directory)
            let entry = try #require(await recordCopiedFile(history, file))
            let pasteboard = FakePasteboard(png: Fixture.minimal)

            #expect(await history.copyOriginal(of: entry, to: pasteboard) == .restored)

            #expect(await pasteboard.contents == [[
                PasteboardEntry(type: "public.file-url", data: Data(file.absoluteString.utf8)),
                PasteboardEntry(type: ClipboardPolicy.markerType, data: Data()),
            ]])
            #expect(!copies.hasCopies)
        }
    }

    /// An entry from a copied image, not a file, restores its image even with copies (#88).
    @Test func anImageEntryRestoresItsImageEvenWithCopies() async throws {
        try await withHistoryDirectory { directory in
            let (history, copies) = storeWithCopies(directory)
            let entry = try #require(await record(history))
            let pasteboard = FakePasteboard(png: Fixture.minimal)

            #expect(!entry.isFromCopiedFile)
            #expect(await history.copyOriginal(of: entry, to: pasteboard) == .restored)

            #expect(await pasteboard.contents == [[
                PasteboardEntry(type: "public.png", data: original),
                PasteboardEntry(type: ClipboardPolicy.markerType, data: Data()),
            ]])
            #expect(!copies.hasCopies)
        }
    }

    /// A copied file's entry whose original is gone from disk writes nothing (#88).
    @Test func aCopiedFilesEntryWithItsOriginalGoneWritesNothing() async throws {
        try await withHistoryDirectory { directory in
            let file = directory.deletingLastPathComponent().appending(path: "Screenshot.png")
            _ = try #require(await recordCopiedFile(storeWithCopies(directory).history, file))
            let (relaunched, copies) = storeWithCopies(directory)
            let entry = try #require(await relaunched.pruneAndList().first)
            try FileManager.default.removeItem(at: directory.appending(path: "\(entry.id.uuidString).original"))
            let pasteboard = FakePasteboard(png: Fixture.minimal)

            #expect(await relaunched.copyOriginal(of: entry, to: pasteboard) == .originalMissing)

            #expect(await pasteboard.writeCount == 0)
            #expect(!copies.hasCopies)
        }
    }

    /// The file's path is kept in memory only, never on disk (privacy rule in
    /// docs/design/README.md): after a relaunch, a copied file's entry restores from History's
    /// copy, never from that path.
    @Test func aCopiedFilesPathIsNotKeptOnDisk() async throws {
        try await withHistoryDirectory { directory in
            let file = try writeCopiedFile(nextTo: directory)
            let entry = try #require(
                await store(directory).record(
                    original: original, originalType: .png, optimized: optimized, optimizedType: .png, preset: .balanced, originalFile: file
                )
            )
            let pasteboard = FakePasteboard(png: Fixture.minimal)

            #expect(await store(directory).copyOriginal(of: entry, to: pasteboard) == .restored)

            #expect(await pasteboard.contents?.first?.first == PasteboardEntry(type: "public.png", data: original))
            for name in files(in: directory) {
                let data = try Data(contentsOf: directory.appending(path: name))
                #expect(!String(decoding: data, as: UTF8.self).contains("Screenshot"), "\(name) names the file")
            }
        }
    }

    @Test func aThumbnailIsMadeOnceFromTheOptimizedImageKeptOnDiskAndDeletedWithItsEntry() async throws {
        try await withHistoryDirectory { directory in
            let history = store(directory)
            let entry = try #require(await record(history))
            let decoded = Mutex<[Data]>([])
            // A 680 x 500 opaque red image, as the decoder helper would return it.
            let decode: @Sendable (Data) async throws -> DecodedImage = { data in
                decoded.withLock { $0.append(data) }
                return DecodedImage(width: 680, height: 500, rgba: Data([255, 0, 0, 255].repeated(680 * 500)))
            }

            let first = try #require(await history.thumbnail(of: entry, decode: decode))
            let again = await store(directory).thumbnail(of: entry, decode: decode)

            #expect(decoded.withLock { $0 } == [optimized])
            #expect(first.width == 68 && first.height == 50)
            #expect(first.rgba == Data([255, 0, 0, 255].repeated(68 * 50)))
            #expect(again == first)
            #expect(files(in: directory).contains("\(entry.id).thumbnail"))

            await history.delete(entry)

            #expect(files(in: directory) == ["index.json"])
        }
    }

    @Test func writesHandedOffWithoutWaitingLandOnDiskInOrder() async {
        await withHistoryDirectory { directory in
            let history = store(directory)
            for preset in [QualityPreset.lossless, .balanced, .smallest] {
                history.recordLater(original: original, originalType: .png, optimized: optimized, optimizedType: .png, preset: preset)
            }

            await history.finishWrites()

            #expect(await store(directory).pruneAndList().map(\.preset) == [.smallest, .balanced, .lossless])
        }
    }

    /// Compare in the capsule (#51) opens the run's entry, even when clicked before the write lands.
    @Test func aRunsEntryIsFoundRightAfterItsWriteIsHandedOff() async throws {
        try await withHistoryDirectory { directory in
            let history = store(directory)
            let id = try #require(
                history.recordLater(original: original, originalType: .png, optimized: optimized, optimizedType: .png, preset: .smallest)
            )

            let entry = try #require(await history.entry(id))

            #expect(entry.id == id)
            #expect(entry.preset == .smallest)
            #expect(await history.pruneAndList() == [entry])
        }
    }

    @Test func aRunsEntryIsNotFoundOnceDeletedClearedOrPruned() async throws {
        try await withHistoryDirectory { directory in
            let history = store(directory, retention: .oneDay)
            func recordRun() throws -> HistoryEntry.ID {
                try #require(
                    history.recordLater(original: original, originalType: .png, optimized: optimized, optimizedType: .png, preset: .balanced)
                )
            }

            let deleted = try recordRun()
            await history.delete(try #require(await history.entry(deleted)))
            #expect(await history.entry(deleted) == nil)

            let pruned = try recordRun()
            #expect(await history.entry(pruned) != nil)
            date.advance(by: 25 * 3_600)
            _ = await history.pruneAndList()
            #expect(await history.entry(pruned) == nil)

            let cleared = try recordRun()
            #expect(await history.entry(cleared) != nil)
            await history.clear()
            #expect(await history.entry(cleared) == nil)
        }
    }

    /// The capsule looks its run up on show and on click; only a prune deletes from disk.
    @Test func aLookupDeletesNothingFromDisk() async throws {
        try await withHistoryDirectory { directory in
            let history = store(directory, retention: .oneDay)
            let old = try #require(await record(history))
            date.advance(by: 25 * 3_600)

            _ = await history.entry(old.id)

            #expect(files(in: directory) == ["index.json", "\(old.id).original", "\(old.id).optimized"])
        }
    }

    @Test func withHistoryOffARunHasNoEntry() async {
        await withHistoryDirectory { directory in
            let history = store(directory, retention: .off)

            let id = history.recordLater(original: original, originalType: .png, optimized: optimized, optimizedType: .png, preset: .balanced)

            #expect(id == nil)
        }
    }

    @Test func aStrayImageFileNoEntryNamesIsDeletedOnLoadAndOnPrune() async throws {
        try await withHistoryDirectory { directory in
            let history = store(directory)
            let entry = try #require(await record(history))
            let stray = directory.appending(path: "\(UUID().uuidString).original")
            try original.write(to: stray)

            #expect(await store(directory).pruneAndList() == [entry])
            #expect(files(in: directory) == ["index.json", "\(entry.id).original", "\(entry.id).optimized"])

            try original.write(to: stray)
            #expect(await history.pruneAndList() == [entry])
            #expect(files(in: directory) == ["index.json", "\(entry.id).original", "\(entry.id).optimized"])
        }
    }

    @Test func aCorruptIndexLeavesNoImageFilesBehind() async throws {
        try await withHistoryDirectory { directory in
            let history = store(directory)
            await record(history)
            await record(history)
            try Data("not json".utf8).write(to: directory.appending(path: "index.json"))

            #expect(await store(directory).pruneAndList() == [])
            #expect(files(in: directory).subtracting(["index.json"]).isEmpty)
        }
    }

    @Test func whenTheIndexCannotBeSavedARunRecordsNothingAndLeavesNoFiles() async throws {
        try await withHistoryDirectory { directory in
            // A folder where the index file should be: writing the index fails.
            try FileManager.default.createDirectory(at: directory.appending(path: "index.json"), withIntermediateDirectories: true)
            let history = store(directory)

            let entry = await record(history)

            #expect(entry == nil)
            #expect(await history.pruneAndList() == [])
            #expect(files(in: directory) == ["index.json"])
        }
    }

    @Test func thumbnailsCountTowardTheMaximumSize() async throws {
        try await withHistoryDirectory { directory in
            // Two entries keep 2,400 bytes of images: they fit in 3,000 only without thumbnails.
            let history = store(directory, maximumSize: 3_000)
            let oldest = try #require(await record(history))
            _ = await history.thumbnail(of: oldest) { _ in
                DecodedImage(width: 20, height: 20, rgba: Data(repeating: 255, count: 20 * 20 * 4))
            }
            date.advance(by: 60)

            let newest = try #require(await record(history))

            #expect(await history.pruneAndList() == [newest])
            #expect(!files(in: directory).contains("\(oldest.id).thumbnail"))
        }
    }

    @Test func aVeryWideImageGetsAThumbnailThatFitsBothWays() async throws {
        try await withHistoryDirectory { directory in
            let history = store(directory)
            let entry = try #require(await record(history))

            let thumbnail = try #require(await history.thumbnail(of: entry) { _ in
                DecodedImage(width: 10_000, height: 100, rgba: Data(repeating: 255, count: 10_000 * 100 * 4))
            })

            #expect(thumbnail.width <= 68 && thumbnail.height <= 50)
            #expect(thumbnail.width == 68)
        }
    }

    @Test func transparentPixelsAddNoDarkFringeToAThumbnail() async throws {
        try await withHistoryDirectory { directory in
            let history = store(directory)
            let entry = try #require(await record(history))
            // 136 x 100: every other pixel opaque red, the rest fully transparent black.
            let red: [UInt8] = [255, 0, 0, 255], clear: [UInt8] = [0, 0, 0, 0]
            let pixels: [UInt8] = (0..<(136 * 100)).flatMap { $0 % 2 == 0 ? red : clear }

            let thumbnail = try #require(await history.thumbnail(of: entry) { _ in
                DecodedImage(width: 136, height: 100, rgba: Data(pixels))
            })

            #expect(thumbnail.width == 68 && thumbnail.height == 50)
            // Each 2 x 2 block is half red, half transparent: red at half opacity, not dark red.
            #expect(Array(thumbnail.rgba.prefix(4)) == [255, 0, 0, 127])
        }
    }
}

private extension Array {
    func repeated(_ count: Int) -> [Element] { Array((0..<count).map { _ in self }.joined()) }
}

/// Which buttons a Recent row shows (#178): Restore and Copy for a file Scrunch shrank in place,
/// only Copy for a clipboard result.
@Suite struct HistoryEntryRestoresFileTests {
    private func entry(backup: BackupStore.ID?) -> HistoryEntry {
        HistoryEntry(
            id: UUID(), date: Date(timeIntervalSinceReferenceDate: 800_000_000), preset: .balanced, originalType: .png,
            originalSize: 2_400_000, optimizedType: .png, optimizedSize: 380_000, backup: backup
        )
    }

    @Test func anEntryWithABackupRestoresAFile() {
        #expect(entry(backup: UUID()).restoresFile)
    }

    @Test func aClipboardResultRestoresNoFile() {
        #expect(!entry(backup: nil).restoresFile)
    }
}
