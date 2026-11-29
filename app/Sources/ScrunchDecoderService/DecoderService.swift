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
public final class DecoderService: NSObject, DecoderXPC, Sendable {
    private let watchdog: Duration
    private let onOverrun: @Sendable () -> Void
    /// The `optimize` searches running now, for `cancelOptimize` to end (#28).
    private let searches = Mutex<[ObjectIdentifier: Cancellation]>([:])

    /// - Parameter onOverrun: called when a request runs past `watchdog`; exits the helper.
    public init(
        watchdog: Duration = DecoderHelper.watchdogTimeout,
        onOverrun: @escaping @Sendable () -> Void = { _exit(EXIT_FAILURE) }
    ) {
        self.watchdog = watchdog
        self.onOverrun = onOverrun
    }

    /// Sets up a connection accepted by the helper's listener to serve `exported`.
    public static func configure(_ connection: NSXPCConnection, exporting exported: NSObject = DecoderService()) {
        connection.exportedInterface = NSXPCInterface(with: DecoderXPC.self)
        connection.exportedObject = exported
        connection.resume()
    }

    public func optimize(
        _ image: Data, quality: String, budgetMilliseconds: Int, reply: @escaping @Sendable (Data?, String?, String?) -> Void
    ) {
        watched {
            guard let preset = QualityPreset(rawValue: quality) else {
                reply(nil, nil, "unknown quality preset \(quality)")
                return
            }
            do {
                // Never more than the watchdog allows for.
                let most = Int(DecoderHelper.optimizerBudget / .milliseconds(1))
                let budget = UInt64(min(max(budgetMilliseconds, 0), most))
                let options = OptimizeOptions(quality: preset.engineQuality, timeBudgetMs: budget)
                let cancellation = Cancellation()
                let id = ObjectIdentifier(cancellation)
                searches.withLock { $0[id] = cancellation }
                defer { _ = searches.withLock { $0.removeValue(forKey: id) } }
                Self.reply(try optimizeCancellable(input: image, options: options, cancellation: cancellation), reply)
            } catch {
                reply(nil, nil, Self.message(error))
            }
        }
    }

    public func cancelOptimize(reply: @escaping @Sendable () -> Void) {
        searches.withLock { $0.values.forEach { $0.cancel() } }
        reply()
    }

    public func optimizeFast(_ image: Data, reply: @escaping @Sendable (Data?, String?, String?) -> Void) {
        watched {
            do {
                Self.reply(try ScrunchEngine.optimizeFast(input: image), reply)
            } catch {
                reply(nil, nil, Self.message(error))
            }
        }
    }

    /// Replies with the smaller image, or with why the image stays as it is.
    private static func reply(_ result: OptimizeResult, _ reply: @Sendable (Data?, String?, String?) -> Void) {
        if result.report.changed {
            reply(result.bytes, nil, nil)
        } else {
            let reason = ScrunchDecoderProtocol.UnchangedReason(result.report.unchangedReason)
            reply(nil, reason.rawValue, nil)
        }
    }

    public func convert(_ image: Data, format: String, quality: String, reply: @escaping @Sendable (Data?, String?) -> Void) {
        watched {
            guard let preset = QualityPreset(rawValue: quality) else {
                reply(nil, "unknown quality preset \(quality)")
                return
            }
            let target: ImageFormat
            switch ImageType(rawValue: format) {
            case .png: target = .png
            case .jpeg: target = .jpeg
            case nil:
                reply(nil, "unknown image format \(format)")
                return
            }
            do {
                let budget = UInt64(DecoderHelper.optimizerBudget / .milliseconds(1))
                let options = OptimizeOptions(quality: preset.engineQuality, timeBudgetMs: budget)
                reply(try ScrunchEngine.convert(input: image, format: target, options: options), nil)
            } catch {
                reply(nil, Self.message(error))
            }
        }
    }

    public func isOpaque(_ image: Data, reply: @escaping @Sendable (Bool, String?) -> Void) {
        watched {
            do {
                reply(try ScrunchEngine.isOpaque(input: image), nil)
            } catch {
                reply(false, Self.message(error))
            }
        }
    }

    public func decode(_ image: Data, reply: @escaping @Sendable (Data?, Int, Int, String?) -> Void) {
        watched {
            do {
                let decoded = try ScrunchEngine.decode(input: image)
                reply(decoded.rgba, Int(decoded.width), Int(decoded.height), nil)
            } catch {
                reply(nil, 0, 0, Self.message(error))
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
    #endif

    /// Runs `work` on the calling thread, calling `onOverrun` if it is still running after
    /// `watchdog`.
    private func watched(_ work: () -> Void) {
        let overrun = DispatchWorkItem(block: onOverrun)
        let deadline = DispatchTime.now() + .nanoseconds(Int(watchdog / .nanoseconds(1)))
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: deadline, execute: overrun)
        work()
        overrun.cancel()
    }

    private static func message(_ error: any Error) -> String {
        switch error {
        case let EngineError.InvalidPng(reason): return "not a valid PNG: \(reason)"
        case let EngineError.InvalidJpeg(reason): return "not a valid JPEG: \(reason)"
        case EngineError.UnsupportedFormat: return "not an image format Scrunch decodes"
        case let EngineError.ImageTooLarge(width, height): return "image is \(width)×\(height), too large"
        case let EngineError.CannotConvert(reason): return "cannot convert: \(reason)"
        default: return "engine error: \(error.localizedDescription)"
        }
    }
}

extension ScrunchDecoderProtocol.UnchangedReason {
    /// The engine's reason; nil (the image changed) maps to already optimal.
    public init(_ engine: ScrunchEngine.UnchangedReason?) {
        switch engine {
        case .outOfTime: self = .outOfTime
        case .encodeFailed: self = .encodeFailed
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
    private let service = DecoderService()

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        DecoderService.configure(connection, exporting: service)
        return true
    }
}
