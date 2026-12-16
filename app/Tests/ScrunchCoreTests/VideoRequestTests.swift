import Foundation
import ScrunchDecoderProtocol
import Testing

/// What a video request to the helper carries (#125): the input and output as file handles,
/// the preset and the metadata policy. The video's bytes never cross XPC.
@Suite struct VideoRequestTests {
    /// What the request encodes for XPC: two file handles and plain values, no data.
    @Test func aRequestEncodesFileHandlesAndNoBytes() throws {
        try withTwoFiles { input, output in
            let request = VideoRequest(
                input: input, output: output, type: .mov, quality: .balanced, metadata: MetadataPolicy()
            )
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
        let (inputURL, outputURL) = (folder.appending(path: "in.mov"), folder.appending(path: "out.mov"))
        try Data("movie".utf8).write(to: inputURL)
        try Data().write(to: outputURL)
        let input = try FileHandle(forReadingFrom: inputURL)
        let output = try FileHandle(forWritingTo: outputURL)
        let request = VideoRequest(
            input: input, output: output, type: .mov, quality: .smallest,
            metadata: MetadataPolicy(removeLocation: false, keepOther: true)
        )
        let receiver = VideoRequestReceiver()

        let received = try await receiver.send(request)

        #expect(received.inputInode == inode(of: input))
        #expect(received.outputInode == inode(of: output))
        #expect(received.type == .mov)
        #expect(received.quality == .smallest)
        #expect(received.metadata == MetadataPolicy(removeLocation: false, keepOther: true))
        #expect(try Data(contentsOf: outputURL) == Data("written by the helper".utf8))
    }

    private func withTwoFiles(_ body: (FileHandle, FileHandle) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (a, b) = (folder.appending(path: "a"), folder.appending(path: "b"))
        try Data().write(to: a)
        try Data().write(to: b)
        try body(FileHandle(forReadingFrom: a), FileHandle(forWritingTo: b))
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
    let type: ImageType?
    let quality: QualityPreset?
    let metadata: MetadataPolicy?
}

@objc private protocol VideoRequestEcho {
    func receive(_ request: VideoRequest, reply: @escaping @Sendable (UInt64, UInt64, String, String, Bool, Bool) -> Void)
}

/// Serves `VideoRequestEcho` on an in-process anonymous listener: it reads what the request
/// carries on the far side of XPC, as the helper does, and writes through the output handle.
private final class VideoRequestReceiver: NSObject, NSXPCListenerDelegate, VideoRequestEcho, @unchecked Sendable {
    private let listener = NSXPCListener.anonymous()

    override init() {
        super.init()
        listener.delegate = self
        listener.resume()
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: VideoRequestEcho.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func receive(_ request: VideoRequest, reply: @escaping @Sendable (UInt64, UInt64, String, String, Bool, Bool) -> Void) {
        try? request.output.write(contentsOf: Data("written by the helper".utf8))
        reply(
            inode(of: request.input), inode(of: request.output), request.type.rawValue, request.quality.rawValue,
            request.metadata.removeLocation, request.metadata.keepOther
        )
    }

    func send(_ request: VideoRequest) async throws -> Received {
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        connection.remoteObjectInterface = NSXPCInterface(with: VideoRequestEcho.self)
        connection.resume()
        defer { connection.invalidate() }
        return try await withCheckedThrowingContinuation { continuation in
            let proxy = connection.remoteObjectProxyWithErrorHandler { continuation.resume(throwing: $0) }
            (proxy as? VideoRequestEcho)?.receive(request) { input, output, type, quality, removeLocation, keepOther in
                continuation.resume(returning: Received(
                    inputInode: input, outputInode: output, type: ImageType(rawValue: type),
                    quality: QualityPreset(rawValue: quality),
                    metadata: MetadataPolicy(removeLocation: removeLocation, keepOther: keepOther)
                ))
            }
        }
    }
}
