import Foundation
import ScrunchEngine
import Testing

@Suite struct EngineBindingTests {
    @Test func compressiblePNGComesBackSmallerThroughTheBinding() throws {
        let result = try optimize(input: Fixture.compressible, options: OptimizeOptions(quality: .lossless, timeBudgetMs: nil))

        #expect(result.bytes.count < Fixture.compressible.count)
        #expect(result.report.changed)
        #expect(result.report.inputSize == UInt64(Fixture.compressible.count))
        #expect(result.report.outputSize == UInt64(result.bytes.count))
    }

    @Test func invalidInputThrowsAnEngineError() {
        #expect(throws: EngineError.self) {
            try optimize(input: Data("not a png".utf8), options: OptimizeOptions(quality: .lossless, timeBudgetMs: nil))
        }
    }
}
