import AppKit
@testable import ScrunchCore
import Synchronization
import Testing

let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
let jpegSignature: [UInt8] = [0xFF, 0xD8, 0xFF]

/// Converts after `delay` into a stand-in image: the format's signature, then the preset.
/// Records each request.
final class FakeConverter: Engine, Sendable {
    let delay: Duration
    let fails: Bool
    /// A conversion at this preset takes this long instead, or fails when the delay is nil.
    let slow: (preset: QualityPreset, delay: Duration?)?
    private let requests = Mutex<[String]>([])
    private let encoders = Mutex<[EncoderSwitches]>([])

    init(delay: Duration = .zero, fails: Bool = false, slow: (preset: QualityPreset, delay: Duration?)? = nil) {
        self.delay = delay
        self.fails = fails
        self.slow = slow
    }

    /// Each request as "<type> <preset>".
    var recorded: [String] { requests.withLock { $0 } }
    /// The encoder switches (#198) of each request.
    var recordedEncoders: [EncoderSwitches] { encoders.withLock { $0 } }

    static func image(_ format: ImageType, _ quality: QualityPreset) -> Data {
        Data(format == .png ? pngSignature : jpegSignature) + Data(quality.rawValue.utf8)
    }

    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        encoders: EncoderSwitches
    ) async throws(EngineFailure) -> Data {
        requests.withLock { $0.append("\(format.rawValue) \(quality.rawValue)") }
        self.encoders.withLock { $0.append(encoders) }
        let special = slow.flatMap { $0.preset == quality ? $0 : nil }
        try? await Task.sleep(for: special.map { $0.delay ?? .zero } ?? delay)
        if fails || Task.isCancelled || (special != nil && special?.delay == nil) {
            throw .rejected("cannot convert")
        }
        return Self.image(format, quality)
    }

    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> OptimizeOutcome {
        fatalError("not used")
    }

    func optimizeFast(_ image: Data, metadata: MetadataPolicy, encoders: EncoderSwitches) async throws(EngineFailure) -> OptimizeOutcome {
        fatalError("not used")
    }

    func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        fatalError("not used")
    }
}

/// Holds each conversion until its task is cancelled (#207), or a hang guard. Counts the
/// conversions that started and those that saw the cancel.
final class HeldConverter: Engine, Sendable {
    private let counts = Mutex<(started: Int, cancelled: Int)>((0, 0))

    var started: Int { counts.withLock { $0.started } }
    var cancelled: Int { counts.withLock { $0.cancelled } }

    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        encoders: EncoderSwitches
    ) async throws(EngineFailure) -> Data {
        counts.withLock { $0.started += 1 }
        let giveUp = ContinuousClock.now + InProcessHelper.hangGuard
        while !Task.isCancelled, ContinuousClock.now < giveUp { try? await Task.sleep(for: .milliseconds(5)) }
        if Task.isCancelled { counts.withLock { $0.cancelled += 1 } }
        throw .rejected("cancelled")
    }

    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> OptimizeOutcome {
        fatalError("not used")
    }

    func optimizeFast(_ image: Data, metadata: MetadataPolicy, encoders: EncoderSwitches) async throws(EngineFailure) -> OptimizeOutcome {
        fatalError("not used")
    }

    func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        fatalError("not used")
    }
}

final class Frontmost: Sendable {
    let app = Mutex<String?>(nil)
    func set(_ bundleID: String?) { app.withLock { $0 = bundleID } }
    func callAsFunction() -> String? { app.withLock { $0 } }
}

/// Converts as `FakeConverter` does, and downscales after `delay` into a stand-in PNG: the PNG
/// signature, then "halved" and the preset; or fails when `delay` is nil. Records each downscale.
final class HalvingConverter: Engine, Sendable {
    let converter = FakeConverter()
    let delay: Duration?
    /// Moved on by `takes` in each downscale, when given.
    let clock: TestClock?
    let takes: Duration
    private let downscales = Mutex<[String]>([])

    init(delay: Duration? = .zero, clock: TestClock? = nil, takes: Duration = .zero) {
        self.delay = delay
        self.clock = clock
        self.takes = takes
    }

    /// Each downscale as "<percent>% crop <width>x<height>|none side <side>|none <preset>
    /// <budget>".
    var recorded: [String] { downscales.withLock { $0 } }

    static func halved(_ quality: QualityPreset) -> Data {
        Data(pngSignature) + Data("halved \(quality.rawValue)".utf8)
    }

    func downscale(
        _ image: Data, cropTo crop: PixelRect?, toPercent percent: Int, longestSide: Int?, quality: QualityPreset,
        metadata: MetadataPolicy, budget: Duration?, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> DownscaledImage {
        let cropped = crop.map { "\($0.width)x\($0.height)" } ?? "none"
        let budget = budget.map { "\(Int($0 / .milliseconds(1)))ms" } ?? "unlimited"
        downscales.withLock {
            $0.append("\(percent)% crop \(cropped) side \(longestSide.map(String.init) ?? "none") \(quality.rawValue) \(budget)")
        }
        clock?.advance(by: takes)
        try? await Task.sleep(for: delay ?? .zero)
        guard delay != nil, !Task.isCancelled else { throw .rejected("cannot downscale") }
        return DownscaledImage(data: Self.halved(quality), width: 1, height: 1, transparent: false)
    }

    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        encoders: EncoderSwitches
    ) async throws(EngineFailure) -> Data {
        try await converter.convert(image, to: format, quality: quality, metadata: metadata, encoders: encoders)
    }

    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> OptimizeOutcome {
        fatalError("not used")
    }

    func optimizeFast(_ image: Data, metadata: MetadataPolicy, encoders: EncoderSwitches) async throws(EngineFailure) -> OptimizeOutcome {
        fatalError("not used")
    }

    func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        fatalError("not used")
    }
}

/// Runs against private named pasteboards, never the general one. On the main actor, as AppKit
/// asks for promised data at paste time.
@MainActor
@Suite(.serialized) struct PromisedFormatsTests {
    static let figma = "com.figma.Desktop"
    let frontmost = Frontmost()

    private func withPrivatePasteboard<T>(_ body: (NSPasteboard) async throws -> T) async rethrows -> T {
        let pasteboard = NSPasteboard(name: .init("scrunch-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        return try await body(pasteboard)
    }

    /// Copies `original` with a caption, then writes it the way the optimizer does: every image
    /// type promised, `optimized` as the copied type at the preset.
    @discardableResult
    private func copyAndWrite(
        _ original: Data, type: ImageType, optimized: Data? = nil, opaque: Bool = true, engine: any Engine,
        waitBudget: Duration = PasteContext.defaultWaitBudget, metadata: MetadataPolicy = MetadataPolicy(),
        encoders: EncoderSwitches = EncoderSwitches(), rules: ClipboardRules = ClipboardRules(),
        maximumSize: MaximumSize? = nil, to nsPasteboard: NSPasteboard
    ) async -> (PromisedFormats, SystemPasteboard) {
        let item = NSPasteboardItem()
        item.setData(original, forType: .init(type.rawValue))
        item.setString("caption", forType: .string)
        nsPasteboard.clearContents()
        nsPasteboard.writeObjects([item])
        let frontmost = self.frontmost
        let context = PasteContext(waitBudget: waitBudget, rules: rules, maximumSize: maximumSize) { frontmost() }
        let promise = PromisedFormats(
            original: original, copied: type, optimized: optimized ?? FakeConverter.image(type, .balanced),
            opaque: opaque, quality: .balanced, metadata: metadata, encoders: encoders, engine: engine, context: context,
            screenshot: original
        )
        let pasteboard = SystemPasteboard(name: nsPasteboard.name)
        promise.prepare()  // As the optimizer does, before the write.
        let written = await pasteboard.replaceImage(
            optimized ?? FakeConverter.image(type, .balanced), type: type, promising: promise,
            ifChangeCountIs: nsPasteboard.changeCount
        )
        #expect(written != nil)
        return (promise, pasteboard)
    }

    private func item(_ nsPasteboard: NSPasteboard) throws -> NSPasteboardItem {
        try #require(nsPasteboard.pasteboardItems?.first)
    }

    private func timed<T>(_ body: () -> T) -> (T, Duration) {
        let start = ContinuousClock.now
        let result = body()
        return (result, ContinuousClock.now - start)
    }

    // MARK: What is on the clipboard

    @Test func bothFormatsArePromisedWithTheCaptionAndTheMarker() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            await copyAndWrite(Fixture.compressible, type: .png, engine: FakeConverter(), to: nsPasteboard)

            let item = try item(nsPasteboard)

            #expect(item.types.contains(.png))
            #expect(item.types.contains(.init("public.jpeg")))
            #expect(item.string(forType: .string) == "caption")
            #expect(item.types.contains(.init(ClipboardPolicy.markerType)))
        }
    }

    @Test func aTransparentPNGIsNeverPromisedAsAJPEG() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            await copyAndWrite(Fixture.compressible, type: .png, opaque: false, engine: FakeConverter(), to: nsPasteboard)

            let item = try item(nsPasteboard)

            #expect(item.types.contains(.png))
            #expect(!item.types.contains(.init("public.jpeg")))
        }
    }

    // MARK: Which bytes a paste gets

    @Test func anUnknownAppGetsTheCopiedFormatAsOptimized() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            let optimized = Data(pngSignature) + Data("optimized".utf8)
            await copyAndWrite(Fixture.compressible, type: .png, optimized: optimized, engine: FakeConverter(), to: nsPasteboard)

            let item = try item(nsPasteboard)

            #expect(item.data(forType: .png) == optimized)
        }
    }

    @Test func theFirstPasteTargetChoosesAndLaterPastesGetTheSameBytes() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.figma)
            let (promise, _) = await copyAndWrite(Fixture.compressible, type: .png, engine: FakeConverter(), to: nsPasteboard)
            await promise.prepared()  // Ready before the paste, so the wait budget plays no part.
            let item = try item(nsPasteboard)

            let first = item.data(forType: .png)
            frontmost.set(nil)
            let second = item.data(forType: .png)

            #expect(first == FakeConverter.image(.png, .lossless))
            #expect(second == first)
        }
    }

    /// A HEIC or AVIF copy (#114) is promised as itself, with its optimized bytes for every
    /// paste target, and as a PNG and a JPEG made from it, as a PNG or JPEG copy is.
    @Test(arguments: [ImageType.heic, .avif], [nil, "com.figma.Desktop", "com.tinyspeck.slackmacgap"])
    func aHEICOrAVIFCopyGoesOutAsItselfAndAsPNGAndJPEG(_ type: ImageType, _ target: String?) async throws {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(target)
            let optimized = Data("optimized \(type.rawValue)".utf8)
            let (promise, _) = await copyAndWrite(
                Data("original".utf8), type: type, optimized: optimized, engine: FakeConverter(), to: nsPasteboard
            )
            await promise.prepared()  // Ready before the paste, so the wait budget plays no part.
            let item = try item(nsPasteboard)

            #expect(promise.promisedTypes == [type, .png, .jpeg])
            #expect(item.data(forType: .init(type.rawValue)) == optimized)
            #expect(item.data(forType: .png)?.starts(with: pngSignature) == true)
            #expect(item.data(forType: .init("public.jpeg"))?.starts(with: jpegSignature) == true)
        }
    }

    static let keepEverything = MetadataPolicy(removeLocation: false, keepOther: true)

    @Test func aSmallPNGCopyWithEveryMetadataKeptGetsItsLosslessPNGWhenReadyAndSmaller() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.figma)
            let engine = FakeConverter()
            let (promise, _) = await copyAndWrite(
                Fixture.compressible, type: .png, engine: engine, metadata: Self.keepEverything, to: nsPasteboard
            )
            await promise.prepared()  // Ready before the paste, so the wait budget plays no part.

            let item = try item(nsPasteboard)

            #expect(item.data(forType: .png) == FakeConverter.image(.png, .lossless))
        }
    }

    @Test func aSmallPNGCopyWithEveryMetadataKeptGetsTheOriginalWhenItsLosslessPNGIsLarger() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.figma)
            let original = Data(pngSignature) + Data("x".utf8)  // Smaller than any fake result.
            await copyAndWrite(original, type: .png, engine: FakeConverter(), metadata: Self.keepEverything, to: nsPasteboard)

            let item = try item(nsPasteboard)

            #expect(item.data(forType: .png) == original)
        }
    }

    /// Returns how long the paste took.
    func pasteASmallPNGCopyWithEveryMetadataKeptWhenItsLosslessPNGIsLate() async throws -> Duration {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.figma)
            let engine = FakeConverter(delay: .seconds(3))
            await copyAndWrite(
                Fixture.compressible, type: .png, engine: engine, waitBudget: .milliseconds(100),
                metadata: Self.keepEverything, to: nsPasteboard
            )

            let item = try item(nsPasteboard)
            let (png, elapsed) = timed { item.data(forType: .png) }

            #expect(png == Fixture.compressible)
            return elapsed
        }
    }

    @Test func aSmallPNGCopyWithEveryMetadataKeptGetsTheOriginalWhenItsLosslessPNGIsLate() async throws {
        _ = try await pasteASmallPNGCopyWithEveryMetadataKeptWhenItsLosslessPNGIsLate()
    }

    /// Returns how long the paste took.
    func pasteALargePNGCopyWithEveryMetadataKept() async throws -> Duration {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.figma)
            let engine = FakeConverter(delay: .milliseconds(200))
            let original = Data(pngSignature) + Data(count: PromisedFormats.losslessWarmLimit)
            let (promise, _) = await copyAndWrite(original, type: .png, engine: engine, metadata: Self.keepEverything, to: nsPasteboard)

            let item = try item(nsPasteboard)
            let (png, elapsed) = timed { item.data(forType: .png) }

            #expect(png == original)
            // Every started conversion has recorded its request once these have all ended.
            await promise.prepared()
            #expect(!engine.recorded.contains("png lossless"))
            promise.finish()
            return elapsed
        }
    }

    @Test func aLargePNGCopyWithEveryMetadataKeptIsNotWarmedAndGetsTheOriginal() async throws {
        _ = try await pasteALargePNGCopyWithEveryMetadataKept()
    }

    @Test func aLosslessPNGOfAPNGCopyIsConvertedWhenMetadataIsRemoved() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.figma)
            let engine = FakeConverter()
            let (promise, _) = await copyAndWrite(Fixture.compressible, type: .png, engine: engine, to: nsPasteboard)
            await promise.prepared()  // Ready before the paste, so the wait budget plays no part.

            let item = try item(nsPasteboard)

            #expect(item.data(forType: .png) == FakeConverter.image(.png, .lossless))
        }
    }

    /// The encoder switches (#198) given to the promised formats reach every conversion as they
    /// were given: the one route they take into a copy's conversions.
    @Test(arguments: [EncoderSwitchesBitmaskTests.allOn, EncoderSwitchesBitmaskTests.allOff])
    func theEncoderSwitchesReachTheConversions(_ switches: EncoderSwitches) async throws {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.figma)
            let engine = FakeConverter()
            let (promise, _) = await copyAndWrite(
                Fixture.compressible, type: .png, engine: engine, encoders: switches, to: nsPasteboard
            )
            await promise.prepared()

            #expect(!engine.recordedEncoders.isEmpty)
            #expect(engine.recordedEncoders.allSatisfy { $0 == switches })
        }
    }

    @Test func theCopiedTypeFallsBackToTheOptimizedBytesWhenItsConversionFails() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.figma)
            let optimized = Data(pngSignature) + Data("optimized".utf8)
            await copyAndWrite(
                Fixture.compressible, type: .png, optimized: optimized, engine: FakeConverter(fails: true),
                metadata: MetadataPolicy(removeLocation: true, keepOther: true), to: nsPasteboard
            )

            let item = try item(nsPasteboard)

            #expect(item.data(forType: .png) == optimized)
        }
    }

    @Test func theCopiedTypeFallsBackToTheOptimizedBytesWhenItsConversionIsLate() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.figma)
            let optimized = Data(pngSignature) + Data("optimized".utf8)
            await copyAndWrite(
                Fixture.compressible, type: .png, optimized: optimized, engine: FakeConverter(delay: .seconds(3)),
                waitBudget: .milliseconds(100), to: nsPasteboard
            )

            let item = try item(nsPasteboard)

            #expect(item.data(forType: .png) == optimized)
        }
    }

    /// Returns how long the paste took.
    func pasteAnotherTypeThatIsNotReadyInTime() async throws -> Duration {
        try await withPrivatePasteboard { nsPasteboard in
            await copyAndWrite(
                Fixture.compressible, type: .png, engine: FakeConverter(delay: .seconds(3)),
                waitBudget: .milliseconds(100), to: nsPasteboard
            )

            let item = try item(nsPasteboard)
            let (jpeg, elapsed) = timed { item.data(forType: .init("public.jpeg")) }

            #expect(jpeg == nil)
            return elapsed
        }
    }

    @Test func anotherTypeThatIsNotReadyInTimeGetsNothing() async throws {
        _ = try await pasteAnotherTypeThatIsNotReadyInTime()
    }

    @Test func anotherTypeThatFailsGetsNothing() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            await copyAndWrite(Fixture.photoJPEG, type: .jpeg, engine: FakeConverter(fails: true), to: nsPasteboard)

            let item = try item(nsPasteboard)

            #expect(item.data(forType: .png) == nil)
        }
    }

    // MARK: Paste rules (#21)

    static let chat = "com.example.Chat"
    /// A "Pasted into" Smallest rule for Chat; the copies here are Balanced.
    static let chatSmallest = ClipboardRules(apps: [
        AppRule(bundleID: chat, name: "Chat", kind: .pastedInto, action: .preset(.smallest)),
    ])

    @Test(arguments: [ImageType.png, .jpeg])
    func aPasteIntoAnAppWithAPasteRuleGetsBytesMadeAtItsPreset(_ type: ImageType) async throws {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.chat)
            await copyAndWrite(Fixture.compressible, type: .png, engine: FakeConverter(), rules: Self.chatSmallest, to: nsPasteboard)

            let item = try item(nsPasteboard)

            #expect(item.data(forType: .init(type.rawValue)) == FakeConverter.image(type, .smallest))
        }
    }

    /// The rule is explicit: a target that prefers a lossless PNG gets a PNG at the rule's preset.
    @Test func aPasteRuleWinsOverALosslessPNGPreference() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.figma)
            let rules = ClipboardRules(apps: [
                AppRule(bundleID: Self.figma, name: "Figma", kind: .pastedInto, action: .preset(.smallest)),
            ])
            await copyAndWrite(
                Fixture.compressible, type: .png, engine: FakeConverter(), metadata: Self.keepEverything, rules: rules,
                to: nsPasteboard
            )

            let item = try item(nsPasteboard)

            #expect(item.data(forType: .png) == FakeConverter.image(.png, .smallest))
        }
    }

    @Test func aPasteIntoAnAppWithNoPasteRuleGetsTheSameBytesAsWithoutRules() async throws {
        func paste(rules: ClipboardRules) async throws -> [Data?] {
            try await withPrivatePasteboard { nsPasteboard in
                frontmost.set("com.example.Other")
                let (promise, _) = await copyAndWrite(
                    Fixture.compressible, type: .png, engine: FakeConverter(), rules: rules, to: nsPasteboard
                )
                await promise.prepared()  // Ready before the paste, so the wait budget plays no part.
                let item = try item(nsPasteboard)
                return [item.data(forType: .png), item.data(forType: .init("public.jpeg"))]
            }
        }

        let withoutRules = try await paste(rules: ClipboardRules())
        let withAChatRule = try await paste(rules: Self.chatSmallest)

        #expect(withAChatRule == withoutRules)
        #expect(withoutRules == [FakeConverter.image(.png, .balanced), FakeConverter.image(.jpeg, .balanced)])
    }

    @Test func aPasteRuleAtTheCopysPresetMakesNothingNew() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.chat)
            let engine = FakeConverter()
            let rules = ClipboardRules(apps: [
                AppRule(bundleID: Self.chat, name: "Chat", kind: .pastedInto, action: .preset(.balanced)),
            ])
            let (promise, _) = await copyAndWrite(Fixture.compressible, type: .png, engine: engine, rules: rules, to: nsPasteboard)
            await promise.prepared()
            let before = engine.recorded

            _ = try item(nsPasteboard).data(forType: .init("public.jpeg"))

            #expect(engine.recorded == before)
        }
    }

    /// A paste rule picks only the preset of a PNG or a JPEG: a HEIC or AVIF copy (#114) still
    /// goes out as itself only as its optimized bytes.
    @Test func aHEICCopyGoesOutAsItselfAsOptimizedEvenWithAPasteRule() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.chat)
            let optimized = Data("optimized heic".utf8)
            await copyAndWrite(
                Data("original".utf8), type: .heic, optimized: optimized, engine: FakeConverter(), rules: Self.chatSmallest,
                to: nsPasteboard
            )

            let item = try item(nsPasteboard)

            #expect(item.data(forType: .init(ImageType.heic.rawValue)) == optimized)
            #expect(item.data(forType: .png) == FakeConverter.image(.png, .smallest))
        }
    }

    /// The rule's conversion fails, or is `slow` past the wait: the paste gets the copy-time
    /// bytes for that type. Returns how long the paste took.
    func pasteWithARuleWhoseConversionIsNotReady(slow: Duration?) async throws -> Duration {
        try await withPrivatePasteboard { nsPasteboard in
            let engine = FakeConverter(slow: (.smallest, slow))
            let (promise, _) = await copyAndWrite(
                Fixture.compressible, type: .png, engine: engine, waitBudget: .milliseconds(200),
                rules: Self.chatSmallest, to: nsPasteboard
            )
            await promise.prepared()  // The copy-time bytes are ready; the rule's are not started.
            frontmost.set(Self.chat)  // After the copy, so the copy does not warm the rule (#337).
            let item = try item(nsPasteboard)

            let (jpeg, elapsed) = timed { item.data(forType: .init("public.jpeg")) }

            #expect(jpeg == FakeConverter.image(.jpeg, .balanced))
            return elapsed
        }
    }

    /// A large PNG copy pasted into Figma, which has a paste rule whose conversion is later than
    /// the wait. Figma's own lossless PNG is not warmed for a large copy, so it starts at the
    /// paste; it must run alongside the rule's conversion, in the same wait. Returns the PNG
    /// pasted and how long the paste took.
    func pasteALargePNGIntoFigmaWithALatePasteRule() async throws -> (Data?, Duration) {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.figma)
            let rules = ClipboardRules(apps: [
                AppRule(bundleID: Self.figma, name: "Figma", kind: .pastedInto, action: .preset(.smallest)),
            ])
            let engine = FakeConverter(slow: (.smallest, .seconds(3)))
            let original = Data(pngSignature) + Data(count: PromisedFormats.losslessWarmLimit)
            let (promise, _) = await copyAndWrite(
                original, type: .png, engine: engine, waitBudget: .seconds(1), rules: rules, to: nsPasteboard
            )
            let item = try item(nsPasteboard)

            let result = timed { item.data(forType: .png) }

            promise.finish()
            return result
        }
    }

    @Test func aPasteGetsTheCopyTimeBytesWhenTheRulesConversionIsLate() async throws {
        _ = try await pasteWithARuleWhoseConversionIsNotReady(slow: .seconds(3))
    }

    @Test func aPasteGetsTheCopyTimeBytesWhenTheRulesConversionFails() async throws {
        _ = try await pasteWithARuleWhoseConversionIsNotReady(slow: nil)
    }

    // MARK: Warm-up for a paste rule (#21)

    @Test func activatingAnAppWithAPasteRuleStartsOneConversionAtItsPreset() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            let engine = FakeConverter()
            let (promise, pasteboard) = await copyAndWrite(
                Fixture.compressible, type: .png, engine: engine, rules: Self.chatSmallest, to: nsPasteboard
            )
            await promise.prepared()
            let before = engine.recorded.count

            await pasteboard.warmPromise(for: Self.chat)
            await promise.prepared()

            #expect(Array(engine.recorded.dropFirst(before)) == ["public.png smallest"])
        }
    }

    /// A paste into an app whose rule's conversion is finished, warmed when the app became
    /// frontmost, gets the rule's bytes and starts no conversion for what it would get with no
    /// rule: the decoder helper is shared. Figma's lossless PNG is not warmed for a large copy.
    @Test func aPasteWithAFinishedPasteRuleStartsNoOtherConversion() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.figma)
            let rules = ClipboardRules(apps: [
                AppRule(bundleID: Self.figma, name: "Figma", kind: .pastedInto, action: .preset(.smallest)),
            ])
            let engine = FakeConverter()
            let original = Data(pngSignature) + Data(count: PromisedFormats.losslessWarmLimit)
            let (promise, pasteboard) = await copyAndWrite(
                original, type: .png, engine: engine, rules: rules, to: nsPasteboard
            )
            await pasteboard.warmPromise(for: Self.figma)
            await promise.prepared()
            let before = engine.recorded

            let png = try item(nsPasteboard).data(forType: .png)
            await promise.prepared()

            #expect(png == FakeConverter.image(.png, .smallest))
            #expect(engine.recorded == before)
        }
    }

    /// The app frontmost at the copy never becomes frontmost, so the copy starts its paste rule's
    /// conversion (#337), before any paste.
    @Test func aCopyStartsThePasteRuleConversionOfTheAppFrontmostAtTheCopy() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.chat)
            let engine = FakeConverter()
            let (promise, _) = await copyAndWrite(
                Fixture.compressible, type: .png, engine: engine, rules: Self.chatSmallest, to: nsPasteboard
            )
            await promise.prepared()

            #expect(engine.recorded.filter { $0.hasSuffix(" smallest") } == ["public.png smallest"])
        }
    }

    @Test func activatingAnAppWithNoPasteRuleStartsNothing() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            let engine = FakeConverter()
            let (promise, pasteboard) = await copyAndWrite(
                Fixture.compressible, type: .png, engine: engine, rules: Self.chatSmallest, to: nsPasteboard
            )
            await promise.prepared()
            let before = engine.recorded

            await pasteboard.warmPromise(for: "com.example.Other")
            await pasteboard.warmPromise(for: nil)
            await promise.prepared()

            #expect(engine.recorded == before)
        }
    }

    @Test func activatingAnAppWithAPasteRuleWithNoPromiseOnTheClipboardStartsNothing() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            let engine = FakeConverter()
            let (promise, pasteboard) = await copyAndWrite(
                Fixture.compressible, type: .png, engine: engine, rules: Self.chatSmallest, to: nsPasteboard
            )
            await promise.prepared()
            let before = engine.recorded
            nsPasteboard.clearContents()
            nsPasteboard.setString("copied meanwhile", forType: .string)

            await pasteboard.warmPromise(for: Self.chat)
            await promise.prepared()

            #expect(engine.recorded == before)
        }
    }

    // MARK: Halve Retina screenshots (#120)

    /// A "Pasted into" Smallest rule for Chat that halves Retina screenshots.
    static let chatHalving = ClipboardRules(apps: [
        AppRule(bundleID: chat, name: "Chat", kind: .pastedInto, action: .preset(.smallest), halvesRetinaScreenshots: true),
    ])

    static func retina(width: Int = 40, height: Int = 30) throws -> Data {
        try RetinaFixture.png(width: width, height: height, density: (5669, 5669))
    }

    /// Through the decoder helper: a 2x screenshot pasted into an app whose rule halves gets a
    /// PNG at half its width and height, and its density says 72 dpi.
    @Test func aRetinaScreenshotPastedIntoAHalvingAppGetsAPNGAtHalfItsSizeAnd72DPI() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.chat)
            // A wait long enough for the helper on any machine: the result is tested, not the wait.
            await copyAndWrite(
                try Self.retina(), type: .png, engine: InProcessHelper().engine(), waitBudget: .seconds(60),
                rules: Self.chatHalving, to: nsPasteboard
            )

            let png = try #require(try item(nsPasteboard).data(forType: .png))

            #expect(RetinaFixture.size(of: png).map { [$0.0, $0.1] } == [20, 15])
            #expect(RetinaFixture.dpi(of: png).map { [$0.0, $0.1] } == [72, 72])
        }
    }

    /// Through the decoder helper: a target that takes a JPEG gets a JPEG at half the size, and
    /// its density says 72 dpi too, whatever metadata is kept.
    @Test(arguments: [false, true])
    func aRetinaScreenshotPastedIntoAHalvingAppGetsAJPEGAtHalfItsSizeAnd72DPI(_ keepsMetadata: Bool) async throws {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.chat)
            // A wait long enough for the helper on any machine: the result is tested, not the wait.
            await copyAndWrite(
                try Self.retina(), type: .png, engine: InProcessHelper().engine(), waitBudget: .seconds(60),
                metadata: keepsMetadata ? Self.keepEverything : MetadataPolicy(), rules: Self.chatHalving,
                to: nsPasteboard
            )

            let jpeg = try #require(try item(nsPasteboard).data(forType: .init("public.jpeg")))

            #expect(jpeg.starts(with: jpegSignature))
            #expect(RetinaFixture.size(of: jpeg).map { [$0.0, $0.1] } == [20, 15])
            #expect(RetinaFixture.dpi(of: jpeg).map { [$0.0, $0.1] } == [72, 72])
        }
    }

    @Test func aHalvedPNGIsMadeFromTheOriginalAtTheRulesPresetInTheHelpersBudget() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.chat)
            let engine = HalvingConverter()
            await copyAndWrite(try Self.retina(), type: .png, engine: engine, rules: Self.chatHalving, to: nsPasteboard)

            let png = try item(nsPasteboard).data(forType: .png)

            #expect(png == HalvingConverter.halved(.smallest))
            #expect(engine.recorded == ["50% crop none side none smallest 1000ms"])
        }
    }

    /// A target that takes a JPEG gets a JPEG of the halved image at the rule's preset, made from
    /// a lossless halved PNG, so it loses quality once.
    @Test func aHalvedJPEGIsConvertedFromALosslessHalvedPNG() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            let engine = HalvingConverter()
            let (promise, _) = await copyAndWrite(
                try Self.retina(), type: .png, engine: engine, rules: Self.chatHalving, to: nsPasteboard
            )
            await promise.prepared()
            frontmost.set(Self.chat)  // After the copy, so its halved PNG is not warmed (#337).
            let before = engine.converter.recorded

            let jpeg = try item(nsPasteboard).data(forType: .init("public.jpeg"))

            // The converter's JPEG, with a JFIF segment saying 72 dpi after its start.
            let jfif72: [UInt8] = [0xFF, 0xE0, 0, 16, 0x4A, 0x46, 0x49, 0x46, 0, 1, 1, 1, 0, 72, 0, 72, 0, 0]
            let converted = FakeConverter.image(.jpeg, .smallest)
            #expect(jpeg == converted.prefix(2) + jfif72 + converted.dropFirst(2))
            #expect(engine.recorded == ["50% crop none side none lossless 1000ms"])
            #expect(Array(engine.converter.recorded.dropFirst(before.count)) == ["public.jpeg smallest"])
        }
    }

    /// A downscale that used the whole budget leaves none for the JPEG: it is not started, and
    /// the halved JPEG fails, so a paste falls back.
    @Test func aHalvedJPEGIsNotConvertedWhenTheDownscaleUsedTheWholeBudget() async throws {
        let clock = TestClock()
        let engine = HalvingConverter(clock: clock, takes: .seconds(1))  // The helper's budget.
        let conversions = CopyConversions(
            original: try Self.retina(), metadata: MetadataPolicy(), encoders: EncoderSwitches(), engine: engine,
            screenshot: try Self.retina(), clock: clock
        )
        let request = ConversionRequest(type: .jpeg, quality: .smallest, halved: true)
        defer { conversions.release([request]) }

        let job = conversions.hold(request)
        await job.task?.value

        #expect(job.ready == nil)
        #expect(engine.recorded == ["50% crop none side none lossless 1000ms"])
        #expect(engine.converter.recorded.isEmpty)
    }

    @Test func withHalvingOffARetinaScreenshotGetsTheFullSizeRuleResult() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.chat)
            let engine = HalvingConverter()
            await copyAndWrite(try Self.retina(), type: .png, engine: engine, rules: Self.chatSmallest, to: nsPasteboard)

            let png = try item(nsPasteboard).data(forType: .png)

            #expect(png == FakeConverter.image(.png, .smallest))
            #expect(engine.recorded.isEmpty)
        }
    }

    @Test(arguments: [("72 dpi", ImageType.png), ("no density", .png), ("JPEG", .jpeg)])
    func anImageThatIsNotARetinaScreenshotIsNotHalved(_ name: String, _ type: ImageType) async throws {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.chat)
            let engine = HalvingConverter()
            let original = switch name {
            case "72 dpi": try RetinaFixture.png(width: 40, height: 30, density: (2835, 2835))
            case "no density": try RetinaFixture.png(width: 40, height: 30, density: nil)
            default: Fixture.photoJPEG
            }
            await copyAndWrite(original, type: type, engine: engine, rules: Self.chatHalving, to: nsPasteboard)

            let png = try item(nsPasteboard).data(forType: .png)

            #expect(png == FakeConverter.image(.png, .smallest))
            #expect(engine.recorded.isEmpty)
        }
    }

    /// A halved and a full-size image of the same format and preset are different jobs: one app's
    /// paste never gets the other's.
    @Test func halvedAndFullSizeResultsAtTheSamePresetAreDifferentJobs() async throws {
        let mail = "com.example.Mail"
        let rules = ClipboardRules(apps: Self.chatHalving.apps + [
            AppRule(bundleID: mail, name: "Mail", kind: .pastedInto, action: .preset(.smallest)),
        ])
        let frontmost = Frontmost()
        let promise = PromisedFormats(
            original: try Self.retina(), copied: .png, optimized: FakeConverter.image(.png, .balanced), opaque: true,
            quality: .balanced, metadata: MetadataPolicy(), encoders: EncoderSwitches(), engine: HalvingConverter(),
            context: PasteContext(waitBudget: .seconds(60), rules: rules) { frontmost() }, screenshot: try Self.retina()
        )
        defer { promise.finish() }

        frontmost.set(mail)
        let fullSize = promise.data(for: .png)
        frontmost.set(Self.chat)
        let halved = promise.data(for: .png)

        #expect(fullSize == FakeConverter.image(.png, .smallest))
        #expect(halved == HalvingConverter.halved(.smallest))
    }

    /// Halving works at the copy's own preset too: the rule asks for a new size, not only a new
    /// preset.
    @Test func aHalvingRuleAtTheCopysPresetStillHalves() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.chat)
            let engine = HalvingConverter()
            let rules = ClipboardRules(apps: [
                AppRule(
                    bundleID: Self.chat, name: "Chat", kind: .pastedInto, action: .preset(.balanced),
                    halvesRetinaScreenshots: true
                ),
            ])
            await copyAndWrite(try Self.retina(), type: .png, engine: engine, rules: rules, to: nsPasteboard)

            #expect(try item(nsPasteboard).data(forType: .png) == HalvingConverter.halved(.balanced))
        }
    }

    /// Odd sides round down, to at least 1 pixel: the helper is asked for half of the even part.
    @Test(arguments: [(41, 31, "40x30"), (1, 3, "1x2")])
    func oddSidesRoundDown(_ width: Int, _ height: Int, _ crop: String) async throws {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.chat)
            let engine = HalvingConverter()
            await copyAndWrite(
                try Self.retina(width: width, height: height), type: .png, engine: engine, rules: Self.chatHalving,
                to: nsPasteboard
            )

            _ = try item(nsPasteboard).data(forType: .png)

            #expect(engine.recorded == ["50% crop \(crop) side none smallest 1000ms"])
        }
    }

    /// Through the decoder helper, as the app makes them.
    @Test(arguments: [(41, 31, [20, 15]), (3, 1, [1, 1])])
    func oddSidesRoundDownThroughTheHelper(_ width: Int, _ height: Int, _ halved: [Int]) async throws {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.chat)
            await copyAndWrite(
                try Self.retina(width: width, height: height), type: .png, engine: InProcessHelper().engine(),
                waitBudget: .seconds(60), rules: Self.chatHalving, to: nsPasteboard
            )

            let png = try #require(try item(nsPasteboard).data(forType: .png))

            #expect(RetinaFixture.size(of: png).map { [$0.0, $0.1] } == halved)
        }
    }

    /// Maximum size (#119) still caps a halved image.
    @Test func maximumSizeStillCapsAHalvedImage() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.chat)
            await copyAndWrite(
                try Self.retina(width: 2600, height: 10), type: .png, engine: InProcessHelper().engine(),
                waitBudget: .seconds(60), rules: Self.chatHalving, maximumSize: .pixels1280, to: nsPasteboard
            )

            let png = try #require(try item(nsPasteboard).data(forType: .png))

            #expect(RetinaFixture.size(of: png).map { [$0.0, $0.1] } == [1280, 5])
        }
    }

    /// The halved image fails: the paste gets the copy-time bytes, at full size.
    @Test(arguments: [ImageType.png, .jpeg])
    func aPasteGetsTheFullSizeCopyTimeBytesWhenTheHalvedImageFails(_ type: ImageType) async throws {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.chat)
            let (promise, _) = await copyAndWrite(
                try Self.retina(), type: .png, engine: HalvingConverter(delay: nil), rules: Self.chatHalving,
                to: nsPasteboard
            )
            await promise.prepared()

            let data = try item(nsPasteboard).data(forType: .init(type.rawValue))

            #expect(data == FakeConverter.image(type, .balanced))
        }
    }

    /// The halved image is later than the wait: the paste gets the copy-time bytes, at full size.
    /// Returns how long the paste took.
    func pasteWithAHalvedImageThatIsLate() async throws -> Duration {
        try await withPrivatePasteboard { nsPasteboard in
            let (promise, _) = await copyAndWrite(
                try Self.retina(), type: .png, engine: HalvingConverter(delay: .seconds(3)),
                waitBudget: .milliseconds(200), rules: Self.chatHalving, to: nsPasteboard
            )
            await promise.prepared()  // The copy-time bytes are ready; the halved image is not started.
            frontmost.set(Self.chat)  // After the copy, so the copy does not warm it (#337).
            let item = try item(nsPasteboard)

            let (png, elapsed) = timed { item.data(forType: .png) }

            promise.finish()
            #expect(png == FakeConverter.image(.png, .balanced))
            return elapsed
        }
    }

    @Test func aPasteGetsTheFullSizeCopyTimeBytesWhenTheHalvedImageIsLate() async throws {
        _ = try await pasteWithAHalvedImageThatIsLate()
    }

    /// Through the decoder helper, a full-size Retina screenshot (#337), 3024 × 1964 at 144 dpi,
    /// copied while `target`, whose Balanced rule halves, is frontmost, then pasted there as
    /// `type`, the type `target` prefers, once everything the copy started has ended. `target`
    /// never becomes frontmost after the copy, so no activation starts the halved image.
    func pasteAFullSizeRetinaScreenshotCopiedInAHalvingApp(
        _ target: String, as type: ImageType
    ) async throws -> Data? {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(target)
            let rules = ClipboardRules(apps: [
                AppRule(
                    bundleID: target, name: "Target", kind: .pastedInto, action: .preset(.balanced),
                    halvesRetinaScreenshots: true
                ),
            ])
            let screenshot = try RetinaFixture.png(width: 3024, height: 1964, density: (5669, 5669), noisy: true)
            let (promise, _) = await copyAndWrite(
                screenshot, type: .png, optimized: screenshot, engine: InProcessHelper().engine(), rules: rules,
                to: nsPasteboard
            )
            await promise.prepared()

            return try item(nsPasteboard).data(forType: .init(type.rawValue))
        }
    }

    @Test func activatingAnAppWhoseRuleHalvesStartsTheHalvedImage() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            let engine = HalvingConverter()
            let (promise, pasteboard) = await copyAndWrite(
                try Self.retina(), type: .png, engine: engine, rules: Self.chatHalving, to: nsPasteboard
            )
            await promise.prepared()

            await pasteboard.warmPromise(for: Self.chat)
            await promise.prepared()

            #expect(engine.recorded.count == 1)
        }
    }

    // MARK: The real path, through the decoder helper

    @Test(arguments: [ImageType.png, .jpeg])
    func everyTypeGetsBytesOfThatTypeOrNothing(copied: ImageType) async throws {
        try await withPrivatePasteboard { nsPasteboard in
            let original = copied == .png ? Fixture.compressible : Fixture.photoJPEG
            for target in [nil, Self.figma, "com.tinyspeck.slackmacgap"] {
                frontmost.set(target)
                await copyAndWrite(original, type: copied, optimized: original, engine: InProcessHelper().engine(), to: nsPasteboard)
                let item = try item(nsPasteboard)

                for type in ImageType.allCases {
                    guard let data = item.data(forType: .init(type.rawValue)) else { continue }
                    #expect(data.starts(with: type == .png ? pngSignature : jpegSignature), "\(type) for \(target ?? "unknown")")
                }
            }
        }
    }

    /// Remove location is on by default: no paste, into any app, gets the copy's GPS location.
    @Test(arguments: [ImageType.png, .jpeg])
    func noPasteCarriesTheLocation(copied: ImageType) async throws {
        try await withPrivatePasteboard { nsPasteboard in
            let image = copied == .png ? Fixture.compressible : Fixture.photoJPEG
            let original = try Fixture.withLocation(image, as: copied == .png ? .png : .jpeg)
            #expect(Fixture.hasLocation(original))
            let engine = InProcessHelper().engine()
            let optimized = try await engine.convert(original, to: copied, quality: .balanced, metadata: MetadataPolicy())
            for metadata in [MetadataPolicy(), MetadataPolicy(removeLocation: true, keepOther: true)] {
                for target in [nil, Self.figma, "com.tinyspeck.slackmacgap"] {
                    frontmost.set(target)
                    await copyAndWrite(original, type: copied, optimized: optimized, engine: engine, metadata: metadata, to: nsPasteboard)
                    let item = try item(nsPasteboard)

                    for type in ImageType.allCases {
                        guard let data = item.data(forType: .init(type.rawValue)) else { continue }
                        #expect(!Fixture.hasLocation(data), "\(type) for \(target ?? "unknown"), \(metadata)")
                    }
                }
            }
        }
    }

    /// Pastes the lossless PNG of a JPEG copy into Figma, right after the copy. Returns how long
    /// the paste took.
    func pasteALosslessPNGOfAJPEGIntoFigma(waitBudget: Duration) async throws -> Duration {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.figma)
            let engine = InProcessHelper().engine()
            await copyAndWrite(
                Fixture.photoJPEG, type: .jpeg, optimized: Fixture.photoJPEG, engine: engine, waitBudget: waitBudget,
                to: nsPasteboard
            )

            let item = try item(nsPasteboard)
            let (png, elapsed) = timed { item.data(forType: .png) }

            let pasted = try #require(png)
            #expect(pasted.starts(with: pngSignature))
            #expect(try await engine.decode(pasted) == engine.decode(Fixture.photoJPEG))
            print("Figma-style lossless PNG paste of the JPEG fixture, right after the copy: \(elapsed)")
            return elapsed
        }
    }

    /// Also shows the main thread waiting on the helper does not deadlock. With a wait budget
    /// long enough for a loaded machine; the Timing step checks the default one.
    @Test func aLosslessPNGOfAJPEGIsWarmedForFigmaAndServed() async throws {
        _ = try await pasteALosslessPNGOfAJPEGIntoFigma(waitBudget: .seconds(30))
    }

    /// Pastes the JPEG of a PNG screenshot copy right after the copy, made by the engine with
    /// "Pure-Rust JPEG encoder" (#186) on or off. Returns the pasted bytes and how long the paste
    /// took, and prints how long the conversion took.
    func pasteAJPEGOfAScreenshotRightAfterTheCopy(
        encoders: EncoderSwitches, waitBudget: Duration
    ) async throws -> (Data?, Duration) {
        try await withPrivatePasteboard { nsPasteboard in
            let engine = InProcessHelper().engine()
            let start = ContinuousClock.now
            let (promise, _) = await copyAndWrite(
                try Fixture.screenshot, type: .png, engine: engine, waitBudget: waitBudget, encoders: encoders,
                to: nsPasteboard
            )

            let item = try item(nsPasteboard)
            let (jpeg, elapsed) = timed { item.data(forType: .init("public.jpeg")) }
            await promise.prepared()
            let converted = ContinuousClock.now - start
            promise.finish()

            let served = jpeg == nil ? "nothing" : "a JPEG"
            print(
                "JPEG paste of the screenshot, pureRustJPEG \(encoders.pureRustJPEG): \(served) in \(elapsed);",
                "conversions done \(converted) after the copy"
            )
            return (jpeg, elapsed)
        }
    }

    /// "Pure-Rust JPEG encoder" (#186), on or off: the engine's JPEG is served. With a wait budget
    /// long enough for a loaded machine; the Timing step checks the default one.
    @Test(arguments: [true, false])
    func aJPEGOfAPNGCopyIsConvertedAndServed(pureRustJPEG: Bool) async throws {
        let (jpeg, _) = try await pasteAJPEGOfAScreenshotRightAfterTheCopy(
            encoders: EncoderSwitches(pureRustJPEG: pureRustJPEG), waitBudget: .seconds(30)
        )
        #expect(try #require(jpeg).starts(with: jpegSignature))
    }

    // MARK: Scrunch's own reads, quitting and moving on

    /// Returns how long the read took.
    func readOwnClipboard() async throws -> Duration {
        try await withPrivatePasteboard { nsPasteboard in
            frontmost.set(Self.figma)
            let engine = FakeConverter(delay: .seconds(3))
            let (_, pasteboard) = await copyAndWrite(Fixture.compressible, type: .png, engine: engine, to: nsPasteboard)

            let start = ContinuousClock.now
            let read = try #require(await pasteboard.readImage())
            let elapsed = ContinuousClock.now - start

            #expect(read.data == Fixture.compressible)
            #expect(read.type == .png)
            return elapsed
        }
    }

    @Test func scrunchReadsItsOwnClipboardAsTheOriginal() async throws {
        _ = try await readOwnClipboard()
    }

    /// Returns how long resolving the promises took.
    func quitWhileConversionsRun() async throws -> Duration {
        try await withPrivatePasteboard { nsPasteboard in
            let optimized = Data(pngSignature) + Data("optimized".utf8)
            let (_, pasteboard) = await copyAndWrite(
                Fixture.compressible, type: .png, optimized: optimized, engine: FakeConverter(delay: .seconds(3)), to: nsPasteboard
            )

            let ((), elapsed) = timed { pasteboard.resolvePromises() }

            let item = try item(nsPasteboard)
            #expect(item.data(forType: .png) == optimized)
            #expect(item.data(forType: .init("public.jpeg")) == nil)
            return elapsed
        }
    }

    @Test func quittingResolvesPromisesWithWhatIsReady() async throws {
        _ = try await quitWhileConversionsRun()
    }

    /// NSPasteboard is safe from one thread at a time only. Quitting while a write is under way
    /// on the pasteboard's queue waits for that write, then resolves what it promised.
    /// Returns how long a paste took after quitting.
    func quitDuringAWrite() async throws -> Duration {
        try await withPrivatePasteboard { nsPasteboard in
            let (_, pasteboard) = await copyAndWrite(Fixture.compressible, type: .png, engine: FakeConverter(), to: nsPasteboard)
            let writing = Mutex<(started: Bool, done: Bool)>((false, false))
            await pasteboard.afterClearingForTesting {
                writing.withLock { $0.started = true }
                Thread.sleep(forTimeInterval: 0.3)
                writing.withLock { $0.done = true }
            }
            let optimized = Data(pngSignature) + Data("second".utf8)
            let promise = PromisedFormats(
                original: Fixture.compressible, copied: .png, optimized: optimized, opaque: true, quality: .balanced,
                metadata: MetadataPolicy(), engine: FakeConverter(delay: .seconds(3)), context: PasteContext { nil }
            )
            let changeCount = nsPasteboard.changeCount
            let write = Task { await pasteboard.replaceImage(optimized, type: .png, promising: promise, ifChangeCountIs: changeCount) }
            while !writing.withLock({ $0.started }) { try await Task.sleep(for: .milliseconds(5)) }

            pasteboard.resolvePromises()

            #expect(writing.withLock { $0.done })
            #expect(await write.value != nil)
            let item = try item(nsPasteboard)
            let (jpeg, elapsed) = timed { item.data(forType: .init("public.jpeg")) }
            #expect(jpeg == nil)
            return elapsed
        }
    }

    @Test func quittingDuringAWriteWaitsForItAndResolvesItsPromises() async throws {
        _ = try await quitDuringAWrite()
    }

    @Test func aCopyThatRacesInBetweenClearingAndWritingIsNotTakenForScrunchs() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            let item = NSPasteboardItem()
            item.setData(Fixture.compressible, forType: .png)
            nsPasteboard.clearContents()
            nsPasteboard.writeObjects([item])
            let pasteboard = SystemPasteboard(name: nsPasteboard.name)
            let name = nsPasteboard.name
            await pasteboard.afterClearingForTesting {
                let racer = NSPasteboard(name: name)
                racer.clearContents()
                racer.setString("copied meanwhile", forType: .string)
            }
            let context = PasteContext { nil }
            let promise = PromisedFormats(
                original: Fixture.compressible, copied: .png, optimized: FakeConverter.image(.png, .balanced),
                opaque: true, quality: .balanced, metadata: MetadataPolicy(), engine: FakeConverter(), context: context
            )

            _ = await pasteboard.replaceImage(Data(), type: .png, promising: promise, ifChangeCountIs: nsPasteboard.changeCount)

            // Scrunch's own write would be read from memory, as the original.
            let read = try #require(await pasteboard.readImage())
            #expect(read.data != Fixture.compressible)
        }
    }

    @Test func aNewCopyFreesTheOriginal() async {
        await withPrivatePasteboard { nsPasteboard in
            let (promise, _) = await copyAndWrite(Fixture.compressible, type: .png, engine: FakeConverter(), to: nsPasteboard)

            nsPasteboard.clearContents()
            nsPasteboard.setString("copied meanwhile", forType: .string)

            #expect(promise.isFinished)
        }
    }

    /// When the clipboard moves on, the conversions nobody holds any more are cancelled, and the
    /// cancel reaches the engine's `convert` (#207), which `XPCEngine` passes on to the helper.
    @Test func aNewCopyCancelsTheConversionsInTheEngine() async throws {
        try await withPrivatePasteboard { nsPasteboard in
            let engine = HeldConverter()
            await copyAndWrite(Fixture.compressible, type: .png, engine: engine, to: nsPasteboard)
            let giveUp = ContinuousClock.now + InProcessHelper.hangGuard
            while engine.started == 0, ContinuousClock.now < giveUp { try await Task.sleep(for: .milliseconds(5)) }
            try #require(engine.started > 0)

            nsPasteboard.clearContents()
            nsPasteboard.setString("copied meanwhile", forType: .string)

            while engine.cancelled < engine.started, ContinuousClock.now < giveUp {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(engine.cancelled == engine.started)
        }
    }
}

/// The wall-clock halves of the PromisedFormatsTests above. A Swift timing test lives in a suite whose name ends in `TimingTests`: scripts/test.sh
/// skips those suites in the main run and runs them only in its Timing step.
@MainActor
@Suite(.serialized) struct PromisedFormatsTimingTests {
    let tests = PromisedFormatsTests()

    @Test func aSmallPNGCopyWithEveryMetadataKeptGetsTheOriginalWithinASecondWhenItsLosslessPNGIsLate() async throws {
        #expect(try await tests.pasteASmallPNGCopyWithEveryMetadataKeptWhenItsLosslessPNGIsLate() < .seconds(1))
    }

    @Test func aLargePNGCopyWithEveryMetadataKeptGetsTheOriginalAtOnce() async throws {
        #expect(try await tests.pasteALargePNGCopyWithEveryMetadataKept() < .milliseconds(50))
    }

    @Test func anotherTypeThatIsNotReadyInTimeGetsNothingWithinASecond() async throws {
        #expect(try await tests.pasteAnotherTypeThatIsNotReadyInTime() < .seconds(1))
    }

    @Test func aLosslessPNGOfAJPEGIsWarmedForFigmaAndServedWithinTheDefaultBudget() async throws {
        let budget = PasteContext.defaultWaitBudget
        #expect(try await tests.pasteALosslessPNGOfAJPEGIntoFigma(waitBudget: budget) < budget)
    }

    /// The 300 ms paste wait (#7) holds with "Pure-Rust JPEG encoder" (#186) on and off: a paste
    /// right after the copy ends within the wait, with the JPEG or with nothing.
    @Test(arguments: [true, false])
    func aJPEGPasteRightAfterTheCopyEndsWithinTheDefaultBudget(pureRustJPEG: Bool) async throws {
        let budget = PasteContext.defaultWaitBudget
        let (_, elapsed) = try await tests.pasteAJPEGOfAScreenshotRightAfterTheCopy(
            encoders: EncoderSwitches(pureRustJPEG: pureRustJPEG), waitBudget: budget
        )
        #expect(elapsed < budget + .milliseconds(100))
    }

    /// A full-size Retina screenshot (#337) pasted as a PNG into the halving app it was copied in
    /// is halved: the downscale and its PNG encode end within the helper's 1 s.
    @Test func aFullSizeRetinaScreenshotCopiedInAHalvingAppIsPastedThereAsAPNGAtHalfItsSize() async throws {
        let png = try #require(try await tests.pasteAFullSizeRetinaScreenshotCopiedInAHalvingApp(
            PromisedFormatsTests.chat, as: .png
        ))

        #expect(RetinaFixture.size(of: png).map { [$0.0, $0.1] } == [1512, 982])
        #expect(RetinaFixture.dpi(of: png).map { [$0.0, $0.1] } == [72, 72])
    }

    /// A full-size Retina screenshot (#337) pasted into the halving app it was copied in, one that
    /// prefers a JPEG, is halved: the JPEG is converted in what the downscale leaves of the
    /// helper's 1 s.
    @Test func aFullSizeRetinaScreenshotCopiedInAHalvingAppIsPastedThereAsAJPEGAtHalfItsSize() async throws {
        let jpeg = try #require(try await tests.pasteAFullSizeRetinaScreenshotCopiedInAHalvingApp(
            "com.tinyspeck.slackmacgap", as: .jpeg
        ))

        #expect(jpeg.starts(with: jpegSignature))
        #expect(RetinaFixture.size(of: jpeg).map { [$0.0, $0.1] } == [1512, 982])
        #expect(RetinaFixture.dpi(of: jpeg).map { [$0.0, $0.1] } == [72, 72])
    }

    /// A late halved image (#120) adds no wait: the paste ends within the budget, at full size.
    @Test func aPasteWithALateHalvedImageWaitsNoLongerThanTheBudget() async throws {
        #expect(try await tests.pasteWithAHalvedImageThatIsLate() < .milliseconds(200 + 100))
    }

    /// A paste rule's late conversion (#21) adds no wait: the paste ends within the budget.
    @Test func aPasteWithALatePasteRuleConversionWaitsNoLongerThanTheBudget() async throws {
        #expect(try await tests.pasteWithARuleWhoseConversionIsNotReady(slow: .seconds(3)) < .milliseconds(200 + 100))
    }

    /// When a paste rule's conversion (#21) is late, the no-rule conversion for that type has
    /// run in the same wait: the paste gets its bytes, within the budget.
    @Test func aPasteWithALatePasteRuleGetsTheNoRuleBytesMadeDuringTheWait() async throws {
        let (png, elapsed) = try await tests.pasteALargePNGIntoFigmaWithALatePasteRule()
        #expect(png == FakeConverter.image(.png, .lossless))
        #expect(elapsed < .seconds(1) + .milliseconds(100))
    }

    @Test func scrunchReadsItsOwnClipboardFromMemoryWithoutWaiting() async throws {
        #expect(try await tests.readOwnClipboard() < .milliseconds(100))
    }

    @Test func quittingResolvesPromisesWithoutWaiting() async throws {
        #expect(try await tests.quitWhileConversionsRun() < .milliseconds(100))
    }

    @Test func afterQuittingDuringAWriteAPasteDoesNotWait() async throws {
        #expect(try await tests.quitDuringAWrite() < .milliseconds(100))
    }
}
