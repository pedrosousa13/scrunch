import Foundation
import ScrunchCore
import Testing

actor FakePasteboard: Pasteboard {
    private(set) var png: Data?
    private(set) var types: [[String]]
    private(set) var writeCount = 0
    private var changeCount = 0
    /// Simulates another app copying this PNG right after the optimizer reads the item types.
    private var copiedByAnotherAppAfterTypes: Data?
    /// Simulates another app copying this PNG right after the optimizer reads the PNG.
    private var copiedByAnotherAppAfterRead: Data?

    init(png: Data?, types: [[String]] = [["public.png"]]) {
        self.png = png
        self.types = types
    }

    func copyAfterTypes(_ other: Data) { copiedByAnotherAppAfterTypes = other }
    func copyAfterRead(_ other: Data) { copiedByAnotherAppAfterRead = other }

    func itemTypes() -> (types: [[String]], changeCount: Int) {
        let result = (types, changeCount)
        if let other = copiedByAnotherAppAfterTypes { copy(other) }
        return result
    }

    func readPNG() -> (png: Data, changeCount: Int)? {
        guard let png else { return nil }
        let result = (png, changeCount)
        if let other = copiedByAnotherAppAfterRead { copy(other) }
        return result
    }

    func replacePNG(_ data: Data, ifChangeCountIs expected: Int) -> Bool {
        guard changeCount == expected else { return false }
        png = data
        types = [["public.png", ClipboardPolicy.markerType]]
        writeCount += 1
        changeCount += 1
        return true
    }

    private func copy(_ other: Data) {
        png = other
        changeCount += 1
    }
}

@Suite struct ClipboardOptimizerTests {
    @Test func pngIsReplacedWhenTheEngineShrinksIt() async throws {
        let pasteboard = FakePasteboard(png: Fixture.compressible)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine()).run()

        let written = try #require(await pasteboard.png)
        #expect(written.count < Fixture.compressible.count)
        #expect(await pasteboard.writeCount == 1)
        #expect(outcome == .replaced(before: Fixture.compressible.count, after: written.count))
    }

    @Test func pngIsLeftUntouchedWhenItDoesNotGetSmaller() async {
        let pasteboard = FakePasteboard(png: Fixture.minimal)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine()).run()

        #expect(await pasteboard.png == Fixture.minimal)
        #expect(await pasteboard.writeCount == 0)
        #expect(outcome == .notSmaller(size: Fixture.minimal.count))
    }

    @Test func nothingHappensWhenThereIsNoPNG() async {
        let pasteboard = FakePasteboard(png: nil)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine()).run()

        #expect(await pasteboard.png == nil)
        #expect(await pasteboard.writeCount == 0)
        #expect(outcome == .noPNG)
    }

    @Test func corruptPNGDataIsLeftUntouchedAndTheEngineErrorIsKept() async throws {
        let corrupt = Data("not really a png".utf8)
        let pasteboard = FakePasteboard(png: corrupt)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine()).run()

        #expect(await pasteboard.png == corrupt)
        #expect(await pasteboard.writeCount == 0)
        guard case let .failed(reason) = outcome else {
            Issue.record("expected .failed, got \(outcome)")
            return
        }
        #expect(!reason.isEmpty)
    }

    @Test func aNewCopyDuringOptimizationIsNotOverwritten() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)
        await pasteboard.copyAfterRead(Fixture.minimal)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine()).run()

        #expect(await pasteboard.png == Fixture.minimal)
        #expect(await pasteboard.writeCount == 0)
        #expect(outcome == .clipboardChanged)
    }

    @Test func automaticRunSkipsWhatThePolicySkipsWithoutTouchingTheClipboard() async {
        let pasteboard = FakePasteboard(
            png: Fixture.compressible, types: [["public.png", "org.nspasteboard.ConcealedType"]]
        )

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine())
            .runAutomatic(sourceApp: "com.example.Passwords", rules: ClipboardRules())

        #expect(outcome == .skipped(.concealed))
        #expect(await pasteboard.png == Fixture.compressible)
        #expect(await pasteboard.writeCount == 0)
    }

    @Test func automaticRunOptimizesWhatThePolicyAllows() async throws {
        let pasteboard = FakePasteboard(png: Fixture.compressible)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine())
            .runAutomatic(sourceApp: "com.apple.Preview", rules: ClipboardRules())

        let written = try #require(await pasteboard.png)
        #expect(outcome == .replaced(before: Fixture.compressible.count, after: written.count))
    }

    @Test func automaticRunLeavesACopyMadeAfterThePolicyCheckAlone() async {
        let pasteboard = FakePasteboard(png: Fixture.minimal)
        await pasteboard.copyAfterTypes(Fixture.compressible)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine())
            .runAutomatic(sourceApp: "com.apple.Preview", rules: ClipboardRules())

        #expect(outcome == .clipboardChanged)
        #expect(await pasteboard.png == Fixture.compressible)
        #expect(await pasteboard.writeCount == 0)
    }

    @Test func aCancelledRunWritesNothing() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)

        let task = Task { await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine()).run() }
        task.cancel()
        let outcome = await task.value

        #expect(outcome == .cancelled)
        #expect(await pasteboard.png == Fixture.compressible)
        #expect(await pasteboard.writeCount == 0)
    }
}
