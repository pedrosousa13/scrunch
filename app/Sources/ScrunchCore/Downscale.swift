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

    /// Moves to `percent`, a share a number key picked (#117): the next press goes on from there.
    mutating func jump(to percent: Int) {
        self.percent = percent
    }
}

/// Keys 1 to 9 on the result capsule (#117): each downscales the result to a share of its
/// original's width and height, 1 to 10%, 9 to 90%, by the minus button's path. They act only
/// while the pointer is over the capsule and the capsule offers Downscale.
public enum DownscaleKey {
    /// The share, in percent, a key's characters pick; nil for any other key.
    public static func share(for characters: String?) -> Int? {
        guard let characters, characters.count == 1, let digit = Int(characters), (1...9).contains(digit) else { return nil }
        return digit * 10
    }

    /// Whether the keys act: the pointer is over the capsule and the capsule offers Downscale.
    public static func acts(hovered: Bool, offered: Bool) -> Bool {
        hovered && offered
    }
}

/// What the minus button downscales: the original of a run's one result, in its format, and the
/// preset the run used. Every press starts again from this original.
public struct DownscaleSource: Equatable, Sendable {
    public let original: Data
    public let type: ImageType
    public let preset: QualityPreset

    public init(original: Data, type: ImageType, preset: QualityPreset) {
        self.original = original
        self.type = type
        self.preset = preset
    }
}

/// A downscaled image and its size as it shows, upright.
public struct DownscaledImage: Equatable, Sendable {
    public let data: Data
    public let width: Int
    public let height: Int

    public init(data: Data, width: Int, height: Int) {
        self.data = data
        self.width = width
        self.height = height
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
    /// another step was running, or Cancel stopped it.
    case notFitted
}

/// The result capsule's minus button (#116) and Fit under (#121) for the last run's one result.
/// The minus button downscales it from its original (`DownscaleSteps`), optimized at the run's
/// preset in the original's format; Fit under shrinks the original again, under a size. Either
/// puts the new result where the run put its result: on the clipboard, or in the user file the
/// run wrote. Undo still puts the original back, as after any run; History's entry shows the new
/// result. A step while another runs does nothing.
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
        public var pureRustPNG: Bool
        public var ownPNGQuantizer: Bool
        public var pureRustJPEG: Bool
        /// "Keep file dates and tags" (#110), for a file written again.
        public var keepFileAttributes: Bool

        public init(metadata: MetadataPolicy, pureRustPNG: Bool, ownPNGQuantizer: Bool, pureRustJPEG: Bool, keepFileAttributes: Bool) {
            self.metadata = metadata
            self.pureRustPNG = pureRustPNG
            self.ownPNGQuantizer = ownPNGQuantizer
            self.pureRustJPEG = pureRustJPEG
            self.keepFileAttributes = keepFileAttributes
        }
    }

    /// What one press made.
    public struct Pressed: Equatable, Sendable {
        public let originalSize: Int
        public let size: Int
        /// The new result's size as it shows, in pixels.
        public let width: Int
        public let height: Int
        /// Whether another press can make it smaller still.
        public let canDownscale: Bool

        public init(originalSize: Int, size: Int, width: Int, height: Int, canDownscale: Bool) {
            self.originalSize = originalSize
            self.size = size
            self.width = width
            self.height = height
            self.canDownscale = canDownscale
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
    private var isPressing = false
    /// A step wrote over the run's own result.
    private var isChanged = false

    /// - Parameters:
    ///   - historyEntry: the run's History entry, which each step updates.
    ///   - resultSize: the size of the run's own result, for Fit under.
    public init(
        source: DownscaleSource, target: Target, engine: any Engine, settings: Settings, history: HistoryStore? = nil,
        historyEntry: HistoryEntry.ID? = nil, resultSize: Int? = nil
    ) {
        self.resultSize = resultSize
        self.source = source
        self.target = target
        self.engine = engine
        self.settings = settings
        self.history = history
        self.historyEntry = historyEntry
    }

    /// Downscales to the next step and writes the result. Nil, and the step stays, when there is
    /// no next step, another press is running, the engine fails, or the write finds the
    /// clipboard or the file changed since the run.
    public func press() async -> Pressed? {
        guard let percent = steps.next else { return nil }
        return await downscale(toPercent: percent)
    }

    /// A number key (#117): downscales to `percent` (10 to 90) of the original's width and height
    /// and writes the result, as a press does. The next press goes on from `percent`. Nil, and no
    /// change, when another step is running, the engine fails, or the write finds the clipboard
    /// or the file changed since the run.
    public func downscale(toPercent percent: Int) async -> Pressed? {
        guard !isPressing else { return nil }
        isPressing = true
        defer { isPressing = false }
        guard let image = try? await engine.downscale(
            source.original, toPercent: percent, quality: source.preset, metadata: settings.metadata,
            pureRustPNG: settings.pureRustPNG, ownPNGQuantizer: settings.ownPNGQuantizer, pureRustJPEG: settings.pureRustJPEG
        ) else { return nil }
        guard await write(image.data) else { return nil }
        steps.jump(to: percent)
        return Pressed(
            originalSize: source.original.count, size: image.data.count, width: image.width, height: image.height,
            canDownscale: steps.canPress
        )
    }

    /// Fit under (#121): shrinks the original again, to at most `limit` bytes, at the run's
    /// preset and below (`Engine.fit`), and writes the result. Compared with the run's own
    /// result, not the last step's: after a smaller size, a larger one gives the quality back.
    /// Writes nothing when the run's result is under `limit` and nothing changed it, when nothing
    /// fits, or when the clipboard or the file changed since the run.
    public func fit(under limit: Int) async -> FitResult {
        guard !isPressing else { return .notFitted }
        if !isChanged, let resultSize, resultSize <= limit { return .alreadyUnder(limit: limit) }
        isPressing = true
        defer { isPressing = false }
        let fitted: FitOutcome
        do throws(EngineFailure) {
            fitted = try await engine.fit(
                source.original, under: limit, quality: source.preset, metadata: settings.metadata,
                pureRustPNG: settings.pureRustPNG, ownPNGQuantizer: settings.ownPNGQuantizer, pureRustJPEG: settings.pureRustJPEG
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
        case .underLimit: (data, downscaled) = (source.original, false)
        case let .fitted(image, wasDownscaled): (data, downscaled) = (image, wasDownscaled)
        }
        guard await write(data) else { return .notFitted }
        return .fitted(before: source.original.count, after: data.count, limit: limit, downscaled: downscaled)
    }

    /// Writes `data` where the run put its result, and History's entry shows it. False, and
    /// nothing written, when the clipboard or the file changed since the run.
    private func write(_ data: Data) async -> Bool {
        let written = switch target {
        case let .clipboard(original): await original.replaceShrunk(with: data)
        case let .file(backups, backup): backups.rewrite(backup, with: data, keepFileAttributes: settings.keepFileAttributes)
        }
        guard written else { return false }
        isChanged = true
        if let historyEntry { await history?.replaceOptimized(of: historyEntry, with: data) }
        return true
    }
}

public extension ResultDownscaler {
    /// The capsule's minus button and Fit under for a run's result (#116, #121): one smaller
    /// image, in its own format and not HDR, on the clipboard (`OriginalKeeper.downscaleSource`)
    /// or in the one user file a drop wrote (`fileSource`, with its backup in `backups`). Nil for
    /// anything else: copied files, several files, a file saved in another format.
    init?(
        for outcome: ClipboardOutcome, userFileRuns: [HistoryStore.UserFileRun], fileSource: DownscaleSource?,
        clipboard: OriginalKeeper, backups: BackupStore, engine: any Engine, settings: Settings, history: HistoryStore? = nil
    ) {
        guard case let .replaced(before, after, entry, nil, nil) = outcome, after < before else { return nil }
        let target: Target
        let source: DownscaleSource
        switch (userFileRuns.count, fileSource, clipboard.downscaleSource) {
        case let (1, file?, _):
            (target, source) = (.file(backups, userFileRuns[0].backup), file)
        // The kept original is this run's: the same size as the run's original.
        case let (0, nil, kept?) where kept.original.count == before:
            (target, source) = (.clipboard(clipboard), kept)
        default:
            return nil
        }
        self.init(
            source: source, target: target, engine: engine, settings: settings, history: history, historyEntry: entry,
            resultSize: after
        )
    }
}
