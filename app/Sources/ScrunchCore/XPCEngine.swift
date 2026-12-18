import Foundation
import ScrunchDecoderProtocol

/// `Engine` backed by the decoder helper, an XPC service with its own App Sandbox and no file
/// or network entitlements.
///
/// One connection is kept open between requests, so the helper stays warm. When the helper
/// crashes, or its connection is interrupted or invalidated, the request in flight fails and
/// the next request opens a new connection, which relaunches the helper.
///
/// After `idleTimeout` with no request, the engine asks the helper to exit, to free the memory
/// it keeps after a run (#75). It sends nothing more to that helper: the next request waits
/// until the helper is gone, then launches a fresh one, so no request races the exit.
///
/// macOS gives XPC services no reliable hard memory limit. Instead the engine rejects images over
/// `MAX_PIXELS` or `MAX_DIMENSION` before it allocates their pixels, every request here fails after
/// `timeout`, and the helper exits when a request runs past `DecoderHelper.watchdogTimeout`. A
/// search with no budget (#172) gets hang guards instead: `searchTimeout` and
/// `DecoderHelper.searchWatchdogTimeout`. XPC runs one helper process per app, so after a timeout
/// or a cancellation the next request waits until that helper has answered everything sent to it,
/// or has exited and a fresh one starts. A cancelled `optimize` also asks the helper to end its
/// search, which the helper answers at once, so that wait is short (#28, #42); so does a
/// cancelled `fit` or `convert` (#207). The search's last step may run on in the helper after
/// that answer; the helper keeps it from delaying the next first tier, and holds the next
/// `optimize` until it ends. launchd relaunches a service no sooner
/// than 10 s after its previous launch, so that can add a few seconds when the helper got stuck
/// soon after it started.
public final class XPCEngine: Engine, @unchecked Sendable {
    public static let defaultTimeout = DecoderHelper.requestTimeout

    /// How long the app waits for a reply, and how long the helper lets a request run before it
    /// exits.
    private struct Limits: Sendable {
        let timeout: Duration
        let watchdog: Duration
    }

    /// For every request but an `optimize` or a `convert` with no budget.
    private let limits: Limits
    /// For an `optimize` (#172) or a `convert` (#159) with no budget: hang guards.
    private let searchLimits: Limits
    /// For a video shrink (#125): a hang guard.
    private let videoLimits = Limits(timeout: DecoderHelper.videoTimeout, watchdog: DecoderHelper.videoWatchdogTimeout)
    /// For a PDF shrink (#134): a hang guard.
    private let pdfLimits = Limits(timeout: DecoderHelper.pdfTimeout, watchdog: DecoderHelper.pdfWatchdogTimeout)
    private let makeConnection: @Sendable () -> NSXPCConnection
    /// Held by every video job, so the Mac does not idle-sleep while one runs (#132).
    private let keepAwake: KeepAwake
    private let lock = NSLock()
    private var current: NSXPCConnection?
    /// The connection to a helper whose request timed out or was cancelled, until that helper
    /// exits or has answered every request sent on it; or to a helper asked to exit when idle,
    /// until it exits.
    private var stuck: Stuck?
    /// How many requests on each connection the helper has not answered yet.
    private var unanswered: [ObjectIdentifier: Int] = [:]
    /// How many requests wait for the stuck helper before they are sent.
    private var waiting = 0
    private let idleTimeout: Duration
    private let idleClock: any Clock<Duration>
    /// Runs out `idleTimeout` after the last request was answered. The next answer replaces it,
    /// and it asks nothing while a request is in flight.
    private var idleCountdown: Task<Void, Never>?
    /// Whether a helper launched for this engine may still run: false once its connection
    /// dropped, so the engine never launches a helper only to ask it to exit.
    private var helperMayRun = false

    /// How long, on the idle clock, the engine waits for a helper asked to exit when idle. It
    /// exits at once unless a request from another engine reached it first; after this wait
    /// the engine uses it again.
    public static let idleExitWait: Duration = .seconds(2)

    /// Connects to the decoder helper embedded in the app.
    public convenience init(timeout: Duration = defaultTimeout, idleTimeout: Duration = DecoderHelper.idleTimeout) {
        self.init(timeout: timeout, idleTimeout: idleTimeout) {
            NSXPCConnection(serviceName: DecoderHelper.serviceName)
        }
    }

    /// - Parameters:
    ///   - helperWatchdog: how long a request may run before the helper exits.
    ///   - searchTimeout, searchWatchdog: `timeout` and `helperWatchdog` for an `optimize`
    ///     with no budget (#172): hang guards, far past the longest valid search.
    ///   - idleTimeout: how long the engine sends no request before it asks the helper to exit.
    ///   - idleClock: times `idleTimeout`. Tests pass a clock they move themselves.
    ///   - keepAwake: held while each video job runs (#132). Tests pass one with a fake activity.
    ///   - makeConnection: opens a new, not yet resumed, connection to a helper.
    public init(
        timeout: Duration = defaultTimeout,
        helperWatchdog: Duration = DecoderHelper.watchdogTimeout,
        searchTimeout: Duration = DecoderHelper.searchTimeout,
        searchWatchdog: Duration = DecoderHelper.searchWatchdogTimeout,
        idleTimeout: Duration = DecoderHelper.idleTimeout,
        idleClock: any Clock<Duration> = ContinuousClock(),
        keepAwake: KeepAwake = .forVideos,
        makeConnection: @escaping @Sendable () -> NSXPCConnection
    ) {
        limits = Limits(timeout: timeout, watchdog: helperWatchdog)
        searchLimits = Limits(timeout: searchTimeout, watchdog: searchWatchdog)
        self.idleTimeout = idleTimeout
        self.idleClock = idleClock
        self.makeConnection = makeConnection
        self.keepAwake = keepAwake
    }

    deinit {
        idleCountdown?.cancel()
        current?.invalidate()
        stuck?.connection.invalidate()
    }

    public func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> OptimizeOutcome {
        let milliseconds = budget.map { Int($0 / .milliseconds(1)) } ?? DecoderHelper.noBudget
        let id = UUID()
        // A search with no budget runs to its end (#172): only the search's hang guard ends it.
        return try await call(endsSearchWhenCancelled: id, limits: budget == nil ? searchLimits : limits) { helper, finish in
            helper.optimize(
                image, id: id, quality: quality.rawValue, budgetMilliseconds: milliseconds,
                removeLocation: metadata.removeLocation, keepOtherMetadata: metadata.keepOther,
                encoders: encoders.bitmask
            ) { Self.finish(finish, $0, $1, $2, $3, $4) }
        }
    }

    public func optimizeFast(
        _ image: Data, metadata: MetadataPolicy, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> OptimizeOutcome {
        try await call { helper, finish in
            helper.optimizeFast(
                image, removeLocation: metadata.removeLocation, keepOtherMetadata: metadata.keepOther,
                encoders: encoders.bitmask
            ) {
                Self.finish(finish, $0, $1, $2, $3, $4)
            }
        }
    }

    /// Finishes an `optimize` or `optimizeFast` request with the helper's reply.
    private static func finish(
        _ finish: Finish<OptimizeOutcome>, _ data: Data?, _ transparent: Bool, _ score: NSNumber?, _ reason: String?,
        _ error: String?
    ) {
        if let error {
            finish(.failure(.rejected(error)))
        } else if let data, reason == UnchangedReason.hdr.rawValue {
            finish(.success(.hdrMetadataRemoved(data)))
        } else if let data, reason == UnchangedReason.hdrShrunk.rawValue {
            finish(.success(.hdrShrunk(data, score: score?.doubleValue)))
        } else if let data, reason == UnchangedReason.hdrFlattened.rawValue {
            finish(.success(.hdrFlattened(data)))
        } else if let data {
            finish(.success(.changed(data, transparent: transparent, score: score?.doubleValue)))
        } else if let reason = reason.flatMap(UnchangedReason.init(rawValue:)) {
            finish(.success(.unchanged(reason)))
        } else {
            finish(.failure(.rejected("the decoder sent no image and no reason")))
        }
    }

    public func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> Data {
        try await convert(
            image, to: format, quality: quality, metadata: metadata, budget: DecoderHelper.optimizerBudget, encoders: encoders
        )
    }

    public func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?,
        encoders: EncoderSwitches
    ) async throws(EngineFailure) -> Data {
        let milliseconds = budget.map { Int($0 / .milliseconds(1)) } ?? DecoderHelper.noBudget
        let id = UUID()
        // With no budget (#159) the conversion runs to its end, under the search's hang guard.
        // Cancelled, it is ended in the helper as a search is (#207).
        return try await call(endsSearchWhenCancelled: id, limits: budget == nil ? searchLimits : limits) { helper, finish in
            helper.convert(
                image, id: id, format: format.rawValue, quality: quality.rawValue, budgetMilliseconds: milliseconds,
                removeLocation: metadata.removeLocation, keepOtherMetadata: metadata.keepOther,
                encoders: encoders.bitmask
            ) { data, reason, error in
                if let data, error == nil {
                    finish(.success(data))
                } else if error == nil, let reason = reason.flatMap(UnchangedReason.init(rawValue:)) {
                    finish(.failure(.unchanged(reason)))
                } else {
                    finish(.failure(.rejected(error ?? "the decoder sent no image")))
                }
            }
        }
    }

    public func fit(
        _ image: Data, under maxBytes: Int, as format: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        encoders: EncoderSwitches
    ) async throws(EngineFailure) -> FitOutcome {
        let id = UUID()
        // No time limit, as the full search (#172): only the search's hang guard ends it.
        return try await call(endsSearchWhenCancelled: id, limits: searchLimits) { helper, finish in
            helper.fitUnder(
                image, id: id, maxBytes: maxBytes, format: format.rawValue, quality: quality.rawValue,
                removeLocation: metadata.removeLocation, keepOtherMetadata: metadata.keepOther, encoders: encoders.bitmask
            ) { data, downscaled, reason, error in
                if let error {
                    finish(.failure(.rejected(error)))
                } else if let data {
                    finish(.success(.fitted(data, downscaled: downscaled)))
                } else {
                    switch reason.flatMap(FitReason.init(rawValue:)) {
                    case .underLimit?: finish(.success(.underLimit))
                    case .doesNotFit?: finish(.success(.doesNotFit))
                    case .cancelled?: finish(.failure(.cancelled))
                    case nil: finish(.failure(.rejected("the decoder sent no image and no reason")))
                    }
                }
            }
        }
    }

    public func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        try await call { helper, finish in
            helper.decode(image) { rgba, width, height, error in
                if let rgba, error == nil {
                    finish(.success(DecodedImage(width: width, height: height, rgba: rgba)))
                } else {
                    finish(.failure(.rejected(error ?? "no pixels")))
                }
            }
        }
    }

    public func downscale(
        _ image: Data, cropTo crop: PixelRect?, toPercent percent: Int, longestSide: Int?, quality: QualityPreset,
        metadata: MetadataPolicy, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> DownscaledImage {
        // No time limit, as a full search (#172): only the search's hang guard ends it.
        try await downscale(
            image, cropTo: crop, toPercent: percent, longestSide: longestSide, quality: quality, metadata: metadata,
            budget: nil, encoders: encoders
        )
    }

    public func downscale(
        _ image: Data, cropTo crop: PixelRect?, toPercent percent: Int, longestSide: Int?, quality: QualityPreset,
        metadata: MetadataPolicy, budget: Duration?, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> DownscaledImage {
        let milliseconds = budget.map { Int($0 / .milliseconds(1)) } ?? DecoderHelper.noBudget
        // With no budget, only the search's hang guard ends it; with one (#120), the request's
        // limits, as a budgeted `convert`.
        return try await call(limits: budget == nil ? searchLimits : limits) { helper, finish in
            helper.downscale(
                image, cropX: crop?.x ?? 0, cropY: crop?.y ?? 0, cropWidth: crop?.width ?? 0, cropHeight: crop?.height ?? 0,
                percent: percent, longestSide: longestSide ?? 0, quality: quality.rawValue,
                budgetMilliseconds: milliseconds, removeLocation: metadata.removeLocation,
                keepOtherMetadata: metadata.keepOther, encoders: encoders.bitmask
            ) { data, width, height, transparent, error in
                if let data, error == nil {
                    finish(.success(DownscaledImage(data: data, width: width, height: height, transparent: transparent)))
                } else {
                    finish(.failure(.rejected(error ?? "the decoder sent no image")))
                }
            }
        }
    }

    public func shownSize(of image: Data) async throws(EngineFailure) -> PixelSize {
        try await call { helper, finish in
            helper.shownSize(image) { width, height, error in
                if error == nil, width > 0, height > 0 {
                    finish(.success(PixelSize(width: width, height: height)))
                } else {
                    finish(.failure(.rejected(error ?? "the decoder sent no size")))
                }
            }
        }
    }

    public func shrinkVideo(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset, metadata: MetadataPolicy
    ) async throws(EngineFailure) -> VideoOutcome {
        let request = VideoRequest(input: input, output: output, type: type, quality: quality, metadata: metadata)
        // Cancel stops the helper's encode too, at its next frame, as for a resize (#133).
        return try await videoCall(endsSearchWhenCancelled: request.id, limits: videoLimits) { helper, finish in
            helper.shrinkVideo(request) { reply, error in
                if let reply {
                    finish(.success(reply.outcome))
                } else if error == DecoderHelper.cancelled {
                    finish(.failure(.cancelled))
                } else {
                    finish(.failure(.rejected(error ?? "the decoder sent no video")))
                }
            }
        }
    }

    public func resizeVideo(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        size: PixelSize, crop: PixelRect?
    ) async throws(EngineFailure) -> VideoResult {
        let request = VideoRequest(
            input: input, output: output, type: type, quality: quality, metadata: metadata, size: size, crop: crop
        )
        // Cancel stops the helper's encode too, at its next frame, as for Convert to GIF.
        return try await videoCall(endsSearchWhenCancelled: request.id, limits: videoLimits) { helper, finish in
            helper.shrinkVideo(request) { reply, error in
                if case let .shrunk(result)? = reply?.outcome {
                    finish(.success(result))
                } else if error == DecoderHelper.cancelled {
                    finish(.failure(.cancelled))
                } else {
                    finish(.failure(.rejected(error ?? "the decoder sent no video")))
                }
            }
        }
    }

    public func convertVideoToGIF(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset
    ) async throws(EngineFailure) -> Int {
        let request = VideoConvertRequest(input: input, output: output, type: type, quality: quality)
        // The video hang guard, which the request carries for the helper's watchdog. Cancel stops
        // the helper's work too, at its next frame, not only the wait for it.
        let limits = Limits(timeout: request.timeout, watchdog: request.watchdog)
        return try await videoCall(endsSearchWhenCancelled: request.id, limits: limits) { helper, finish in
            helper.convertVideoToGIF(request) { size, error in
                if error == nil, size > 0 {
                    finish(.success(size))
                } else if error == DecoderHelper.cancelled {
                    finish(.failure(.cancelled))
                } else {
                    finish(.failure(.rejected(error ?? "the decoder sent no GIF")))
                }
            }
        }
    }

    public func convertVideoToWebM(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset, facts: VideoFacts
    ) async throws(EngineFailure) -> Int {
        let request = VideoConvertRequest(
            input: input, output: output, type: type, quality: quality, timeout: DecoderHelper.webmTimeout(for: facts)
        )
        // A hang guard that grows with the video, which the helper's watchdog follows. Cancel
        // stops the helper's work too, at its next frame, as for Convert to GIF.
        let limits = Limits(timeout: request.timeout, watchdog: request.watchdog)
        return try await videoCall(endsSearchWhenCancelled: request.id, limits: limits) { helper, finish in
            helper.convertVideoToWebM(request) { size, error in
                if error == nil, size > 0 {
                    finish(.success(size))
                } else if error == DecoderHelper.cancelled {
                    finish(.failure(.cancelled))
                } else {
                    finish(.failure(.rejected(error ?? "the decoder sent no WebM")))
                }
            }
        }
    }

    public func removeAudio(
        input: FileHandle, output: FileHandle, type: ImageType, metadata: MetadataPolicy
    ) async throws(EngineFailure) -> Int {
        let request = AudioRemovalRequest(input: input, output: output, type: type, metadata: metadata)
        // Cancel stops the helper's copy too, at its next sample, as for a video shrink (#133).
        return try await videoCall(endsSearchWhenCancelled: request.id, limits: videoLimits) { helper, finish in
            helper.removeAudio(request) { size, error in
                if error == nil, size > 0 {
                    finish(.success(size))
                } else if error == DecoderHelper.cancelled {
                    finish(.failure(.cancelled))
                } else {
                    finish(.failure(.rejected(error ?? "the decoder sent no video")))
                }
            }
        }
    }

    public func shrinkPDF(
        input: FileHandle, output: FileHandle, quality: QualityPreset, metadata: MetadataPolicy, shrinkSigned: Bool
    ) async throws(EngineFailure) -> PDFOutcome {
        let request = PDFRequest(
            input: input, output: output, quality: quality, metadata: metadata, shrinkSigned: shrinkSigned
        )
        return try await call(limits: pdfLimits) { helper, finish in
            helper.shrinkPDF(request) { reply, error in
                if let reply {
                    finish(.success(reply.outcome))
                } else {
                    finish(.failure(.rejected(error ?? "the decoder sent no PDF")))
                }
            }
        }
    }

    public func fitPDF(
        input: FileHandle, output: FileHandle, under maxBytes: Int, quality: QualityPreset, metadata: MetadataPolicy,
        shrinkSigned: Bool
    ) async throws(EngineFailure) -> PDFFitOutcome {
        let request = PDFRequest(
            input: input, output: output, quality: quality, metadata: metadata, shrinkSigned: shrinkSigned
        )
        // A hang guard that grows with the PDF and the ladder's steps, which the helper's watchdog
        // follows. Cancel stops the helper's ladder too, after its step, not only the wait for it.
        let limits = Limits(timeout: request.fitTimeout, watchdog: request.fitWatchdog)
        return try await call(endsSearchWhenCancelled: request.id, limits: limits) { helper, finish in
            helper.fitPDF(request, maxBytes: maxBytes) { reply, error in
                if let reply {
                    finish(.success(reply.outcome))
                } else if error == DecoderHelper.cancelled {
                    finish(.failure(.cancelled))
                } else {
                    finish(.failure(.rejected(error ?? "the decoder sent no PDF")))
                }
            }
        }
    }

    #if DEBUG
    /// Makes the helper crash. Throws the `.helperFailed` that the crash causes.
    public func crashHelperForTesting() async throws(EngineFailure) {
        try await call { helper, finish in
            helper.crashForTesting { finish(.success(())) }
        }
    }

    /// Sends a request that blocks the helper for `seconds`.
    public func stallHelperForTesting(seconds: Double) async throws(EngineFailure) {
        try await call { helper, finish in
            helper.stallForTesting(seconds: seconds) { finish(.success(())) }
        }
    }

    /// The helper's process ID.
    public func helperProcessIDForTesting() async throws(EngineFailure) -> Int32 {
        try await call { helper, finish in
            helper.processIDForTesting { finish(.success($0)) }
        }
    }

    /// How many `stallHelperForTesting` requests the helper process is blocked in, on any
    /// connection.
    public func helperStallsInProgressForTesting() async throws(EngineFailure) -> Int {
        try await call { helper, finish in
            helper.stallsInProgressForTesting { finish(.success($0)) }
        }
    }

    /// How many requests wait for a helper whose request timed out or was cancelled, before
    /// they are sent.
    public var requestsWaitingForAStuckHelperForTesting: Int {
        lock.withLock { waiting }
    }

    /// How many oxipng compressions of `optimize` searches run in the helper process, on any
    /// connection, including those of cancelled searches.
    public func helperCompressionsRunningForTesting() async throws(EngineFailure) -> Int {
        try await call { helper, finish in
            helper.compressionsRunningForTesting { finish(.success($0)) }
        }
    }
    #endif

    private typealias Finish<T> = @Sendable (Result<T, EngineFailure>) -> Void

    /// `call` for a video job: the Mac does not idle-sleep until it ends (#132), however it ends.
    private func videoCall<T: Sendable>(
        endsSearchWhenCancelled search: UUID? = nil, limits: Limits,
        _ send: (DecoderXPC, @escaping Finish<T>) -> Void
    ) async throws(EngineFailure) -> T {
        try await keepAwake.run { () async throws(EngineFailure) -> T in
            try await call(endsSearchWhenCancelled: search, limits: limits, send)
        }
    }

    /// Sends one request and waits for its reply, a connection error, the timeout or the
    /// cancellation of the calling task, whichever comes first.
    /// - Parameters:
    ///   - endsSearchWhenCancelled: the ID of the `optimize`, `fitUnder`, `convert` or `fitPDF`
    ///     request sent, or of a video job's; on cancellation, also ask the helper to end it, so
    ///     it answers at once rather than when its work ends (#28, #42, #207, #136).
    ///   - limits: the request's timeout and the helper's watchdog for it; `limits` unless given.
    private func call<T: Sendable>(
        endsSearchWhenCancelled search: UUID? = nil, limits: Limits? = nil,
        _ send: (DecoderXPC, @escaping Finish<T>) -> Void
    ) async throws(EngineFailure) -> T {
        let limits = limits ?? self.limits
        let connection = try await connection()
        let id = ObjectIdentifier(connection)
        let start = ContinuousClock.now
        let once = Once<Result<T, EngineFailure>>()
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                once.attach(continuation)
                // Counted as answered before the caller resumes, so the idle countdown that the
                // answer starts is already running when the caller sends its next request (#75).
                let finish: Finish<T> = { [weak self] result in
                    self?.answered(id)
                    once.resume(result)
                }
                let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                    finish(.failure(.helperFailed(error.localizedDescription)))
                }
                guard let helper = proxy as? DecoderXPC else {
                    finish(.failure(.helperFailed("the decoder interface is wrong")))
                    return
                }
                // Retired before the caller resumes, so its next request cannot reach the busy
                // helper first (#30).
                DispatchQueue.global().asyncAfter(deadline: .now() + limits.timeout.timeInterval) { [weak self] in
                    once.resume(.failure(.timedOut)) { self?.retire(id, requestStart: start, watchdog: limits.watchdog) }
                }
                send(helper, finish)
            }
        } onCancel: { [weak self] in
            once.resume(.failure(.cancelled)) {
                self?.retire(id, requestStart: start, watchdog: limits.watchdog)
                if let search { self?.cancelSearch(search) }
            }
        }
        return try result.get()
    }

    /// The connection for one more request: call `answered` when its reply or error arrives.
    ///
    /// After a timeout or a cancellation, first waits until the stuck helper is idle or exits
    /// (or should have), so the request neither queues behind its work nor dies with it. Checks
    /// again after every wait, under the lock, because another request can get stuck meanwhile.
    /// Throws `.cancelled` at once when the task is cancelled.
    private func connection() async throws(EngineFailure) -> NSXPCConnection {
        enum Next {
            case ready(NSXPCConnection)
            case wait(Stuck)
        }
        while true {
            if Task.isCancelled { throw .cancelled }
            let next: Next = lock.withLock {
                if let stuck {
                    waiting += 1
                    return .wait(stuck)
                }
                if let current {
                    unanswered[ObjectIdentifier(current), default: 0] += 1
                    return .ready(current)
                }
                let connection = openConnection()
                current = connection
                unanswered[ObjectIdentifier(connection)] = 1
                return .ready(connection)
            }
            switch next {
            case let .ready(connection):
                return connection
            case let .wait(stuck):
                await stuck.idle.wait(until: stuck.watchdogDeadline)
                lock.withLock {
                    waiting -= 1
                    // For a request cancelled while it waited, so the helper still goes idle.
                    startTheIdleCountdownIfIdle()
                }
                if Task.isCancelled { throw .cancelled }
                let cleared = lock.withLock {
                    guard self.stuck?.idle === stuck.idle else { return false }
                    self.stuck = nil
                    return true
                }
                if cleared { stuck.connection.invalidate() }
            }
        }
    }

    /// A new connection, which launches the helper if it is not running. Call under `lock`.
    private func openConnection() -> NSXPCConnection {
        let connection = makeConnection()
        connection.remoteObjectInterface = NSXPCInterface(with: DecoderXPC.self)
        // A crashed helper interrupts the connection; open a new one for the next request.
        let id = ObjectIdentifier(connection)
        connection.interruptionHandler = { [weak self] in self?.drop(id) }
        connection.invalidationHandler = { [weak self] in self?.drop(id) }
        connection.resume()
        helperMayRun = true
        return connection
    }

    /// The request on this connection timed out or was cancelled, so its helper may still be
    /// working on it. The helper's watchdog makes it exit; until then the next request waits
    /// rather than queue behind that work and fail when the watchdog ends it.
    /// When the helper answers every request on the connection first, the next request goes
    /// ahead, as it no longer queues behind them. A cancelled `optimize` is answered before its
    /// last step ends; the helper keeps that step from delaying what comes next (#42).
    private func retire(_ id: ObjectIdentifier, requestStart: ContinuousClock.Instant, watchdog: Duration) {
        let replaced: Stuck? = lock.withLock {
            guard let current, ObjectIdentifier(current) == id, unanswered[id] != nil else { return nil }
            self.current = nil
            defer {
                stuck = Stuck(connection: current, idle: Signal(), watchdogDeadline: requestStart + watchdog + .seconds(1))
            }
            return stuck
        }
        // No connection opens while one is stuck, so there is none to replace; never leak one.
        replaced?.connection.invalidate()
    }

    /// Asks the helper to end the `optimize` search with this ID, which it answers at once. The
    /// retired connection stays the safety net: the next request still waits until the helper
    /// has answered every request on it, or the watchdog's time is up. Sent on a connection of
    /// its own, because the helper answers one connection's requests in order, so on the busy one
    /// it would wait for the search (#28). It can reach the helper before the search does; the
    /// helper then ends the search when it arrives (#42).
    private func cancelSearch(_ id: UUID) {
        // NSXPCConnection is thread-safe; it is only invalidated from the reply handlers.
        nonisolated(unsafe) let connection = makeConnection()
        connection.remoteObjectInterface = NSXPCInterface(with: DecoderXPC.self)
        connection.resume()
        let proxy = connection.remoteObjectProxyWithErrorHandler { _ in connection.invalidate() }
        guard let helper = proxy as? DecoderXPC else { return connection.invalidate() }
        helper.cancelOptimize(id: id) { connection.invalidate() }
    }

    /// The helper answered a request on this connection, or the connection failed.
    private func answered(_ id: ObjectIdentifier) {
        let freed: Stuck? = lock.withLock {
            assert(unanswered[id] != nil, "a request was answered twice")
            unanswered[id, default: 1] -= 1
            guard unanswered[id] == 0 else { return nil }
            unanswered[id] = nil
            // The stuck helper has answered every request on its connection: the next request
            // goes ahead, on a new connection, as a cancelled search's last step may still hold
            // this one (#42).
            var freed: Stuck?
            if let stuck, ObjectIdentifier(stuck.connection) == id {
                self.stuck = nil
                freed = stuck
            }
            startTheIdleCountdownIfIdle()
            return freed
        }
        freed?.idle.fire()
        freed?.connection.invalidate()
    }

    /// Whether a helper may run and no request is in flight or waiting. Call under `lock`.
    private var isIdle: Bool {
        unanswered.isEmpty && waiting == 0 && stuck == nil && helperMayRun
    }

    /// Starts `idleTimeout` again when the engine is idle (#75). Call under `lock`.
    private func startTheIdleCountdownIfIdle() {
        guard isIdle else { return }
        idleCountdown?.cancel()
        idleCountdown = Task { [weak self, idleClock, idleTimeout] in
            guard (try? await idleClock.sleep(for: idleTimeout)) != nil else { return }
            self?.askTheIdleHelperToExit()
        }
    }

    /// No request for `idleTimeout`: asks the helper to exit, and holds the next request until
    /// it has, or until `idleExitWait` shows that it did not (#75).
    private func askTheIdleHelperToExit() {
        let idle: Stuck? = lock.withLock {
            // A countdown replaced by a later one is cancelled under the lock, so only the
            // latest gets past this check.
            guard !Task.isCancelled, isIdle else { return nil }
            // With no connection, as after a timeout, a new one reaches the running helper.
            let connection = current ?? openConnection()
            current = nil
            stuck = Stuck(connection: connection, idle: Signal(), watchdogDeadline: nil)
            return stuck
        }
        guard let idle else { return }
        let helper = idle.connection.remoteObjectProxyWithErrorHandler { _ in } as? DecoderXPC
        helper?.exitIfIdle()
        Task { [weak self, idleClock] in
            try? await idleClock.sleep(for: Self.idleExitWait)
            self?.useTheHelperThatStayed(idle)
        }
    }

    /// The helper asked to exit is still there: a request reached it first. The engine uses
    /// it again, and the countdown starts again.
    private func useTheHelperThatStayed(_ idle: Stuck) {
        let stayed = lock.withLock {
            guard stuck?.idle === idle.idle else { return false }
            stuck = nil
            current = idle.connection
            startTheIdleCountdownIfIdle()
            return true
        }
        if stayed { idle.idle.fire() }
    }

    /// Stops using the connection with this identity: its helper exited or it failed.
    private func drop(_ id: ObjectIdentifier) {
        let (dropped, idle): (NSXPCConnection?, Signal?) = lock.withLock {
            if let stuck, ObjectIdentifier(stuck.connection) == id {
                self.stuck = nil
                helperMayRun = false
                return (stuck.connection, stuck.idle)
            }
            guard let current, ObjectIdentifier(current) == id else { return (nil, nil) }
            self.current = nil
            helperMayRun = false
            return (current, nil)
        }
        idle?.fire()
        dropped?.invalidate()
    }
}

/// A connection that requests must not use yet: its helper may still be busy with a request
/// that timed out or was cancelled, or it was asked to exit when idle (#75).
private struct Stuck: @unchecked Sendable {
    let connection: NSXPCConnection
    /// Fires when the helper exits, has answered every request on the connection, or (asked to
    /// exit) stayed past `XPCEngine.idleExitWait`.
    let idle: Signal
    /// For a busy helper, when its watchdog should have ended it: requests wait no longer.
    /// Nil for a helper asked to exit, whose wait the idle clock times.
    let watchdogDeadline: ContinuousClock.Instant?
}

/// Resumes a continuation once with the first result it gets; later results are ignored.
/// A result that arrives before the continuation is attached is kept until then.
private final class Once<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    private var result: T?
    private var done = false

    func attach(_ continuation: CheckedContinuation<T, Never>) {
        let early: T? = lock.withLock {
            if let result { return result }
            self.continuation = continuation
            return nil
        }
        if let early { continuation.resume(returning: early) }
    }

    /// Delivers `value` unless a result was already delivered. When it does, runs `first`
    /// before the waiting task can resume; `first` must not use this `Once`.
    func resume(_ value: T, first: () -> Void = {}) {
        let continuation: CheckedContinuation<T, Never>? = lock.withLock {
            guard !done else { return nil }
            done = true
            first()
            defer { self.continuation = nil }
            if self.continuation == nil { result = value }
            return self.continuation
        }
        continuation?.resume(returning: value)
    }
}

/// Fires once; waiters wake when it fires, at their deadline, or when their task is cancelled.
private final class Signal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var nextWaiter = 0
    private var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
    /// Waiters cancelled before they started waiting.
    private var cancelled: Set<Int> = []

    func fire() {
        let woken = lock.withLock {
            fired = true
            defer { waiters = [:] }
            return waiters.values
        }
        woken.forEach { $0.resume() }
    }

    /// Waits until the signal fires, or `deadline` passes when there is one.
    func wait(until deadline: ContinuousClock.Instant?) async {
        let remaining = deadline.map { $0 - .now }
        if let remaining, remaining <= .zero { return }
        let waiter = lock.withLock {
            defer { nextWaiter += 1 }
            return nextWaiter
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let waiting = lock.withLock {
                    if fired || cancelled.remove(waiter) != nil { return false }
                    waiters[waiter] = continuation
                    return true
                }
                guard waiting else { return continuation.resume() }
                guard let remaining else { return }
                DispatchQueue.global().asyncAfter(deadline: .now() + remaining.timeInterval) { [weak self] in
                    self?.fire()
                }
            }
        } onCancel: {
            let continuation = lock.withLock {
                guard let continuation = waiters.removeValue(forKey: waiter) else {
                    cancelled.insert(waiter)
                    return CheckedContinuation<Void, Never>?.none
                }
                return continuation
            }
            continuation?.resume()
        }
    }
}

private extension Duration {
    var timeInterval: TimeInterval {
        let (seconds, attoseconds) = components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }
}
