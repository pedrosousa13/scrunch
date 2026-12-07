import AppKit
import Foundation
import ScrunchCore
import Testing

/// A copied PNG or JPEG file, shrunk through the real decoder helper and a private pasteboard
/// (#65): the copy is smaller and decodes, and the original file does not change.
@Suite(.serialized) struct CopiedFileIntegrationTests {
    static let resources = Bundle(for: BundleToken.self).resourceURL!
    final class BundleToken {}

    /// The bytes, modification date and extended attributes of a file.
    struct FileState: Equatable {
        let bytes: Data
        let modified: Date?
        let attributes: [String: Data]

        init(_ url: URL) throws {
            bytes = try Data(contentsOf: url)
            modified = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            var attributes: [String: Data] = [:]
            try url.withUnsafeFileSystemRepresentation { path in
                let path = try #require(path)
                var names = [CChar](repeating: 0, count: 4096)
                let length = listxattr(path, &names, names.count, XATTR_NOFOLLOW)
                try #require(length >= 0)
                for name in names[..<length].split(separator: 0).map({ String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self) }) {
                    var value = [UInt8](repeating: 0, count: 4096)
                    let size = getxattr(path, name, &value, value.count, 0, XATTR_NOFOLLOW)
                    try #require(size >= 0)
                    attributes[name] = Data(value[..<size])
                }
            }
            self.attributes = attributes
        }
    }

    @Test(arguments: [("compressible.png", ImageType.png), ("photo.jpg", .jpeg)])
    func aCopiedFileIsShrunkIntoACopyThatDecodes(_ name: String, _ type: ImageType) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "scrunch-it-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: name)
        try Data(contentsOf: Self.resources.appending(components: "Fixtures", name)).write(to: file)
        let tagged = file.withUnsafeFileSystemRepresentation { path in
            setxattr(path!, "me.pedrosousa.scrunch.test", "kept", 4, 0, 0)
        }
        try #require(tagged == 0)
        let before = try FileState(file)

        let nsPasteboard = NSPasteboard(name: .init("scrunch-test-\(UUID().uuidString)"))
        defer { nsPasteboard.releaseGlobally() }
        nsPasteboard.clearContents()
        nsPasteboard.writeObjects([file as NSURL])
        let pasteboard = SystemPasteboard(name: nsPasteboard.name)
        let copies = ShrunkCopyStore(directory: folder.appending(path: "Copies", directoryHint: .isDirectory))
        let engine = XPCEngine()

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, metadata: MetadataPolicy(), copies: copies, shrinkHDR: true, pureRustPNG: false, ownPNGQuantizer: false, pureRustJPEG: false)
            .runAutomatic(sourceApp: "com.apple.finder", rules: ClipboardRules(), quality: .balanced)

        guard case let .replaced(beforeSize, afterSize, _, _, _) = outcome else {
            Issue.record("expected a shrunk copy, got \(outcome)")
            return
        }
        let copy = try #require(await pasteboard.fileURLs().urls.first)
        let shrunk = try Data(contentsOf: copy)
        #expect(copy.lastPathComponent == name)
        #expect(copy.path(percentEncoded: false).hasPrefix(copies.directory.path(percentEncoded: false)))
        #expect(beforeSize == before.bytes.count && afterSize == shrunk.count)
        #expect(shrunk.count < before.bytes.count)
        #expect(nsPasteboard.pasteboardItems?.first?.data(forType: .init(type.rawValue)) == shrunk)
        let decoded = try await engine.decode(shrunk)
        let original = try await engine.decode(before.bytes)
        #expect(decoded.width == original.width && decoded.height == original.height)
        #expect(try FileState(file) == before)
    }

    /// Several copied files (#73): two images and a PDF. Both images become shrunk copies in
    /// their places, the PDF's item stays as it was, and no original changes.
    @Test func severalCopiedFilesAreShrunkInTheirOrderAndOtherFilesStay() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "scrunch-it-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let png = folder.appending(path: "compressible.png")
        let pdf = folder.appending(path: "report.pdf")
        let jpeg = folder.appending(path: "photo.jpg")
        try Data(contentsOf: Self.resources.appending(components: "Fixtures", "compressible.png")).write(to: png)
        try Data("%PDF-1.4\n%%EOF\n".utf8).write(to: pdf)
        try Data(contentsOf: Self.resources.appending(components: "Fixtures", "photo.jpg")).write(to: jpeg)
        let before = try [png, pdf, jpeg].map(FileState.init)

        let nsPasteboard = NSPasteboard(name: .init("scrunch-test-\(UUID().uuidString)"))
        defer { nsPasteboard.releaseGlobally() }
        nsPasteboard.clearContents()
        nsPasteboard.writeObjects([png as NSURL, pdf as NSURL, jpeg as NSURL])
        let pdfItem = try #require(nsPasteboard.pasteboardItems?[1])
        let pdfTypes = pdfItem.types
        let pdfData = pdfTypes.map { pdfItem.data(forType: $0) }
        let pasteboard = SystemPasteboard(name: nsPasteboard.name)
        let copies = ShrunkCopyStore(directory: folder.appending(path: "Copies", directoryHint: .isDirectory))
        let engine = XPCEngine()

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, metadata: MetadataPolicy(), copies: copies, shrinkHDR: true, pureRustPNG: false, ownPNGQuantizer: false, pureRustJPEG: false)
            .runAutomatic(sourceApp: "com.apple.finder", rules: ClipboardRules(), quality: .balanced)

        guard case .filesReplaced(shrunk: 2, files: 3, _, _) = outcome else {
            Issue.record("expected two shrunk copies, got \(outcome)")
            return
        }
        let urls = await pasteboard.fileURLs().urls
        try #require(urls.count == 3)
        #expect(urls[0].lastPathComponent == "compressible.png" && urls[0] != png)
        #expect(urls[1] == pdf)
        #expect(urls[2].lastPathComponent == "photo.jpg" && urls[2] != jpeg)
        let items = try #require(nsPasteboard.pasteboardItems)
        #expect(items[0].data(forType: .png) == (try Data(contentsOf: urls[0])))
        #expect(items[2].data(forType: .init(ImageType.jpeg.rawValue)) == (try Data(contentsOf: urls[2])))
        #expect(items[1].types == pdfTypes)
        #expect(pdfTypes.map { items[1].data(forType: $0) } == pdfData)
        for (index, original) in [0: before[0], 2: before[2]] {
            let shrunk = try Data(contentsOf: urls[index])
            #expect(shrunk.count < original.bytes.count)
            let decoded = try await engine.decode(shrunk)
            let source = try await engine.decode(original.bytes)
            #expect(decoded.width == source.width && decoded.height == source.height)
        }
        #expect(try [png, pdf, jpeg].map(FileState.init) == before)
    }
}
