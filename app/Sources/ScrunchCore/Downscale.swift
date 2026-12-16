import Carbon.HIToolbox
import Foundation

/// The steps of the result capsule's minus button (#116): each press makes the result a smaller
/// share of its original's width and height, 75%, then 50%, then 10 points less each press, down
/// to 10%, the last step.
public struct DownscaleSteps: Equatable, Sendable {
    /// The share of the original's width and height, in percent, the result has now: 100 before
    /// the first press.
    public private(set) var percent = 100

    public init() {}

    /// The share the next press gives; nil at the last step.
    public var next: Int? {
        switch percent {
        case 100: 75
        case 75: 50
        case ...10: nil
        default: percent - 10
        }
    }

    /// Whether a press can make the result smaller still.
    public var canPress: Bool { next != nil }

    /// Moves to the next step and returns its share; nil, and no change, at the last step.
    @discardableResult
    public mutating func press() -> Int? {
        guard let next else { return nil }
        percent = next
        return next
    }

    /// Moves to `share`, a share a number key picked (#117): the next press goes on from there.
    mutating func jump(to share: Int) {
        percent = share
    }
}

public extension PixelSize {
    /// The size a video of this size, as it shows, comes out at after the minus button and Crop
    /// (#129): `crop`'s size, or the whole picture's, at `percent` of its width and height, each
    /// side rounded down to an even number, as the encoder needs, and at least 2.
    func videoSize(croppedTo crop: PixelRect?, percent: Int) -> PixelSize {
        func side(_ length: Int) -> Int { max(2, length * percent / 100 / 2 * 2) }
        return PixelSize(width: side(crop?.width ?? width), height: side(crop?.height ?? height))
    }
}

/// What the result capsule asks to downscale: the minus button's next step (#116), or the share
/// of the original a number key picked (#117).
public enum DownscaleRequest: Equatable, Sendable {
    case nextStep
    /// A share of the original's width and height, in percent, 10 to 90.
    case share(Int)
}

/// The result capsule's minus button (#116). Crop (#118) shows with it, and is off while it is.
public enum MinusButtonState: Equatable, Sendable {
    /// A press downscales one step.
    case ready
    /// A step is running: off.
    case running
    /// The last step is done, or a step did not write: off.
    case done

    /// The button after a press, a number key or a crop that started from `before` ended, on
    /// the capsule that is still shown: ready when `pressed` can be made smaller still, done
    /// after the last step. A press that wrote nothing turns it off, unless `keepsOnNothing`: a
    /// crop (#118), or a video's press, which runs as a run that can fail or be cancelled
    /// (#129), leaves it as it was.
    public static func after(_ pressed: ResultDownscaler.Pressed?, from before: Self, keepsOnNothing: Bool) -> Self {
        guard let pressed else { return keepsOnNothing ? before : .done }
        return pressed.canDownscale ? .ready : .done
    }
}

/// Keys 1 to 9 on the result capsule (#117): each downscales the result to a share of its
/// original's width and height, 1 to 10%, 9 to 90%, by the minus button's path. The capsule's
/// panel takes the keyboard while the pointer is over a capsule that offers Downscale; a key
/// acts only while the minus button is on.
public enum DownscaleKey {
    /// The digit of each key 1 to 9, on the number row and the keypad. A key code names the key's
    /// place on the keyboard, not the character it types, so the keys work on AZERTY and other
    /// layouts.
    private static let digits: [Int: Int] = [
        kVK_ANSI_1: 1, kVK_ANSI_2: 2, kVK_ANSI_3: 3, kVK_ANSI_4: 4, kVK_ANSI_5: 5,
        kVK_ANSI_6: 6, kVK_ANSI_7: 7, kVK_ANSI_8: 8, kVK_ANSI_9: 9,
        kVK_ANSI_Keypad1: 1, kVK_ANSI_Keypad2: 2, kVK_ANSI_Keypad3: 3, kVK_ANSI_Keypad4: 4,
        kVK_ANSI_Keypad5: 5, kVK_ANSI_Keypad6: 6, kVK_ANSI_Keypad7: 7, kVK_ANSI_Keypad8: 8,
        kVK_ANSI_Keypad9: 9,
    ]

    /// The share, in percent, the key with `keyCode` picks; nil for any other key.
    public static func share(forKeyCode keyCode: UInt16) -> Int? {
        digits[Int(keyCode)].map { $0 * 10 }
    }

    /// The share the key with `keyCode` downscales to; nil when it is not 1 to 9, or when the
    /// minus button is not ready (no step left, or a step is running).
    public static func share(forKeyCode keyCode: UInt16, minusReady: Bool) -> Int? {
        minusReady ? share(forKeyCode: keyCode) : nil
    }

    /// Whether keys 1 to 9 can downscale what the capsule shows: a Shrunk result, or Already
    /// optimal, for a video left as it is (#129), while it has the minus button. Not Shrinking,
    /// which shows while the next run goes, and not any other capsule.
    public static func offers(_ content: ResultCapsule?) -> Bool {
        switch content {
        case .shrunk, .alreadyOptimal: true
        default: false
        }
    }

    /// Whether the capsule's panel takes the keyboard: the pointer is over the capsule and the
    /// capsule offers Downscale. While it does, every key goes to the capsule and no further.
    public static func takesKeys(hovered: Bool, offered: Bool) -> Bool {
        hovered && offered
    }
}

/// What the minus button downscales: the original of a run's one result, in its format, and the
/// preset the run used. Every press starts again from this original, or from `capped`.
public struct DownscaleSource: Equatable, Sendable {
    public let original: Data
    public let type: ImageType
    public let preset: QualityPreset
    /// The run's result when Maximum size capped it (#119): every press, crop and Fit under
    /// starts from it, not from the original over the limit. Nil when the run did not cap it.
    public let capped: Data?

    public init(original: Data, type: ImageType, preset: QualityPreset, capped: Data? = nil) {
        self.original = original
        self.type = type
        self.preset = preset
        self.capped = capped
    }

    /// The image each press, crop and Fit under starts from.
    var start: Data { capped ?? original }
}

/// A downscaled image and its size as it shows, upright.
public struct DownscaledImage: Equatable, Sendable {
    public let data: Data
    public let width: Int
    public let height: Int
    /// The image may have a pixel that is not fully opaque, so it is not promised as a JPEG
    /// (#119); always false for a JPEG.
    public let transparent: Bool

    public init(data: Data, width: Int, height: Int, transparent: Bool = false) {
        self.data = data
        self.width = width
        self.height = height
        self.transparent = transparent
    }
}

/// What Fit under (#121) did: `ResultDownscaler.fit(under:)`.
public enum FitResult: Equatable, Sendable {
    /// The result's place holds the fitted image, of `after` bytes, made from the original of
    /// `before` bytes, at most `limit`; `downscaled` when it took a smaller size.
    case fitted(before: Int, after: Int, limit: Int, downscaled: Bool)
    /// The run's result is already at or under `limit`, and nothing changed it since; nothing
    /// is written.
    case alreadyUnder(limit: Int)
    /// Nothing fits under `limit`, or the engine failed; the result stays as it was.
    case doesNotFit(limit: Int)
    /// Nothing was fitted, and nothing changed: the clipboard or the file changed since the run,
    /// another step was running, or Cancel stopped it. Also for a result in a format the engine
    /// does not fit: WebP or AVIF, after Convert (#122).
    case notFitted
}

/// What Convert (#122) did: `ResultDownscaler.convert(to:)`.
public enum ConvertResult: Equatable, Sendable {
    /// The result's place holds the original, of `before` bytes, converted from `from` to `to`,
    /// of `after` bytes. `dimensions` when a press of the minus button or a crop made it smaller
    /// in pixels: its size then. `toSDR` when the original is HDR and the result is not: a GIF of
    /// an HDR video (#126).
    case converted(before: Int, after: Int, from: ImageType, to: ImageType, dimensions: PixelSize?, toSDR: Bool = false)
    /// The engine did not convert it: an HDR, animated or multi-page image, which the format
    /// would flatten or cut to one frame or page. The result stays as it was.
    case unchanged(UnchangedReason)
    /// The format cannot take it: a JPEG of an image with transparency, or a JPEG or AVIF at
    /// Lossless. The result stays as it was.
    case refused(SkipReason)
    /// The engine failed; the result stays as it was.
    case failed
    /// Nothing was converted, and nothing changed: the result is in that format already, the
    /// clipboard or the file changed since the run, another step was running, or Cancel stopped
    /// it.
    case notConverted
}

/// The result capsule's minus button (#116), Crop menu (#118) and Fit under (#121) for the last
/// run's one result. The minus button downscales it from its original (`DownscaleSteps`), and
/// Crop keeps the largest centred part of the original with a ratio (`CropRatio`), each
/// optimized at the run's preset in the original's format. The two combine: a step after a crop
/// keeps the crop, and a crop after a step keeps the step's share of the size. Fit under shrinks
/// the original again, under a size. Each puts the new result where the run put its result: on
/// the clipboard, or in the user file the run wrote. Undo still puts the original back, as after
/// any run; History's entry shows the new result. A step while another runs does nothing. When
/// Maximum size capped the run's result (#119), each starts from that result in place of the
/// original (`DownscaleSource.capped`). Convert (#122) converts the original to another format,
/// at the run's preset, with the conversion a file saved in another format gets (#159); then the
/// minus button, Crop and Fit under keep that format.
public actor ResultDownscaler {
    /// Where the run put its result.
    public enum Target: Sendable {
        /// On the clipboard: `OriginalKeeper` keeps the original for Undo.
        case clipboard(OriginalKeeper)
        /// In the user file of this backup (#103, #109): in place, or a new file in the output
        /// folder.
        case file(BackupStore, BackupStore.ID)
    }

    /// The settings every press runs with, read when the run ended.
    public struct Settings: Sendable {
        public var metadata: MetadataPolicy
        /// The encoder choices (#198), for every engine request of a press: Convert to WebP
        /// (#122) reads "Pure-Rust WebP encoder" (#185).
        public var encoders: EncoderSwitches
        /// "Keep file dates and tags" (#110), for a file written again.
        public var keepFileAttributes: Bool

        public init(metadata: MetadataPolicy, encoders: EncoderSwitches, keepFileAttributes: Bool) {
            self.metadata = metadata
            self.encoders = encoders
            self.keepFileAttributes = keepFileAttributes
        }
    }

    /// What one press of the minus button, or one crop, made.
    public struct Pressed: Equatable, Sendable {
        public let originalSize: Int
        public let size: Int
        /// The new result's size as it shows, in pixels.
        public let width: Int
        public let height: Int
        /// Whether another press can make it smaller still.
        public let canDownscale: Bool
        /// The original's format and the result's, after Convert (#122); nil in the original's.
        public let formats: FormatChange?

        public init(originalSize: Int, size: Int, width: Int, height: Int, canDownscale: Bool, formats: FormatChange? = nil) {
            self.originalSize = originalSize
            self.size = size
            self.width = width
            self.height = height
            self.canDownscale = canDownscale
            self.formats = formats
        }
    }

    private let source: DownscaleSource
    private let target: Target
    private let engine: any Engine
    private let settings: Settings
    private let history: HistoryStore?
    private let historyEntry: HistoryEntry.ID?
    /// The size of the run's own result; nil when not known, so Fit under always asks the
    /// engine.
    private let resultSize: Int?
    private var steps = DownscaleSteps()
    /// The part of the original each step keeps (#118), in the original as it shows; nil for
    /// all of it.
    private var crop: PixelRect?
    /// The size the original shows at, once a crop read it.
    private var shownSize: PixelSize?
    private var isPressing = false
    /// A step wrote over the run's own result.
    private var isChanged = false
    /// The result's format: the original's, until Convert (#122) changes it.
    private var format: ImageType

    /// - Parameters:
    ///   - historyEntry: the run's History entry, which each step updates.
    ///   - resultSize: the size of the run's own result, for Fit under.
    ///   - resultFormat: the format the run saved its result in, when not the original's: a file
    ///     saved in another format (#159).
    public init(
        source: DownscaleSource, target: Target, engine: any Engine, settings: Settings, history: HistoryStore? = nil,
        historyEntry: HistoryEntry.ID? = nil, resultSize: Int? = nil, resultFormat: ImageType? = nil
    ) {
        self.resultSize = resultSize
        self.source = source
        runResultFormat = resultFormat ?? source.type
        format = runResultFormat
        self.target = target
        self.engine = engine
        self.settings = settings
        self.history = history
        self.historyEntry = historyEntry
    }

    /// The format the run saved its result in, before any Convert (#122): the original's, or the
    /// one the preset's output format chose (#159). What the capsule's Convert menu leaves out
    /// first.
    public nonisolated let runResultFormat: ImageType

    /// Whether the capsule offers Fit under (#121) for the run's result: in its original's
    /// format, or in a format the engine fits.
    public nonisolated var offersFitUnder: Bool { Self.fitsUnder(runResultFormat, original: source.type) }

    /// Whether Fit under works on a result in `format` of an original in `original`'s.
    private static func fitsUnder(_ format: ImageType, original: ImageType) -> Bool {
        format == original || ImageType.fitsUnder(format, from: original)
    }

    /// Downscales to the next step and writes the result. Nil, and the step stays, when there is
    /// no next step, another press is running, the engine fails, or the write finds the
    /// clipboard or the file changed since the run.
    public func press() async -> Pressed? {
        guard let percent = steps.next else { return nil }
        return await downscale(toShare: percent)
    }

    /// A number key (#117): downscales to `share` (10 to 90) percent of the original's width and
    /// height and writes the result, as a press does. The next press goes on from `share`. Nil,
    /// and no change, when another step is running, the engine fails, or the write finds the
    /// clipboard or the file changed since the run.
    public func downscale(toShare share: Int) async -> Pressed? {
        guard !isPressing else { return nil }
        isPressing = true
        defer { isPressing = false }
        guard let image = await renderAndWrite(crop: crop, percent: share) else { return nil }
        steps.jump(to: share)
        return pressed(image)
    }

    /// Crop (#118): crops the original to the largest centred part with `ratio`, at the share of
    /// its size the minus button reached, and writes the result. Each crop starts again from the
    /// original. Nil, and nothing written, when the result has that ratio already (the original
    /// has it and nothing cropped it, or the last crop was to it), another step is running, the
    /// engine fails, or the clipboard or the file changed since the run.
    public func crop(to ratio: CropRatio) async -> Pressed? {
        guard !isPressing else { return nil }
        isPressing = true
        defer { isPressing = false }
        if shownSize == nil { shownSize = try? await engine.shownSize(of: source.start) }
        guard let shownSize else { return nil }
        let rect = ratio.rect(in: shownSize)
        guard rect != crop, let image = await renderAndWrite(crop: rect, percent: steps.percent) else { return nil }
        crop = rect
        return pressed(image)
    }

    /// The original cropped to `crop` and at `percent` of its size, in the result's format,
    /// written where the run put its result; nil, and nothing written, when the engine fails or
    /// the write finds the clipboard or the file changed since the run.
    private func renderAndWrite(crop: PixelRect?, percent: Int) async -> RenderedImage? {
        guard let image = try? await render(crop: crop, percent: percent, in: format), await write(image.data, as: format)
        else { return nil }
        return image
    }

    /// An image `render` makes, and its size in pixels when it was cropped or downscaled.
    private typealias RenderedImage = (data: Data, size: PixelSize?)

    /// The original cropped to `crop` and at `percent` of its size, optimized at the run's preset
    /// in `format`. In the original's format, the engine's downscale. In another (#122), the
    /// downscale at Lossless, of a JPEG as a PNG, then the conversion to `format` at the preset;
    /// uncropped at its full size, the conversion only.
    private func render(crop: PixelRect?, percent: Int, in format: ImageType) async throws(EngineFailure) -> RenderedImage {
        let resizes = crop != nil || percent < 100
        let sameFormat = format == source.type
        var image = source.start
        var size: PixelSize?
        if resizes {
            // The engine has no call that resizes and converts at once, so the image is resized
            // first, at Lossless, and that result is converted. A JPEG at Lossless is still
            // encoded as a JPEG again, which loses detail, so a JPEG is turned into a PNG first,
            // without loss and with its EXIF orientation, and resized as that PNG.
            if !sameFormat, source.type == .jpeg { image = try await convert(image, to: .png, quality: .lossless) }
            let downscaled = try await engine.downscale(
                image, cropTo: crop, toPercent: percent, longestSide: nil, quality: sameFormat ? source.preset : .lossless,
                metadata: settings.metadata, encoders: settings.encoders
            )
            (image, size) = (downscaled.data, PixelSize(width: downscaled.width, height: downscaled.height))
            if sameFormat { return (image, size) }
        }
        let converted = try await convert(image, to: format, quality: source.preset)
        return (converted, size)
    }

    /// The engine's conversion of `image` to `format` at `quality`, with no time limit, as a file
    /// saved in another format gets it (#159).
    private func convert(_ image: Data, to format: ImageType, quality: QualityPreset) async throws(EngineFailure) -> Data {
        try await engine.convert(
            image, to: format, quality: quality, metadata: settings.metadata, budget: nil, encoders: settings.encoders
        )
    }

    private func pressed(_ image: RenderedImage) -> Pressed {
        Pressed(
            originalSize: source.original.count, size: image.data.count, width: image.size?.width ?? 0,
            height: image.size?.height ?? 0, canDownscale: steps.canPress, formats: FormatChange(from: source.type, to: format)
        )
    }

    /// Convert (#122): converts the original to `target` at the run's preset, at the share of its
    /// size the minus button reached and with the last crop, and writes the result where the run
    /// put its result, under the new format's extension for a file. Written even when it is
    /// larger: the user picked the format. Nothing written when the format cannot take the image
    /// (`ConvertResult`), the engine fails, another step is running, Cancel stopped it, or the
    /// clipboard or the file changed since the run.
    public func convert(to target: ImageType) async -> ConvertResult {
        guard !isPressing, target != format else { return .notConverted }
        if let refusal = target.conversionRefusal(at: source.preset) { return .refused(refusal) }
        isPressing = true
        defer { isPressing = false }
        let image: RenderedImage
        do throws(EngineFailure) {
            image = try await render(crop: crop, percent: steps.percent, in: target)
        } catch {
            switch await ConversionFailure.of(error, converting: source.start, to: target, engine: engine) {
            case .cancelled: return .notConverted
            case let .unchanged(reason): return .unchanged(reason)
            case let .refused(reason): return .refused(reason)
            case .failed: return .failed
            }
        }
        guard !Task.isCancelled, await write(image.data, as: target) else { return .notConverted }
        format = target
        return .converted(
            before: source.original.count, after: image.data.count, from: source.type, to: target, dimensions: image.size
        )
    }

    /// Fit under (#121): shrinks the original again, to at most `limit` bytes, at the run's
    /// preset and below (`Engine.fit`), and writes the result. Compared with the run's own
    /// result, not the last step's: after a smaller size, a larger one gives the quality back.
    /// The minus button's steps and a crop (#118) do not carry over: after a crop, it shrinks
    /// the run's original, uncropped.
    /// Writes nothing when the run's result is under `limit` and nothing changed it, when nothing
    /// fits, or when the clipboard or the file changed since the run.
    /// After Convert (#122), the result is fitted in its format: a PNG or a JPEG original in WebP
    /// or AVIF from its own pixels (#246); for a PNG or a JPEG result, the original is converted
    /// to it at the highest quality first, then fitted in it.
    public func fit(under limit: Int) async -> FitResult {
        guard !isPressing, Self.fitsUnder(format, original: source.type) else { return .notFitted }
        if !isChanged, let resultSize, resultSize <= limit { return .alreadyUnder(limit: limit) }
        isPressing = true
        defer { isPressing = false }
        let fitted: FitOutcome
        var start = source.start
        do throws(EngineFailure) {
            if format != source.type, ImageType.engineInputs.contains(format) {
                start = try await convert(source.start, to: format, quality: .lossless)
            }
            fitted = try await engine.fit(
                start, under: limit, as: format, quality: source.preset, metadata: settings.metadata,
                encoders: settings.encoders
            )
        } catch {
            if error == .cancelled || Task.isCancelled { return .notFitted }
            return .doesNotFit(limit: limit)
        }
        let (data, downscaled): (Data, Bool)
        switch fitted {
        case .doesNotFit: return .doesNotFit(limit: limit)
        // The original fits and the preset finds nothing smaller: it is the best there is. Any
        // other original under the limit comes back `.fitted`, as the preset's own result.
        case .underLimit: (data, downscaled) = (start, false)
        case let .fitted(image, wasDownscaled): (data, downscaled) = (image, wasDownscaled)
        }
        guard await write(data, as: format) else { return .notFitted }
        return .fitted(before: source.original.count, after: data.count, limit: limit, downscaled: downscaled)
    }

    /// Writes `data`, in `type`, where the run put its result, and History's entry shows it: a
    /// file in another type than the result's goes under that type's extension (#122). False,
    /// and nothing written, when the clipboard or the file changed since the run.
    private func write(_ data: Data, as type: ImageType) async -> Bool {
        let keepFileAttributes = settings.keepFileAttributes
        let written = switch target {
        case let .clipboard(original): await original.replaceShrunk(with: data, type: type)
        case let .file(backups, backup) where type == format:
            backups.rewrite(backup, with: data, keepFileAttributes: keepFileAttributes)
        case let .file(backups, backup):
            backups.rewrite(backup, with: data, as: type, keepFileAttributes: keepFileAttributes)
        }
        guard written else { return false }
        isChanged = true
        if let historyEntry { await history?.replaceOptimized(of: historyEntry, with: data, type: type) }
        return true
    }
}

public extension ResultDownscaler {
    /// The capsule's minus button, Crop and Fit under for a run's result (#116, #118, #121): one
    /// smaller image, in its own format and not HDR, on the clipboard
    /// (`OriginalKeeper.downscaleSource`) or in the one user file a drop wrote (`fileSource`,
    /// with its backup in `backups`), the file in another format when the run saved it in one
    /// (#159). Nil for anything else: copied files, several files.
    init?(
        for outcome: ClipboardOutcome, userFileRuns: [HistoryStore.UserFileRun], fileSource: DownscaleSource?,
        clipboard: OriginalKeeper, backups: BackupStore, engine: any Engine, settings: Settings, history: HistoryStore? = nil
    ) {
        guard case let .replaced(before, after, entry, nil, formats) = outcome, after < before else { return nil }
        let target: Target
        let source: DownscaleSource
        switch (userFileRuns.count, fileSource, clipboard.downscaleSource) {
        case let (1, file?, _):
            (target, source) = (.file(backups, userFileRuns[0].backup), file)
        // The kept original is this run's: the same size as the run's original. A clipboard
        // image keeps its format.
        case let (0, nil, kept?) where kept.original.count == before && formats == nil:
            (target, source) = (.clipboard(clipboard), kept)
        default:
            return nil
        }
        self.init(
            source: source, target: target, engine: engine, settings: settings, history: history, historyEntry: entry,
            resultSize: after, resultFormat: formats?.to
        )
    }
}

extension ImageType {
    /// The formats the engine decodes, and so fits from in another format.
    static let engineInputs: Set<ImageType> = [.png, .jpeg]

    /// Whether the engine fits a result in `format`, after Convert (#122) or Settings > Formats
    /// (#159), of an original in `original`'s: a PNG or a JPEG of any original, converted to it
    /// first; a WebP or an AVIF only of a PNG or a JPEG original, from its pixels (#246).
    public static func fitsUnder(_ format: ImageType, from original: ImageType) -> Bool {
        engineInputs.contains(format) || ([.webp, .avif].contains(format) && engineInputs.contains(original))
    }
}
