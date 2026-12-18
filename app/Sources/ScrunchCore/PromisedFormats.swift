import AppKit
import ScrunchDecoderProtocol

/// How Scrunch picks the format for each paste, from Settings.
///
/// Of the encoder settings, only "Pure-Rust WebP encoder" travels here, because only the
/// promised formats' conversions encode WebP. The settings that the final search uses too
/// ("Pure-Rust PNG compression", "Own PNG quantizer", "Pure-Rust JPEG encoder") are
/// `ClipboardOptimizer` init parameters.
public struct PasteContext: Sendable {
    /// How long a paste waits for a format still being made. AppKit asks for promised data
    /// synchronously, usually on the main thread of the app that owns the clipboard (Scrunch),
    /// while the pasting app waits.
    public static let defaultWaitBudget: Duration = .milliseconds(300)

    public var formats: PasteTargetFormats
    public var waitBudget: Duration
    /// The app rules; only the "Pasted into" ones play a part here (#21). A paste target's rule
    /// picks the preset its paste is made at, and can halve a Retina screenshot (#120).
    public var rules: ClipboardRules
    /// Maximum size (#119); nil is Off. It caps a halved Retina screenshot (#120).
    public var maximumSize: MaximumSize?
    /// Bundle ID of the frontmost app. macOS does not tell a data provider which app asked for
    /// the data, so the frontmost app at paste time is taken as the paste target.
    public let frontmostApp: @Sendable () -> String?

    public init(
        formats: PasteTargetFormats = .standard,
        waitBudget: Duration = defaultWaitBudget,
        rules: ClipboardRules = ClipboardRules(),
        maximumSize: MaximumSize? = nil,
        frontmostApp: @escaping @Sendable () -> String?
    ) {
        self.formats = formats
        self.waitBudget = waitBudget
        self.rules = rules
        self.maximumSize = maximumSize
        self.frontmostApp = frontmostApp
    }

    /// The app's context, from Settings: nil while "Give each app the best format it accepts"
    /// is off, as nothing is promised then, so paste rules do nothing.
    public init?(settings: Settings, frontmostApp: @escaping @Sendable () -> String?) {
        guard settings.pasteTargetFormats else { return nil }
        self.init(
            rules: ClipboardRules(apps: settings.appRules), maximumSize: settings.maximumSize, frontmostApp: frontmostApp
        )
    }
}

/// What the engine is asked to make from the original.
struct ConversionRequest: Hashable {
    let type: ImageType
    let quality: QualityPreset
    /// The copy's Retina screenshot at half its width and height (#120), not the original at its
    /// size: a different job from the full-size one of the same format and preset.
    let halved: Bool

    init(type: ImageType, quality: QualityPreset, halved: Bool = false) {
        self.type = type
        self.quality = quality
        self.halved = halved
    }
}

/// One conversion, which any number of pastes can wait for.
final class ConversionJob: @unchecked Sendable {
    private let lock = NSLock()
    private let done = DispatchGroup()
    private var result: Data?
    /// Set before `CopyConversions.hold` hands the job out, and never again, so it needs no lock.
    var task: Task<Void, Never>?

    init() { done.enter() }

    init(finished data: Data?) {
        result = data
    }

    func finish(_ data: Data?) {
        lock.withLock { result = data }
        done.leave()
    }

    /// The result now, without waiting; nil while it is being made or when it failed.
    var ready: Data? { lock.withLock { result } }

    /// The result, or nil when the conversion failed or is not done within `budget`. A budget
    /// of zero or less waits for nothing.
    func wait(_ budget: Duration) -> Data? {
        let nanoseconds = max(0, Int(budget / .nanoseconds(1)))
        guard done.wait(timeout: .now() + .nanoseconds(nanoseconds)) == .success else { return nil }
        return ready
    }
}

/// The conversions of one copy, shared by the promised formats of each write of its run (the
/// fast tier, then the final result), so the helper makes each one once per copy (#5). Every
/// conversion here has the same inputs apart from its request: the original copy, the
/// metadata policy and the encoder setting are fixed, and the request holds the format, the
/// preset and whether it is halved (#120). Bytes made from anything else, such as a write's
/// optimized bytes, stay with that write.
///
/// A conversion runs while at least one write's promised formats hold it. When the last one
/// lets go (the clipboard moved on, or the write never happened), it is cancelled and forgotten.
/// One run makes one of these; nothing survives into the next copy.
final class CopyConversions: @unchecked Sendable {
    let original: Data
    let metadata: MetadataPolicy
    /// The encoder choices (#198), for every conversion.
    let encoders: EncoderSwitches
    /// The Retina screenshot a halved request is made from (#120), and its size; nil when the
    /// copy is not one.
    private let screenshot: (data: Data, size: PixelSize)?
    /// Maximum size (#119), which caps a halved screenshot.
    private let maximumSize: MaximumSize?
    /// Starts a stopwatch on the injected clock: what a halved request's conversion has used of
    /// the helper's budget.
    private let stopwatch: @Sendable () -> @Sendable () -> Duration
    private let engine: any Engine
    private let lock = NSLock()
    private var held: [ConversionRequest: (job: ConversionJob, holders: Int)] = [:]

    /// - Parameter screenshot: the copy as it was, to halve when it is a Retina screenshot
    ///   (`PNGDensity`); nil when nothing is halved. Usually `original`; a copy capped at Maximum
    ///   size is halved from the copy before the cap.
    /// - Parameter clock: times a halved request against the helper's budget.
    init(
        original: Data, metadata: MetadataPolicy, encoders: EncoderSwitches, engine: any Engine,
        screenshot: Data? = nil, maximumSize: MaximumSize? = nil, clock: some Clock<Duration> = ContinuousClock()
    ) {
        self.original = original
        self.metadata = metadata
        self.encoders = encoders
        self.engine = engine
        self.screenshot = screenshot.flatMap { data in
            guard PNGDensity.isRetinaScreenshot(data), let size = PNGDensity.pixelSize(of: data) else { return nil }
            return (data, size)
        }
        self.maximumSize = maximumSize
        stopwatch = {
            let start = clock.now
            return { start.duration(to: clock.now) }
        }
    }

    /// Whether a halved request has a Retina screenshot to halve.
    var halves: Bool { screenshot != nil }

    /// The conversion for `request`, started now unless it is already finished or in flight.
    /// Each call must be balanced by one `release`.
    func hold(_ request: ConversionRequest) -> ConversionJob {
        lock.withLock {
            if let entry = held[request] {
                held[request] = (entry.job, entry.holders + 1)
                return entry.job
            }
            let job = ConversionJob()
            let (engine, original, metadata, encoders) = (engine, original, metadata, encoders)
            let (screenshot, longestSide, stopwatch) = (screenshot, maximumSize?.longestSide, stopwatch)
            // Detached, so it never runs on the main actor that a paste may be blocking.
            job.task = Task.detached(priority: .userInitiated) {
                guard request.halved else {
                    return job.finish(
                        try? await engine.convert(
                            original, to: request.type, quality: request.quality, metadata: metadata, encoders: encoders
                        )
                    )
                }
                guard let screenshot else { return job.finish(nil) }
                job.finish(
                    await Self.halve(
                        screenshot.data, size: screenshot.size, to: request, longestSide: longestSide,
                        metadata: metadata, encoders: encoders, engine: engine, elapsed: stopwatch()
                    )
                )
            }
            held[request] = (job, 1)
            return job
        }
    }

    /// `screenshot`, of `size`, at half its width and height (#120), with its longest side at
    /// most `longestSide`, in `request`'s format at its preset, its density 72 dpi. An odd side
    /// loses its last row or column first, so it rounds down, to at least 1 pixel. The helper's
    /// budget is for the whole of it: a JPEG is converted, in what is left of it, from a lossless
    /// halved PNG, so it loses quality once. Nil when the helper refuses or fails, or when the
    /// downscale used the whole budget, so the JPEG is not started. `elapsed` is a stopwatch
    /// started now.
    private static func halve(
        _ screenshot: Data, size: PixelSize, to request: ConversionRequest, longestSide: Int?,
        metadata: MetadataPolicy, encoders: EncoderSwitches, engine: any Engine,
        elapsed: @Sendable () -> Duration
    ) async -> Data? {
        let budget = DecoderHelper.optimizerBudget
        let even = PixelSize(width: max(1, size.width & ~1), height: max(1, size.height & ~1))
        let crop = even == size ? nil : PixelRect(x: 0, y: 0, width: even.width, height: even.height)
        guard let halved = try? await engine.downscale(
            screenshot, cropTo: crop, toPercent: 50, longestSide: longestSide,
            quality: request.type == .png ? request.quality : .lossless, metadata: metadata, budget: budget,
            encoders: encoders
        ) else { return nil }
        let png = PNGDensity.atStandardDensity(halved.data)
        guard request.type != .png else { return png }
        let left = budget - elapsed()
        guard left > .zero else { return nil }
        let converted = try? await engine.convert(
            png, to: request.type, quality: request.quality, metadata: metadata, budget: left, encoders: encoders
        )
        return request.type == .jpeg ? converted.map(JPEGDensity.atStandardDensity) : converted
    }

    /// Lets go of each request once; a conversion nobody holds any more is cancelled.
    func release(_ requests: some Sequence<ConversionRequest>) {
        let dropped = lock.withLock {
            requests.compactMap { request -> Task<Void, Never>? in
                guard let entry = held[request] else { return nil }
                guard entry.holders <= 1 else {
                    held[request] = (entry.job, entry.holders - 1)
                    return nil
                }
                held[request] = nil
                return entry.job.task
            }
        }
        dropped.forEach { $0.cancel() }
    }
}

/// Makes every image type Scrunch promises on the clipboard when an app pastes it, in the
/// format the paste target prefers (`PasteTargetFormats`). Each is made from the original copy
/// in the decoder helper, and keeps of its metadata only what the metadata policy keeps: the
/// original bytes never go out unless the policy keeps all of it.
///
/// First paste wins: AppKit keeps the bytes a provider gives for a type and never asks for that
/// type again, so later pastes of the same copy, into any app, get what the first target got.
/// This is a platform limit.
///
/// Bytes always match their type. When a format is not ready within the wait budget, or fails,
/// the copied type gets the optimized bytes, and any other type gets nothing, so the pasting app
/// falls back to another type on the clipboard. A transparent PNG is never promised as a JPEG.
///
/// `prepare()` starts the likely formats before the promise goes on the clipboard, so most
/// pastes are served from memory.
///
/// Paste rules (#21): when the paste target has a "Pasted into" rule whose preset is not the
/// copy's, each type it asks for is made from the original at the rule's preset, in the format
/// `PasteTargetFormats` picks (a lossless PNG preference becomes a PNG at that preset). A paste
/// waits at most the wait budget in all. The no-rule conversion for that type runs alongside
/// the rule's, in the same wait: when the rule's bytes are not ready in time, or fail, the paste
/// gets what it would get with no rule, as far as that is ready by the end of the wait. When
/// the rule's bytes are made already, the no-rule conversion does not start.
/// `warm(for:)` starts the rule's conversion when its app becomes frontmost, and `prepare()` starts
/// it for the app frontmost at the copy (#337).
///
/// Halve Retina screenshots (#120): when the paste target's rule halves and the copy is a
/// Retina screenshot (a PNG at 144 dpi, `PNGDensity`), each type it asks for is made from that
/// screenshot at half its width and height, at the rule's preset, even the copy's own, with its
/// density at 72 dpi and Maximum size still capping it. It is its own conversion, with the same
/// wait and fallback as a rule's: when late or failed, the paste gets the full-size bytes it
/// would get with no rule.
///
/// No deadlock: a paste blocks the thread AppKit calls in, often the main thread, but nothing
/// that finishes a conversion needs that thread. Conversions run in detached tasks on the
/// cooperative pool, and `XPCEngine` gets its replies, errors and timeouts on XPC and global
/// dispatch queues, never on the main queue or the main actor.
///
/// The paste target's bundle ID is used only in memory, to choose the format; it is never
/// stored or logged.
public final class PromisedFormats: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    /// Above this many bytes, a copy's lossless PNG is not warmed after the copy: it is slow to
    /// make, and the one decoder helper is shared. A JPEG copy's is made when an app asks for it;
    /// a PNG copy with all metadata kept goes out as the original.
    public static let losslessWarmLimit = 1_000_000

    /// The formats `PasteTargetFormats` picks between, which every copy is also promised as:
    /// PNG and JPEG only. WebP and AVIF are output formats of shrunk files (#159).
    static let pasteTargetTypes: [ImageType] = [.png, .jpeg]

    public let copied: ImageType
    /// The copied type first, then each other type the image can become without loss of
    /// transparency.
    public let promisedTypes: [ImageType]
    private let quality: QualityPreset
    private let context: PasteContext
    /// Whether the copy is a Retina screenshot that a halving paste rule halves (#120).
    private let halves: Bool
    /// The copied type at the preset: this write's optimized bytes, never shared.
    private let optimizedRequest: ConversionRequest
    private let lock = NSLock()
    /// The copy's original, metadata policy and conversions. Nil once the clipboard has moved on.
    private var conversions: CopyConversions?
    /// Nil once the clipboard has moved on.
    private var optimizedData: Data?
    /// The optimized bytes, and every conversion this write holds.
    private var jobs: [ConversionRequest: ConversionJob] = [:]
    /// Quitting: answer with what is ready, and start nothing.
    private var resolving = false

    /// - Parameters:
    ///   - original: the copied image as it was, before Scrunch optimized it.
    ///   - optimized: the copied image optimized at `quality`.
    ///   - opaque: false when the image has transparency, so it is not promised as a JPEG.
    ///   - quality: the user's preset, for formats the target takes at the preset.
    ///   - metadata: what every format keeps of the original's metadata.
    ///   - encoders: the encoder choices (#198), for every format converted: the only route
    ///     they take into the copy's conversions.
    ///   - screenshot: the copy as it was, which a halving paste rule halves when it is a Retina
    ///     screenshot (#120); nil when nothing is halved, as for an image the user downscaled.
    public convenience init(
        original: Data, copied: ImageType, optimized: Data, opaque: Bool,
        quality: QualityPreset, metadata: MetadataPolicy, encoders: EncoderSwitches,
        engine: any Engine, context: PasteContext, screenshot: Data? = nil
    ) {
        let conversions = CopyConversions(
            original: original, metadata: metadata, encoders: encoders, engine: engine, screenshot: screenshot,
            maximumSize: context.maximumSize
        )
        self.init(
            conversions: conversions, copied: copied, optimized: optimized, opaque: opaque, quality: quality, context: context
        )
    }

    /// One write of a run: `conversions` holds the copy's conversions, shared with the run's
    /// other write.
    init(
        conversions: CopyConversions, copied: ImageType, optimized: Data, opaque: Bool,
        quality: QualityPreset, context: PasteContext
    ) {
        self.conversions = conversions
        optimizedData = optimized
        self.copied = copied
        // The copied type, which can be a HEIC or an AVIF (#114), then the paste target formats.
        promisedTypes = [copied] + Self.pasteTargetTypes.filter { $0 != copied && ($0 != .jpeg || opaque) }
        self.quality = quality
        self.context = context
        halves = conversions.halves
        optimizedRequest = ConversionRequest(type: copied, quality: quality)
        jobs[optimizedRequest] = ConversionJob(finished: optimized)
    }

    /// The original copy, for Scrunch's own reads of its clipboard; nil once it has moved on.
    public var original: Data? { lock.withLock { conversions?.original } }

    /// True once the clipboard has moved on and the images are freed.
    public var isFinished: Bool { original == nil }

    /// Starts making, in the background, what an unknown app would get for each promised type,
    /// then the lossless PNG when the copy is small enough. A PNG copy's lossless PNG is warmed
    /// even when the original could go out as itself: the lossless PNG has the same pixels and
    /// is usually smaller. First, what the frontmost app's paste rule asks for (`warm(for:)`), for
    /// a preset rule (#21) as for a halving one (#120): an app frontmost at the copy never becomes
    /// frontmost, so its activation warm-up never comes, and a rule's conversion started only at
    /// paste can miss the paste's wait for a large image, such as a full-size Retina screenshot
    /// to halve (#337).
    public func prepare() {
        warm(for: context.frontmostApp())
        for type in promisedTypes {
            _ = job(for: request(for: type, target: nil))
        }
        // Measured in docs/benchmarks/2026-11-30-promised-formats.md: no other warming is needed.
        if promisedTypes.contains(.png), (original?.count ?? .max) <= Self.losslessWarmLimit {
            _ = job(for: ConversionRequest(type: .png, quality: .lossless))
        }
    }

    /// Waits until every conversion started so far has ended.
    public func prepared() async {
        let tasks = lock.withLock { jobs.values.compactMap(\.task) }
        for task in tasks { await task.value }
    }

    /// From now on, answers every type with the best result already made, without waiting or
    /// starting anything: for quitting, when AppKit or `SystemPasteboard.resolvePromises()`
    /// collects every promised type.
    public func resolveWithWhatIsReady() {
        lock.withLock { resolving = true }
    }

    /// The bytes for `type`, in the format the frontmost app prefers. Waits up to the budget.
    /// Nil only for a type other than the copied one: bytes never carry another type's label.
    public func data(for type: ImageType) -> Data? {
        let (conversions, optimized, resolving) = lock.withLock { (self.conversions, optimizedData, self.resolving) }
        guard let conversions else { return nil }
        let original = conversions.original
        let made: Data?
        if resolving {
            // What an unknown app would get, else any other result of that type.
            made = lock.withLock {
                jobs[request(for: type, target: nil)]?.ready
                    ?? jobs.lazy.filter { $0.key.type == type }.compactMap(\.value.ready).first
            }
        } else {
            let target = context.frontmostApp()
            let deadline = ContinuousClock.now + context.waitBudget
            var left: Duration { deadline - ContinuousClock.now }
            // A paste rule's conversion starts first; the no-rule one runs alongside it, in the
            // same wait, for when the rule's bytes are late or fail. Bytes the rule has made
            // already, often warmed, go out with no other conversion: the decoder helper is shared.
            let ruled = ruleRequest(for: type, target: target).map(job(for:))
            if let ready = ruled?.ready {
                made = ready
            } else {
                let noRule: (_ wait: Duration) -> Data?
                if copied == .png, conversions.metadata.keepsEverything,
                   context.formats.format(for: type, copied: copied, target: target) == .losslessPNG {
                    // A PNG copy whose policy keeps all of its metadata is a lossless PNG already.
                    // Its lossless PNG, warmed only when the copy is small, is served instead when
                    // it is ready in time and smaller.
                    let warmed = lock.withLock { jobs[ConversionRequest(type: .png, quality: .lossless)] }
                    noRule = { wait in warmed?.wait(wait).map { $0.count < original.count ? $0 : original } ?? original }
                } else {
                    let job = job(for: request(for: type, target: target))
                    noRule = { wait in job.wait(wait) }
                }
                made = ruled?.wait(left) ?? noRule(left)
            }
        }
        return made ?? (type == copied ? optimized : nil)
    }

    public func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        guard let imageType = ImageType(rawValue: type.rawValue), let data = data(for: imageType) else { return }
        item.setData(data, forType: type)
    }

    /// The clipboard moved on: stop conversions nobody will ask for, and free the images.
    public func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
        finish()
    }

    /// Stops every conversion no other write of the run still holds, and frees the images: the
    /// clipboard moved on, or the promise never went on it.
    public func finish() {
        let (conversions, shared) = lock.withLock {
            defer { jobs = [:]; optimizedData = nil; self.conversions = nil }
            return (self.conversions, jobs.keys.filter { $0 != optimizedRequest })
        }
        conversions?.release(shared)
    }

    /// Starts the conversion a paste into `target` would ask for first, when `target` has a
    /// paste rule whose preset is not the copy's (#21), or that halves this copy (#120): its most
    /// preferred type, at the rule's preset. For an app that has just become frontmost while this
    /// promise is on the clipboard, and for the app frontmost at the copy (`prepare()`).
    public func warm(for target: String?) {
        let types = context.formats.preferred(by: target, copied: copied).map(\.imageType)
        guard let type = types.first(where: promisedTypes.contains), let request = ruleRequest(for: type, target: target),
              !lock.withLock({ resolving }) else { return }
        _ = job(for: request)
    }

    /// What `target`'s paste rule asks for `type`, or nil when it has none, its preset is the
    /// copy's and it halves nothing, or `type` is a HEIC or AVIF copy's own type, which goes out
    /// only as optimized. A rule that halves a Retina screenshot (#120) asks for it halved, at any
    /// preset.
    private func ruleRequest(for type: ImageType, target: String?) -> ConversionRequest? {
        guard Self.pasteTargetTypes.contains(type), let rule = context.rules.pasteRule(for: target),
              case let .preset(preset) = rule.action else { return nil }
        if halves, rule.halvesRetinaScreenshots { return ConversionRequest(type: type, quality: preset, halved: true) }
        guard preset != quality else { return nil }
        return ConversionRequest(type: type, quality: preset)
    }

    private func request(for type: ImageType, target: String?) -> ConversionRequest {
        // A HEIC or AVIF copy (#114) goes out as itself only as its optimized bytes.
        if type == copied, !Self.pasteTargetTypes.contains(type) { return optimizedRequest }
        switch context.formats.format(for: type, copied: copied, target: target) {
        case .png: return ConversionRequest(type: .png, quality: quality)
        case .losslessPNG: return ConversionRequest(type: .png, quality: .lossless)
        case .jpeg: return ConversionRequest(type: .jpeg, quality: quality)
        }
    }

    /// This write's job for `request`: one it holds already, or the copy's conversion, started
    /// only when no write of the run has started it.
    private func job(for request: ConversionRequest) -> ConversionJob {
        lock.withLock {
            if let job = jobs[request] { return job }
            guard let conversions, !resolving else { return ConversionJob(finished: nil) }
            let job = conversions.hold(request)
            jobs[request] = job
            return job
        }
    }
}
