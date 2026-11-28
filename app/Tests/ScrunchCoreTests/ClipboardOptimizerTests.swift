import Foundation
import ScrunchCore
import Testing

@MainActor
final class FakePasteboard: Pasteboard {
    private(set) var png: Data?
    private(set) var writeCount = 0
    private(set) var changeCount = 0
    /// Simulates another app copying this PNG right after the optimizer reads the pasteboard.
    var copiedByAnotherAppAfterRead: Data?

    init(png: Data?) { self.png = png }

    func readPNG() -> Data? {
        defer {
            if let other = copiedByAnotherAppAfterRead {
                png = other
                changeCount += 1
            }
        }
        return png
    }

    func writePNG(_ data: Data) {
        png = data
        writeCount += 1
        changeCount += 1
    }
}

@MainActor
@Suite struct ClipboardOptimizerTests {
    @Test func pngIsReplacedWhenTheEngineShrinksIt() async throws {
        let pasteboard = FakePasteboard(png: Fixture.compressible)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard).run()

        let written = try #require(pasteboard.png)
        #expect(written.count < Fixture.compressible.count)
        #expect(pasteboard.writeCount == 1)
        #expect(outcome == .replaced(before: Fixture.compressible.count, after: written.count))
    }

    @Test func pngIsLeftUntouchedWhenItDoesNotGetSmaller() async {
        let pasteboard = FakePasteboard(png: Fixture.minimal)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard).run()

        #expect(pasteboard.png == Fixture.minimal)
        #expect(pasteboard.writeCount == 0)
        #expect(outcome == .notSmaller(size: Fixture.minimal.count))
    }

    @Test func nothingHappensWhenThereIsNoPNG() async {
        let pasteboard = FakePasteboard(png: nil)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard).run()

        #expect(pasteboard.png == nil)
        #expect(pasteboard.writeCount == 0)
        #expect(outcome == .noPNG)
    }

    @Test func corruptPNGDataIsLeftUntouchedAndTheEngineErrorIsKept() async throws {
        let corrupt = Data("not really a png".utf8)
        let pasteboard = FakePasteboard(png: corrupt)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard).run()

        #expect(pasteboard.png == corrupt)
        #expect(pasteboard.writeCount == 0)
        guard case let .failed(reason) = outcome else {
            Issue.record("expected .failed, got \(outcome)")
            return
        }
        #expect(!reason.isEmpty)
    }

    @Test func aNewCopyDuringOptimizationIsNotOverwritten() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)
        pasteboard.copiedByAnotherAppAfterRead = Fixture.minimal

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard).run()

        #expect(pasteboard.png == Fixture.minimal)
        #expect(pasteboard.writeCount == 0)
        #expect(outcome == .clipboardChanged)
    }
}
