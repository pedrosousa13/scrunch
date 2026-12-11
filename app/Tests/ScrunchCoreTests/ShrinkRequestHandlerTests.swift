import Foundation
@testable import ScrunchCore
import ScrunchServiceProtocol
import Testing

/// The app's side of the local interface (#141): files that come as open handles go through the
/// drop's shrink, in place or into a new file the caller made, and show in History.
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
            handler = ShrinkRequestHandler(shrinker: shrinker) { options }
        }

        /// Settings as a drop would have them, with an output folder that a handle run ignores.
        static let options = DroppedFileShrinker.Options(
            quality: .balanced, metadata: MetadataPolicy(), shrinkHDR: true, pureRustPNG: false, ownPNGQuantizer: false,
            pureRustJPEG: false, keepFileAttributes: false, destination: .folder(bookmark: Data([1, 2, 3])),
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

    @Test func aFileGivenInPlaceIsWrittenOverSmallerAndShowsInHistory() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            let before = try #require(inode(of: file))

            let response = await setup.handler.handle(
                ShrinkRequest(preset: nil, files: [.init(input: 0, output: 0)]), handles: [try updating(file)]
            )

            let written = try Data(contentsOf: file)
            #expect(response == ShrinkResponse(files: [.shrunk(inputSize: Fixture.compressible.count, outputSize: written.count)]))
            #expect(written.count < Fixture.compressible.count)
            #expect(written.starts(with: [0x89, 0x50, 0x4E, 0x47]))
            #expect(inode(of: file) == before)
            let entries = await setup.entries()
            #expect(entries.count == 1)
            #expect(entries.first?.optimizedSize == written.count)
            // The app has no access to the file to put its original back.
            #expect(entries.first?.restoresFile == false)
        }
    }

    @Test func aFileWithAnOutputIsWrittenThereAndTheInputStaysAsItWas() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let input = try setup.file("Photo.png", Fixture.compressible)
            let output = try setup.file("Out.png", Data())

            let response = await setup.handler.handle(
                ShrinkRequest(preset: nil, files: [.init(input: 0, output: 1)]),
                handles: [try reading(input), try updating(output)]
            )

            let written = try Data(contentsOf: output)
            #expect(response == ShrinkResponse(files: [.shrunk(inputSize: Fixture.compressible.count, outputSize: written.count)]))
            #expect(written.count < Fixture.compressible.count)
            #expect(try Data(contentsOf: input) == Fixture.compressible)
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

            #expect(response == ShrinkResponse(files: [.unchanged("already optimal", inputSize: Fixture.minimal.count)]))
            #expect(try Data(contentsOf: output).isEmpty)
            #expect(await setup.entries().isEmpty)
        }
    }

    @Test func theRequestsPresetWinsOverSettings() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.jpg", Fixture.photoJPEG)

            _ = await setup.handler.handle(
                ShrinkRequest(preset: .smallest, files: [.init(input: 0, output: 0)]), handles: [try updating(file)]
            )

            #expect(await setup.entries().map(\.preset) == [.smallest])
        }
    }

    @Test func aFileScrunchDoesNotReadIsSkipped() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("notes.txt", Data("hello".utf8))

            let response = await setup.handler.handle(
                ShrinkRequest(preset: nil, files: [.init(input: 0, output: 0)]), handles: [try updating(file)]
            )

            #expect(response == ShrinkResponse(files: [.skipped("unsupported format", inputSize: 5)]))
            #expect(try Data(contentsOf: file) == Data("hello".utf8))
        }
    }

    /// The result is written whole before the file is cut to its length, so a write that stops
    /// short never leaves the file empty, and fails.
    @Test func aShortWriteFailsAndTheFileIsNotCut() async throws {
        try await withTemporaryFolder { folder in
            let file = try Setup(folder).file("Photo.png", Data("0123456789".utf8))
            let handle = try updating(file)
            let stopsShort: (Int32, UnsafeRawPointer?, Int, off_t) -> Int = { descriptor, bytes, count, offset in
                pwrite(descriptor, bytes, count - 1, offset)
            }

            #expect(throws: (any Error).self) {
                try DroppedFileShrinker.write(
                    Data("abcd".utf8), into: .init(input: handle, output: handle), pwrite: stopsShort
                )
            }
            #expect(try Data(contentsOf: file) == Data("abc3456789".utf8))
        }
    }

    @Test func aWholeWriteCutsTheFileToTheResult() async throws {
        try await withTemporaryFolder { folder in
            let file = try Setup(folder).file("Photo.png", Data("0123456789".utf8))
            let handle = try updating(file)

            try DroppedFileShrinker.write(Data("abcd".utf8), into: .init(input: handle, output: handle))

            #expect(try Data(contentsOf: file) == Data("abcd".utf8))
        }
    }

    @Test func eachFileGetsItsOwnResultInOrder() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let photo = try setup.file("Photo.png", Fixture.compressible)
            let notes = try setup.file("notes.txt", Data("hello".utf8))

            let response = await setup.handler.handle(
                ShrinkRequest(preset: nil, files: [.init(input: 0, output: 0), .init(input: 1, output: 1), .init(input: 2, output: 2)]),
                handles: [try updating(notes), try updating(photo)]
            )

            #expect(response.files.map(\.status) == [.skipped, .shrunk, .failed])
            #expect(response.files.last?.reason == "no file handle for this file")
        }
    }
}
