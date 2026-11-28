import Foundation
import ScrunchCore
import Testing

actor FakePasteboard: Pasteboard {
    private(set) var image: Data?
    private(set) var imageType: ImageType
    private(set) var types: [[String]]
    private(set) var writeCount = 0
    private(set) var promise: PromisedFormats?
    private var changeCount = 0
    /// Simulates another app copying this PNG right after the optimizer reads the item types.
    private var copiedByAnotherAppAfterTypes: Data?
    /// Simulates another app copying this PNG right after the optimizer reads the PNG.
    private var copiedByAnotherAppAfterRead: Data?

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

    var png: Data? { imageType == .png ? image : nil }

    func copyAfterTypes(_ other: Data) { copiedByAnotherAppAfterTypes = other }
    func copyAfterRead(_ other: Data) { copiedByAnotherAppAfterRead = other }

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

    func replaceImage(_ data: Data, type: ImageType, promising: PromisedFormats?, ifChangeCountIs expected: Int) -> Bool {
        guard changeCount == expected else { return false }
        self.promise = promising
        image = data
        imageType = type
        types = [[type.rawValue, ClipboardPolicy.markerType]]
        writeCount += 1
        changeCount += 1
        return true
    }

    private func copy(_ other: Data) {
        image = other
        imageType = .png
        changeCount += 1
    }
}

/// Leaves every image as it is, for the given reason.
struct Unchanged: Engine {
    let reason: UnchangedReason

    func optimize(_ image: Data, quality: QualityPreset) async throws(EngineFailure) -> OptimizeOutcome {
        .unchanged(reason)
    }

    func convert(_ image: Data, to format: ImageType, quality: QualityPreset) async throws(EngineFailure) -> Data {
        fatalError("not used")
    }

    func isOpaque(_ image: Data) async throws(EngineFailure) -> Bool {
        fatalError("not used")
    }

    func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        fatalError("not used")
    }
}

/// Records the quality of each request, and answers like the real engine.
actor QualitySpy: Engine {
    private(set) var qualities: [QualityPreset] = []

    func optimize(_ image: Data, quality: QualityPreset) async throws(EngineFailure) -> OptimizeOutcome {
        qualities.append(quality)
        return try await LocalEngine().optimize(image, quality: quality)
    }

    nonisolated func convert(_ image: Data, to format: ImageType, quality: QualityPreset) async throws(EngineFailure) -> Data {
        fatalError("not used")
    }

    nonisolated func isOpaque(_ image: Data) async throws(EngineFailure) -> Bool {
        fatalError("not used")
    }

    nonisolated func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        fatalError("not used")
    }
}

@Suite struct ClipboardOptimizerTests {
    @Test func pngIsReplacedWhenTheEngineShrinksIt() async throws {
        let pasteboard = FakePasteboard(png: Fixture.compressible)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine()).run(quality: .balanced)

        let written = try #require(await pasteboard.png)
        #expect(written.count < Fixture.compressible.count)
        #expect(await pasteboard.writeCount == 1)
        #expect(outcome == .replaced(before: Fixture.compressible.count, after: written.count))
    }

    @Test func everyFormatIsPromisedFromTheOriginalWhenAPasteContextIsGiven() async throws {
        let pasteboard = FakePasteboard(png: Fixture.compressible)
        let context = PasteContext { nil }

        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), pasteContext: context).run(quality: .balanced)

        let promise = try #require(await pasteboard.promise)
        #expect(promise.copied == .png)
        #expect(promise.promisedTypes == [.png, .jpeg])
        #expect(promise.data(for: .png) == (await pasteboard.png))
        #expect(promise.original == Fixture.compressible)
        #expect(promise.data(for: .jpeg)?.starts(with: [0xFF, 0xD8, 0xFF]) == true)
    }

    @Test func nothingIsPromisedWithoutAPasteContext() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)

        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine()).run(quality: .balanced)

        #expect(await pasteboard.writeCount == 1)
        #expect(await pasteboard.promise == nil)
    }

    @Test func pngIsLeftUntouchedWhenItDoesNotGetSmaller() async {
        let pasteboard = FakePasteboard(png: Fixture.minimal)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine()).run(quality: .balanced)

        #expect(await pasteboard.png == Fixture.minimal)
        #expect(await pasteboard.writeCount == 0)
        #expect(outcome == .unchanged(size: Fixture.minimal.count, reason: .alreadyOptimal))
    }

    @Test func nothingHappensWhenThereIsNoPNG() async {
        let pasteboard = FakePasteboard(png: nil)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine()).run(quality: .balanced)

        #expect(await pasteboard.png == nil)
        #expect(await pasteboard.writeCount == 0)
        #expect(outcome == .noImage)
    }

    @Test func corruptPNGDataIsLeftUntouchedAndTheEngineErrorIsKept() async throws {
        let corrupt = Data("not really a png".utf8)
        let pasteboard = FakePasteboard(png: corrupt)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine()).run(quality: .balanced)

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

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine()).run(quality: .balanced)

        #expect(await pasteboard.png == Fixture.minimal)
        #expect(await pasteboard.writeCount == 0)
        #expect(outcome == .clipboardChanged)
    }

    @Test func automaticRunSkipsWhatThePolicySkipsWithoutTouchingTheClipboard() async {
        let pasteboard = FakePasteboard(
            png: Fixture.compressible, types: [["public.png", "org.nspasteboard.ConcealedType"]]
        )

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine())
            .runAutomatic(sourceApp: "com.example.Passwords", rules: ClipboardRules(), quality: .balanced)

        #expect(outcome == .skipped(.concealed))
        #expect(await pasteboard.png == Fixture.compressible)
        #expect(await pasteboard.writeCount == 0)
    }

    @Test func automaticRunOptimizesWhatThePolicyAllows() async throws {
        let pasteboard = FakePasteboard(png: Fixture.compressible)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine())
            .runAutomatic(sourceApp: "com.apple.Preview", rules: ClipboardRules(), quality: .balanced)

        let written = try #require(await pasteboard.png)
        #expect(outcome == .replaced(before: Fixture.compressible.count, after: written.count))
    }

    @Test func automaticRunLeavesACopyMadeAfterThePolicyCheckAlone() async {
        let pasteboard = FakePasteboard(png: Fixture.minimal)
        await pasteboard.copyAfterTypes(Fixture.compressible)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine())
            .runAutomatic(sourceApp: "com.apple.Preview", rules: ClipboardRules(), quality: .balanced)

        #expect(outcome == .clipboardChanged)
        #expect(await pasteboard.png == Fixture.compressible)
        #expect(await pasteboard.writeCount == 0)
    }

    @Test func theEnginesReasonForLeavingTheImageIsKept() async {
        for reason in [UnchangedReason.alreadyOptimal, .outOfTime, .encodeFailed] {
            let pasteboard = FakePasteboard(png: Fixture.compressible)

            let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: Unchanged(reason: reason))
                .run(quality: .balanced)

            #expect(outcome == .unchanged(size: Fixture.compressible.count, reason: reason))
            #expect(await pasteboard.writeCount == 0)
        }
    }

    @Test func theStatusLineSaysWhyTheImageWasLeftAsIs() {
        #expect(ClipboardOutcome.unchanged(size: 1, reason: .alreadyOptimal).summary
            == "Already optimal; clipboard left as is")
        #expect(ClipboardOutcome.unchanged(size: 1, reason: .outOfTime).summary
            == "Ran out of time; clipboard left as is")
        #expect(ClipboardOutcome.unchanged(size: 1, reason: .encodeFailed).summary
            == "Could not encode a smaller image; clipboard left as is")
    }

    @Test func aJPEGIsReplacedWithASmallerJPEG() async throws {
        let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine())
            .runAutomatic(sourceApp: "com.apple.Preview", rules: ClipboardRules(), quality: .smallest)

        let written = try #require(await pasteboard.image)
        #expect(await pasteboard.imageType == .jpeg)
        #expect(written.starts(with: [0xFF, 0xD8, 0xFF]))
        #expect(outcome == .replaced(before: Fixture.photoJPEG.count, after: written.count))
    }

    @Test func theChosenQualityReachesTheEngine() async {
        let engine = QualitySpy()

        _ = await ClipboardOptimizer(pasteboard: FakePasteboard(png: Fixture.compressible), engine: engine)
            .run(quality: .lossless)
        _ = await ClipboardOptimizer(pasteboard: FakePasteboard(png: Fixture.compressible), engine: engine)
            .runAutomatic(sourceApp: nil, rules: ClipboardRules(), quality: .smallest)

        #expect(await engine.qualities == [.lossless, .smallest])
    }

    @Test func aCancelledRunWritesNothing() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)

        let task = Task { await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine()).run(quality: .balanced) }
        task.cancel()
        let outcome = await task.value

        #expect(outcome == .cancelled)
        #expect(await pasteboard.png == Fixture.compressible)
        #expect(await pasteboard.writeCount == 0)
    }
}
