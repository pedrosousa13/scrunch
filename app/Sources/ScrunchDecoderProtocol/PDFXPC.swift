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
    /// Names a Fit under (#136) for `cancelOptimize`; a new one for each request.
    public let id: UUID

    public init(
        input: FileHandle, output: FileHandle, quality: QualityPreset, metadata: MetadataPolicy, shrinkSigned: Bool = false,
        id: UUID = UUID()
    ) {
        self.id = id
        self.input = input
        self.output = output
        self.quality = quality
        self.metadata = metadata
        self.shrinkSigned = shrinkSigned
    }

    /// How long the app waits for the reply to a Fit under (#136) of this request:
    /// `DecoderHelper.pdfFitTimeout(bytes:quality:)` for the input's size, which the app and the
    /// helper both read from the input's file descriptor.
    public var fitTimeout: Duration {
        var info = stat()
        let bytes = fstat(input.fileDescriptor, &info) == 0 ? Int(info.st_size) : 0
        return DecoderHelper.pdfFitTimeout(bytes: bytes, quality: quality)
    }

    /// How long the helper lets a Fit under run before it exits: a second past `fitTimeout`, so
    /// the app reports the timeout first.
    public var fitWatchdog: Duration { fitTimeout + .seconds(1) }

    public static var supportsSecureCoding: Bool { true }

    public func encode(with coder: NSCoder) {
        coder.encode(input, forKey: "input")
        coder.encode(output, forKey: "output")
        coder.encode(quality.rawValue, forKey: "quality")
        coder.encode(metadata.removeLocation, forKey: "removeLocation")
        coder.encode(metadata.keepOther, forKey: "keepOther")
        coder.encode(shrinkSigned, forKey: "shrinkSigned")
        coder.encode(id as NSUUID, forKey: "id")
    }

    public init?(coder: NSCoder) {
        guard let input = coder.decodeObject(of: FileHandle.self, forKey: "input"),
              let output = coder.decodeObject(of: FileHandle.self, forKey: "output"),
              let quality = (coder.decodeObject(of: NSString.self, forKey: "quality") as String?).flatMap(QualityPreset.init),
              let id = coder.decodeObject(of: NSUUID.self, forKey: "id")
        else { return nil }
        self.id = id as UUID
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

/// What Fit under gave for a PDF (#136).
public enum PDFFitOutcome: Equatable, Sendable {
    /// A PDF of `size` bytes, at most the limit, was written to the output; `downscaled` when it
    /// took a lower image resolution than the preset's.
    case fitted(size: Int, downscaled: Bool)
    /// Nothing was written: the PDF is already at or under the limit, and no step made it smaller.
    case underLimit
    /// Nothing was written: no step fits under the limit.
    case doesNotFit
}

/// A `PDFFitOutcome` over XPC.
@objc(SCPDFFitReply)
public final class PDFFitReply: NSObject, NSSecureCoding, Sendable {
    public let outcome: PDFFitOutcome

    public init(_ outcome: PDFFitOutcome) {
        self.outcome = outcome
    }

    public static var supportsSecureCoding: Bool { true }

    public func encode(with coder: NSCoder) {
        switch outcome {
        case let .fitted(size, downscaled):
            coder.encode(size, forKey: "size")
            coder.encode(downscaled, forKey: "downscaled")
        case .underLimit: coder.encode(true, forKey: "underLimit")
        case .doesNotFit: break
        }
    }

    public init?(coder: NSCoder) {
        if coder.containsValue(forKey: "size") {
            outcome = .fitted(size: coder.decodeInteger(forKey: "size"), downscaled: coder.decodeBool(forKey: "downscaled"))
        } else {
            outcome = coder.decodeBool(forKey: "underLimit") ? .underLimit : .doesNotFit
        }
    }
}
