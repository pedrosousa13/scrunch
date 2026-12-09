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
}

/// What the minus button downscales: the original of a run's one result, in its format, PNG or
/// JPEG, and the preset the run used. Every press starts again from this original.
public struct DownscaleSource: Equatable, Sendable {
    public let original: Data
    public let type: ImageType
    public let preset: QualityPreset

    public init(original: Data, type: ImageType, preset: QualityPreset) {
        self.original = original
        self.type = type
        self.preset = preset
    }

    /// A source only for a format the engine downscales: PNG or JPEG.
    init?(downscaling original: Data, type: ImageType, preset: QualityPreset) {
        guard type == .png || type == .jpeg else { return nil }
        self.init(original: original, type: type, preset: preset)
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

/// The result capsule's minus button (#116): downscales the last run's one result from its
/// original (`DownscaleSteps`), optimized at the run's preset in the original's format, and puts
/// it where the run put its result: on the clipboard, or in the user file the run wrote. Undo
/// still puts the original back, as after any run; History's entry shows the new result. A press
/// while another runs does nothing.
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
    private var steps = DownscaleSteps()
    private var isPressing = false

    /// - Parameter historyEntry: the run's History entry, which each press updates.
    public init(
        source: DownscaleSource, target: Target, engine: any Engine, settings: Settings, history: HistoryStore? = nil,
        historyEntry: HistoryEntry.ID? = nil
    ) {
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
        guard !isPressing, let percent = steps.next else { return nil }
        isPressing = true
        defer { isPressing = false }
        guard let image = try? await engine.downscale(
            source.original, toPercent: percent, quality: source.preset, metadata: settings.metadata,
            pureRustPNG: settings.pureRustPNG, ownPNGQuantizer: settings.ownPNGQuantizer, pureRustJPEG: settings.pureRustJPEG
        ) else { return nil }
        let written = switch target {
        case let .clipboard(original): await original.replaceShrunk(with: image.data)
        case let .file(backups, backup): backups.rewrite(backup, with: image.data, keepFileAttributes: settings.keepFileAttributes)
        }
        guard written else { return nil }
        steps.press()
        if let historyEntry { await history?.replaceOptimized(of: historyEntry, with: image.data) }
        return Pressed(
            originalSize: source.original.count, size: image.data.count, width: image.width, height: image.height,
            canDownscale: steps.canPress
        )
    }
}
