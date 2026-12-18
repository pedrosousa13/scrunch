import Foundation
import ScrunchDecoderProtocol
import ScrunchEngine
import Synchronization

/// Runs in the decoder helper: the only place the engine parses untrusted image bytes.
/// The helper has the App Sandbox and no file or network entitlements.
///
/// Every request runs under a watchdog. A request still running after `watchdog` makes the
/// helper exit: XPC runs one helper process per app, so stuck work would otherwise keep running
/// and slow every later request. The app's next request relaunches the helper.
///
/// When the app has sent no request for `DecoderHelper.idleTimeout`, it asks the helper to exit
/// (`exitIfIdle`), so the helper does not hold hundreds of MB while Scrunch sits idle in the
/// menu bar (#75). The app's next request relaunches it.
public final class DecoderService: NSObject, DecoderXPC, Sendable {
    private let watchdog: Duration
    private let searchWatchdog: Duration
    private let budgetLimit: Duration
    private let onOverrun: @Sendable () -> Void
    private let search: Search
    private let conversion: Conversion
    private let work: URL
    /// The `optimize`, `fitUnder` and `convert` requests running now, and the cancels that came
    /// first, for `cancelOptimize` (#28, #42, #207).
    private let searches = Searches()
    private let requests: RequestsInFlight

    /// The engine call an `optimize` request makes.
    public typealias Search = @Sendable (Data, OptimizeOptions, Cancellation) throws -> OptimizeResult
    /// The engine call a `convert` request makes.
    public typealias Conversion = @Sendable (Data, ImageFormat, OptimizeOptions) throws -> Data

    /// - Parameters:
    ///   - watchdog: how long a request may run before the helper exits.
    ///   - searchWatchdog: the same for an `optimize` request with no budget (#172): a hang
    ///     guard, far past the longest valid search.
    ///   - budgetLimit: the most budget an `optimize` request with a budget gets, whatever it
    ///     asks for; the watchdog allows for no more. Tests raise both so a search outlasts any
    ///     delay.
    ///   - onOverrun: called when a request runs past `watchdog`; exits the helper.
    ///   - search: the engine's search. Tests replace it to hold a search in the engine.
    ///   - conversion: the engine's conversion. Tests replace it to see the options it gets.
    ///   - work: where a video shrink, resize or Remove audio puts its temporary copies. Tests
    ///     replace it to see them deleted.
    ///   - onIdle: called on `exitIfIdle` when no request is in flight; the helper's exits.
    ///     The default does nothing, so a service in a test never exits the test process.
    public init(
        watchdog: Duration = DecoderHelper.watchdogTimeout,
        searchWatchdog: Duration = DecoderHelper.searchWatchdogTimeout,
        budgetLimit: Duration = DecoderHelper.optimizerBudget,
        onOverrun: @escaping @Sendable () -> Void = { _exit(EXIT_FAILURE) },
        search: @escaping Search = { try optimizeCancellable(input: $0, options: $1, cancellation: $2) },
        conversion: @escaping Conversion = { try ScrunchEngine.convert(input: $0, format: $1, options: $2) },
        work: URL = FileManager.default.temporaryDirectory,
        onIdle: @escaping @Sendable () -> Void = {}
    ) {
        self.watchdog = watchdog
        self.searchWatchdog = searchWatchdog
        self.budgetLimit = budgetLimit
        self.onOverrun = onOverrun
        self.search = search
        self.conversion = conversion
        self.work = work
        self.requests = RequestsInFlight(onIdle: onIdle)
    }

    /// Sets up a connection accepted by the helper's listener to serve `exported`.
    public static func configure(_ connection: NSXPCConnection, exporting exported: NSObject = DecoderService()) {
        connection.exportedInterface = NSXPCInterface(with: DecoderXPC.self)
        connection.exportedObject = exported
        connection.resume()
    }

    public func optimize(
        _ image: Data, id: UUID, quality: String, budgetMilliseconds: Int, removeLocation: Bool, keepOtherMetadata: Bool,
        encoders: Int, reply: @escaping @Sendable (Data?, Bool, NSNumber?, String?, String?) -> Void
    ) {
        guard let preset = QualityPreset(rawValue: quality) else {
            return reply(nil, false, nil, nil, "unknown quality preset \(quality)")
        }
        let reply = OptimizeReply(reply)
        // Waits while two cancelled searches are still draining, before this request's
        // watchdog starts: their own watchdogs bound the wait (#11, #42).
        guard let (cancellation, waited) = searches.start(id, reply) else { return reply.outOfTime() }
        defer { searches.end(id) }
        // The app's timeout runs from when it sent the request, so any wait comes off a
        // budget, and the request still ends within the budget plus the last step. With nothing
        // left the engine searches nothing, but still removes the metadata the policy removes.
        let budget = engineBudget(budgetMilliseconds, waited: waited)
        // With no budget the full search runs to its end (#172), under the search's hang guard.
        let unlimited = budgetMilliseconds == DecoderHelper.noBudget
        watched(for: unlimited ? searchWatchdog : watchdog) {
            do {
                let metadata = Self.metadata(removeLocation: removeLocation, keepOther: keepOtherMetadata)
                // A WebP is encoded again with libwebp: the spec names the existing libwebp encoder
                // (#162), so an optimize never reads the Pure-Rust WebP setting.
                var switches = EncoderSwitches(bitmask: encoders)
                switches.pureRustWebP = false
                let options = OptimizeOptions(
                    quality: preset.engineQuality, timeBudgetMs: budget, metadata: metadata, encoders: switches
                )
                switch ImageIOInput.format(of: image) {
                case .heic?:
                    let outcome = try HEIC.optimize(
                        image, quality: preset.engineQuality, policy: metadata, budgetMilliseconds: budget,
                        cancellation: cancellation
                    )
                    Self.reply(outcome, reply.send)
                // A TIFF is written again by ImageIO here, lossless at every preset (#164).
                case .tiff?:
                    let outcome = try TIFF.optimize(
                        image, policy: metadata, budgetMilliseconds: budget, cancellation: cancellation
                    )
                    Self.reply(outcome, reply.send)
                // A WebP or an AVIF is decoded here and encoded again by the engine's encoder for
                // its format (#162, #163).
                case .webp?:
                    Self.reply(try ImageIOInput.optimize(image, as: .webp, options: options, conversion: conversion), reply.send)
                case .avif?:
                    Self.reply(try ImageIOInput.optimize(image, as: .avif, options: options, conversion: conversion), reply.send)
                case nil: Self.reply(try search(image, options, cancellation), reply.send)
                }
            } catch {
                reply.send(nil, false, nil, nil, Self.message(error))
            }
        }
    }

    public func cancelOptimize(id: UUID, reply: @escaping @Sendable () -> Void) {
        // Answered now: the engine returns only after the step it is in, which can take a second.
        // Until then the search stays under the watchdog, in `optimize` (#42), and a new search
        // may enter the engine beside it (#11).
        searches.cancel(id)?.outOfTime()
        reply()
    }

    public func fitUnder(
        _ image: Data, id: UUID, maxBytes: Int, format: String, quality: String, removeLocation: Bool,
        keepOtherMetadata: Bool, encoders: Int, reply: @escaping @Sendable (Data?, Bool, String?, String?) -> Void
    ) {
        guard let preset = QualityPreset(rawValue: quality) else {
            return reply(nil, false, nil, "unknown quality preset \(quality)")
        }
        guard maxBytes > 0 else { return reply(nil, false, nil, "Fit under takes a limit above 0") }
        // A fitted image has no score (#153): the reply drops it.
        let reply = OptimizeReply { data, downscaled, _, reason, error in reply(data, downscaled, reason, error) }
        guard let (cancellation, _) = searches.start(id, reply) else { return reply.outOfTime() }
        defer { searches.end(id) }
        // No time limit, as a full search (#172): only the search's hang guard ends it.
        watched(for: searchWatchdog) {
            do {
                // Fit under always shrinks an HDR JPEG, and encodes WebP with libwebp as an
                // optimize does.
                var switches = EncoderSwitches(bitmask: encoders)
                (switches.shrinkHDR, switches.pureRustWebP) = (true, false)
                let options = OptimizeOptions(
                    quality: preset.engineQuality, timeBudgetMs: nil,
                    metadata: Self.metadata(removeLocation: removeLocation, keepOther: keepOtherMetadata), encoders: switches
                )
                // The engine fits the formats it decodes itself, PNG and JPEG, in their own format
                // or in WebP or AVIF (#246); the others are fitted here and written again in their
                // format, as a shrink writes them.
                if let format = ImageIOInput.format(of: image) {
                    let outcome = try ImageIOFit.fit(
                        image, as: format, maxBytes: maxBytes, options: options, conversion: conversion,
                        cancellation: cancellation, stopped: { reply.isAnswered }
                    )
                    switch outcome {
                    case let .fitted(data, downscaled): reply.send(data, downscaled, nil, nil, nil)
                    case .underLimit: reply.send(nil, false, nil, FitReason.underLimit.rawValue, nil)
                    case .doesNotFit: reply.send(nil, false, nil, FitReason.doesNotFit.rawValue, nil)
                    case .stopped: reply.outOfTime()
                    }
                    return
                }
                guard let target = Self.imageFormat(format) else {
                    return reply.send(nil, false, nil, nil, "unknown image format \(format)")
                }
                let result = try ScrunchEngine.fitUnderAs(
                    input: image, format: target, maxBytes: UInt64(maxBytes), options: options, cancellation: cancellation
                )
                switch result.outcome {
                case let .fitted(downscaled): reply.send(result.bytes, downscaled, nil, nil, nil)
                case .underLimit: reply.send(nil, false, nil, FitReason.underLimit.rawValue, nil)
                case .doesNotFit: reply.send(nil, false, nil, FitReason.doesNotFit.rawValue, nil)
                case .cancelled: reply.outOfTime()
                }
            } catch {
                reply.send(nil, false, nil, nil, Self.message(error))
            }
        }
    }

    public func optimizeFast(
        _ image: Data, removeLocation: Bool, keepOtherMetadata: Bool, encoders: Int,
        reply: @escaping @Sendable (Data?, Bool, NSNumber?, String?, String?) -> Void
    ) {
        watched {
            do {
                let metadata = Self.metadata(removeLocation: removeLocation, keepOther: keepOtherMetadata)
                switch ImageIOInput.format(of: image) {
                // A HEIC's fast step only removes the metadata the policy removes (#161).
                case .heic?:
                    let outcome = try HEIC.optimize(
                        image, quality: nil, policy: metadata, budgetMilliseconds: nil, cancellation: Cancellation()
                    )
                    Self.reply(outcome, reply)
                // A WebP or an AVIF has no fast lossless step (#162, #163): only the final tier
                // encodes it again. Nor has a TIFF (#164): its compression takes longer than the
                // first tier allows on a 12 MP image.
                case .webp?, .avif?, .tiff?: Self.reply(ImageIOInput.Outcome.unchanged(.alreadyOptimal), reply)
                case nil:
                    let pureRustPNG = EncoderSwitches(bitmask: encoders).pureRustPNG
                    Self.reply(try ScrunchEngine.optimizeFast(input: image, metadata: metadata, pureRustPng: pureRustPNG), reply)
                }
            } catch {
                reply(nil, false, nil, nil, Self.message(error))
            }
        }
    }

    /// The engine's format for an `ImageType` raw value that `convert` and `fitUnder` make. Nil for
    /// any other: HEIC, TIFF and GIF are not output formats (#161, #164, #131), and Settings >
    /// Formats offers none of them. A video (#125) is not an image, nor is a PDF (#134).
    private static func imageFormat(_ format: String) -> ImageFormat? {
        switch ImageType(rawValue: format) {
        case .png: .png
        case .jpeg: .jpeg
        case .webp: .webP
        case .avif: .avif
        case .heic, .tiff, .gif, .mp4, .mov, .wav, .aiff, .flac, .mp3, .m4a, .pdf, .webm, nil: nil
        }
    }

    private static func metadata(removeLocation: Bool, keepOther: Bool) -> ScrunchEngine.MetadataPolicy {
        ScrunchEngine.MetadataPolicy(removeLocation: removeLocation, keepOther: keepOther)
    }

    /// Replies with the changed image, whether it has transparent pixels and its score, or with
    /// why the image stays as it is (and `false`, as on errors: no image goes out). A changed HDR
    /// JPEG comes with both: the image and the `hdr`, `hdrShrunk` or `hdrFlattened` reason.
    private static func reply(_ result: OptimizeResult, _ reply: @Sendable (Data?, Bool, NSNumber?, String?, String?) -> Void) {
        let reason = ScrunchDecoderProtocol.UnchangedReason(result.report.unchangedReason)
        if result.report.changed {
            reply(
                result.bytes, result.transparent, NSNumber(value: result.report.score),
                [.hdr, .hdrShrunk, .hdrFlattened].contains(reason) ? reason.rawValue : nil, nil
            )
        } else {
            reply(nil, false, nil, reason.rawValue, nil)
        }
    }

    /// Replies with a HEIC's, a WebP's, an AVIF's or a TIFF's outcome: the smaller file, or why it
    /// stays as it is. The engine does not score these, so no score goes out.
    private static func reply(_ outcome: ImageIOInput.Outcome, _ reply: @Sendable (Data?, Bool, NSNumber?, String?, String?) -> Void) {
        switch outcome {
        case let .shrunk(image, transparent): reply(image, transparent, nil, nil, nil)
        case let .unchanged(reason): reply(nil, false, nil, reason.rawValue, nil)
        }
    }

    public func convert(
        _ image: Data, id: UUID, format: String, quality: String, budgetMilliseconds: Int, removeLocation: Bool,
        keepOtherMetadata: Bool, encoders: Int, reply: @escaping @Sendable (Data?, String?, String?) -> Void
    ) {
        // `cancelOptimize` ends a conversion as it ends a search (#207): the reply goes at once,
        // and the engine's conversion runs on under the watchdog, draining as a search's step does.
        let reply = OptimizeReply { data, _, _, reason, error in reply(data, reason, error) }
        guard let (_, waited) = searches.start(id, reply) else { return reply.outOfTime() }
        defer { searches.end(id) }
        // Any wait for draining searches comes off the budget, as for `optimize`.
        let budget = engineBudget(budgetMilliseconds, waited: waited)
        // With no budget the conversion runs to its end (#159), under the search's hang guard.
        let unlimited = budgetMilliseconds == DecoderHelper.noBudget
        watched(for: unlimited ? searchWatchdog : watchdog) {
            guard let preset = QualityPreset(rawValue: quality) else {
                reply.send(nil, false, nil, nil, "unknown quality preset \(quality)")
                return
            }
            // A WAV, AIFF or FLAC becomes an MP3 or an AAC file here (#139), never an image.
            let input = ImageType(signatureOf: image)
            let sound = input.map { [.wav, .aiff, .flac].contains($0) } ?? false
            if let audio = ImageType(rawValue: format), [.mp3, .m4a].contains(audio) || sound {
                guard sound, [.mp3, .m4a].contains(audio) else {
                    return reply.send(nil, false, nil, nil, "cannot convert \(input?.rawValue ?? "this file") to \(format)")
                }
                do {
                    let policy = Self.metadata(removeLocation: removeLocation, keepOther: keepOtherMetadata)
                    reply.send(try Audio.convert(image, to: audio, quality: preset, policy: policy), false, nil, nil, nil)
                } catch {
                    reply.send(nil, false, nil, nil, Self.message(error))
                }
                return
            }
            guard let target = Self.imageFormat(format) else {
                reply.send(nil, false, nil, nil, "unknown image format \(format)")
                return
            }
            do {
                let metadata = Self.metadata(removeLocation: removeLocation, keepOther: keepOtherMetadata)
                // The engine converts a HEIC, a WebP, an AVIF or a TIFF from a lossless PNG of it
                // that ImageIO writes here, with its color profile and the metadata the policy
                // keeps (#161, #162, #163, #164).
                var image = image
                if let format = ImageIOInput.format(of: image) {
                    switch try ImageIOInput.png(of: image, as: format, policy: metadata) {
                    case let .png(png): image = png
                    case let .unchanged(reason): return reply.send(nil, false, nil, reason.rawValue, nil)
                    }
                }
                // A conversion does not read "Shrink HDR images": the engine's default stays.
                var switches = EncoderSwitches(bitmask: encoders)
                switches.shrinkHDR = true
                let options = OptimizeOptions(
                    quality: preset.engineQuality, timeBudgetMs: budget, metadata: metadata, encoders: switches
                )
                reply.send(try conversion(image, target, options), false, nil, nil, nil)
            } catch {
                reply.send(nil, false, nil, nil, Self.message(error))
            }
        }
    }

    /// The engine's budget for a request that asked for `budgetMilliseconds` and waited `waited`
    /// for draining searches: never more than the watchdog allows for, less the wait. Nil for
    /// no budget.
    private func engineBudget(_ budgetMilliseconds: Int, waited: Duration) -> UInt64? {
        guard budgetMilliseconds != DecoderHelper.noBudget else { return nil }
        let most = Int(budgetLimit / .milliseconds(1))
        return UInt64(max(min(budgetMilliseconds, most) - Int(waited / .milliseconds(1)), 0))
    }

    public func exitIfIdle() {
        requests.exitIfIdle()
    }

    public func decode(_ image: Data, reply: @escaping @Sendable (Data?, Int, Int, String?) -> Void) {
        watched {
            if let format = ImageIOInput.format(of: image) {
                do throws(ImageIOInput.Failure) {
                    let pixels = try ImageIOInput.pixels(of: image, as: format)
                    reply(pixels.rgba, pixels.width, pixels.height, nil)
                } catch {
                    reply(nil, 0, 0, error.message)
                }
                return
            }
            do {
                let decoded = try ScrunchEngine.decode(input: image)
                reply(decoded.rgba, Int(decoded.width), Int(decoded.height), nil)
            } catch {
                reply(nil, 0, 0, Self.message(error))
            }
        }
    }

    public func downscale(
        _ image: Data, cropX: Int, cropY: Int, cropWidth: Int, cropHeight: Int, percent: Int, longestSide: Int,
        quality: String, budgetMilliseconds: Int, removeLocation: Bool, keepOtherMetadata: Bool, encoders: Int,
        reply: @escaping @Sendable (Data?, Int, Int, Bool, String?) -> Void
    ) {
        // With no budget it runs to its end, under the search's hang guard (#116); with one, as a
        // budgeted conversion (#120).
        let budget = engineBudget(budgetMilliseconds, waited: .zero)
        watched(for: budget == nil ? searchWatchdog : watchdog) {
            guard let preset = QualityPreset(rawValue: quality) else {
                return reply(nil, 0, 0, false, "unknown quality preset \(quality)")
            }
            guard let percent = UInt8(exactly: percent), (1...100).contains(percent) else {
                return reply(nil, 0, 0, false, "the scale must be 1 to 100 percent")
            }
            var crop: CropRect?
            if cropWidth != 0 {
                guard let x = UInt32(exactly: cropX), let y = UInt32(exactly: cropY), let width = UInt32(exactly: cropWidth),
                      let height = UInt32(exactly: cropHeight)
                else { return reply(nil, 0, 0, false, "the crop is not inside the image") }
                crop = CropRect(x: x, y: y, width: width, height: height)
            }
            // Maximum size (#119); 0 is no limit.
            var side: UInt32?
            if longestSide != 0 {
                guard let exact = UInt32(exactly: longestSide) else {
                    return reply(nil, 0, 0, false, "the maximum size is out of range")
                }
                side = exact
            }
            do {
                // A downscale refuses an HDR image, and encodes WebP with libwebp, as an optimize.
                var switches = EncoderSwitches(bitmask: encoders)
                (switches.shrinkHDR, switches.pureRustWebP) = (true, false)
                let options = OptimizeOptions(
                    quality: preset.engineQuality, timeBudgetMs: budget,
                    metadata: Self.metadata(removeLocation: removeLocation, keepOther: keepOtherMetadata), encoders: switches
                )
                // The engine resizes the formats it decodes itself, PNG and JPEG; the others are
                // resized here and written again in their format, as a shrink writes them.
                if let format = ImageIOInput.format(of: image) {
                    let resized = try ImageIODownscale.downscale(
                        image, as: format, crop: crop, percent: Int(percent), longestSide: side.map(Int.init),
                        options: options, conversion: conversion
                    )
                    return reply(resized.data, resized.width, resized.height, resized.transparent, nil)
                }
                let resized = try optimizeResized(
                    input: image, resize: Resize(crop: crop, percent: percent, maxSide: side), options: options
                )
                reply(resized.bytes, Int(resized.width), Int(resized.height), resized.transparent, nil)
            } catch {
                reply(nil, 0, 0, false, Self.message(error))
            }
        }
    }

    public func shownSize(_ image: Data, reply: @escaping @Sendable (Int, Int, String?) -> Void) {
        watched {
            do {
                if let format = ImageIOInput.format(of: image) {
                    let (width, height) = try ImageIODownscale.shownSize(of: image, as: format)
                    return reply(width, height, nil)
                }
                let size = try ScrunchEngine.shownSize(input: image)
                reply(Int(size.width), Int(size.height), nil)
            } catch {
                reply(0, 0, Self.message(error))
            }
        }
    }

    /// A video shrink (#125), or with a size, the capsule's minus button or Crop (#129), always
    /// written at that size. `cancelOptimize` ends either (#133).
    public func shrinkVideo(_ request: VideoRequest, reply: @escaping @Sendable (VideoReply?, String?) -> Void) {
        cancellableJob(request.id, watchdog: DecoderHelper.videoWatchdogTimeout, reply: reply) { [work] cancellation in
            if let size = request.size {
                return VideoReply(.shrunk(try await Video.resize(
                    input: request.input, output: request.output, type: request.type, quality: request.quality,
                    metadata: request.metadata, size: size, crop: request.crop, cancellation: cancellation, work: work
                )))
            }
            return VideoReply(try await Video.shrink(
                input: request.input, output: request.output, type: request.type, quality: request.quality,
                metadata: request.metadata, cancellation: cancellation, work: work
            ))
        }
    }

    public func convertVideoToGIF(_ request: VideoConvertRequest, reply: @escaping @Sendable (Int, String?) -> Void) {
        cancellableJob(request.id, watchdog: Self.watchdog(for: request), reply: Self.sizeReply(reply)) { cancellation in
            try await VideoGIF.convert(
                input: request.input, output: request.output, type: request.type, quality: request.quality,
                cancellation: cancellation
            )
        }
    }

    public func convertVideoToWebM(_ request: VideoConvertRequest, reply: @escaping @Sendable (Int, String?) -> Void) {
        cancellableJob(request.id, watchdog: Self.watchdog(for: request), reply: Self.sizeReply(reply)) { cancellation in
            try await VideoWebM.convert(
                input: request.input, output: request.output, type: request.type, quality: request.quality,
                cancellation: cancellation
            )
        }
    }

    /// How long the helper lets a Convert to GIF (#126) or to WebM (#130) run before it exits:
    /// the request's own `watchdog`, which grows with the video for a WebM.
    static func watchdog(for request: VideoConvertRequest) -> Duration { request.watchdog }

    /// `reply` for a job that gives a file's size: with no size, a cancelled job's, it sends 0.
    private static func sizeReply(
        _ reply: @escaping @Sendable (Int, String?) -> Void
    ) -> @Sendable (Int?, String?) -> Void {
        { reply($0 ?? 0, $1) }
    }

    /// Runs `job` under `watchdog` and replies with what it gives. `cancelOptimize` with `id`
    /// ends it as it ends a search (#133): the reply goes at once, with no value and the
    /// cancelled error, and the job stops at its next check, draining as a search's step does.
    private func cancellableJob<Value: Sendable>(
        _ id: UUID, watchdog: Duration, reply: @escaping @Sendable (Value?, String?) -> Void,
        _ job: @escaping @Sendable (Cancellation) async throws -> Value
    ) {
        // The reply that goes once carries no value: the one `job` gives waits here for it.
        let value = Mutex<Value?>(nil)
        let once = OptimizeReply { _, _, _, reason, error in
            reply(value.withLock { $0 }, error ?? reason.map { _ in DecoderHelper.cancelled })
        }
        guard let (cancellation, _) = searches.start(id, once) else { return once.outOfTime() }
        defer { searches.end(id) }
        watched(for: watchdog) {
            // AVFoundation's reads and writes are async; this request's thread waits for them,
            // so the watchdog and the count of requests in flight cover the whole job.
            let done = DispatchSemaphore(value: 0)
            Task {
                do {
                    let result = try await job(cancellation)
                    value.withLock { $0 = result }
                    once.send(nil, false, nil, nil, nil)
                } catch {
                    once.send(nil, false, nil, nil, Self.message(error))
                }
                done.signal()
            }
            done.wait()
        }
    }

    public func removeAudio(_ request: AudioRemovalRequest, reply: @escaping @Sendable (Int, String?) -> Void) {
        cancellableJob(
            request.id, watchdog: DecoderHelper.videoWatchdogTimeout, reply: Self.sizeReply(reply)
        ) { [work] cancellation in
            try await Video.removeAudio(
                input: request.input, output: request.output, type: request.type, metadata: request.metadata,
                cancellation: cancellation, work: work
            )
        }
    }

    public func shrinkPDF(_ request: PDFRequest, reply: @escaping @Sendable (PDFReply?, String?) -> Void) {
        watched(for: DecoderHelper.pdfWatchdogTimeout) {
            do {
                let outcome = try ScrunchEngine.shrinkPdf(
                    input: request.input.fileDescriptor, output: request.output.fileDescriptor,
                    quality: request.quality.engineQuality,
                    policy: Self.metadata(removeLocation: request.metadata.removeLocation, keepOther: request.metadata.keepOther),
                    shrinkSigned: request.shrinkSigned
                )
                switch outcome {
                case let .shrunk(size): reply(PDFReply(.shrunk(size: Int(size))), nil)
                case .unchanged: reply(PDFReply(.unchanged(.alreadyOptimal)), nil)
                case .hasAttachment: reply(PDFReply(.unchanged(.hasAttachment)), nil)
                case .signed: reply(PDFReply(.signed), nil)
                }
            } catch {
                reply(nil, Self.message(error))
            }
        }
    }

    /// Fit under for a PDF (#136): the engine's ladder, under the request's watchdog, which grows
    /// with the PDF and the ladder's steps. `cancelOptimize` ends it as it ends a video job: the
    /// reply goes at once, and the engine stops after its step.
    public func fitPDF(
        _ request: PDFRequest, maxBytes: Int, reply: @escaping @Sendable (PDFFitReply?, String?) -> Void
    ) {
        cancellableJob(request.id, watchdog: request.fitWatchdog, reply: reply) { cancellation in
            let fit = try ScrunchEngine.fitPdf(
                input: request.input.fileDescriptor, output: request.output.fileDescriptor,
                maxBytes: UInt64(max(maxBytes, 0)), quality: request.quality.engineQuality,
                policy: Self.metadata(removeLocation: request.metadata.removeLocation, keepOther: request.metadata.keepOther),
                shrinkSigned: request.shrinkSigned, cancellation: cancellation
            )
            switch fit.outcome {
            case let .fitted(downscaled):
                guard let size = fit.size else { throw EngineError.InvalidPdf(reason: "no size for the fitted PDF") }
                return PDFFitReply(.fitted(size: Int(size), downscaled: downscaled))
            case .underLimit: return PDFFitReply(.underLimit)
            case .doesNotFit: return PDFFitReply(.doesNotFit)
            case .cancelled: throw EngineError.Cancelled
            }
        }
    }

    #if DEBUG
    public func crashForTesting(reply: @escaping @Sendable () -> Void) {
        fatalError("crash requested for testing")
    }

    /// Stalls in progress across every connection in this process.
    private static let stalls = Mutex(0)

    public func stallForTesting(seconds: Double, reply: @escaping @Sendable () -> Void) {
        watched {
            Self.stalls.withLock { $0 += 1 }
            Thread.sleep(forTimeInterval: seconds)
            Self.stalls.withLock { $0 -= 1 }
            reply()
        }
    }

    public func stallsInProgressForTesting(reply: @escaping @Sendable (Int) -> Void) {
        reply(Self.stalls.withLock { $0 })
    }

    public func processIDForTesting(reply: @escaping @Sendable (Int32) -> Void) {
        reply(getpid())
    }

    public func compressionsRunningForTesting(reply: @escaping @Sendable (Int) -> Void) {
        reply(Int(compressionsRunning()))
    }
    #endif

    /// Runs `work` on the calling thread, calling `onOverrun` if it is still running after
    /// `limit`, `watchdog` unless given. Every request runs here, so this also counts the
    /// requests in flight.
    private func watched(for limit: Duration? = nil, _ work: () -> Void) {
        requests.run {
            let overrun = DispatchWorkItem(block: onOverrun)
            let deadline = DispatchTime.now() + .nanoseconds(Int((limit ?? watchdog) / .nanoseconds(1)))
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: deadline, execute: overrun)
            work()
            overrun.cancel()
        }
    }

    private static func message(_ error: any Error) -> String {
        switch error {
        case let EngineError.InvalidPng(reason): return "not a valid PNG: \(reason)"
        case let EngineError.InvalidJpeg(reason): return "not a valid JPEG: \(reason)"
        case let EngineError.InvalidGif(reason): return "not a valid GIF: \(reason)"
        case let EngineError.InvalidPdf(reason): return "cannot shrink the PDF: \(reason)"
        case EngineError.UnsupportedFormat: return "not an image format Scrunch decodes"
        case let EngineError.ImageTooLarge(width, height): return "image is \(width)×\(height), too large"
        case let EngineError.CannotConvert(reason): return "cannot convert: \(reason)"
        case let EngineError.CannotResize(reason): return "cannot downscale: \(reason)"
        case let EngineError.CannotMakeGif(reason): return "cannot make the GIF: \(reason)"
        case let EngineError.CannotMakeWebm(reason): return "cannot make the WebM: \(reason)"
        case EngineError.Cancelled: return DecoderHelper.cancelled
        case let failure as ImageIOInput.Failure: return failure.message
        case let failure as Video.Failure: return failure.message
        case let failure as VideoGIF.Failure: return failure.message
        case let EngineError.InvalidAudio(reason): return "not a valid sound file: \(reason)"
        case let failure as AudioInput.Failure: return failure.description
        default: return "engine error: \(error.localizedDescription)"
        }
    }
}

/// Counts the requests in flight, so that the helper exits on `exitIfIdle` only when it has
/// none (#75).
private final class RequestsInFlight: Sendable {
    private let running = Mutex(0)
    private let onIdle: @Sendable () -> Void

    init(onIdle: @escaping @Sendable () -> Void) {
        self.onIdle = onIdle
    }

    func run(_ work: () -> Void) {
        running.withLock { $0 += 1 }
        work()
        running.withLock { $0 -= 1 }
    }

    /// Calls `onIdle` when no request is in flight. It runs under the lock, so no request
    /// starts while the helper exits.
    func exitIfIdle() {
        running.withLock {
            if $0 == 0 { onIdle() }
        }
    }
}

/// The `optimize` searches of one helper process, by request ID.
///
/// A cancelled search is answered at once, but its engine call ends only after the step it is
/// in: an oxipng compression runs to its end, up to a second or more later. Until then the
/// search is draining. A new search does not wait for one draining search: it enters the
/// engine at once, with all of its budget (#11). So that cancelled steps never pile up when
/// copies come fast, at most two cancelled steps drain at once, and a third search waits
/// until one of them ends. Two drain when a search that entered beside a draining one is
/// cancelled too (#42). The fast tier never waits here.
private final class Searches: @unchecked Sendable {
    /// How many cancels to keep for requests that have not arrived. A cancel is kept until its
    /// request arrives, so this holds only the cancels that came after their request ended or
    /// whose request never came, such as when its connection failed.
    static let earlyCancelsKept = 64

    private struct Search {
        let cancellation: Cancellation
        let reply: OptimizeReply
        /// Its engine call has started.
        var inEngine = false
    }

    /// Guards everything below, and wakes searches waiting for draining ones to end.
    private let condition = NSCondition()
    private var running: [UUID: Search] = [:]
    /// Cancels for requests not seen yet, oldest first.
    private var earlyCancels: [UUID] = []
    /// Draining searches: cancelled, and their engine call has not returned yet.
    private var draining: Set<UUID> = []
    /// How many draining searches a search may enter the engine beside.
    static let drainingAllowed = 1

    /// A request starts: waits while more than `drainingAllowed` searches are draining, then
    /// returns the cancellation for its engine call and how long it waited (zero when it did
    /// not); or nil when it was cancelled first, before it arrived or while it waited.
    func start(_ id: UUID, _ reply: OptimizeReply) -> (Cancellation, Duration)? {
        condition.withLock {
            if let index = earlyCancels.firstIndex(of: id) {
                earlyCancels.remove(at: index)
                return nil
            }
            let cancellation = Cancellation()
            running[id] = Search(cancellation: cancellation, reply: reply)
            var waited = Duration.zero
            if draining.count > Self.drainingAllowed {
                let arrived = ContinuousClock.now
                while draining.count > Self.drainingAllowed, running[id] != nil { condition.wait() }
                waited = ContinuousClock.now - arrived
            }
            guard running[id] != nil else { return nil }
            running[id]?.inEngine = true
            return (cancellation, waited)
        }
    }

    /// The request's engine call returned, or it never started one.
    func end(_ id: UUID) {
        condition.withLock {
            running[id] = nil
            if draining.remove(id) != nil { condition.broadcast() }
        }
    }

    /// Ends the request's search, and returns its reply to send; or keeps the cancel for when
    /// the request arrives.
    func cancel(_ id: UUID) -> OptimizeReply? {
        condition.withLock {
            guard let search = running.removeValue(forKey: id) else {
                earlyCancels.append(id)
                if earlyCancels.count > Self.earlyCancelsKept { earlyCancels.removeFirst() }
                return nil
            }
            search.cancellation.cancel()
            if search.inEngine { draining.insert(id) }
            // A search waiting to enter the engine wakes and returns.
            condition.broadcast()
            return search.reply
        }
    }
}

/// An `optimize` reply that goes out once: with the engine's result, or out of time when the
/// request is cancelled first (#42).
private final class OptimizeReply: Sendable {
    private let reply: Mutex<(@Sendable (Data?, Bool, NSNumber?, String?, String?) -> Void)?>

    init(_ reply: @escaping @Sendable (Data?, Bool, NSNumber?, String?, String?) -> Void) {
        self.reply = Mutex(reply)
    }

    @Sendable func send(_ data: Data?, _ transparent: Bool, _ score: NSNumber?, _ reason: String?, _ error: String?) {
        let reply = self.reply.withLock { reply in
            defer { reply = nil }
            return reply
        }
        reply?(data, transparent, score, reason, error)
    }

    func outOfTime() {
        send(nil, false, nil, ScrunchDecoderProtocol.UnchangedReason.outOfTime.rawValue, nil)
    }

    /// The reply went: a cancel answered the request before its work ended.
    var isAnswered: Bool {
        reply.withLock { $0 == nil }
    }
}

extension ScrunchDecoderProtocol.UnchangedReason {
    /// The engine's reason; nil (the image changed) maps to already optimal.
    public init(_ engine: ScrunchEngine.UnchangedReason?) {
        switch engine {
        case .outOfTime: self = .outOfTime
        case .encodeFailed: self = .encodeFailed
        case .hdr: self = .hdr
        case .hdrShrunk: self = .hdrShrunk
        case .hdrFlattened: self = .hdrFlattened
        case .alreadyOptimal, nil: self = .alreadyOptimal
        }
    }
}

extension QualityPreset {
    /// The engine's quality for this preset; the engine owns the SSIMULACRA2 targets.
    public var engineQuality: Quality {
        switch self {
        case .lossless: return .lossless
        case .balanced: return .balanced
        case .smallest: return .smallest
        }
    }
}

/// The helper's `NSXPCListener.service()` delegate. Every connection shares one service, so
/// `cancelOptimize` on one connection reaches a search running for another (#28).
public final class DecoderListenerDelegate: NSObject, NSXPCListenerDelegate {
    // `_exit`, as on an overrun: no atexit handler or static destructor runs while other XPC
    // threads are alive. XPC has no call to stop an idle service (transactions are deprecated),
    // and a service may exit when it has no work; the app sends no request until it is gone.
    private let service = DecoderService(onIdle: { _exit(EXIT_SUCCESS) })

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        DecoderService.configure(connection, exporting: service)
        return true
    }
}

extension OptimizeOptions {
    /// The engine's options with each of `encoders`' switches (#198): the one place a switch
    /// becomes an engine option.
    init(quality: Quality, timeBudgetMs: UInt64?, metadata: ScrunchEngine.MetadataPolicy, encoders: EncoderSwitches) {
        self.init(
            quality: quality, timeBudgetMs: timeBudgetMs, metadata: metadata, shrinkHdr: encoders.shrinkHDR,
            pureRustPng: encoders.pureRustPNG, ownPngQuantizer: encoders.ownPNGQuantizer,
            pureRustWebp: encoders.pureRustWebP, pureRustJpeg: encoders.pureRustJPEG
        )
    }
}
