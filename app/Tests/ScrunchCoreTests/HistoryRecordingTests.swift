import Foundation
import ScrunchCore
import Testing

@Suite struct HistoryRecordingTests {
    private func withHistory(_ body: (HistoryStore) async throws -> Void) async rethrows {
        let directory = FileManager.default.temporaryDirectory.appending(path: "scrunch-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(HistoryStore(directory: directory, limits: HistoryLimits(retention: .sevenDays, maximumSize: 500_000_000)))
    }

    @Test func aRunThatShrinksTheClipboardRecordsOneEntryWithBothImages() async throws {
        try await withHistory { history in
            let pasteboard = FakePasteboard(png: Fixture.compressible)

            let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy(), history: history)
                .run(quality: .smallest)
            await history.finishWrites()

            guard case let .replaced(before, after, _, _, _) = outcome else {
                Issue.record("expected a shrink, got \(outcome)")
                return
            }
            let entries = await history.pruneAndList()
            #expect(entries.count == 1)
            let entry = try #require(entries.first)
            #expect(entry.originalSize == before)
            #expect(entry.optimizedSize == after)
            #expect(entry.originalType == .png && entry.optimizedType == .png)
            #expect(entry.preset == .smallest)
            #expect(await history.originalData(of: entry) == Fixture.compressible)
            #expect(await history.optimizedData(of: entry) == pasteboard.png)
        }
    }

    /// The capsule's Compare (#51) opens the entry of the run it shows.
    @Test func aRunThatShrinksTheClipboardNamesTheEntryItRecords() async throws {
        try await withHistory { history in
            let pasteboard = FakePasteboard(png: Fixture.compressible)
            _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy(), history: history)
                .run(quality: .balanced)

            let outcome = await ClipboardOptimizer(pasteboard: FakePasteboard(png: Fixture.compressible), engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy(), history: history)
                .run(quality: .smallest)

            let id = try #require(outcome.historyEntry, "expected a shrink that names its entry, got \(outcome)")
            let entry = try #require(await history.entry(id))
            #expect(entry.preset == .smallest)
            #expect(await history.pruneAndList().first == entry)
        }
    }

    /// Several copied files (#73): each shrunk file is an entry of its own.
    @Test func eachShrunkFileOfSeveralRecordsAnEntry() async throws {
        try await withHistory { history in
            try await withTemporaryFolder { folder in
                let files = [folder.appending(path: "a.png"), folder.appending(path: "b.jpg")]
                try Fixture.compressible.write(to: files[0])
                try Fixture.photoJPEG.write(to: files[1])

                _ = await ClipboardOptimizer(
                    pasteboard: FakePasteboard(files: files), engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy(),
                    history: history, copies: ShrunkCopyStore(directory: folder.appending(path: "Copies"))
                ).run(quality: .balanced)
                await history.finishWrites()

                let entries = await history.pruneAndList()
                #expect(entries.count == 2)
                #expect(Set(entries.map(\.originalSize)) == [Fixture.compressible.count, Fixture.photoJPEG.count])
            }
        }
    }

    /// A copied image file (#71, #79): History's Restore puts the original file back, not its
    /// image.
    @Test func restoringACopiedFilesEntryPutsTheOriginalFileBack() async throws {
        try await withHistory { history in
            try await withTemporaryFolder { folder in
                let file = folder.appending(path: "a.png")
                try Fixture.compressible.write(to: file)

                _ = await ClipboardOptimizer(
                    pasteboard: FakePasteboard(files: [file]), engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy(),
                    history: history, copies: ShrunkCopyStore(directory: folder.appending(path: "Copies"))
                ).run(quality: .balanced)
                await history.finishWrites()
                let entry = try #require(await history.pruneAndList().first)
                let pasteboard = FakePasteboard(png: Fixture.minimal)

                #expect(await history.copyOriginal(of: entry, to: pasteboard) == .restored)

                #expect(await pasteboard.files == [file])
                #expect(await pasteboard.types == [[FakePasteboard.fileURLType, ClipboardPolicy.markerType]])
            }
        }
    }

    /// A shrink in Balanced stores the engine's score of its result (#153), for Compare's line.
    @Test func aBalancedRunStoresTheScoreOfItsResult() async throws {
        try await withHistory { history in
            let outcome = await ClipboardOptimizer(
                pasteboard: FakePasteboard(jpeg: Fixture.photoJPEG), engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy(),
                history: history
            ).run(quality: .balanced)

            let id = try #require(outcome.historyEntry, "expected a shrink, got \(outcome)")
            let score = try #require(await history.entry(id)?.score)
            #expect(score >= 80 && score < 100)
        }
    }

    @Test func aJPEGRunRecordsTheJPEGs() async throws {
        try await withHistory { history in
            let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)

            _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy(), history: history).run(quality: .balanced)
            await history.finishWrites()

            let entry = try #require(await history.pruneAndList().first)
            #expect(entry.originalType == .jpeg && entry.optimizedType == .jpeg)
            #expect(await history.originalData(of: entry) == Fixture.photoJPEG)
            #expect(await history.optimizedData(of: entry) == pasteboard.image)
        }
    }

    /// A HEIC copy (#114) has History and Restore Original as a PNG or JPEG copy does: one
    /// entry with both HEICs, and Restore puts the original HEIC back on the clipboard.
    @Test(.hardwareEncoder) func aHEICRunRecordsTheHEICsAndRestorePutsTheOriginalBack() async throws {
        try await withHistory { history in
            let pasteboard = FakePasteboard(image: Fixture.photoHEIC, type: .heic)

            let outcome = await ClipboardOptimizer(
                pasteboard: pasteboard, engine: InProcessHelper().engine(), clock: TestClock(), metadata: MetadataPolicy(), history: history
            ).run(quality: .balanced)
            await history.finishWrites()

            let id = try #require(outcome.historyEntry, "expected an entry, got \(outcome)")
            let entry = try #require(await history.entry(id))
            #expect(entry.originalType == .heic && entry.optimizedType == .heic)
            #expect(entry.originalSize == Fixture.photoHEIC.count)
            #expect(await history.originalData(of: entry) == Fixture.photoHEIC)
            #expect(await history.optimizedData(of: entry) == pasteboard.image)
            let restored = FakePasteboard(png: Fixture.minimal)

            #expect(await history.copyOriginal(of: entry, to: restored) == .restored)

            #expect(await restored.contents == [[
                PasteboardEntry(type: "public.heic", data: Fixture.photoHEIC),
                PasteboardEntry(type: ClipboardPolicy.markerType, data: Data()),
            ]])
        }
    }

    @Test func aRunThatOnlyWroteTheFastResultRecordsTheFastResult() async throws {
        try await withHistory { history in
            let pasteboard = FakePasteboard(png: Fixture.compressible)
            let fast = Data(repeating: 1, count: 20)
            let engine = TwoTierEngine(fast: .changed(fast, transparent: false), final: .unchanged(.alreadyOptimal))

            _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy(), history: history).run(quality: .balanced)
            await history.finishWrites()

            let entry = try #require(await history.pruneAndList().first)
            #expect(await history.pruneAndList().count == 1)
            #expect(await history.optimizedData(of: entry) == fast)
        }
    }

    @Test func aRunThatDoesNotShrinkTheClipboardRecordsNothing() async {
        await withHistory { history in
            let pasteboard = FakePasteboard(png: Fixture.minimal)

            let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy(), history: history)
                .run(quality: .balanced)
            await history.finishWrites()

            #expect(outcome == .unchanged(size: Fixture.minimal.count, reason: .alreadyOptimal))
            #expect(await history.pruneAndList().isEmpty)
        }
    }
}
