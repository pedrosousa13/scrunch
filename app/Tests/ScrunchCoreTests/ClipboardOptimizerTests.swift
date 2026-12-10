import Foundation
import Synchronization
@testable import ScrunchCore
import Testing

actor FakePasteboard: Pasteboard {
    private(set) var image: Data?
    private(set) var imageType: ImageType
    private(set) var types: [[String]]
    private(set) var writeCount = 0
    /// Every image written, in order.
    private(set) var writes: [Data] = []
    private(set) var promise: PromisedFormats?
    private(set) var changeCount = 0
    /// Simulates another app copying this PNG right after the optimizer reads the item types.
    private var copiedByAnotherAppAfterTypes: Data?
    /// Simulates another app copying this PNG right after the optimizer reads the PNG.
    private var copiedByAnotherAppAfterRead: Data?
    /// Simulates another app copying this PNG right before a `writeContents` writes.
    private var copiedByAnotherAppBeforeContentsWrite: Data?
    /// Every type and its bytes, when the clipboard holds more than the image.
    private(set) var contents: [[PasteboardEntry]]?
    /// Runs at the start of each image write, with its promise.
    private var atWrite: @Sendable (PromisedFormats?) async -> Void = { _ in }
    /// Some type's data cannot be read, so the whole clipboard cannot be read as it is.
    private var hasUnreadableType = false
    /// The file URL of each item that has one (#65).
    private(set) var files: [URL] = []
    /// Every copy a `writeFiles` put on the clipboard, in order.
    private(set) var writtenFiles: [URL] = []
    /// The last copy a `writeFiles` put on the clipboard.
    var writtenFile: URL? { writtenFiles.last }

    static let fileURLType = "public.file-url"

    /// What Finder copies: one item per file, each with its file URL and its icon.
    init(files: [URL]) {
        image = nil
        imageType = .png
        let items = files.map {
            [PasteboardEntry(type: Self.fileURLType, data: Data($0.absoluteString.utf8)), PasteboardEntry(type: "com.apple.icns", data: Data([1]))]
        }
        types = items.map { $0.map(\.type) }
        contents = items
        self.files = files
    }

    init(png: Data?, types: [[String]] = [["public.png"]]) {
        image = png
        imageType = .png
        self.types = types
    }

    init(jpeg: Data) {
        image = jpeg
        imageType = .jpeg
        types = [["public.jpeg"]]
    }

    /// One item with only this image (#114).
    init(image: Data, type: ImageType) {
        self.image = image
        imageType = type
        types = [[type.rawValue]]
    }

    /// One item with these types and bytes; the image is its first type in
    /// `ClipboardPolicy.imageTypes`, as `SystemPasteboard` reads it.
    init(item: [PasteboardEntry]) {
        let image = ClipboardPolicy.imageTypes.lazy.compactMap { type in item.first { $0.type == type.rawValue } }.first
        self.image = image?.data
        imageType = image.map { ImageType(rawValue: $0.type)! } ?? .png
        types = [item.map(\.type)]
        contents = [item]
    }

    var png: Data? { imageType == .png ? image : nil }

    func copyAfterTypes(_ other: Data) { copiedByAnotherAppAfterTypes = other }
    func copyAfterRead(_ other: Data) { copiedByAnotherAppAfterRead = other }
    func copyBeforeContentsWrite(_ other: Data) { copiedByAnotherAppBeforeContentsWrite = other }
    func onWrite(_ body: @escaping @Sendable (PromisedFormats?) async -> Void) { atWrite = body }

    func itemTypes() -> (types: [[String]], changeCount: Int) {
        let result = (types, changeCount)
        if let other = copiedByAnotherAppAfterTypes { copy(other) }
        return result
    }

    func readImage() -> ClipboardImage? {
        guard let image else { return nil }
        let result = ClipboardImage(data: image, type: imageType, changeCount: changeCount)
        if let other = copiedByAnotherAppAfterRead { copy(other) }
        return result
    }

    func replaceImage(_ data: Data, type: ImageType, promising: PromisedFormats?, ifChangeCountIs expected: Int) async -> Int? {
        await atWrite(promising)
        guard changeCount == expected else { return nil }
        self.promise = promising
        image = data
        imageType = type
        types = [[type.rawValue, ClipboardPolicy.markerType]]
        contents = nil
        files = []
        writeCount += 1
        writes.append(data)
        changeCount += 1
        return changeCount
    }

    func makeATypeUnreadable() { hasUnreadableType = true }

    func readContents() -> PasteboardContents? {
        if hasUnreadableType { return nil }
        let items = contents ?? types.map { item in
            item.map { PasteboardEntry(type: $0, data: $0 == imageType.rawValue ? image ?? Data() : Data()) }
        }
        return PasteboardContents(items: items, changeCount: changeCount)
    }

    func writeContents(_ items: [[PasteboardEntry]], ifChangeCountIs expected: Int) -> Int? {
        if let other = copiedByAnotherAppBeforeContentsWrite { copy(other) }
        guard changeCount == expected else { return nil }
        let marked = items.map { $0 + [PasteboardEntry(type: ClipboardPolicy.markerType, data: Data())] }
        contents = marked
        types = marked.map { $0.map(\.type) }
        let first = marked.first ?? []
        let image = first.first { $0.type == ImageType.png.rawValue } ?? first.first { $0.type == ImageType.jpeg.rawValue }
        self.image = image?.data
        imageType = image.map { ImageType(rawValue: $0.type)! } ?? .png
        files = marked.compactMap { item in
            item.first { $0.type == Self.fileURLType }.flatMap { URL(string: String(decoding: $0.data, as: UTF8.self)) }
        }
        writeCount += 1
        changeCount += 1
        return changeCount
    }

    /// How many times `fileURLs()` read the clipboard.
    private(set) var fileURLReads = 0

    func fileURLs() -> (urls: [URL], changeCount: Int) {
        fileURLReads += 1
        return (files, changeCount)
    }

    func writeFiles(_ copies: [Int: ShrunkFile], ifChangeCountIs expected: Int) async -> Int? {
        await atWrite(nil)
        guard changeCount == expected else { return nil }
        let current = contents ?? types.map { item in
            item.map { PasteboardEntry(type: $0, data: $0 == imageType.rawValue ? image ?? Data() : Data()) }
        }
        let items = current.enumerated().map { index, item in
            guard let file = copies[index] else { return item }
            // A video's copy goes as its file URL only (#125), as `SystemPasteboard` writes it.
            return [PasteboardEntry(type: Self.fileURLType, data: Data(file.url.absoluteString.utf8))]
                + (file.type.isVideo ? [] : [PasteboardEntry(type: file.type.rawValue, data: file.image)])
                + [PasteboardEntry(type: ClipboardPolicy.markerType, data: Data())]
        }
        // The image of the first item that has one, as `readImage` reads it.
        let first = copies.keys.min().flatMap { copies[$0] }
        image = first?.image
        imageType = first?.type ?? .png
        contents = items
        types = items.map { $0.map(\.type) }
        files = items.compactMap { item in
            item.first { $0.type == Self.fileURLType }.flatMap { URL(string: String(decoding: $0.data, as: UTF8.self)) }
        }
        for index in copies.keys.sorted() {
            writtenFiles.append(copies[index]!.url)
            writes.append(copies[index]!.image)
        }
        writeCount += 1
        changeCount += 1
        return changeCount
    }

    /// Finder copies this file now.
    func copyFile(_ file: URL) {
        image = nil
        let item = [PasteboardEntry(type: Self.fileURLType, data: Data(file.absoluteString.utf8))]
        contents = [item]
        types = [item.map(\.type)]
        files = [file]
        changeCount += 1
    }

    /// Another app copies this PNG now.
    func copy(_ other: Data) {
        image = other
        imageType = .png
        contents = nil
        files = []
        changeCount += 1
    }
}

/// Leaves every image as it is, for the given reason.
struct Unchanged: Engine {
    let reason: UnchangedReason

    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?, shrinkHDR: Bool,
        pureRustPNG: Bool, ownPNGQuantizer: Bool, pureRustJPEG: Bool
    ) async throws(EngineFailure) -> OptimizeOutcome {
        .unchanged(reason)
    }

    func optimizeFast(_ image: Data, metadata: MetadataPolicy, pureRustPNG: Bool) async throws(EngineFailure) -> OptimizeOutcome {
        .unchanged(reason)
    }

    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        pureRustPNG: Bool, ownPNGQuantizer: Bool, pureRustWebP: Bool, pureRustJPEG: Bool
    ) async throws(EngineFailure) -> Data {
        fatalError("not used")
    }

    func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        fatalError("not used")
    }
}

/// Records the quality of each request, and answers like the real engine.
actor QualitySpy: Engine {
    private(set) var qualities: [QualityPreset] = []

    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?, shrinkHDR: Bool,
        pureRustPNG: Bool, ownPNGQuantizer: Bool, pureRustJPEG: Bool
    ) async throws(EngineFailure) -> OptimizeOutcome {
        qualities.append(quality)
        return try await LocalEngine().optimize(
            image, quality: quality, metadata: metadata, budget: budget, shrinkHDR: shrinkHDR, pureRustPNG: pureRustPNG,
            ownPNGQuantizer: ownPNGQuantizer, pureRustJPEG: pureRustJPEG
        )
    }

    nonisolated func optimizeFast(_ image: Data, metadata: MetadataPolicy, pureRustPNG: Bool) async throws(EngineFailure) -> OptimizeOutcome {
        try await LocalEngine().optimizeFast(image, metadata: metadata, pureRustPNG: pureRustPNG)
    }

    nonisolated func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        pureRustPNG: Bool, ownPNGQuantizer: Bool, pureRustWebP: Bool, pureRustJPEG: Bool
    ) async throws(EngineFailure) -> Data {
        fatalError("not used")
    }

    nonisolated func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        fatalError("not used")
    }
}

/// Answers the fast tier and the full search with set outcomes, or fails the fast tier with
/// `fastFails`. While it answers the fast tier, runs `duringFast`, which can move a test clock.
/// Before it answers the full search, runs `beforeFinal`, which can copy something else or wait
/// to be cancelled. Records each request.
actor TwoTierEngine: Engine {
    private let fast: OptimizeOutcome
    private let fastFails: EngineFailure?
    private let final: OptimizeOutcome
    private let duringFast: @Sendable () async -> Void
    private let beforeFinal: @Sendable () async -> Void
    private(set) var fastCalls = 0
    private(set) var finalInputs: [Data] = []
    private(set) var finalBudgets: [Duration?] = []
    /// The "Shrink HDR images" flag of every final request (#171).
    private(set) var finalShrinkHDR: [Bool] = []
    /// The preset of every final request.
    private(set) var finalQuality: [QualityPreset] = []
    private(set) var finalSawCancellation = false
    /// Conversions started, and those that ended cancelled.
    private(set) var conversions = 0
    private(set) var cancelledConversions = 0
    private let conversionsWaitForCancellation: Bool
    /// The metadata policy of every request: fast, final and conversions, in order.
    private(set) var metadata: [MetadataPolicy] = []
    /// The "Pure-Rust PNG compression" flag of every request (#183), in the same order.
    private(set) var pureRustPNG: [Bool] = []
    /// The "Own PNG quantizer" flag of every final search and conversion (#184), in order.
    private(set) var ownPNGQuantizer: [Bool] = []
    /// The "Pure-Rust JPEG encoder" flag of every final search and conversion (#186), in order.
    private(set) var pureRustJPEG: [Bool] = []

    init(
        fast: OptimizeOutcome, fastFails: EngineFailure? = nil, final: OptimizeOutcome,
        duringFast: @escaping @Sendable () async -> Void = {},
        beforeFinal: @escaping @Sendable () async -> Void = {},
        conversionsWaitForCancellation: Bool = false
    ) {
        self.conversionsWaitForCancellation = conversionsWaitForCancellation
        self.fast = fast
        self.fastFails = fastFails
        self.final = final
        self.duringFast = duringFast
        self.beforeFinal = beforeFinal
    }

    func optimizeFast(_ image: Data, metadata: MetadataPolicy, pureRustPNG: Bool) async throws(EngineFailure) -> OptimizeOutcome {
        fastCalls += 1
        self.metadata.append(metadata)
        self.pureRustPNG.append(pureRustPNG)
        await duringFast()
        if let fastFails { throw fastFails }
        return fast
    }

    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?, shrinkHDR: Bool,
        pureRustPNG: Bool, ownPNGQuantizer: Bool, pureRustJPEG: Bool
    ) async throws(EngineFailure) -> OptimizeOutcome {
        finalInputs.append(image)
        finalBudgets.append(budget)
        finalShrinkHDR.append(shrinkHDR)
        finalQuality.append(quality)
        self.metadata.append(metadata)
        self.pureRustPNG.append(pureRustPNG)
        self.ownPNGQuantizer.append(ownPNGQuantizer)
        self.pureRustJPEG.append(pureRustJPEG)
        await beforeFinal()
        if Task.isCancelled { finalSawCancellation = true }
        return final
    }

    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        pureRustPNG: Bool, ownPNGQuantizer: Bool, pureRustWebP: Bool, pureRustJPEG: Bool
    ) async throws(EngineFailure) -> Data {
        self.metadata.append(metadata)
        self.pureRustPNG.append(pureRustPNG)
        self.ownPNGQuantizer.append(ownPNGQuantizer)
        self.pureRustJPEG.append(pureRustJPEG)
        conversions += 1
        if conversionsWaitForCancellation {
            for _ in 0..<500 where !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
            if Task.isCancelled { cancelledConversions += 1 }
        }
        return image
    }

    nonisolated func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        fatalError("not used")
    }
}

/// Stand-ins for engine output: PNGs only in name, of a given size.
func pngBytes(_ count: Int) -> Data { Data(repeating: 1, count: count) }

/// Each run gets a `TestClock`, which moves only when a test moves it: on the wall clock, a
/// loaded machine could spend the 1 s budget before the final search, and the outcome would depend
/// on how fast the machine is. The same goes for the other suites that run the optimizer.
@Suite struct ClipboardOptimizerTests {
    @Test func pngIsReplacedWhenTheEngineShrinksIt() async throws {
        let pasteboard = FakePasteboard(png: Fixture.compressible)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced)

        let written = try #require(await pasteboard.png)
        #expect(written.count < Fixture.compressible.count)
        #expect(await pasteboard.writeCount == 1)
        #expect(outcome == .replaced(before: Fixture.compressible.count, after: written.count))
    }

    @Test func everyFormatIsPromisedFromTheOriginalWhenAPasteContextIsGiven() async throws {
        let pasteboard = FakePasteboard(png: Fixture.compressible)
        let context = PasteContext(pureRustWebP: false) { nil }

        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), pasteContext: context, clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced)

        let promise = try #require(await pasteboard.promise)
        #expect(promise.copied == .png)
        #expect(promise.promisedTypes == [.png, .jpeg])
        #expect(promise.data(for: .png) == (await pasteboard.png))
        #expect(promise.original == Fixture.compressible)
        #expect(promise.data(for: .jpeg)?.starts(with: [0xFF, 0xD8, 0xFF]) == true)
    }

    /// A shrunk HEIC or AVIF (#114) is promised as itself and as a PNG and a JPEG made from the
    /// original by the decoder helper, as a PNG or JPEG is.
    @Test(arguments: [(ImageType.heic, Fixture.photoHEIC), (.avif, Fixture.photoAVIF)])
    func aHEICOrAVIFIsPromisedAsItselfAndAsPNGAndJPEG(_ type: ImageType, _ image: Data) async throws {
        let pasteboard = FakePasteboard(image: image, type: type)
        let context = PasteContext(pureRustWebP: false) { nil }
        let helper = InProcessHelper()

        _ = await ClipboardOptimizer(
            pasteboard: pasteboard, engine: helper.engine(), pasteContext: context, clock: TestClock(), metadata: MetadataPolicy()
        ).run(quality: .balanced)

        let promise = try #require(await pasteboard.promise)
        await promise.prepared()  // Ready before the paste, so the wait budget plays no part.
        #expect(promise.copied == type)
        #expect(promise.promisedTypes == [type, .png, .jpeg])
        let written = try #require(await pasteboard.image)
        #expect(ImageType(signatureOf: written) == type)
        #expect(promise.data(for: type) == written)
        #expect(promise.data(for: .png)?.starts(with: [0x89, 0x50, 0x4E, 0x47]) == true)
        #expect(promise.data(for: .jpeg)?.starts(with: [0xFF, 0xD8, 0xFF]) == true)
    }

    /// "Pure-Rust WebP encoder" (#185) in the paste context reaches the promised conversions.
    @Test(arguments: [true, false])
    func thePasteContextsPureRustWebPSettingReachesTheConversions(pureRustWebP: Bool) async throws {
        let pasteboard = FakePasteboard(png: Fixture.compressible)
        let engine = ConversionFlagEngine()
        let context = PasteContext(pureRustWebP: pureRustWebP) { nil }

        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, pasteContext: context, clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced)
        let promise = try #require(await pasteboard.promise)
        _ = promise.data(for: .jpeg)

        #expect(!engine.flags.isEmpty)
        #expect(engine.flags.allSatisfy { $0 == pureRustWebP })
    }

    @Test func nothingIsPromisedWithoutAPasteContext() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)

        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await pasteboard.writeCount == 1)
        #expect(await pasteboard.promise == nil)
    }

    @Test func pngIsLeftUntouchedWhenItDoesNotGetSmaller() async {
        let pasteboard = FakePasteboard(png: Fixture.minimal)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await pasteboard.png == Fixture.minimal)
        #expect(await pasteboard.writeCount == 0)
        #expect(outcome == .unchanged(size: Fixture.minimal.count, reason: .alreadyOptimal))
    }

    @Test func nothingHappensWhenThereIsNoPNG() async {
        let pasteboard = FakePasteboard(png: nil)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await pasteboard.png == nil)
        #expect(await pasteboard.writeCount == 0)
        #expect(outcome == .noImage)
    }

    @Test func corruptPNGDataIsLeftUntouchedAndTheEngineErrorIsKept() async throws {
        let corrupt = Data("not really a png".utf8)
        let pasteboard = FakePasteboard(png: corrupt)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced)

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

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await pasteboard.png == Fixture.minimal)
        #expect(await pasteboard.writeCount == 0)
        #expect(outcome == .clipboardChanged)
    }

    @Test func automaticRunSkipsWhatThePolicySkipsWithoutTouchingTheClipboard() async {
        let pasteboard = FakePasteboard(
            png: Fixture.compressible, types: [["public.png", "org.nspasteboard.ConcealedType"]]
        )

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy())
            .runAutomatic(sourceApp: "com.example.Passwords", rules: ClipboardRules(), quality: .balanced)

        #expect(outcome == .skipped(.concealed))
        #expect(await pasteboard.png == Fixture.compressible)
        #expect(await pasteboard.writeCount == 0)
    }

    @Test func automaticRunOptimizesWhatThePolicyAllows() async throws {
        let pasteboard = FakePasteboard(png: Fixture.compressible)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy())
            .runAutomatic(sourceApp: "com.apple.Preview", rules: ClipboardRules(), quality: .balanced)

        let written = try #require(await pasteboard.png)
        #expect(outcome == .replaced(before: Fixture.compressible.count, after: written.count))
    }

    @Test func automaticRunLeavesACopyMadeAfterThePolicyCheckAlone() async {
        let pasteboard = FakePasteboard(png: Fixture.minimal)
        await pasteboard.copyAfterTypes(Fixture.compressible)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy())
            .runAutomatic(sourceApp: "com.apple.Preview", rules: ClipboardRules(), quality: .balanced)

        #expect(outcome == .clipboardChanged)
        #expect(await pasteboard.png == Fixture.compressible)
        #expect(await pasteboard.writeCount == 0)
    }

    @Test func theEnginesReasonForLeavingTheImageIsKept() async {
        for reason in [UnchangedReason.alreadyOptimal, .outOfTime, .encodeFailed, .hdr] {
            let pasteboard = FakePasteboard(png: Fixture.compressible)

            let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: Unchanged(reason: reason), clock: TestClock(), metadata: MetadataPolicy())
                .run(quality: .balanced)

            #expect(outcome == .unchanged(size: Fixture.compressible.count, reason: reason))
            #expect(await pasteboard.writeCount == 0)
        }
    }

    /// The design's form, "Shrunk 2.4 MB → 380 KB (−84%)", with the capsule's rounding.
    @Test func theStatusLineShowsBothSizesAndThePercentChange() {
        #expect(ClipboardOutcome.replaced(before: 2_400_000, after: 380_000).summary == "Shrunk 2.4 MB → 380 KB (−84%)")
        #expect(ClipboardOutcome.replaced(before: 1_000_000, after: 999_000).summary == "Shrunk 1 MB → 999 KB (−1%)")
        #expect(ClipboardOutcome.filesReplaced(shrunk: 3, files: 5, before: 4_800_000, after: 1_100_000).summary
            == "Shrunk 3 of 5 files; 3.7 MB saved")
    }

    @Test func theStatusLineSaysWhyTheImageWasLeftAsIs() {
        #expect(ClipboardOutcome.unchanged(size: 1, reason: .alreadyOptimal).summary
            == "Already optimal; clipboard left as is")
        #expect(ClipboardOutcome.unchanged(size: 1, reason: .outOfTime).summary
            == "Ran out of time; clipboard left as is")
        #expect(ClipboardOutcome.unchanged(size: 1, reason: .encodeFailed).summary
            == "Could not encode a smaller image; clipboard left as is")
        #expect(ClipboardOutcome.unchanged(size: 1, reason: .hdr).summary == "HDR image; clipboard left as is")
        #expect(ClipboardOutcome.hdrMetadataRemoved(size: 1).summary == "HDR image; metadata removed")
        #expect(ClipboardOutcome.hdrFlattened(size: 1).summary == "HDR image; metadata removed, HDR lost")
        #expect(ClipboardOutcome.replaced(before: 1_000, after: 1_000).summary == "Metadata removed; same size")
        #expect(ClipboardOutcome.unchanged(size: 1, reason: .animated).summary == "Animated image; left as is")
        #expect(ClipboardOutcome.unchanged(size: 1, reason: .multiPage).summary == "Multi-page image; left as is")
    }

    /// A file Scrunch already shrank (#115) shows in the same form as the capsule's skip.
    @Test func theStatusLineSaysAFileWasAlreadyShrunk() {
        #expect(ClipboardOutcome.skipped(.alreadyShrunk).summary == "Skipped: already shrunk")
    }

    /// An image in a format the clipboard path does not take reads as a copied file in such a
    /// format does: "Skipped: unsupported format" (#114).
    @Test func theStatusLineSaysTheFormatIsUnsupported() {
        #expect(ClipboardOutcome.skipped(.unsupportedImage).summary == "Skipped: unsupported format")
    }

    /// Only the user's Cancel shows this (#172): a run that pausing automatic mode stops is not
    /// reported at all (`ClipboardWatcherTests.stoppingCancelsTheRunAndStopsPolling`).
    @Test func theStatusLineSaysACancelledRunLeftTheClipboard() {
        #expect(ClipboardOutcome.cancelled.summary == "Cancelled; clipboard left as is")
    }

    /// A cancelled run of files (#175), from a drop, a watched folder or the Finder Service,
    /// never touched the clipboard: its status line names the files.
    @Test func theStatusLineSaysACancelledFilesRunLeftTheFiles() {
        #expect(ClipboardOutcome.filesCancelled.summary == "Cancelled; files left as they were")
    }

    @Test func aJPEGIsReplacedWithASmallerJPEG() async throws {
        let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy())
            .runAutomatic(sourceApp: "com.apple.Preview", rules: ClipboardRules(), quality: .smallest)

        let written = try #require(await pasteboard.image)
        #expect(await pasteboard.imageType == .jpeg)
        #expect(written.starts(with: [0xFF, 0xD8, 0xFF]))
        #expect(outcome == .replaced(before: Fixture.photoJPEG.count, after: written.count))
    }

    /// A HEIC or AVIF copy (#114) is shrunk by the decoder helper, as the app's engine does it,
    /// into a smaller image of the same type, with its location removed by default.
    @Test(arguments: [(ImageType.heic, Fixture.photoHEIC), (.avif, Fixture.photoAVIF)])
    func aHEICOrAVIFIsReplacedWithASmallerOneOfTheSameType(_ type: ImageType, _ image: Data) async throws {
        #expect(Fixture.hasLocation(image))
        let pasteboard = FakePasteboard(image: image, type: type)
        let helper = InProcessHelper()

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: helper.engine(), clock: TestClock(), metadata: MetadataPolicy())
            .runAutomatic(sourceApp: "com.apple.Preview", rules: ClipboardRules(), quality: .balanced)

        let written = try #require(await pasteboard.image)
        #expect(outcome == .replaced(before: image.count, after: written.count))
        #expect(written.count < image.count)
        #expect(await pasteboard.imageType == type)
        #expect(ImageType(signatureOf: written) == type)
        #expect(!Fixture.hasLocation(written))
    }

    /// An HDR HEIC or AVIF that a new encode would flatten (#114) stays on the clipboard as it
    /// was: "Skipped: HDR image", as for an HDR PNG.
    @Test(arguments: [(ImageType.heic, Fixture.isoGainMapHEIC), (.heic, Fixture.pqHEIC), (.avif, Fixture.hdrAVIF)])
    func anHDRHEICOrAVIFIsSkippedAndTheClipboardStaysAsItWas(_ type: ImageType, _ image: Data) async {
        let pasteboard = FakePasteboard(image: image, type: type)
        let helper = InProcessHelper()

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: helper.engine(), clock: TestClock(), metadata: MetadataPolicy())
            .runAutomatic(sourceApp: "com.apple.Preview", rules: ClipboardRules(), quality: .balanced)

        #expect(outcome == .unchanged(size: image.count, reason: .hdr))
        #expect(ResultCapsule(outcome) == .skipped(reason: "HDR image"))
        #expect(await pasteboard.image == image)
        #expect(await pasteboard.writeCount == 0)
    }

    @Test func theChosenQualityReachesTheEngine() async {
        let engine = QualitySpy()

        _ = await ClipboardOptimizer(pasteboard: FakePasteboard(png: Fixture.compressible), engine: engine, clock: TestClock(), metadata: MetadataPolicy())
            .run(quality: .lossless)
        _ = await ClipboardOptimizer(pasteboard: FakePasteboard(png: Fixture.compressible), engine: engine, clock: TestClock(), metadata: MetadataPolicy())
            .runAutomatic(sourceApp: nil, rules: ClipboardRules(), quality: .smallest)

        #expect(await engine.qualities == [.lossless, .smallest])
    }

    @Test func aPresetRuleForTheSourceAppReachesTheEngineInsteadOfTheGlobalPreset() async {
        let engine = QualitySpy()
        let rules = ClipboardRules(apps: [AppRule(bundleID: "com.example.Design", name: "Design", action: .preset(.lossless))])

        _ = await ClipboardOptimizer(pasteboard: FakePasteboard(png: Fixture.compressible), engine: engine, clock: TestClock(), metadata: MetadataPolicy())
            .runAutomatic(sourceApp: "com.example.Design", rules: rules, quality: .smallest)

        #expect(await engine.qualities == [.lossless])
    }

    @Test func aSkipRuleLeavesTheClipboardUntouched() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)
        let rules = ClipboardRules(apps: [AppRule(bundleID: "com.example.Design", name: "Design", action: .skip)])

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy())
            .runAutomatic(sourceApp: "com.example.Design", rules: rules, quality: .balanced)

        #expect(outcome == .skipped(.ignoredSourceApp("Design")))
        #expect(outcome.summary == "Skipped: Design rule")
        #expect(await pasteboard.png == Fixture.compressible)
        #expect(await pasteboard.writeCount == 0)
    }

    @Test func aCancelledRunWritesNothing() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)

        let task = Task { await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced) }
        task.cancel()
        let outcome = await task.value

        #expect(outcome == .cancelled)
        #expect(await pasteboard.png == Fixture.compressible)
        #expect(await pasteboard.writeCount == 0)
    }

    // MARK: Two tiers (#28)

    @Test func theFastResultGoesFirstAndASmallerFinalResultReplacesIt() async {
        let original = pngBytes(100)
        let pasteboard = FakePasteboard(png: original)
        let engine = TwoTierEngine(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false))

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await pasteboard.writes == [pngBytes(60), pngBytes(30)])
        #expect(await engine.finalInputs == [original])
        #expect(outcome == .replaced(before: 100, after: 30))
    }

    @Test func aCopyMadeBetweenTheTiersIsNotOverwritten() async {
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let engine = TwoTierEngine(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false), beforeFinal: {
            await pasteboard.copy(Fixture.minimal)
        })

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await pasteboard.png == Fixture.minimal)
        #expect(await pasteboard.writes == [pngBytes(60)])
        #expect(outcome == .replaced(before: 100, after: 60))
    }

    @Test func pausingDuringTheFinalSearchWritesNothingMore() async {
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let (searching, started) = AsyncStream.makeStream(of: Void.self)
        let engine = TwoTierEngine(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false), beforeFinal: {
            started.yield()
            // Like a helper whose answer arrives after the pause.
            try? await Task.sleep(for: .seconds(60))
        })

        let task = Task { await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced) }
        for await _ in searching { break }
        task.cancel()
        let outcome = await task.value

        #expect(await pasteboard.writes == [pngBytes(60)])
        #expect(outcome == .replaced(before: 100, after: 60))
    }

    @Test func aFinalResultNoSmallerThanTheFastOneIsDropped() async {
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let engine = TwoTierEngine(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(70), transparent: false))

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await pasteboard.writes == [pngBytes(60)])
        #expect(outcome == .replaced(before: 100, after: 60))
    }

    @Test func whenNothingFastIsSmallerOnlyTheFinalResultIsWritten() async {
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let engine = TwoTierEngine(fast: .unchanged(.alreadyOptimal), final: .changed(pngBytes(30), transparent: false))

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await pasteboard.writes == [pngBytes(30)])
        #expect(outcome == .replaced(before: 100, after: 30))
    }

    @Test func theFinalWritePromisesEveryFormatFromTheOriginal() async throws {
        let original = pngBytes(100)
        let pasteboard = FakePasteboard(png: original)
        let engine = TwoTierEngine(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false))

        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, pasteContext: PasteContext(pureRustWebP: false) { nil }, clock: TestClock(), metadata: MetadataPolicy())
            .run(quality: .balanced)

        let promise = try #require(await pasteboard.promise)
        #expect(promise.original == original)
        #expect(promise.data(for: .png) == pngBytes(30))
    }

    /// The full search has no time limit (#172): one that runs long past 1 s still writes its
    /// smaller result, after the fast one.
    @Test func aFinalSearchLongerThanOneSecondStillWritesItsSmallerResult() async {
        let clock = TestClock()
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let engine = TwoTierEngine(
            fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false),
            duringFast: { clock.advance(by: .seconds(2)) }, beforeFinal: { clock.advance(by: .seconds(30)) }
        )

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: clock, metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await engine.finalBudgets == [nil])
        #expect(await pasteboard.writes == [pngBytes(60), pngBytes(30)])
        #expect(outcome == .replaced(before: 100, after: 30))
    }

        @Test func aNewCopyCancelsTheFinalSearch() async {
        let clock = TestClock()
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let (searching, started) = AsyncStream.makeStream(of: Void.self)
        let engine = TwoTierEngine(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false), beforeFinal: {
            started.yield()
            try? await Task.sleep(for: .seconds(60))
        })

        let task = Task { await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: clock, metadata: MetadataPolicy()).run(quality: .balanced) }
        for await _ in searching { break }
        await pasteboard.copy(Fixture.minimal)
        await clock.untilSomethingSleeps()
        clock.advance(by: ClipboardOptimizer.copyCheckInterval)
        let outcome = await task.value

        #expect(await engine.finalSawCancellation)
        #expect(await pasteboard.png == Fixture.minimal)
        #expect(await pasteboard.writes == [pngBytes(60)])
        #expect(outcome == .replaced(before: 100, after: 60))
    }

    @Test func aFailedFastTierStillRunsTheFinalSearch() async {
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let engine = TwoTierEngine(fast: .unchanged(.alreadyOptimal), fastFails: .timedOut, final: .changed(pngBytes(30), transparent: false))

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await pasteboard.writes == [pngBytes(30)])
        #expect(outcome == .replaced(before: 100, after: 30))
    }

    /// Settings > Advanced reaches every engine request: the fast tier, the final search and the
    /// formats made for a paste.
    @Test func everyRequestTakesTheMetadataSettings() async throws {
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let engine = TwoTierEngine(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false))
        let policy = MetadataPolicy(removeLocation: false, keepOther: true)

        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, pasteContext: PasteContext(pureRustWebP: false) { nil }, clock: TestClock(), metadata: policy)
            .run(quality: .balanced)
        let promise = try #require(await pasteboard.promise)
        _ = promise.data(for: .jpeg)

        // The fast tier, the final search, then the warmed formats and the JPEG.
        let requests = await engine.metadata
        #expect(requests.count > 3)
        #expect(requests.allSatisfy { $0 == policy })
    }

    /// "Pure-Rust PNG compression" (#183) reaches every engine request too, on or off.
    @Test(arguments: [true, false])
    func everyRequestTakesPureRustPNGCompression(pureRustPNG: Bool) async throws {
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let engine = TwoTierEngine(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false))

        _ = await ClipboardOptimizer(
            pasteboard: pasteboard, engine: engine, pasteContext: PasteContext(pureRustWebP: false) { nil }, clock: TestClock(), metadata: MetadataPolicy(),
            shrinkHDR: true, pureRustPNG: pureRustPNG, ownPNGQuantizer: false, pureRustJPEG: false
        )
            .run(quality: .balanced)
        let promise = try #require(await pasteboard.promise)
        _ = promise.data(for: .jpeg)

        // The fast tier, the final search, then the warmed formats and the JPEG.
        let requests = await engine.pureRustPNG
        #expect(requests.count > 3)
        #expect(requests.allSatisfy { $0 == pureRustPNG })
    }

    /// "Own PNG quantizer" (#184) reaches the final search and every conversion, on or off.
    @Test(arguments: [true, false])
    func theFinalSearchAndConversionsTakeOwnPNGQuantizer(ownPNGQuantizer: Bool) async throws {
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let engine = TwoTierEngine(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false))

        _ = await ClipboardOptimizer(
            pasteboard: pasteboard, engine: engine, pasteContext: PasteContext(pureRustWebP: false) { nil }, clock: TestClock(), metadata: MetadataPolicy(),
            shrinkHDR: true, pureRustPNG: false, ownPNGQuantizer: ownPNGQuantizer, pureRustJPEG: false
        )
            .run(quality: .balanced)
        let promise = try #require(await pasteboard.promise)
        _ = promise.data(for: .jpeg)

        // The final search, then the warmed formats and the JPEG.
        let requests = await engine.ownPNGQuantizer
        #expect(requests.count > 2)
        #expect(await engine.conversions == requests.count - 1)
        #expect(requests.allSatisfy { $0 == ownPNGQuantizer })
    }

    /// "Pure-Rust JPEG encoder" (#186) reaches the final search and every conversion, on or off.
    @Test(arguments: [true, false])
    func theFinalSearchAndConversionsTakePureRustJPEG(pureRustJPEG: Bool) async throws {
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let engine = TwoTierEngine(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false))

        _ = await ClipboardOptimizer(
            pasteboard: pasteboard, engine: engine, pasteContext: PasteContext(pureRustWebP: false) { nil }, clock: TestClock(), metadata: MetadataPolicy(),
            shrinkHDR: true, pureRustPNG: false, ownPNGQuantizer: false, pureRustJPEG: pureRustJPEG
        )
            .run(quality: .balanced)
        let promise = try #require(await pasteboard.promise)
        _ = promise.data(for: .jpeg)

        // The final search, then the warmed formats and the JPEG.
        let requests = await engine.pureRustJPEG
        #expect(requests.count > 2)
        #expect(await engine.conversions == requests.count - 1)
        #expect(requests.allSatisfy { $0 == pureRustJPEG })
    }

    /// With other metadata kept, the engine blanks the GPS data where it is: a changed image of
    /// the same size, which must still reach the clipboard.
    @Test func aSameSizeResultIsWritten() async {
        let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)
        var blanked = Fixture.photoJPEG
        blanked[blanked.count - 3] ^= 0xFF
        let engine = TwoTierEngine(fast: .unchanged(.alreadyOptimal), final: .changed(blanked, transparent: false))

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy())
            .run(quality: .balanced)

        #expect(await pasteboard.writes == [blanked])
        #expect(outcome == .replaced(before: Fixture.photoJPEG.count, after: Fixture.photoJPEG.count))
    }

    @Test func anHDRImageWithItsLocationRemovedIsWritten() async {
        let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)
        var blanked = Fixture.photoJPEG
        blanked[blanked.count - 3] ^= 0xFF
        let engine = TwoTierEngine(fast: .unchanged(.alreadyOptimal), final: .hdrMetadataRemoved(blanked))

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy())
            .run(quality: .balanced)

        #expect(await pasteboard.writes == [blanked])
        #expect(outcome == .hdrMetadataRemoved(size: Fixture.photoJPEG.count))
    }

    /// Removing the metadata took the gain map with it: the image is written, and the outcome
    /// says it is no longer HDR.
    @Test func anHDRImageThatLostItsGainMapIsWrittenAndSaysSo() async {
        let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)
        var blanked = Fixture.photoJPEG
        blanked[blanked.count - 3] ^= 0xFF
        let engine = TwoTierEngine(fast: .hdrFlattened(blanked), final: .hdrFlattened(blanked))

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy())
            .run(quality: .balanced)

        #expect(await pasteboard.writes == [blanked])
        #expect(outcome == .hdrFlattened(size: Fixture.photoJPEG.count))
    }

    /// An HDR run records one History entry of the same size on both sides, remembering which
    /// HDR outcome it was, whether tier 1's write or tier 2's ends the run (#13).
    @Test(arguments: [true, false], [true, false])
    func anHDRRunRecordsItsHistoryEntry(lost: Bool, inFastTier: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "scrunch-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = HistoryStore(directory: directory, limits: HistoryLimits(retention: .sevenDays, maximumSize: 500_000_000))
        var blanked = Fixture.photoJPEG
        blanked[blanked.count - 3] ^= 0xFF
        let hdr: OptimizeOutcome = lost ? .hdrFlattened(blanked) : .hdrMetadataRemoved(blanked)
        let engine = inFastTier
            ? TwoTierEngine(fast: hdr, final: .unchanged(.alreadyOptimal))
            : TwoTierEngine(fast: .unchanged(.alreadyOptimal), final: hdr)

        let outcome = await ClipboardOptimizer(
            pasteboard: FakePasteboard(jpeg: Fixture.photoJPEG), engine: engine, clock: TestClock(), metadata: MetadataPolicy(),
            history: history
        ).run(quality: .balanced)

        let id = try #require(outcome.historyEntry, "expected an entry, got \(outcome)")
        let size = Fixture.photoJPEG.count
        #expect(outcome == (lost ? .hdrFlattened(size: size, historyEntry: id) : .hdrMetadataRemoved(size: size, historyEntry: id)))
        let entry = try #require(await history.entry(id))
        #expect(entry.originalSize == size)
        #expect(entry.optimizedSize == size)
        #expect(entry.hdr == (lost ? .lost : .kept))
        #expect(await history.originalData(of: entry) == Fixture.photoJPEG)
        #expect(await history.optimizedData(of: entry) == blanked)
    }

    /// A smaller HDR image from the final search (#171) replaces tier 1's blanked one, or the
    /// original when every metadata is kept and tier 1 does not run. It is a shrink that stays
    /// HDR: one History entry with the real sizes, marked HDR kept.
    @Test(arguments: [MetadataPolicy(), MetadataPolicy(removeLocation: false, keepOther: true)])
    func aSmallerHDRImageIsWrittenAndRecordedAsAShrinkThatKeptItsHDR(metadata: MetadataPolicy) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "scrunch-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = HistoryStore(directory: directory, limits: HistoryLimits(retention: .sevenDays, maximumSize: 500_000_000))
        let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)
        var blanked = Fixture.photoJPEG
        blanked[blanked.count - 3] ^= 0xFF
        let shrunk = Fixture.photoJPEG.prefix(Fixture.photoJPEG.count / 2)
        let engine = TwoTierEngine(fast: .hdrMetadataRemoved(blanked), final: .hdrShrunk(shrunk))

        let outcome = await ClipboardOptimizer(
            pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: metadata, history: history
        ).run(quality: .balanced)

        let id = try #require(outcome.historyEntry, "expected an entry, got \(outcome)")
        #expect(outcome == .replaced(before: Fixture.photoJPEG.count, after: shrunk.count, historyEntry: id, hdr: .kept))
        #expect(await pasteboard.writes.last == shrunk)
        let entry = try #require(await history.entry(id))
        #expect(entry.originalSize == Fixture.photoJPEG.count)
        #expect(entry.optimizedSize == shrunk.count)
        #expect(entry.hdr == .kept)
        #expect(await history.optimizedData(of: entry) == shrunk)
    }

    /// "Shrink HDR images" reaches the engine's final search (#171): off, the engine only blanks
    /// an HDR image's metadata in place, and the run ends as before #171.
    @Test(arguments: [true, false])
    func shrinkHDRImagesReachesTheFinalSearch(shrinkHDR: Bool) async {
        let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)
        var blanked = Fixture.photoJPEG
        blanked[blanked.count - 3] ^= 0xFF
        let engine = TwoTierEngine(fast: .hdrMetadataRemoved(blanked), final: .hdrMetadataRemoved(blanked))

        let outcome = await ClipboardOptimizer(
            pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy(), shrinkHDR: shrinkHDR
        ).run(quality: .balanced)

        #expect(await engine.finalShrinkHDR == [shrinkHDR])
        #expect(outcome == .hdrMetadataRemoved(size: Fixture.photoJPEG.count))
        #expect(await pasteboard.writes == [blanked])
    }

    @Test(arguments: [true, false], [true, false])
    func anHDRRunRecordsNothingWithHistoryOff(lost: Bool, inFastTier: Bool) async {
        let directory = FileManager.default.temporaryDirectory.appending(path: "scrunch-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = HistoryStore(directory: directory, limits: HistoryLimits(retention: .off, maximumSize: 500_000_000))
        var blanked = Fixture.photoJPEG
        blanked[blanked.count - 3] ^= 0xFF
        let hdr: OptimizeOutcome = lost ? .hdrFlattened(blanked) : .hdrMetadataRemoved(blanked)
        let engine = inFastTier
            ? TwoTierEngine(fast: hdr, final: .unchanged(.alreadyOptimal))
            : TwoTierEngine(fast: .unchanged(.alreadyOptimal), final: hdr)

        let outcome = await ClipboardOptimizer(
            pasteboard: FakePasteboard(jpeg: Fixture.photoJPEG), engine: engine, clock: TestClock(), metadata: MetadataPolicy(),
            history: history
        ).run(quality: .balanced)

        let size = Fixture.photoJPEG.count
        #expect(outcome == (lost ? .hdrFlattened(size: size) : .hdrMetadataRemoved(size: size)))
        #expect(await history.pruneAndList().isEmpty)
    }

    /// A JPEG has no fast lossless step, so with every metadata kept the fast tier has nothing to do.
    @Test func aJPEGSkipsTheFastTierWhenEveryMetadataIsKept() async {
        let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)
        let engine = TwoTierEngine(fast: .unchanged(.alreadyOptimal), final: .changed(pngBytes(30), transparent: false))

        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy(removeLocation: false, keepOther: true))
            .run(quality: .balanced)

        #expect(await engine.fastCalls == 0)
        #expect(await pasteboard.writes == [pngBytes(30)])
    }

    /// The fast tier removes a JPEG's metadata, so the copy never keeps its location while the
    /// final search runs, or when the search finds nothing or is cancelled.
    @Test func aJPEGGetsItsMetadataRemovedInTheFastTier() async {
        var stripped = Fixture.photoJPEG
        stripped.removeLast(10)
        for final in [OptimizeOutcome.unchanged(.encodeFailed), .changed(Fixture.photoJPEG, transparent: false)] {
            let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)
            let engine = TwoTierEngine(fast: .changed(stripped, transparent: false), final: final)

            let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy())
                .run(quality: .balanced)

            #expect(await engine.fastCalls == 1)
            #expect(await pasteboard.writes == [stripped])
            #expect(outcome == .replaced(before: Fixture.photoJPEG.count, after: stripped.count))
        }
    }

    /// The run is cancelled during the final search (#172): the fast tier's removal stands.
    @Test func anHDRJPEGKeepsItsLocationRemovedInTheFastTierWhenTheRunIsCancelled() async {
        let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)
        var blanked = Fixture.photoJPEG
        blanked[blanked.count - 3] ^= 0xFF
        let (searching, started) = AsyncStream.makeStream(of: Void.self)
        let engine = TwoTierEngine(fast: .hdrMetadataRemoved(blanked), final: .hdrMetadataRemoved(blanked), beforeFinal: {
            started.yield()
            try? await Task.sleep(for: .seconds(60))
        })

        let task = Task {
            await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy())
                .run(quality: .balanced)
        }
        for await _ in searching { break }
        task.cancel()
        let outcome = await task.value

        #expect(await pasteboard.writes == [blanked])
        #expect(outcome == .hdrMetadataRemoved(size: Fixture.photoJPEG.count))
    }

    @Test(arguments: [true, false])
    func theEnginesTransparencyDecidesWhetherAPNGIsPromisedAsAJPEG(transparent: Bool) async {
        let promised: [ImageType] = transparent ? [.png] : [.png, .jpeg]
        for (fast, final) in [
            (OptimizeOutcome.changed(pngBytes(60), transparent: transparent), OptimizeOutcome.unchanged(.alreadyOptimal)),
            (.unchanged(.alreadyOptimal), .changed(pngBytes(30), transparent: transparent)),
        ] {
            let pasteboard = FakePasteboard(png: pngBytes(100))
            let engine = TwoTierEngine(fast: fast, final: final)

            _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, pasteContext: PasteContext(pureRustWebP: false) { nil }, clock: TestClock(), metadata: MetadataPolicy())
                .run(quality: .balanced)

            #expect(await pasteboard.promise?.promisedTypes == promised)
        }
    }

    /// The final write reuses the fast write's conversions (#5), so it starts none of its own.
    @Test func warmingStartsBeforeTheFirstPasteboardWriteAndServesBoth() async {
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let engine = TwoTierEngine(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false))
        let startedAtWrite = Mutex<[Int]>([])
        await pasteboard.onWrite { promise in
            // Ends every conversion started so far, so the engine has seen them.
            await promise?.prepared()
            let started = await engine.conversions
            startedAtWrite.withLock { $0.append(started) }
        }

        // A clock that stands still: on the wall clock, a loaded machine could spend the budget
        // before the final search, and the run would end with one write.
        _ = await ClipboardOptimizer(
            pasteboard: pasteboard, engine: engine, pasteContext: PasteContext(pureRustWebP: false) { nil }, clock: TestClock(), metadata: MetadataPolicy()
        )
            .run(quality: .balanced)

        let counts = startedAtWrite.withLock { $0 }
        #expect(counts.count == 2)
        #expect(counts.first.map { $0 > 0 } == true)
        #expect(counts.last == counts.first)
    }

    @Test func aWriteRefusedForANewCopyStopsItsWarming() async throws {
        let pasteboard = FakePasteboard(png: pngBytes(100))
        await pasteboard.copyAfterRead(pngBytes(90))
        let engine = TwoTierEngine(
            fast: .changed(pngBytes(60), transparent: false), final: .unchanged(.alreadyOptimal), conversionsWaitForCancellation: true
        )

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, pasteContext: PasteContext(pureRustWebP: false) { nil }, clock: TestClock(), metadata: MetadataPolicy())
            .run(quality: .balanced)

        #expect(outcome == .clipboardChanged)
        func counts() async -> (started: Int, cancelled: Int) {
            (await engine.conversions, await engine.cancelledConversions)
        }
        let deadline = ContinuousClock.now + .seconds(2)
        var (started, cancelled) = await counts()
        while started == 0 || cancelled < started, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            (started, cancelled) = await counts()
        }
        #expect(started > 0)
        #expect(cancelled == started)
    }
}

/// Answers the fast tier and the full search with set outcomes. Each conversion holds until
/// `release()` or until it is cancelled, so a test sees it in flight without waiting on a clock.
/// Records each conversion as "<type> <preset>" when it starts.
final class HeldConversions: Engine, Sendable {
    private struct State {
        var released = false
        var waiting: [UUID: CheckedContinuation<Void, Never>] = [:]
        var requests: [String] = []
        var cancelled = 0
    }

    private let fast: OptimizeOutcome
    private let final: OptimizeOutcome
    private let state = Mutex(State())
    /// One element each time a conversion ends, cancelled or not.
    let ended: AsyncStream<Void>
    private let end: AsyncStream<Void>.Continuation

    init(fast: OptimizeOutcome, final: OptimizeOutcome) {
        self.fast = fast
        self.final = final
        (ended, end) = AsyncStream.makeStream(of: Void.self)
    }

    /// Every conversion started, as "<type> <preset>".
    var requests: [String] { state.withLock { $0.requests } }
    /// Conversions that ended cancelled.
    var cancelled: Int { state.withLock { $0.cancelled } }

    /// Lets every conversion, held or still to come, finish.
    func release() {
        let waiting = state.withLock { state in
            state.released = true
            defer { state.waiting = [:] }
            return Array(state.waiting.values)
        }
        waiting.forEach { $0.resume() }
    }

    func optimizeFast(_ image: Data, metadata: MetadataPolicy, pureRustPNG: Bool) async throws(EngineFailure) -> OptimizeOutcome { fast }

    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?, shrinkHDR: Bool,
        pureRustPNG: Bool, ownPNGQuantizer: Bool, pureRustJPEG: Bool
    ) async throws(EngineFailure) -> OptimizeOutcome { final }

    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        pureRustPNG: Bool, ownPNGQuantizer: Bool, pureRustWebP: Bool, pureRustJPEG: Bool
    ) async throws(EngineFailure) -> Data {
        state.withLock { $0.requests.append("\(format.rawValue) \(quality.rawValue)") }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (held: CheckedContinuation<Void, Never>) in
                let goOn = state.withLock { state in
                    if state.released || Task.isCancelled { return true }
                    state.waiting[id] = held
                    return false
                }
                if goOn { held.resume() }
            }
        } onCancel: {
            state.withLock { $0.waiting.removeValue(forKey: id) }?.resume()
        }
        defer { end.yield() }
        if Task.isCancelled {
            state.withLock { $0.cancelled += 1 }
            throw .rejected("cancelled")
        }
        return FakeConverter.image(format, quality)
    }

    func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        fatalError("not used")
    }
}

/// A run writes the clipboard twice, the fast tier and then the final result, each with its own
/// promised formats. Conversions from the same original with the same settings are made once
/// per copy and serve both writes (#5).
@Suite(.timeLimit(.minutes(1))) struct SharedConversionsTests {
    /// A 100-byte opaque PNG copy, promised to an unknown app: its JPEG at the preset and its
    /// warmed lossless PNG are converted; the PNG at the preset is the optimized bytes.
    static let distinctConversions = ["public.jpeg balanced", "public.png lossless"]

    /// Runs one copy with a paste context; returns each write's promised formats, in order.
    private func run(
        _ pasteboard: FakePasteboard, engine: any Engine, quality: QualityPreset = .balanced
    ) async -> [PromisedFormats] {
        let promises = Mutex<[PromisedFormats]>([])
        await pasteboard.onWrite { promise in
            if let promise { promises.withLock { $0.append(promise) } }
        }
        _ = await ClipboardOptimizer(
            pasteboard: pasteboard, engine: engine, pasteContext: PasteContext(pureRustWebP: false) { nil }, clock: TestClock(), metadata: MetadataPolicy()
        )
            .run(quality: quality)
        return promises.withLock { $0 }
    }

    @Test func aConversionInFlightForTheFastWriteServesTheFinalWrite() async throws {
        let engine = HeldConversions(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false))

        let promises = await run(FakePasteboard(png: pngBytes(100)), engine: engine)
        engine.release()
        for promise in promises { await promise.prepared() }

        #expect(promises.count == 2)
        #expect(engine.requests.sorted() == Self.distinctConversions)
        #expect(promises.last?.data(for: .jpeg) == FakeConverter.image(.jpeg, .balanced))
    }

    /// The copied type at the preset is each write's own optimized bytes, not a conversion from
    /// the original: the final write never serves the fast result.
    @Test func eachWriteServesItsOwnOptimizedBytesAsTheCopiedType() async throws {
        let engine = HeldConversions(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false))

        let promises = await run(FakePasteboard(png: pngBytes(100)), engine: engine)
        engine.release()

        try #require(promises.count == 2)
        #expect(promises[0].data(for: .png) == pngBytes(60))
        #expect(promises[1].data(for: .png) == pngBytes(30))
    }

    /// Nothing carries over from one copy to the next, even of the same image at the same preset.
    @Test func eachCopyMakesItsOwnConversions() async {
        let engine = HeldConversions(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false))
        engine.release()
        let pasteboard = FakePasteboard(png: pngBytes(100))

        let first = await run(pasteboard, engine: engine)
        await pasteboard.copy(pngBytes(100))
        let second = await run(pasteboard, engine: engine, quality: .smallest)
        for promise in first + second { await promise.prepared() }

        #expect(engine.requests.sorted() == [
            "public.jpeg balanced", "public.jpeg smallest", "public.png lossless", "public.png lossless",
        ])
    }

    /// AppKit finishes the fast write's promised formats when the final write replaces them. The
    /// conversions the final write holds go on.
    @Test func replacingTheFastWriteKeepsTheConversionsTheFinalWriteHolds() async throws {
        let engine = HeldConversions(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false))

        let promises = await run(FakePasteboard(png: pngBytes(100)), engine: engine)
        try #require(promises.count == 2)
        promises[0].finish()
        engine.release()
        await promises[1].prepared()

        #expect(engine.cancelled == 0)
        #expect(promises[1].data(for: .jpeg) == FakeConverter.image(.jpeg, .balanced))
    }

    /// A new copy finishes the final write's promised formats after the fast write's: every
    /// conversion of the run is cancelled.
    @Test func aNewCopyCancelsEveryConversionOfTheRun() async throws {
        let engine = HeldConversions(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false))

        let promises = await run(FakePasteboard(png: pngBytes(100)), engine: engine)
        try #require(promises.count == 2)
        promises[0].finish()
        promises[1].finish()
        var ended = 0
        for await _ in engine.ended {
            ended += 1
            if ended == Self.distinctConversions.count { break }
        }

        #expect(engine.requests.sorted() == Self.distinctConversions)
        #expect(engine.cancelled == Self.distinctConversions.count)
    }
}

/// The engine in the test process, recording the "Pure-Rust WebP encoder" flag of each
/// conversion (#185).
final class ConversionFlagEngine: Engine, Sendable {
    private let recorded = Mutex<[Bool]>([])
    var flags: [Bool] { recorded.withLock { $0 } }

    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?, shrinkHDR: Bool,
        pureRustPNG: Bool, ownPNGQuantizer: Bool, pureRustJPEG: Bool
    ) async throws(EngineFailure) -> OptimizeOutcome {
        try await LocalEngine().optimize(
            image, quality: quality, metadata: metadata, budget: budget, shrinkHDR: shrinkHDR, pureRustPNG: pureRustPNG,
            ownPNGQuantizer: ownPNGQuantizer, pureRustJPEG: pureRustJPEG
        )
    }

    func optimizeFast(_ image: Data, metadata: MetadataPolicy, pureRustPNG: Bool) async throws(EngineFailure) -> OptimizeOutcome {
        try await LocalEngine().optimizeFast(image, metadata: metadata, pureRustPNG: pureRustPNG)
    }

    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy, pureRustPNG: Bool,
        ownPNGQuantizer: Bool, pureRustWebP: Bool, pureRustJPEG: Bool
    ) async throws(EngineFailure) -> Data {
        recorded.withLock { $0.append(pureRustWebP) }
        return try await LocalEngine().convert(
            image, to: format, quality: quality, metadata: metadata, pureRustPNG: pureRustPNG,
            ownPNGQuantizer: ownPNGQuantizer, pureRustWebP: pureRustWebP, pureRustJPEG: pureRustJPEG
        )
    }

    func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        fatalError("not used")
    }
}

/// ADR-0002's clipboard budget for a 12 MP HEIC copy (#114), which depends on the machine's
/// speed: the first result (metadata removal only) on the clipboard within 150 ms. The final
/// result has no time limit (ADR-0002, #172), so only its write is checked. A suite whose name
/// ends in `TimingTests` runs only in scripts/test.sh's Timing step.
@Suite struct ClipboardHEICTimingTests {
    @Test func a12MPHEICCopyHasItsFirstResultOnTheClipboardWithin150ms() async throws {
        let photo = HEICTimingTests.photo12MP
        let engine = InProcessHelper().engine()
        // Once to warm ImageIO up, as a helper that already answered a request is.
        _ = try await engine.optimizeFast(photo, metadata: MetadataPolicy())
        let pasteboard = FakePasteboard(image: photo, type: .heic)
        let writes = Mutex<[ContinuousClock.Instant]>([])
        await pasteboard.onWrite { _ in writes.withLock { $0.append(.now) } }

        let start = ContinuousClock.now
        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy())
            .run(quality: .balanced)

        guard case .replaced = outcome else {
            Issue.record("expected a shrink, got \(outcome)")
            return
        }
        // The fast tier's write, then the final search's.
        #expect(writes.withLock(\.count) == 2)
        let first = try #require(writes.withLock { $0.first }) - start
        #expect(!Fixture.hasLocation(try #require(await pasteboard.writes.first)))
        #expect(first < .milliseconds(150), "\(first)")
    }
}
