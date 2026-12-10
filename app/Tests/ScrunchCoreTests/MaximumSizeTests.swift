import Foundation
@testable import ScrunchCore
import Testing

/// An engine for Maximum size (#119): every image shows at `size`. The fast tier, the full search,
/// a downscale, a conversion and Fit under each answer with their own bytes, and every request is
/// recorded in order. With `refusesDownscale`, a downscale fails as for an HDR or animated image.
actor CappingEngine: Engine {
    enum Request: Equatable {
        case fast(Data)
        case optimize(Data)
        case shownSize(Data)
        case downscale(Data, crop: PixelRect?, percent: Int, longestSide: Int?, quality: QualityPreset)
        case convert(Data, to: ImageType)
        case fit(Data)
    }

    static let fast = Data(repeating: 2, count: 60)
    static let optimized = Data(repeating: 3, count: 50)
    static let capped = Data(repeating: 4, count: 40)
    static let converted = Data(repeating: 5, count: 30)
    static let fitted = Data(repeating: 6, count: 20)

    private let size: PixelSize
    private let refusesDownscale: Bool
    private(set) var requests: [Request] = []

    init(size: PixelSize, refusesDownscale: Bool = false) {
        self.size = size
        self.refusesDownscale = refusesDownscale
    }

    func optimizeFast(_ image: Data, metadata: MetadataPolicy, pureRustPNG: Bool) async throws(EngineFailure) -> OptimizeOutcome {
        requests.append(.fast(image))
        return .changed(Self.fast, transparent: false)
    }

    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?, shrinkHDR: Bool,
        pureRustPNG: Bool, ownPNGQuantizer: Bool, pureRustJPEG: Bool
    ) async throws(EngineFailure) -> OptimizeOutcome {
        requests.append(.optimize(image))
        return .changed(Self.optimized, transparent: false)
    }

    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy, pureRustPNG: Bool,
        ownPNGQuantizer: Bool, pureRustWebP: Bool, pureRustJPEG: Bool
    ) async throws(EngineFailure) -> Data {
        requests.append(.convert(image, to: format))
        return Self.converted
    }

    func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        throw .rejected("not used")
    }

    func fit(
        _ image: Data, under maxBytes: Int, quality: QualityPreset, metadata: MetadataPolicy, pureRustPNG: Bool,
        ownPNGQuantizer: Bool, pureRustJPEG: Bool
    ) async throws(EngineFailure) -> FitOutcome {
        requests.append(.fit(image))
        return .fitted(Self.fitted, downscaled: false)
    }

    func shownSize(of image: Data) async throws(EngineFailure) -> PixelSize {
        requests.append(.shownSize(image))
        return size
    }

    func downscale(
        _ image: Data, cropTo crop: PixelRect?, toPercent percent: Int, longestSide: Int?, quality: QualityPreset,
        metadata: MetadataPolicy, pureRustPNG: Bool, ownPNGQuantizer: Bool, pureRustJPEG: Bool
    ) async throws(EngineFailure) -> DownscaledImage {
        requests.append(.downscale(image, crop: crop, percent: percent, longestSide: longestSide, quality: quality))
        if refusesDownscale { throw .rejected("cannot resize the image: it is an HDR image") }
        return DownscaledImage(data: Self.capped, width: 2560, height: 1600, transparent: false)
    }
}

/// Maximum size (#119): every image Scrunch shrinks, over the limit, comes out with its longest
/// side at the limit; Off, every request to the engine is as before.
@Suite struct MaximumSizeTests {
    /// The image the tests shrink: a PNG signature, so a file of it reads as a PNG, standing for
    /// a 2880 × 1800 screenshot or whatever size the engine says it shows at.
    private static let original = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(repeating: 1, count: 92)
    private static let screenshot = PixelSize(width: 2880, height: 1800)

    private func optimizer(
        _ pasteboard: FakePasteboard, _ engine: some Engine, maximumSize: MaximumSize?, original: OriginalKeeper? = nil,
        copies: ShrunkCopyStore? = nil
    ) -> ClipboardOptimizer {
        ClipboardOptimizer(
            pasteboard: pasteboard, engine: engine, original: original, metadata: MetadataPolicy(), copies: copies,
            shrinkHDR: true, pureRustPNG: false, ownPNGQuantizer: false, pureRustJPEG: false, maximumSize: maximumSize
        )
    }

    private func withPrivateSettings(_ body: (Settings) async throws -> Void) async rethrows {
        let name = "scrunch-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        try await body(Settings(defaults: defaults))
    }

    @Test func aCopiedImageOverTheMaximumSizeIsCappedAndGetsNoFirstResult() async {
        let pasteboard = FakePasteboard(png: Self.original)
        let engine = CappingEngine(size: Self.screenshot)

        let outcome = await optimizer(pasteboard, engine, maximumSize: .pixels2560).run(quality: .balanced)

        #expect(outcome == .replaced(before: Self.original.count, after: CappingEngine.capped.count))
        // The clipboard never holds a result over the limit, not even for the first 150 ms.
        #expect(await pasteboard.writes == [CappingEngine.capped])
        #expect(await engine.requests == [
            .shownSize(Self.original),
            .downscale(Self.original, crop: nil, percent: 100, longestSide: 2560, quality: .balanced),
        ])
    }

    @Test func withMaximumSizeOffTheEngineGetsTheSameRequestsAsBefore() async {
        let pasteboard = FakePasteboard(png: Self.original)
        let engine = CappingEngine(size: Self.screenshot)

        let outcome = await optimizer(pasteboard, engine, maximumSize: nil).run(quality: .balanced)

        #expect(outcome == .replaced(before: Self.original.count, after: CappingEngine.optimized.count))
        #expect(await pasteboard.writes == [CappingEngine.fast, CappingEngine.optimized])
        #expect(await engine.requests == [.fast(Self.original), .optimize(Self.original)])
    }

    @Test func anImageAtOrUnderTheMaximumSizeShrinksAsWithNoLimit() async {
        let pasteboard = FakePasteboard(png: Self.original)
        let engine = CappingEngine(size: PixelSize(width: 1000, height: 800))

        let outcome = await optimizer(pasteboard, engine, maximumSize: .pixels2560).run(quality: .balanced)

        #expect(outcome == .replaced(before: Self.original.count, after: CappingEngine.optimized.count))
        #expect(await pasteboard.writes == [CappingEngine.fast, CappingEngine.optimized])
        #expect(await engine.requests == [.shownSize(Self.original), .fast(Self.original), .optimize(Self.original)])
    }

    /// An HDR, animated, multi-page or CMYK image, which the engine does not resize, keeps its
    /// size and shrinks in the full search, as with no limit.
    @Test func anImageTheEngineDoesNotResizeKeepsItsSize() async {
        let pasteboard = FakePasteboard(png: Self.original)
        let engine = CappingEngine(size: Self.screenshot, refusesDownscale: true)

        let outcome = await optimizer(pasteboard, engine, maximumSize: .pixels2560).run(quality: .balanced)

        #expect(outcome == .replaced(before: Self.original.count, after: CappingEngine.optimized.count))
        #expect(await pasteboard.writes == [CappingEngine.optimized])
        #expect(await engine.requests.last == .optimize(Self.original))
    }

    @Test func aCopiedFileOverTheMaximumSizeIsCappedInItsCopy() async throws {
        try await withTemporaryFolder { folder in
            let file = folder.appending(path: "Shot.png")
            try Self.original.write(to: file)
            let pasteboard = FakePasteboard(files: [file])
            let copies = ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            let engine = CappingEngine(size: Self.screenshot)

            _ = await optimizer(pasteboard, engine, maximumSize: .pixels2560, copies: copies).run(quality: .balanced)

            let copy = try #require(await pasteboard.writtenFile)
            #expect(try Data(contentsOf: copy) == CappingEngine.capped)
            #expect(try Data(contentsOf: file) == Self.original)
        }
    }

    /// A drop, Shrink with Scrunch and a watched folder all take their settings from
    /// `enqueue(_:settings:)`.
    @Test func aDroppedFileOverTheMaximumSizeIsCappedInPlace() async throws {
        try await withPrivateSettings { settings in
            try await withTemporaryFolder { folder in
                settings.maximumSize = .pixels2560
                let file = folder.appending(path: "Shot.png")
                try Self.original.write(to: file)
                let engine = CappingEngine(size: Self.screenshot)
                let shrinker = DroppedFileShrinker(engine: engine, backups: BackupStore(directory: folder.appending(path: "Backups")))

                let result = await shrinker.enqueue([file], settings: settings).value

                #expect(result.outcome == .replaced(
                    before: Self.original.count, after: CappingEngine.capped.count, historyEntry: nil
                ))
                #expect(try Data(contentsOf: file) == CappingEngine.capped)
                #expect(await engine.requests == [
                    .shownSize(Self.original),
                    .downscale(Self.original, crop: nil, percent: 100, longestSide: 2560, quality: settings.quality),
                ])
            }
        }
    }

    /// A file saved in another format (#159) is capped first, losslessly, then converted.
    @Test func aDroppedFileSavedInAnotherFormatIsCappedBeforeItIsConverted() async throws {
        try await withPrivateSettings { settings in
            try await withTemporaryFolder { folder in
                settings.maximumSize = .pixels2560
                settings.setOutputFormat(.webp, for: settings.quality)
                let file = folder.appending(path: "Shot.png")
                try Self.original.write(to: file)
                let engine = CappingEngine(size: Self.screenshot)
                let shrinker = DroppedFileShrinker(engine: engine, backups: BackupStore(directory: folder.appending(path: "Backups")))

                _ = await shrinker.enqueue([file], settings: settings).value

                #expect(await engine.requests == [
                    .shownSize(Self.original),
                    .downscale(Self.original, crop: nil, percent: 100, longestSide: 2560, quality: .lossless),
                    .convert(CappingEngine.capped, to: .webp),
                ])
                #expect(try Data(contentsOf: folder.appending(path: "Shot.webp")) == CappingEngine.converted)
            }
        }
    }

    private static let downscaleSettings = ResultDownscaler.Settings(
        metadata: MetadataPolicy(), pureRustPNG: false, ownPNGQuantizer: false, pureRustJPEG: false, keepFileAttributes: false
    )

    /// The minus button and Fit under start from the capped result, not the original over the
    /// limit.
    @Test func downscaleAndFitUnderOfACappedCopyStartFromTheCappedResult() async throws {
        let pasteboard = FakePasteboard(png: Self.original)
        let engine = CappingEngine(size: Self.screenshot)
        let original = OriginalKeeper(pasteboard: pasteboard)
        let outcome = await optimizer(pasteboard, engine, maximumSize: .pixels2560, original: original).run(quality: .balanced)
        let downscaler = try #require(ResultDownscaler(
            for: outcome, userFileRuns: [], fileSource: nil, clipboard: original,
            backups: BackupStore(directory: URL(filePath: NSTemporaryDirectory()).appending(path: UUID().uuidString)),
            engine: engine, settings: Self.downscaleSettings
        ))

        let pressed = try #require(await downscaler.press())
        let fitted = await downscaler.fit(under: 25)

        #expect(pressed.originalSize == Self.original.count)
        #expect(fitted == .fitted(before: Self.original.count, after: CappingEngine.fitted.count, limit: 25, downscaled: false))
        #expect(await engine.requests.suffix(2) == [
            .downscale(CappingEngine.capped, crop: nil, percent: 75, longestSide: nil, quality: .balanced),
            .fit(CappingEngine.capped),
        ])
    }

    @Test func aCappedDroppedFileIsDownscaledFromTheCappedResult() async throws {
        try await withPrivateSettings { settings in
            try await withTemporaryFolder { folder in
                settings.maximumSize = .pixels2560
                let file = folder.appending(path: "Shot.png")
                try Self.original.write(to: file)
                let engine = CappingEngine(size: Self.screenshot)
                let shrinker = DroppedFileShrinker(engine: engine, backups: BackupStore(directory: folder.appending(path: "Backups")))

                let result = await shrinker.enqueue([file], settings: settings).value

                #expect(result.downscaleSource?.original == Self.original)
                #expect(result.downscaleSource?.capped == CappingEngine.capped)
            }
        }
    }
}
