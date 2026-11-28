import Foundation
import ScrunchEngine

public enum ClipboardOutcome: Equatable, Sendable {
    case replaced(before: Int, after: Int)
    case notSmaller(size: Int)
    case noPNG
    /// The clipboard changed while the engine was running; the new contents are kept.
    case clipboardChanged
    /// The engine rejected the PNG data; the pasteboard is untouched.
    case failed(reason: String)
}

/// Optimizes the PNG on a pasteboard in place. The pasteboard is read and written on the
/// main actor; the engine runs off it, so a large image never blocks the UI.
@MainActor
public struct ClipboardOptimizer {
    private let pasteboard: Pasteboard

    public init(pasteboard: Pasteboard) {
        self.pasteboard = pasteboard
    }

    public func run() async -> ClipboardOutcome {
        let changeCount = pasteboard.changeCount
        guard let input = pasteboard.readPNG() else { return .noPNG }

        // The engine decodes untrusted clipboard bytes in-process for now. Issue #4 moves
        // decoding into the sandboxed XPC helper (ADR-0001).
        let result = await Task.detached(priority: .userInitiated) {
            Result { try optimize(input: input, options: OptimizeOptions(level: 2)) }
        }.value

        switch result {
        case let .failure(EngineError.InvalidPng(reason)):
            return .failed(reason: reason)
        case let .failure(error):
            return .failed(reason: error.localizedDescription)
        case let .success(optimized):
            guard optimized.report.changed else { return .notSmaller(size: input.count) }
            guard pasteboard.changeCount == changeCount else { return .clipboardChanged }
            pasteboard.writePNG(optimized.bytes)
            return .replaced(before: input.count, after: optimized.bytes.count)
        }
    }
}
