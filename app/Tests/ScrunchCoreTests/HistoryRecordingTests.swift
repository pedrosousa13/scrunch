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

            guard case let .replaced(before, after, _) = outcome else {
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
