import AppIntents
import Foundation
import ImageIO
@testable import ScrunchCore
import Testing

/// The Shortcuts actions (#142): each action's `perform()`, with fixture files, through the
/// drop's shrink, as Shortcuts runs it in the app. Serialized: an action's runner, set on one
/// action, is shared by every action (`AppDependencyManager.shared`).
@Suite(.serialized) struct ShortcutsActionsTests {
    private struct Setup {
        let folder: URL
        let history: HistoryStore
        let runner: ShortcutsRunner

        init(_ folder: URL, options: DroppedFileShrinker.Options = Setup.options) {
            self.folder = folder
            let backups = BackupStore(directory: folder.appending(path: "Store/Backups"))
            history = HistoryStore(
                directory: folder.appending(path: "Store/History"),
                limits: HistoryLimits(retention: .sevenDays, maximumSize: 500_000_000), backups: backups,
                copies: ShrunkCopyStore(directory: folder.appending(path: "Store/Copies"))
            )
            let shrinker = DroppedFileShrinker(engine: LocalEngine(), backups: backups, history: history)
            runner = ShortcutsRunner(shrinker: shrinker) { options }
        }

        /// Settings as a drop would have them, with an output folder the actions ignore.
        static let options = DroppedFileShrinker.Options(
            quality: .balanced, metadata: MetadataPolicy(), shrinkHDR: true, pureRustPNG: false, ownPNGQuantizer: false,
            pureRustJPEG: false, keepFileAttributes: false, destination: .folder(bookmark: Data([1, 2, 3]))
        )

        /// `data` as a file in the test folder, as Shortcuts hands it to an action.
        func file(_ name: String, _ data: Data) throws -> IntentFile {
            let url = folder.appending(path: name)
            try data.write(to: url)
            return IntentFile(fileURL: url, filename: name)
        }

        func entries() async -> [HistoryEntry] {
            await history.finishWrites()
            return await history.pruneAndList()
        }
    }

    @Test func shrinkFilesReturnsASmallerFile() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            var intent = ShrinkFilesIntent()
            intent.runner = setup.runner
            intent.files = [try setup.file("Photo.png", Fixture.compressible)]

            let files = try #require(try await intent.perform().value)

            #expect(files.count == 1)
            #expect(files.first?.filename == "Photo.png")
            let data = try #require(files.first?.data)
            #expect(data.count < Fixture.compressible.count)
            #expect(data.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        }
    }

    /// The run shows in History, as a drop's does, at the preset the action ran with; with no
    /// backup, as nothing was written over.
    @Test func shrinkFilesAtTheGivenPresetShowsInHistory() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            var intent = ShrinkFilesIntent()
            intent.runner = setup.runner
            intent.files = [try setup.file("Photo.jpg", Fixture.photoJPEG)]
            intent.preset = .smallest

            let files = try #require(try await intent.perform().value)

            let entries = await setup.entries()
            #expect(entries.count == 1)
            #expect(entries.first?.preset == .smallest)
            #expect(entries.first?.originalSize == Fixture.photoJPEG.count)
            #expect(entries.first?.optimizedSize == files.first?.data.count)
            #expect(entries.first?.restoresFile == false)
        }
    }

    /// Every format comes back in that format, under its extension.
    @Test(arguments: [
        (ShortcutsFormat.webp, "Photo.jpg", ImageType.webp, "Photo.webp"), (.avif, "Photo.jpg", .avif, "Photo.avif"),
        (.jpeg, "Photo.png", .jpeg, "Photo.jpg"), (.png, "Photo.jpg", .png, "Photo.png"),
    ])
    func convertFilesReturnsTheFileInTheChosenFormat(format: ShortcutsFormat, input: String, type: ImageType, name: String)
        async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            var intent = ConvertFilesIntent()
            intent.runner = setup.runner
            let data = input.hasSuffix(".jpg") ? Fixture.photoJPEG : Fixture.compressible
            intent.files = [try setup.file(input, data)]
            intent.format = format

            let files = try #require(try await intent.perform().value)

            #expect(files.count == 1)
            #expect(files.first?.filename == name)
            #expect(files.first.map { ImageType(signatureOf: $0.data) } == type)
            #expect(files.first?.type?.identifier == type.rawValue)
        }
    }

    /// A converted file comes back even when it is larger than the original: the user picked the
    /// format.
    @Test func convertFilesReturnsALargerFileInTheChosenFormat() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            var intent = ConvertFilesIntent()
            intent.runner = setup.runner
            intent.files = [try setup.file("Dot.png", Fixture.minimal)]
            intent.format = .avif

            let files = try #require(try await intent.perform().value)

            let data = try #require(files.first?.data)
            #expect(ImageType(signatureOf: data) == .avif)
            #expect(data.count > Fixture.minimal.count)
        }
    }

    /// The longest side comes out as asked, in pixels or as a share of the original's, the
    /// aspect ratio kept, in the original's format.
    @Test(arguments: [
        ("Square.png", 32, ShortcutsResizeUnit.pixels, 32, 32), ("Square.png", 25, .percent, 16, 16),
        ("Photo.jpg", 128, .pixels, 128, 96), ("Photo.jpg", 50, .percent, 128, 96),
    ])
    func resizeImagesReturnsTheImageAtTheSizeAsked(name: String, size: Int, unit: ShortcutsResizeUnit, width: Int, height: Int)
        async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            var intent = ResizeImagesIntent()
            intent.runner = setup.runner
            let original = name.hasSuffix(".png") ? Fixture.compressible : Fixture.photoJPEG
            intent.files = [try setup.file(name, original)]
            intent.size = size
            intent.unit = unit

            let files = try #require(try await intent.perform().value)

            #expect(files.first?.filename == name)
            let data = try #require(files.first?.data)
            #expect(ImageType(signatureOf: data) == ImageType(signatureOf: original))
            let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            #expect(properties?[kCGImagePropertyPixelWidth] as? Int == width)
            #expect(properties?[kCGImagePropertyPixelHeight] as? Int == height)
        }
    }
}
