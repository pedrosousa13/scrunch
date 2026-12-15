import Carbon.HIToolbox
import CoreGraphics
import Foundation
import ImageIO
@testable import ScrunchCore
import Testing
import UniformTypeIdentifiers

/// The capsule's minus button (#116): each press downscales the result from its original, in
/// steps, and Undo still puts the original back.
@Suite struct DownscaleTests {
    @Test func pressesGoFrom75To10PercentThenStop() {
        var steps = DownscaleSteps()
        var percents: [Int] = []
        while let percent = steps.press() { percents.append(percent) }

        #expect(percents == [75, 50, 40, 30, 20, 10])
        #expect(steps.percent == 10)
        #expect(!steps.canPress)
        #expect(steps.press() == nil)
        #expect(steps.percent == 10)
    }

    @Test func noPressIs100Percent() {
        let steps = DownscaleSteps()

        #expect(steps.percent == 100)
        #expect(steps.canPress)
    }

    /// Each press scales the original, not the last result: after 75% and 50%, 40% is 40% of
    /// the original's width and height, not 40% of the 50% result.
    @Test func eachPressDownscalesTheClipboardImageFromItsOriginalAndUndoPutsTheOriginalBack() async throws {
        let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)
        let original = OriginalKeeper(pasteboard: pasteboard)
        let outcome = await ClipboardOptimizer(
            pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), original: original, metadata: MetadataPolicy()
        ).run(quality: .balanced)
        guard case .replaced = outcome else {
            Issue.record("expected replaced, got \(outcome)")
            return
        }
        let source = try #require(original.downscaleSource)
        #expect(source == DownscaleSource(original: Fixture.photoJPEG, type: .jpeg, preset: .balanced))
        let downscaler = ResultDownscaler(source: source, target: .clipboard(original), engine: LocalEngine(), settings: settings)

        var sizes: [Int] = []
        for _ in 0..<3 {
            let pressed = try #require(await downscaler.press())
            let image = try #require(await pasteboard.image)
            #expect(pressed.size == image.count)
            #expect(pressed.originalSize == Fixture.photoJPEG.count)
            sizes.append(try await LocalEngine().decode(image).width)
        }

        // The fixture is 256 × 192.
        #expect(sizes == [192, 128, 102])
        #expect(await pasteboard.imageType == .jpeg)
        #expect(await original.restore())
        #expect(await pasteboard.image == Fixture.photoJPEG)
    }

    /// The clipboard updates as for any result: the downscaled image is promised in the formats a
    /// paste target prefers, each made from the downscaled image, not from the full-size original.
    @Test func aDownscaledClipboardImageIsPromisedInThePasteTargetFormats() async throws {
        let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)
        let original = OriginalKeeper(pasteboard: pasteboard)
        _ = await ClipboardOptimizer(
            pasteboard: pasteboard, engine: LocalEngine(), pasteContext: PasteContext { nil },
            clock: TestClock(), original: original, metadata: MetadataPolicy()
        ).run(quality: .balanced)
        let source = try #require(original.downscaleSource)
        let downscaler = ResultDownscaler(source: source, target: .clipboard(original), engine: LocalEngine(), settings: settings)

        let pressed = try #require(await downscaler.press())

        let promise = try #require(await pasteboard.promise)
        #expect(promise.promisedTypes == [.jpeg, .png])
        // Made before the paste, so a busy machine does not run past the paste's wait.
        await promise.prepared()
        let jpeg = try #require(promise.data(for: .jpeg))
        #expect(jpeg.count == pressed.size)
        let png = try #require(promise.data(for: .png))
        #expect(png.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        // The fixture is 256 × 192; 75% is 192 × 144.
        #expect(try await LocalEngine().decode(png).width == 192)
        #expect(await original.restore())
        #expect(await pasteboard.image == Fixture.photoJPEG)
    }

    @Test func theLastPressIs10PercentThenTheButtonIsOff() async throws {
        let pasteboard = FakePasteboard(png: Fixture.compressible)
        let original = OriginalKeeper(pasteboard: pasteboard)
        _ = await ClipboardOptimizer(
            pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), original: original, metadata: MetadataPolicy()
        ).run(quality: .balanced)
        let source = try #require(original.downscaleSource)
        let downscaler = ResultDownscaler(source: source, target: .clipboard(original), engine: LocalEngine(), settings: settings)

        var last: ResultDownscaler.Pressed?
        for _ in 0..<6 { last = await downscaler.press() }

        // The fixture is 64 × 64.
        #expect(last?.width == 6 && last?.height == 6)
        #expect(last?.canDownscale == false)
        #expect(await downscaler.press() == nil)
        let image = try #require(await pasteboard.image)
        #expect(try await LocalEngine().decode(image).width == 6)
    }

    /// A dropped file's result is downscaled in its file, and Undo puts the original back in it.
    @Test func aDroppedFileIsDownscaledInItsFileAndUndoPutsTheOriginalBack() async throws {
        try await withTemporaryFolder { folder in
            let backups = BackupStore(directory: folder.appending(path: "Store/Backups"))
            let history = HistoryStore(
                directory: folder.appending(path: "Store/History"),
                limits: HistoryLimits(retention: .sevenDays, maximumSize: 500_000_000), backups: backups,
                copies: ShrunkCopyStore(directory: folder.appending(path: "Store/Copies"))
            )
            let file = folder.appending(path: "Photo.png")
            try Fixture.compressible.write(to: file)
            let shrinker = DroppedFileShrinker(engine: LocalEngine(), backups: backups, history: history)
            let result = await shrinker.enqueue([file], quality: .balanced, metadata: MetadataPolicy()).value
            let source = try #require(result.downscaleSource)
            #expect(source == DownscaleSource(original: Fixture.compressible, type: .png, preset: .balanced))
            let entry = try #require(result.outcome.historyEntry)
            let downscaler = ResultDownscaler(
                source: source, target: .file(backups, result.userFileRuns[0].backup), engine: LocalEngine(),
                settings: settings, history: history, historyEntry: entry
            )

            _ = try #require(await downscaler.press())
            let pressed = try #require(await downscaler.press())

            let written = try Data(contentsOf: file)
            #expect(written.count == pressed.size)
            #expect(try await LocalEngine().decode(written).width == 32)
            // History shows the result the file holds now.
            let recorded = try #require(await history.entry(entry))
            #expect(recorded.optimizedSize == written.count)
            #expect(await history.optimizedData(of: recorded) == written)

            let undo = await history.undo(result.userFileRuns, keepFileAttributes: true, to: FakePasteboard(png: nil)) { false }

            #expect(undo == .restoredInFile)
            #expect(try Data(contentsOf: file) == Fixture.compressible)
        }
    }

    /// Several dropped files have no single result to downscale.
    @Test func aDropOfSeveralFilesHasNothingToDownscale() async throws {
        try await withTemporaryFolder { folder in
            let backups = BackupStore(directory: folder.appending(path: "Backups"))
            let files = try ["A.png", "B.png"].map { name in
                let file = folder.appending(path: name)
                try Fixture.compressible.write(to: file)
                return file
            }
            let shrinker = DroppedFileShrinker(engine: LocalEngine(), backups: backups)

            let result = await shrinker.enqueue(files, quality: .balanced, metadata: MetadataPolicy()).value

            #expect(result.userFileRuns.count == 2)
            #expect(result.downscaleSource == nil)
        }
    }

    /// The encoder switches in the downscaler's settings (#198, #251), on or off, reach the
    /// engine in each of the capsule's requests: Downscale, Fit under and Convert.
    @Test(arguments: [true, false])
    func theEncoderSwitchesReachEveryEngineRequest(everySwitchOn: Bool) async throws {
        let switches = EncoderSwitches(
            shrinkHDR: everySwitchOn, pureRustJPEG: everySwitchOn, pureRustPNG: everySwitchOn,
            ownPNGQuantizer: everySwitchOn, pureRustWebP: everySwitchOn
        )
        // Neither case may equal the default, or a dropped value would still pass.
        #expect(switches != EncoderSwitches())
        let pasteboard = FakePasteboard(png: Fixture.compressible)
        let original = OriginalKeeper(pasteboard: pasteboard)
        let engine = CappingEngine(size: PixelSize(width: 64, height: 64))
        _ = await ClipboardOptimizer(
            pasteboard: pasteboard, engine: engine, clock: TestClock(), original: original, metadata: MetadataPolicy()
        ).run(quality: .balanced)
        let source = try #require(original.downscaleSource)
        let downscaler = ResultDownscaler(
            source: source, target: .clipboard(original), engine: engine,
            settings: ResultDownscaler.Settings(metadata: MetadataPolicy(), encoders: switches, keepFileAttributes: true)
        )

        _ = try #require(await downscaler.press())
        #expect(await engine.encoders == [switches])
        _ = await downscaler.fit(under: 10)
        #expect(await engine.encoders == [switches, switches])
        // At the pressed size, Convert is a downscale, then the conversion.
        _ = await downscaler.convert(to: .webp)
        #expect(await engine.encoders == [switches, switches, switches, switches])
    }

    /// Keys 1 to 9 while the pointer is over the capsule (#117), on the number row or the keypad:
    /// 1 is 10% of the original's width and height, 9 is 90%. Any other key picks nothing.
    @Test func numberKeysPickTenToNinetyPercent() {
        let row = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]
        let keypad = [
            kVK_ANSI_Keypad1, kVK_ANSI_Keypad2, kVK_ANSI_Keypad3, kVK_ANSI_Keypad4, kVK_ANSI_Keypad5,
            kVK_ANSI_Keypad6, kVK_ANSI_Keypad7, kVK_ANSI_Keypad8, kVK_ANSI_Keypad9,
        ]
        let shares = [10, 20, 30, 40, 50, 60, 70, 80, 90]
        #expect(row.map { DownscaleKey.share(forKeyCode: UInt16($0)) } == shares)
        #expect(keypad.map { DownscaleKey.share(forKeyCode: UInt16($0)) } == shares)
        for other in [kVK_ANSI_0, kVK_ANSI_Keypad0, kVK_ANSI_A, kVK_ANSI_Minus, kVK_Space, kVK_Escape, kVK_LeftArrow] {
            #expect(DownscaleKey.share(forKeyCode: UInt16(other)) == nil, "\(other)")
        }
    }

    /// The keys go by the key's place, not its character: on AZERTY the 1 key types "&" without
    /// Shift, and it still picks 10%. The mapping takes only the key code, the same on every
    /// layout: 0x12 for the 1 key on the number row.
    @Test func numberKeysGoByKeyCodeNotCharacter() {
        #expect(DownscaleKey.share(forKeyCode: 0x12) == 10)
    }

    /// A key acts only while the minus button is ready: not while a step runs or after the last
    /// step.
    @Test func numberKeysActOnlyWhileTheMinusButtonIsReady() {
        #expect(DownscaleKey.share(forKeyCode: UInt16(kVK_ANSI_5), minusReady: true) == 50)
        #expect(DownscaleKey.share(forKeyCode: UInt16(kVK_ANSI_5), minusReady: false) == nil)
        #expect(DownscaleKey.share(forKeyCode: UInt16(kVK_ANSI_A), minusReady: true) == nil)
    }

    /// Keys downscale only a Shrunk result: not Shrinking, which shows while the next run goes,
    /// even though the result before it had the minus button, and not any other capsule.
    @Test func numberKeysAreOfferedOnlyForAShrunkResult() {
        #expect(DownscaleKey.offers(.shrunk(before: "2 MB", after: "1 MB", change: "−50%")))
        #expect(!DownscaleKey.offers(.shrinking))
        #expect(!DownscaleKey.offers(.shrunkFiles(shrunk: 2, of: 2, saved: "1 MB")))
        #expect(!DownscaleKey.offers(nil))
    }

    /// The panel takes the keyboard only while the pointer is over a capsule that offers
    /// Downscale.
    @Test func thePanelTakesKeysOnlyWhileTheCapsuleIsHoveredAndOffersDownscale() {
        #expect(DownscaleKey.takesKeys(hovered: true, offered: true))
        #expect(!DownscaleKey.takesKeys(hovered: false, offered: true))
        #expect(!DownscaleKey.takesKeys(hovered: true, offered: false))
        #expect(!DownscaleKey.takesKeys(hovered: false, offered: false))
    }

    /// Key 5 downscales a 2000 × 1000 result to 1000 × 500, by the minus button's path, and Undo
    /// puts the original back.
    @Test func key5DownscalesTo50PercentAndUndoPutsTheOriginalBack() async throws {
        let png = Self.gradientPNG(width: 2000, height: 1000)
        let pasteboard = FakePasteboard(png: png)
        let original = OriginalKeeper(pasteboard: pasteboard)
        _ = await ClipboardOptimizer(
            pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), original: original, metadata: MetadataPolicy()
        ).run(quality: .balanced)
        let source = try #require(original.downscaleSource)
        let downscaler = ResultDownscaler(source: source, target: .clipboard(original), engine: LocalEngine(), settings: settings)

        let share = try #require(DownscaleKey.share(forKeyCode: UInt16(kVK_ANSI_5), minusReady: true))
        let pressed = try #require(await downscaler.downscale(toShare: share))

        #expect(pressed.width == 1000 && pressed.height == 500)
        let image = try #require(await pasteboard.image)
        #expect(pressed.size == image.count)
        let decoded = try await LocalEngine().decode(image)
        #expect(decoded.width == 1000 && decoded.height == 500)
        // The minus button goes on from there: 40% next.
        #expect(pressed.canDownscale)
        #expect(await downscaler.press()?.width == 800)
        #expect(await original.restore())
        #expect(await pasteboard.image == png)
    }

    /// A horizontal gradient PNG, which shrinks at the Balanced preset.
    private static func gradientPNG(width: Int, height: Int) -> Data {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let colors = [CGColor(red: 0.1, green: 0.3, blue: 0.8, alpha: 1), CGColor(red: 0.9, green: 0.6, blue: 0.2, alpha: 1)]
        let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: [0, 1])!
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: 0), options: [])
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private let settings = ResultDownscaler.Settings(
        metadata: MetadataPolicy(), encoders: EncoderSwitches(), keepFileAttributes: true
    )
}
