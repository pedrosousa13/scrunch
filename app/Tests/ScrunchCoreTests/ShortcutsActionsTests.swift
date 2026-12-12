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
            intent.files = [try setup.file("Photo.PNG", Fixture.compressible)]

            let files = try #require(try await intent.perform().value)

            #expect(files.count == 1)
            #expect(files.first?.filename == "Photo.PNG")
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

    /// A file Scrunch does not take comes back as it was, and the result lists it as skipped,
    /// with the reason.
    @Test func anUnsupportedFileComesBackUnchangedAndIsListedAsSkipped() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            var intent = ShrinkFilesIntent()
            intent.runner = setup.runner
            let notes = Data("Not an image".utf8)
            intent.files = [try setup.file("Photo.png", Fixture.compressible), try setup.file("Notes.txt", notes)]

            let result = try await intent.perform()

            let files = try #require(result.value)
            #expect(files.map(\.filename) == ["Photo.png", "Notes.txt"])
            #expect(files.last?.data == notes)
            #expect(Self.dialog(of: result).contains("Shrank 1 file. Skipped 1: Notes.txt (unsupported format)."))
        }
    }

    /// The actions take images only: a sound (#139) comes back as it was, not as an MP3 or M4A,
    /// and the result lists it as skipped, with the reason.
    @Test(arguments: ["Shrink", "Convert", "Resize"])
    func aSoundComesBackUnchangedAndIsListedAsSkipped(action: String) async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let files = [try setup.file("Song.wav", Fixture.songWAV), try setup.file("Song.aiff", Fixture.songAIFF)]
            let result = try await Self.perform(action, on: files, setup: setup)

            #expect(result.files.map(\.filename) == ["Song.wav", "Song.aiff"])
            #expect(result.files.map(\.data) == [Fixture.songWAV, Fixture.songAIFF])
            #expect(result.dialog.contains("Skipped 2: Song.wav (not an image), Song.aiff (not an image)."))
            #expect(await setup.entries().isEmpty)
        }
    }

    /// Convert Files returns only files in the chosen format: a GIF (#131) stays a GIF, as the
    /// capsule offers it no Convert, so it comes back as it was and is listed as skipped.
    @Test func convertFilesSkipsAGIF() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let files = [try setup.file("Moving.gif", Fixture.animatedGIF)]
            let result = try await Self.perform("Convert", on: files, setup: setup)

            #expect(result.files.map(\.filename) == ["Moving.gif"])
            #expect(result.files.first?.data == Fixture.animatedGIF)
            #expect(result.dialog.contains("Converted 0 files. Skipped 1: Moving.gif (cannot be converted to WebP)."))
        }
    }

    /// Resize Images returns only images it resized: one already at or under the size, at 100%,
    /// or that the engine does not resize (animated) comes back as it was, listed as skipped.
    @Test(arguments: [
        ("Photo.jpg", 256, ShortcutsResizeUnit.pixels, "already at or under that size"),
        ("Photo.jpg", 1000, .pixels, "already at or under that size"),
        ("Photo.jpg", 100, .percent, "already at or under that size"),
        ("Moving.gif", 50, .percent, "cannot be resized"),
    ])
    func resizeImagesSkipsAnImageItDoesNotResize(name: String, size: Int, unit: ShortcutsResizeUnit, reason: String)
        async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let original = name.hasSuffix(".gif") ? Fixture.animatedGIF : Fixture.photoJPEG
            var intent = ResizeImagesIntent()
            (intent.runner, intent.files, intent.size, intent.unit) = (setup.runner, [try setup.file(name, original)], size, unit)

            let result = try await intent.perform()

            #expect(result.value?.first?.data == original)
            #expect(Self.dialog(of: result).contains("Resized 0 files. Skipped 1: \(name) (\(reason))."))
            #expect(await setup.entries().isEmpty)
        }
    }

    /// Shrink Files never returns a larger file, even when its options convert: only Convert
    /// Files keeps a larger file, for the format the user picked.
    @Test func shrinkingNeverReturnsALargerFile() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Dot.png", Fixture.minimal)

            let run = await setup.runner.run([file], done: "Shrank") { $0.outputFormat = .avif }

            #expect(run.files.first?.data == Fixture.minimal)
            #expect(run.summary.hasPrefix("Shrank 0 files. Skipped 1: Dot.png"))
        }
    }

    /// Runs `action` on `files` (Convert: to WebP; Resize: to 50%), and returns its files and
    /// dialog.
    private static func perform(
        _ action: String, on files: [IntentFile], setup: Setup
    ) async throws -> (files: [IntentFile], dialog: String) {
        switch action {
        case "Shrink":
            var intent = ShrinkFilesIntent()
            (intent.runner, intent.files) = (setup.runner, files)
            let result = try await intent.perform()
            return (result.value ?? [], dialog(of: result))
        case "Convert":
            var intent = ConvertFilesIntent()
            (intent.runner, intent.files, intent.format) = (setup.runner, files, .webp)
            let result = try await intent.perform()
            return (result.value ?? [], dialog(of: result))
        default:
            var intent = ResizeImagesIntent()
            (intent.runner, intent.files, intent.size, intent.unit) = (setup.runner, files, 50, .percent)
            let result = try await intent.perform()
            return (result.value ?? [], dialog(of: result))
        }
    }

    /// The text Shortcuts shows for `result`: IntentDialog has no public accessor, but its
    /// description holds the text.
    private static func dialog(of result: some ProvidesDialog) -> String { String(describing: result) }

    /// No action writes over the files it gets: their bytes are the same after it.
    @Test(arguments: ["Shrink", "Convert", "Resize"])
    func theOriginalFilesAreNotChanged(action: String) async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let files = [try setup.file("Photo.png", Fixture.compressible), try setup.file("Photo.jpg", Fixture.photoJPEG)]
            let result: [IntentFile]?
            switch action {
            case "Shrink":
                var intent = ShrinkFilesIntent()
                (intent.runner, intent.files) = (setup.runner, files)
                result = try await intent.perform().value
            case "Convert":
                var intent = ConvertFilesIntent()
                (intent.runner, intent.files, intent.format) = (setup.runner, files, .webp)
                result = try await intent.perform().value
            default:
                var intent = ResizeImagesIntent()
                (intent.runner, intent.files, intent.size, intent.unit) = (setup.runner, files, 50, .percent)
                result = try await intent.perform().value
            }

            #expect(result?.count == 2)
            #expect(try Data(contentsOf: folder.appending(path: "Photo.png")) == Fixture.compressible)
            #expect(try Data(contentsOf: folder.appending(path: "Photo.jpg")) == Fixture.photoJPEG)
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).sorted() == [
                "Photo.jpg", "Photo.png", "Store",
            ])
        }
    }

    /// Shortcuts' presets are Scrunch's: a preset added to Scrunch shows in Shortcuts too.
    @Test func thePresetsMirrorScrunchsPresets() {
        #expect(ShortcutsPreset.allCases.map(\.preset) == QualityPreset.allCases)
    }

    /// Convert Files offers every output format but "Same as original".
    @Test func theFormatsMirrorTheOutputFormats() {
        #expect(ShortcutsFormat.allCases.map(\.outputFormat) == OutputFormat.allCases.filter { $0 != .sameAsOriginal })
    }
}
