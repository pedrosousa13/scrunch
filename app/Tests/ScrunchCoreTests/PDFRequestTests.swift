import Foundation
import ScrunchDecoderProtocol
import Testing

/// What a PDF request to the helper carries (#134): the input and output as file handles, the
/// preset and the metadata policy. The PDF's bytes never cross XPC.
@Suite struct PDFRequestTests {
    /// What the request encodes for XPC: two file handles and plain values, no data.
    @Test func aRequestEncodesFileHandlesAndNoBytes() throws {
        try withTwoFiles { input, output in
            let request = PDFRequest(input: input, output: output, quality: .balanced, metadata: MetadataPolicy())
            let coder = RecordingCoder()

            request.encode(with: coder)

            #expect(coder.objects.filter { $0 is FileHandle }.count == 2)
            #expect(!coder.objects.contains { $0 is Data || $0 is NSData })
            #expect(coder.objects.allSatisfy { $0 is FileHandle || $0 is String || $0 is NSString || $0 is NSUUID })
        }
    }

    /// Over XPC the helper gets handles to the same two files, the preset and the policy; what it
    /// writes through the output handle lands in the output file.
    @Test func theHelperGetsHandlesToTheSameFiles() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (inputURL, outputURL) = (folder.appending(path: "in.pdf"), folder.appending(path: "out.pdf"))
        try Data("%PDF-1.7".utf8).write(to: inputURL)
        try Data().write(to: outputURL)
        let input = try FileHandle(forReadingFrom: inputURL)
        let output = try FileHandle(forUpdating: outputURL)
        let request = PDFRequest(
            input: input, output: output, quality: .smallest, metadata: MetadataPolicy(removeLocation: false, keepOther: true),
            shrinkSigned: true
        )
        let receiver = PDFRequestReceiver()

        let received = try await receiver.send(request)

        #expect(received.inputInode == inode(of: input))
        #expect(received.outputInode == inode(of: output))
        #expect(received.quality == .smallest)
        #expect(received.metadata == MetadataPolicy(removeLocation: false, keepOther: true))
        #expect(received.shrinkSigned == true)
        #expect(try Data(contentsOf: outputURL) == Data("written by the helper".utf8))
    }

    /// A signed PDF's outcome (#135) comes back from the helper as itself, not as another reason
    /// to leave it as it is, and a request asks to shrink one only when told to.
    @Test func aSignedOutcomeCrossesXPCAndShrinkingSignedPDFsIsOffByDefault() throws {
        for outcome in [PDFOutcome.signed, .unchanged(.hasAttachment), .shrunk(size: 12)] {
            let data = try NSKeyedArchiver.archivedData(withRootObject: PDFReply(outcome), requiringSecureCoding: true)
            let reply = try #require(try NSKeyedUnarchiver.unarchivedObject(ofClass: PDFReply.self, from: data))
            #expect(reply.outcome == outcome)
        }
        try withTwoFiles { input, output in
            #expect(!PDFRequest(input: input, output: output, quality: .balanced, metadata: MetadataPolicy()).shrinkSigned)
        }
    }

    /// A Fit under's outcome (#136) comes back from the helper as itself, and each request has
    /// an ID of its own, for a cancel to name it.
    @Test func aFitOutcomeCrossesXPCAndEachRequestHasItsOwnID() throws {
        for outcome in [PDFFitOutcome.fitted(size: 12, downscaled: true), .fitted(size: 0, downscaled: false), .underLimit, .doesNotFit] {
            let data = try NSKeyedArchiver.archivedData(withRootObject: PDFFitReply(outcome), requiringSecureCoding: true)
            let reply = try #require(try NSKeyedUnarchiver.unarchivedObject(ofClass: PDFFitReply.self, from: data))
            #expect(reply.outcome == outcome)
        }
        try withTwoFiles { input, output in
            let first = PDFRequest(input: input, output: output, quality: .balanced, metadata: MetadataPolicy())
            let second = PDFRequest(input: input, output: output, quality: .balanced, metadata: MetadataPolicy())
            #expect(first.id != second.id)
        }
    }

    private func withTwoFiles(_ body: (FileHandle, FileHandle) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (a, b) = (folder.appending(path: "a"), folder.appending(path: "b"))
        try Data().write(to: a)
        try Data().write(to: b)
        try body(FileHandle(forReadingFrom: a), FileHandle(forUpdating: b))
    }
}

/// Records every object a coder is asked to encode.
private final class RecordingCoder: NSCoder {
    var objects: [Any] = []

    override var allowsKeyedCoding: Bool { true }
    override func encode(_ object: Any?, forKey key: String) {
        if let object { objects.append(object) }
    }
    override func encode(_ value: Bool, forKey key: String) {}
    override func encode(_ value: Int, forKey key: String) {}
    override func encode(_ value: Double, forKey key: String) {}
}

private func inode(of handle: FileHandle) -> UInt64 {
    var info = stat()
    fstat(handle.fileDescriptor, &info)
    return info.st_ino
}

/// What the receiving side saw.
private struct Received: Sendable {
    let inputInode: UInt64
    let outputInode: UInt64
    let quality: QualityPreset?
    let metadata: MetadataPolicy?
    let shrinkSigned: Bool
}

@objc private protocol PDFRequestEcho {
    func receive(_ request: PDFRequest, reply: @escaping @Sendable (UInt64, UInt64, String, Bool, Bool, Bool) -> Void)
}

/// Serves `PDFRequestEcho` on an in-process anonymous listener: it reads what the request
/// carries on the far side of XPC, as the helper does, and writes through the output handle.
private final class PDFRequestReceiver: NSObject, NSXPCListenerDelegate, PDFRequestEcho, @unchecked Sendable {
    private let listener = NSXPCListener.anonymous()

    override init() {
        super.init()
        listener.delegate = self
        listener.resume()
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: PDFRequestEcho.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func receive(_ request: PDFRequest, reply: @escaping @Sendable (UInt64, UInt64, String, Bool, Bool, Bool) -> Void) {
        try? request.output.write(contentsOf: Data("written by the helper".utf8))
        reply(
            inode(of: request.input), inode(of: request.output), request.quality.rawValue, request.metadata.removeLocation,
            request.metadata.keepOther, request.shrinkSigned
        )
    }

    func send(_ request: PDFRequest) async throws -> Received {
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        connection.remoteObjectInterface = NSXPCInterface(with: PDFRequestEcho.self)
        connection.resume()
        defer { connection.invalidate() }
        return try await withCheckedThrowingContinuation { continuation in
            let proxy = connection.remoteObjectProxyWithErrorHandler { continuation.resume(throwing: $0) }
            (proxy as? PDFRequestEcho)?.receive(request) { input, output, quality, removeLocation, keepOther, shrinkSigned in
                continuation.resume(returning: Received(
                    inputInode: input, outputInode: output, quality: QualityPreset(rawValue: quality),
                    metadata: MetadataPolicy(removeLocation: removeLocation, keepOther: keepOther),
                    shrinkSigned: shrinkSigned
                ))
            }
        }
    }
}
