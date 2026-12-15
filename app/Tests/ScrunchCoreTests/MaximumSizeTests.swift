import Foundation
@testable import ScrunchCore
import Testing

/// An engine for Maximum size (#119): every image shows at `size`. The fast tier, the full search,
/// a downscale, a conversion and Fit under each answer with their own bytes, and every request is
/// recorded in order. With `refusesDownscale`, a downscale fails as for an HDR or animated image.
/// With `largerResults`, the capped and the converted image are larger in bytes than the original,
/// as a resized screenshot can be. With `knowsNoSize`, the engine cannot read the size an image
/// shows at. With `convertFailure`, a conversion fails with it (#122). The encoder switches of
/// every downscale, conversion and Fit under are recorded in order (#251).
actor CappingEngine: Engine {
    enum Request: Equatable {
        case fast(Data)
        case optimize(Data)
        case shownSize(Data)
        case downscale(Data, crop: PixelRect?, percent: Int, longestSide: Int?, quality: QualityPreset)
        case convert(Data, to: ImageType)
        case fit(Data, as: ImageType)
    }

    static let fast = Data(repeating: 2, count: 60)
    static let optimized = Data(repeating: 3, count: 50)
    static let capped = Data(repeating: 4, count: 40)
    static let converted = Data(repeating: 5, count: 30)
    static let fitted = Data(repeating: 6, count: 20)
    static let largerCapped = Data(repeating: 7, count: 150)
    static let largerConverted = Data(repeating: 8, count: 160)

    private let size: PixelSize
    private let refusesDownscale: Bool
    private let largerResults: Bool
    private let knowsNoSize: Bool
    private let convertFailure: EngineFailure?
    private(set) var requests: [Request] = []
    private(set) var encoders: [EncoderSwitches] = []

    init(
        size: PixelSize, refusesDownscale: Bool = false, largerResults: Bool = false, knowsNoSize: Bool = false,
        convertFailure: EngineFailure? = nil
    ) {
        self.size = size
        self.refusesDownscale = refusesDownscale
        self.largerResults = largerResults
        self.knowsNoSize = knowsNoSize
        self.convertFailure = convertFailure
    }

    func optimizeFast(_ image: Data, metadata: MetadataPolicy, encoders: EncoderSwitches) async throws(EngineFailure) -> OptimizeOutcome {
        requests.append(.fast(image))
        return .changed(Self.fast, transparent: false)
    }

    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> OptimizeOutcome {
        requests.append(.optimize(image))
        return .changed(Self.optimized, transparent: false)
    }

    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> Data {
        requests.append(.convert(image, to: format))
        self.encoders.append(encoders)
        if let convertFailure { throw convertFailure }
        return largerResults ? Self.largerConverted : Self.converted
    }

    func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        throw .rejected("not used")
    }

    func fit(
        _ image: Data, under maxBytes: Int, as format: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        encoders: EncoderSwitches
    ) async throws(EngineFailure) -> FitOutcome {
        requests.append(.fit(image, as: format))
        self.encoders.append(encoders)
        return .fitted(Self.fitted, downscaled: false)
    }

    func shownSize(of image: Data) async throws(EngineFailure) -> PixelSize {
        requests.append(.shownSize(image))
        if knowsNoSize { throw .rejected("cannot read the image size") }
        return size
    }

    func downscale(
        _ image: Data, cropTo crop: PixelRect?, toPercent percent: Int, longestSide: Int?, quality: QualityPreset,
        metadata: MetadataPolicy, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> DownscaledImage {
        requests.append(.downscale(image, crop: crop, percent: percent, longestSide: longestSide, quality: quality))
        self.encoders.append(encoders)
        if refusesDownscale { throw .rejected("cannot resize the image: it is an HDR image") }
        return DownscaledImage(
            data: largerResults ? Self.largerCapped : Self.capped, width: 2560, height: 1600, transparent: false
        )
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
            encoders: EncoderSwitches(), maximumSize: maximumSize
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
        metadata: MetadataPolicy(), encoders: EncoderSwitches(), keepFileAttributes: false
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
            .fit(CappingEngine.capped, as: .png),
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
    /// The limit comes first: a capped image larger in bytes than the original still replaces it.
    @Test func aDroppedFileOverTheMaximumSizeIsCappedEvenWhenItGetsLarger() async throws {
        try await withPrivateSettings { settings in
            try await withTemporaryFolder { folder in
                settings.maximumSize = .pixels2560
                let file = folder.appending(path: "Shot.png")
                try Self.original.write(to: file)
                let engine = CappingEngine(size: Self.screenshot, largerResults: true)
                let shrinker = DroppedFileShrinker(engine: engine, backups: BackupStore(directory: folder.appending(path: "Backups")))

                let result = await shrinker.enqueue([file], settings: settings).value

                #expect(result.outcome == .replaced(
                    before: Self.original.count, after: CappingEngine.largerCapped.count, historyEntry: nil
                ))
                #expect(try Data(contentsOf: file) == CappingEngine.largerCapped)
            }
        }
    }

    /// A file that came as an open handle (#141) has no backup to restore: a capped image larger
    /// in bytes than the original is not written.
    @Test func aFileThatCameAsAHandleIsNotCappedWhenItWouldGetLarger() async throws {
        try await withPrivateSettings { settings in
            try await withTemporaryFolder { folder in
                settings.maximumSize = .pixels2560
                let file = folder.appending(path: "Shot.png")
                try Self.original.write(to: file)
                let engine = CappingEngine(size: Self.screenshot, largerResults: true)
                let shrinker = DroppedFileShrinker(engine: engine, backups: BackupStore(directory: folder.appending(path: "Backups")))
                let output = folder.appending(path: "Out.png")
                try Data().write(to: output)
                let open = DroppedFileShrinker.OpenFile(
                    input: try FileHandle(forReadingFrom: file), output: try FileHandle(forUpdating: output)
                )

                let outcomes = await shrinker.enqueue([open], options: .init(settings: settings)).value

                #expect(outcomes == [.unchanged(size: Self.original.count, reason: .alreadyOptimal)])
                #expect(try Data(contentsOf: output).isEmpty)
            }
        }
    }

    @Test func aDroppedFileSavedInAnotherFormatIsCappedEvenWhenItGetsLarger() async throws {
        try await withPrivateSettings { settings in
            try await withTemporaryFolder { folder in
                settings.maximumSize = .pixels2560
                settings.setOutputFormat(.webp, for: settings.quality)
                let file = folder.appending(path: "Shot.png")
                try Self.original.write(to: file)
                let engine = CappingEngine(size: Self.screenshot, largerResults: true)
                let shrinker = DroppedFileShrinker(engine: engine, backups: BackupStore(directory: folder.appending(path: "Backups")))

                _ = await shrinker.enqueue([file], settings: settings).value

                #expect(try Data(contentsOf: folder.appending(path: "Shot.webp")) == CappingEngine.largerConverted)
            }
        }
    }

    /// Over several copied files, a file that does not get smaller keeps its original, unless it
    /// is over the limit.
    @Test func oneOfSeveralCopiedFilesOverTheMaximumSizeIsCappedEvenWhenItGetsLarger() async throws {
        try await withTemporaryFolder { folder in
            let files = [folder.appending(path: "Shot.png"), folder.appending(path: "Other.png")]
            for file in files { try Self.original.write(to: file) }
            let pasteboard = FakePasteboard(files: files)
            let copies = ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            let engine = CappingEngine(size: Self.screenshot, largerResults: true)

            let outcome = await optimizer(pasteboard, engine, maximumSize: .pixels2560, copies: copies)
                .run(quality: .balanced)

            // Each write puts every copy so far on the clipboard: the first, then both.
            #expect(await pasteboard.writes == Array(repeating: CappingEngine.largerCapped, count: 3))
            #expect(try await pasteboard.files.map { try Data(contentsOf: $0) } == [
                CappingEngine.largerCapped, CappingEngine.largerCapped,
            ])
            #expect(outcome != .unchanged(size: 2 * Self.original.count, reason: .alreadyOptimal))
        }
    }

    /// With a limit set, an image whose size the engine cannot read gets no first result, which
    /// could be over the limit; the final tier still caps it.
    @Test func anImageOfUnknownSizeGetsNoFirstResultWhenALimitIsSet() async {
        let pasteboard = FakePasteboard(png: Self.original)
        let engine = CappingEngine(size: Self.screenshot, knowsNoSize: true)

        let outcome = await optimizer(pasteboard, engine, maximumSize: .pixels2560).run(quality: .balanced)

        #expect(outcome == .replaced(before: Self.original.count, after: CappingEngine.capped.count))
        #expect(await pasteboard.writes == [CappingEngine.capped])
        #expect(await engine.requests == [
            .shownSize(Self.original),
            .downscale(Self.original, crop: nil, percent: 100, longestSide: 2560, quality: .balanced),
        ])
    }
}
