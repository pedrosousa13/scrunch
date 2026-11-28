import Foundation

public enum ClipboardOutcome: Equatable, Sendable {
    case replaced(before: Int, after: Int)
    case notSmaller(size: Int)
    case noPNG
    /// Automatic mode left the clipboard alone because of the clipboard policy.
    case skipped(SkipReason)
    /// The run was cancelled (automatic mode was paused); the pasteboard is untouched.
    case cancelled
    /// The clipboard changed while the engine was running; the new contents are kept.
    case clipboardChanged
    /// The engine rejected the PNG data, or the decoder helper failed; the pasteboard is untouched.
    case failed(reason: String)
}

/// Optimizes the PNG on a pasteboard in place. Neither the pasteboard work nor the engine runs
/// on the main actor, so a large image or a slow source app never blocks the UI.
public struct ClipboardOptimizer: Sendable {
    private let pasteboard: any Pasteboard
    private let engine: any Engine

    /// - Parameter engine: in the app, an `XPCEngine`, so clipboard bytes are parsed only in
    ///   the sandboxed decoder helper.
    public init(pasteboard: any Pasteboard, engine: any Engine) {
        self.pasteboard = pasteboard
        self.engine = engine
    }

    /// Automatic mode: optimizes only when `ClipboardPolicy` allows it.
    public func runAutomatic(sourceApp: String?, rules: ClipboardRules) async -> ClipboardOutcome {
        let (types, checked) = await pasteboard.itemTypes()
        switch ClipboardPolicy.decide(items: types, sourceApp: sourceApp, rules: rules) {
        case let .skip(reason): return .skipped(reason)
        case .optimize: return await run(ifChangeCountIs: checked)
        }
    }

    /// Optimizes the PNG on the pasteboard. When the calling task is cancelled, nothing is written.
    public func run() async -> ClipboardOutcome {
        await run(ifChangeCountIs: nil)
    }

    /// - Parameter expected: the change count the policy checked; a newer copy is left alone.
    private func run(ifChangeCountIs expected: Int?) async -> ClipboardOutcome {
        guard let (input, changeCount) = await pasteboard.readPNG() else { return .noPNG }
        if let expected, changeCount != expected { return .clipboardChanged }

        let result: Result<Data?, EngineFailure>
        do throws(EngineFailure) {
            result = .success(try await engine.optimizePNG(input, level: 2))
        } catch {
            result = .failure(error)
        }

        if Task.isCancelled { return .cancelled }
        switch result {
        case let .failure(failure):
            return .failed(reason: failure.reason)
        case .success(nil):
            return .notSmaller(size: input.count)
        case let .success(optimized?):
            guard await pasteboard.replacePNG(optimized, ifChangeCountIs: changeCount) else {
                return .clipboardChanged
            }
            return .replaced(before: input.count, after: optimized.count)
        }
    }
}
