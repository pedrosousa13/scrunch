import Foundation

/// Decoded pixels: 8-bit RGBA, unpremultiplied, rows top to bottom with no padding.
public struct DecodedImage: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let rgba: Data
}

public enum EngineFailure: Error, Equatable, Sendable {
    /// The engine rejected the input: malformed, unsupported or too large.
    case rejected(String)
    /// The helper did not reply within the per-request timeout.
    case timedOut
    /// The helper crashed or its connection failed.
    case helperFailed(String)
    /// The calling task was cancelled; the request was abandoned.
    case cancelled

    public var reason: String {
        switch self {
        case let .rejected(message): return message
        case .timedOut: return "the decoder took too long"
        case let .helperFailed(message): return "the decoder stopped: \(message)"
        case .cancelled: return "cancelled"
        }
    }
}

/// The image engine as the app sees it. The app's implementation is `XPCEngine`, so untrusted
/// bytes are only ever parsed in the sandboxed decoder helper, never in the app process.
public protocol Engine: Sendable {
    /// Optimizes a PNG losslessly. Returns nil when the result would not be smaller.
    func optimizePNG(_ png: Data, level: UInt8) async throws(EngineFailure) -> Data?
    /// Decodes the first frame of an image to RGBA8.
    func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage
}
