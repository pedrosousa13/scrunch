import Foundation
import ScrunchEngine
import Testing

@Suite struct EngineBindingTests {
    @Test func compressiblePNGComesBackSmallerThroughTheBinding() throws {
        let result = try optimize(input: Fixture.compressible, options: OptimizeOptions(quality: .lossless, timeBudgetMs: nil, pureRustPng: false, ownPngQuantizer: false, pureRustWebp: false, pureRustJpeg: false))

        #expect(result.bytes.count < Fixture.compressible.count)
        #expect(result.report.changed)
        #expect(result.report.inputSize == UInt64(Fixture.compressible.count))
        #expect(result.report.outputSize == UInt64(result.bytes.count))
    }

    /// Callers that leave out the metadata policy get the engine's default: no location, no other metadata.
    @Test func optionsRemoveLocationAndOtherMetadataByDefault() {
        let options = OptimizeOptions(quality: .balanced, pureRustPng: false, ownPngQuantizer: false, pureRustWebp: false, pureRustJpeg: false)

        #expect(options.metadata == MetadataPolicy(removeLocation: true, keepOther: false))
    }

    @Test func invalidInputThrowsAnEngineError() {
        #expect(throws: EngineError.self) {
            try optimize(input: Data("not a png".utf8), options: OptimizeOptions(quality: .lossless, timeBudgetMs: nil, pureRustPng: false, ownPngQuantizer: false, pureRustWebp: false, pureRustJpeg: false))
        }
    }
}
