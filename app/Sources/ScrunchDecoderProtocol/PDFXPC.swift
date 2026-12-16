import Foundation

/// What the app asks the helper to do with a PDF file (#134): the file to read and the file to
/// write, as file handles, never their bytes. The app opens both, so the helper needs no file
/// access of its own and no new entitlement; XPC passes the handles as file descriptors. The
/// output is open for reading too: the helper reads back what Ghostscript wrote, to blank the
/// metadata the policy removes.
@objc(SCPDFRequest)
public final class PDFRequest: NSObject, NSSecureCoding, Sendable {
    /// The PDF, open for reading.
    public let input: FileHandle
    /// An empty file, open for reading and writing: the helper writes the shrunk PDF here, or
    /// leaves it empty.
    public let output: FileHandle
    public let quality: QualityPreset
    public let metadata: MetadataPolicy
    /// Shrink a digitally signed PDF anyway (#135), which makes its signature invalid: the
    /// capsule's Shrink anyway. Otherwise a signed PDF stays as it is.
    public let shrinkSigned: Bool

    public init(
        input: FileHandle, output: FileHandle, quality: QualityPreset, metadata: MetadataPolicy, shrinkSigned: Bool = false
    ) {
        self.input = input
        self.output = output
        self.quality = quality
        self.metadata = metadata
        self.shrinkSigned = shrinkSigned
    }

    public static var supportsSecureCoding: Bool { true }

    public func encode(with coder: NSCoder) {
        coder.encode(input, forKey: "input")
        coder.encode(output, forKey: "output")
        coder.encode(quality.rawValue, forKey: "quality")
        coder.encode(metadata.removeLocation, forKey: "removeLocation")
        coder.encode(metadata.keepOther, forKey: "keepOther")
        coder.encode(shrinkSigned, forKey: "shrinkSigned")
    }

    public init?(coder: NSCoder) {
        guard let input = coder.decodeObject(of: FileHandle.self, forKey: "input"),
              let output = coder.decodeObject(of: FileHandle.self, forKey: "output"),
              let quality = (coder.decodeObject(of: NSString.self, forKey: "quality") as String?).flatMap(QualityPreset.init)
        else { return nil }
        self.input = input
        self.output = output
        self.quality = quality
        metadata = MetadataPolicy(
            removeLocation: coder.decodeBool(forKey: "removeLocation"), keepOther: coder.decodeBool(forKey: "keepOther")
        )
        shrinkSigned = coder.decodeBool(forKey: "shrinkSigned")
    }
}

/// What shrinking a PDF gave (#134).
public enum PDFOutcome: Equatable, Sendable {
    /// A smaller PDF of `size` bytes was written to the output.
    case shrunk(size: Int)
    /// Nothing was written; the PDF stays as it is.
    case unchanged(UnchangedReason)
    /// The PDF is digitally signed (#135): nothing was written, and it stays as it is, as a
    /// shrink would make the signature invalid.
    case signed
}

/// A `PDFOutcome` over XPC.
@objc(SCPDFReply)
public final class PDFReply: NSObject, NSSecureCoding, Sendable {
    public let outcome: PDFOutcome

    public init(_ outcome: PDFOutcome) {
        self.outcome = outcome
    }

    public static var supportsSecureCoding: Bool { true }

    public func encode(with coder: NSCoder) {
        switch outcome {
        case let .unchanged(reason): coder.encode(reason.rawValue, forKey: "unchanged")
        case let .shrunk(size): coder.encode(size, forKey: "size")
        case .signed: coder.encode(true, forKey: "signed")
        }
    }

    public init?(coder: NSCoder) {
        if let reason = coder.decodeObject(of: NSString.self, forKey: "unchanged") {
            guard let reason = UnchangedReason(rawValue: reason as String) else { return nil }
            outcome = .unchanged(reason)
            return
        }
        if coder.decodeBool(forKey: "signed") {
            outcome = .signed
            return
        }
        outcome = .shrunk(size: coder.decodeInteger(forKey: "size"))
    }
}
