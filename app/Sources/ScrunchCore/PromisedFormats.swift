import AppKit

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
    /// "Pure-Rust WebP encoder" (#185), for every conversion of the copy.
    public let pureRustWebP: Bool
    /// Bundle ID of the frontmost app. macOS does not tell a data provider which app asked for
    /// the data, so the frontmost app at paste time is taken as the paste target.
    public let frontmostApp: @Sendable () -> String?

    public init(
        formats: PasteTargetFormats = .standard,
        waitBudget: Duration = defaultWaitBudget,
        pureRustWebP: Bool,
        frontmostApp: @escaping @Sendable () -> String?
    ) {
        self.formats = formats
        self.waitBudget = waitBudget
        self.pureRustWebP = pureRustWebP
        self.frontmostApp = frontmostApp
    }
}

/// What the engine is asked to make from the original.
struct ConversionRequest: Hashable {
    let type: ImageType
    let quality: QualityPreset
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

    /// The result, or nil when the conversion failed or is not done within `budget`.
    func wait(_ budget: Duration) -> Data? {
        let nanoseconds = Int(budget / .nanoseconds(1))
        guard done.wait(timeout: .now() + .nanoseconds(nanoseconds)) == .success else { return nil }
        return ready
    }
}

/// The conversions of one copy, shared by the promised formats of each write of its run (the
/// fast tier, then the final result), so the helper makes each one once per copy (#5). Every
/// conversion here has the same inputs apart from its request: the original copy, the
/// metadata policy and the encoder setting are fixed, and the request holds the format and the
/// preset. Bytes made from anything else, such as a write's optimized bytes, stay with that
/// write.
///
/// A conversion runs while at least one write's promised formats hold it. When the last one
/// lets go (the clipboard moved on, or the write never happened), it is cancelled and forgotten.
/// One run makes one of these; nothing survives into the next copy.
final class CopyConversions: @unchecked Sendable {
    let original: Data
    let metadata: MetadataPolicy
    /// "Pure-Rust PNG compression" (#183), for every conversion to PNG.
    let pureRustPNG: Bool
    /// "Own PNG quantizer" (#184), for every conversion to PNG.
    let ownPNGQuantizer: Bool
    /// "Pure-Rust WebP encoder" (#185), for every conversion to WebP.
    let pureRustWebP: Bool
    /// "Pure-Rust JPEG encoder" (#186), for every conversion to JPEG.
    let pureRustJPEG: Bool
    private let engine: any Engine
    private let lock = NSLock()
    private var held: [ConversionRequest: (job: ConversionJob, holders: Int)] = [:]

    init(
        original: Data, metadata: MetadataPolicy, pureRustPNG: Bool, ownPNGQuantizer: Bool, pureRustWebP: Bool,
        pureRustJPEG: Bool, engine: any Engine
    ) {
        self.original = original
        self.metadata = metadata
        self.pureRustPNG = pureRustPNG
        self.ownPNGQuantizer = ownPNGQuantizer
        self.pureRustWebP = pureRustWebP
        self.pureRustJPEG = pureRustJPEG
        self.engine = engine
    }

    /// The conversion for `request`, started now unless it is already finished or in flight.
    /// Each call must be balanced by one `release`.
    func hold(_ request: ConversionRequest) -> ConversionJob {
        lock.withLock {
            if let entry = held[request] {
                held[request] = (entry.job, entry.holders + 1)
                return entry.job
            }
            let job = ConversionJob()
            let (engine, original, metadata) = (engine, original, metadata)
            let (pureRustPNG, ownPNGQuantizer) = (pureRustPNG, ownPNGQuantizer)
            let (pureRustWebP, pureRustJPEG) = (pureRustWebP, pureRustJPEG)
            // Detached, so it never runs on the main actor that a paste may be blocking.
            job.task = Task.detached(priority: .userInitiated) {
                job.finish(
                    try? await engine.convert(
                        original, to: request.type, quality: request.quality, metadata: metadata,
                        pureRustPNG: pureRustPNG, ownPNGQuantizer: ownPNGQuantizer, pureRustWebP: pureRustWebP,
                        pureRustJPEG: pureRustJPEG
                    )
                )
            }
            held[request] = (job, 1)
            return job
        }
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
    ///   - pureRustPNG: "Pure-Rust PNG compression" (#183), for every format converted to PNG.
    ///   - ownPNGQuantizer: "Own PNG quantizer" (#184), for every format converted to PNG.
    ///   - pureRustJPEG: "Pure-Rust JPEG encoder" (#186), for every format converted to JPEG.
    public convenience init(
        original: Data, copied: ImageType, optimized: Data, opaque: Bool,
        quality: QualityPreset, metadata: MetadataPolicy, pureRustPNG: Bool, ownPNGQuantizer: Bool, pureRustJPEG: Bool,
        engine: any Engine, context: PasteContext
    ) {
        self.init(
            conversions: CopyConversions(
                original: original, metadata: metadata, pureRustPNG: pureRustPNG, ownPNGQuantizer: ownPNGQuantizer,
                pureRustWebP: context.pureRustWebP, pureRustJPEG: pureRustJPEG, engine: engine
            ),
            copied: copied, optimized: optimized, opaque: opaque, quality: quality, context: context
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
    /// is usually smaller.
    public func prepare() {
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
            if copied == .png, conversions.metadata.keepsEverything,
               context.formats.format(for: type, copied: copied, target: target) == .losslessPNG {
                // A PNG copy whose policy keeps all of its metadata is a lossless PNG already.
                // Its lossless PNG, warmed only when the copy is small, is served instead when it
                // is ready in time and smaller.
                let warmed = lock.withLock { jobs[ConversionRequest(type: .png, quality: .lossless)] }
                let lossless = warmed?.wait(context.waitBudget)
                made = lossless.map { $0.count < original.count ? $0 : original } ?? original
            } else {
                made = job(for: request(for: type, target: target)).wait(context.waitBudget)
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
