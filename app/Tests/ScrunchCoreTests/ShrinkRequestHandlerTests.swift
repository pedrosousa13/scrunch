import Foundation
@testable import ScrunchCore
import ScrunchServiceProtocol
import Testing

/// The app's side of the local interface (#141): files that come as open handles go through the
/// drop's shrink, into a new file the caller made for the result, and show in History.
@Suite struct ShrinkRequestHandlerTests {
    private struct Setup {
        let folder: URL
        let history: HistoryStore
        let handler: ShrinkRequestHandler

        init(_ folder: URL, options: DroppedFileShrinker.Options = Setup.options) {
            self.folder = folder
            let backups = BackupStore(directory: folder.appending(path: "Store/Backups"))
            history = HistoryStore(
                directory: folder.appending(path: "Store/History"),
                limits: HistoryLimits(retention: .sevenDays, maximumSize: 500_000_000), backups: backups,
                copies: ShrunkCopyStore(directory: folder.appending(path: "Store/Copies"))
            )
            let shrinker = DroppedFileShrinker(engine: LocalEngine(), backups: backups, history: history)
            handler = ShrinkRequestHandler(shrinker: shrinker, allowsAgents: { false }) { options }
        }

        /// Settings as a drop would have them, with an output folder that a handle run ignores.
        static let options = DroppedFileShrinker.Options(
            quality: .balanced, metadata: MetadataPolicy(), encoders: EncoderSwitches(), keepFileAttributes: false, destination: .folder(bookmark: Data([1, 2, 3])),
            outputFormat: .sameAsOriginal
        )

        func file(_ name: String, _ data: Data) throws -> URL {
            let file = folder.appending(path: name)
            try data.write(to: file)
            return file
        }

        func entries() async -> [HistoryEntry] {
            await history.finishWrites()
            return await history.pruneAndList()
        }
    }

    private func reading(_ file: URL) throws -> FileHandle { try FileHandle(forReadingFrom: file) }
    private func updating(_ file: URL) throws -> FileHandle { try FileHandle(forUpdating: file) }

    @Test func aShrunkFileIsWrittenIntoItsOutputAndShowsInHistory() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let input = try setup.file("Photo.png", Fixture.compressible)
            let output = try setup.file("Out.png", Data())

            let response = await setup.handler.handle(
                ShrinkRequest(preset: nil, files: [.init(input: 0, output: 1)]),
                handles: [try reading(input), try updating(output)]
            )

            let written = try Data(contentsOf: output)
            #expect(response == ShrinkResponse(
                files: [.shrunk(inputSize: Fixture.compressible.count, outputSize: written.count)], keepsFileDatesAndTags: false
            ))
            #expect(written.count < Fixture.compressible.count)
            #expect(written.starts(with: [0x89, 0x50, 0x4E, 0x47]))
            #expect(try Data(contentsOf: input) == Fixture.compressible)
            let entries = await setup.entries()
            #expect(entries.count == 1)
            #expect(entries.first?.optimizedSize == written.count)
            // The app has no access to the file to put its original back.
            #expect(entries.first?.restoresFile == false)
        }
    }

    /// The app never writes into the file it reads: the caller makes a new file for the result,
    /// so a run that fails partway cannot damage the original.
    @Test func aFileWithTheSameHandleForInputAndOutputIsRefused() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)

            let response = await setup.handler.handle(
                ShrinkRequest(preset: nil, files: [.init(input: 0, output: 0)]), handles: [try updating(file)]
            )

            #expect(response.files == [.failed("the output is the input; give a new file for the result")])
            #expect(try Data(contentsOf: file) == Fixture.compressible)
            #expect(await setup.entries().isEmpty)
        }
    }

    @Test func aFileThatDoesNotShrinkLeavesTheOutputEmpty() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let input = try setup.file("Tiny.png", Fixture.minimal)
            let output = try setup.file("Out.png", Data())

            let response = await setup.handler.handle(
                ShrinkRequest(preset: nil, files: [.init(input: 0, output: 1)]),
                handles: [try reading(input), try updating(output)]
            )

            #expect(response.files == [.unchanged("already optimal", inputSize: Fixture.minimal.count)])
            #expect(try Data(contentsOf: output).isEmpty)
            #expect(await setup.entries().isEmpty)
        }
    }

    /// A PDF left for its attachments (#134) tells the caller why, in lower case, and how to
    /// shrink it.
    @Test func aPDFLeftForItsAttachmentsSaysWhyInLowerCase() {
        #expect(UnchangedReason.hasAttachment.text == "has attachments; turn off Remove location to shrink")
    }

    @Test func theRequestsPresetWinsOverSettings() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.jpg", Fixture.photoJPEG)
            let output = try setup.file("Out.jpg", Data())

            _ = await setup.handler.handle(
                ShrinkRequest(preset: .smallest, files: [.init(input: 0, output: 1)]),
                handles: [try reading(file), try updating(output)]
            )

            #expect(await setup.entries().map(\.preset) == [.smallest])
        }
    }

    @Test func aFileScrunchDoesNotReadIsSkipped() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("notes.txt", Data("hello".utf8))
            let output = try setup.file("Out.txt", Data())

            let response = await setup.handler.handle(
                ShrinkRequest(preset: nil, files: [.init(input: 0, output: 1)]),
                handles: [try reading(file), try updating(output)]
            )

            #expect(response.files == [.skipped("unsupported format", inputSize: 5)])
            #expect(try Data(contentsOf: output).isEmpty)
        }
    }

    /// A write that stops short fails, so the caller never takes a part of the result for it.
    @Test func aShortWriteFails() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let input = try reading(try setup.file("Photo.png", Data("0123456789".utf8)))
            let output = try updating(try setup.file("Out.png", Data()))
            let stopsShort: (Int32, UnsafeRawPointer?, Int, off_t) -> Int = { descriptor, bytes, count, offset in
                pwrite(descriptor, bytes, count - 1, offset)
            }

            #expect(throws: (any Error).self) {
                try DroppedFileShrinker.write(Data("abcd".utf8), into: .init(input: input, output: output), pwrite: stopsShort)
            }
        }
    }

    /// A command-line run (#256): the scrunch command made a backup of its own and sends its id
    /// and the file's path. History records them, and marks the entry as a command-line one:
    /// the app has no access to the file, so its Restore is the command's.
    @Test func aFileWithTheCommandsBackupShowsInHistoryAsACommandLineEntry() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let input = try setup.file("Photo.png", Fixture.compressible)
            let output = try setup.file("Out.png", Data())
            let backup = UUID()

            _ = await setup.handler.handle(
                ShrinkRequest(preset: nil, files: [.init(input: 0, output: 1, backup: backup, path: "/Users/me/Photo.png")]),
                handles: [try reading(input), try updating(output)]
            )

            let entry = try #require(await setup.entries().first)
            #expect(entry.commandLine == HistoryEntry.CommandLineBackup(id: backup, path: "/Users/me/Photo.png"))
            #expect(entry.backup == nil)
            #expect(entry.restoresFile)
        }
    }

    /// The preset's output format applies, as for a drop (#159): the result comes in that format,
    /// and the answer says which, for the command to name the file.
    @Test func aCommandLineRunTakesThePresetsOutputFormatAndSaysIt() async throws {
        try await withTemporaryFolder { folder in
            var options = Setup.options
            options.outputFormat = .webp
            let setup = Setup(folder, options: options)
            let input = try setup.file("Photo.png", Fixture.compressible)
            let output = try setup.file("Out.png", Data())

            let response = await setup.handler.handle(
                ShrinkRequest(preset: nil, files: [.init(input: 0, output: 1)], acceptsFormatChange: true),
                handles: [try reading(input), try updating(output)]
            )

            #expect(response.files.map(\.status) == [.shrunk])
            #expect(response.files.first?.format == "webp")
            #expect(try Data(contentsOf: output).starts(with: Array("RIFF".utf8)))
            #expect(await setup.entries().first?.optimizedType == .webp)
        }
    }

    /// A caller that does not name files from their format, as one written before #256, gets
    /// each file in its own format, whatever the preset's output format; and a file that keeps
    /// its format has none in the answer.
    @Test func aCallerThatDoesNotAcceptAFormatChangeGetsTheFilesOwnFormat() async throws {
        try await withTemporaryFolder { folder in
            var options = Setup.options
            options.outputFormat = .webp
            let setup = Setup(folder, options: options)
            let input = try setup.file("Photo.png", Fixture.compressible)
            let output = try setup.file("Out.png", Data())

            let response = await setup.handler.handle(
                ShrinkRequest(preset: nil, files: [.init(input: 0, output: 1)]), handles: [try reading(input), try updating(output)]
            )

            #expect(response.files.map(\.status) == [.shrunk])
            #expect(response.files.first?.format == nil)
            #expect(try Data(contentsOf: output).starts(with: [0x89, 0x50, 0x4E, 0x47]))
        }
    }

    /// The command copies the dates and tags itself: the answer says whether "Keep file dates
    /// and tags" is on.
    @Test func theAnswerSaysWhetherKeepFileDatesAndTagsIsOn() async throws {
        try await withTemporaryFolder { folder in
            var options = Setup.options
            options.keepFileAttributes = true
            let setup = Setup(folder, options: options)
            let input = try setup.file("Tiny.png", Fixture.minimal)
            let output = try setup.file("Out.png", Data())

            let response = await setup.handler.handle(
                ShrinkRequest(preset: nil, files: [.init(input: 0, output: 1)]), handles: [try reading(input), try updating(output)]
            )

            #expect(response.keepsFileDatesAndTags == true)
        }
    }

    @Test func eachFileGetsItsOwnResultInOrder() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let photo = try setup.file("Photo.png", Fixture.compressible)
            let notes = try setup.file("notes.txt", Data("hello".utf8))

            let response = await setup.handler.handle(
                ShrinkRequest(preset: nil, files: [.init(input: 0, output: 1), .init(input: 2, output: 3), .init(input: 4, output: 5)]),
                handles: [
                    try reading(notes), try updating(try setup.file("Out.txt", Data())),
                    try reading(photo), try updating(try setup.file("Out.png", Data())),
                ]
            )

            #expect(response.files.map(\.status) == [.skipped, .shrunk, .failed])
            #expect(response.files.last?.reason == "no file handle for this file")
        }
    }
}
