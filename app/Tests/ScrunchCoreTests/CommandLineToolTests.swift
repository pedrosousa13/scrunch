import Foundation
import ScrunchCommandLine
import ScrunchServiceProtocol
import Synchronization
import Testing

/// The scrunch command around its connection to the app (#141): it opens the files, sends their
/// handles, prints JSON with each file's paths, and exits non-zero when a file fails or the app
/// cannot be reached.
@Suite struct CommandLineToolTests {
    /// Stands in for the app: answers with `answer`, or throws, and keeps what it got.
    private final class FakeConnection: ShrinkServiceConnection, @unchecked Sendable {
        private let answer: @Sendable (ShrinkRequest, [FileHandle]) throws -> ShrinkResponse
        let received = Mutex<(request: ShrinkRequest, handles: [FileHandle])?>(nil)

        init(_ answer: @escaping @Sendable (ShrinkRequest, [FileHandle]) throws -> ShrinkResponse) {
            self.answer = answer
        }

        func shrink(_ request: ShrinkRequest, handles: [FileHandle]) async throws -> ShrinkResponse {
            received.withLock { $0 = (request, handles) }
            return try answer(request, handles)
        }

        func settings() async throws -> SettingsResponse {
            SettingsResponse(error: "the scrunch command reads no settings")
        }

        func backupsInUse() async throws -> Set<UUID> {
            throw ShrinkServiceFailure(message: "these runs keep no backups")
        }
    }

    /// The app as it answers a file that shrinks: `shrunk` written into the output.
    private static func shrinking(to shrunk: Data, from size: Int) -> FakeConnection {
        FakeConnection { request, handles in try answer(request, handles, shrinkingTo: shrunk, from: size) }
    }

    /// The app's answer when each file shrinks to `shrunk`, written into its output.
    private static func answer(
        _ request: ShrinkRequest, _ handles: [FileHandle], shrinkingTo shrunk: Data, from size: Int
    ) throws -> ShrinkResponse {
        ShrinkResponse(files: try request.files.map { file in
            let output = handles[file.output]
            try output.truncate(atOffset: 0)
            try output.write(contentsOf: shrunk)
            return .shrunk(inputSize: size, outputSize: shrunk.count)
        })
    }

    /// The new files of this test's runs, as the command's signal handler sees them.
    private let newFiles = NewFiles()

    private func run(_ arguments: [String], in folder: URL, _ connection: FakeConnection) async -> CommandLineTool.Output {
        await CommandLineTool.run(arguments, currentDirectory: folder, connection: connection, newFiles: newFiles)
    }

    private func json(_ output: CommandLineTool.Output) throws -> ShrinkResponse {
        try JSONDecoder().decode(ShrinkResponse.self, from: Data(output.standardOutput.utf8))
    }

    private func file(_ name: String, in folder: URL, _ data: Data = Data("original".utf8)) throws -> URL {
        let file = folder.appending(path: name)
        try data.write(to: file)
        return file
    }

    @Test func whenTheAppCannotBeReachedItPrintsAJSONErrorAndFails() async throws {
        try await withTemporaryFolder { folder throws in
            _ = try file("a.png", in: folder)
            let connection = FakeConnection { _, _ in throw ShrinkServiceFailure(message: "Scrunch is not running") }

            let output = await run(["a.png"], in: folder, connection)

            #expect(try json(output) == ShrinkResponse(error: "Scrunch is not running"))
            #expect(output.status == 1)
        }
    }

    @Test func whenTheConnectionBreaksTheNewFilesInTheOutputFolderGo() async throws {
        try await withTemporaryFolder { folder throws in
            _ = try file("a.png", in: folder)
            let out = folder.appending(path: "out")
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
            let connection = FakeConnection { _, _ in throw ShrinkServiceFailure(message: "the connection to Scrunch broke") }

            let output = await run(["-o", "out", "a.png"], in: folder, connection)

            #expect(try json(output) == ShrinkResponse(error: "the connection to Scrunch broke"))
            #expect(output.status == 1)
            #expect(try FileManager.default.contentsOfDirectory(atPath: out.path(percentEncoded: false)).isEmpty)
        }
    }

    /// The names in `folder`, hidden ones too.
    private func names(in folder: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)))
    }

    /// The path of the file an open handle is on.
    private static func path(of handle: FileHandle) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(handle.fileDescriptor, F_GETPATH, &buffer) == 0 else { return nil }
        return String(cString: buffer)
    }

    /// In place, the app writes into a new hidden file beside the original, never into the
    /// original: the command then renames it over the original, at once.
    @Test func aFileShrunkInPlaceIsWrittenBesideItThenRenamedOverIt() async throws {
        try await withTemporaryFolder { folder throws in
            let input = try file("a.png", in: folder)
            // Where the output is while the app writes it; it has the original's name once renamed.
            let written = Mutex<String?>(nil)
            let connection = FakeConnection { request, handles in
                written.withLock { $0 = Self.path(of: handles[request.files[0].output]) }
                return try Self.answer(request, handles, shrinkingTo: Data("tiny".utf8), from: 8)
            }

            let output = await run(["--preset", "smallest", "--force", "a.png"], in: folder, connection)

            let request = try #require(connection.received.withLock { $0?.request })
            #expect(request == ShrinkRequest(preset: .smallest, files: [.init(input: 0, output: 1)]))
            let temporary = try #require(written.withLock { $0 })
            #expect(URL(filePath: temporary).deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
                == folder.standardizedFileURL.resolvingSymlinksInPath())
            #expect(URL(filePath: temporary).lastPathComponent.hasPrefix("."))
            let path = input.path(percentEncoded: false)
            #expect(try json(output) == ShrinkResponse(files: [
                ShrinkFileResult(status: .shrunk, input: path, output: path, inputSize: 8, outputSize: 4),
            ]))
            #expect(output.status == 0)
            #expect(try Data(contentsOf: input) == Data("tiny".utf8))
            #expect(try names(in: folder) == ["a.png"])
        }
    }

    /// The input goes to the app open for reading only: the app cannot change the original.
    @Test func inPlaceTheOriginalIsSentOpenForReadingOnly() async throws {
        try await withTemporaryFolder { folder throws in
            _ = try file("a.png", in: folder)
            let connection = Self.shrinking(to: Data("tiny".utf8), from: 8)

            _ = await run(["a.png"], in: folder, connection)

            let handles = try #require(connection.received.withLock { $0?.handles })
            #expect(fcntl(handles[0].fileDescriptor, F_GETFL) & O_ACCMODE == O_RDONLY)
        }
    }

    @Test func aFileShrunkInPlaceKeepsItsPermissionsAndExtendedAttributes() async throws {
        try await withTemporaryFolder { folder throws in
            let input = try file("a.png", in: folder)
            let path = input.path(percentEncoded: false)
            chmod(path, 0o640)
            let value = Array("kept".utf8)
            setxattr(path, "me.pedrosousa.scrunch.test", value, value.count, 0, 0)

            _ = await run(["a.png"], in: folder, Self.shrinking(to: Data("tiny".utf8), from: 8))

            var info = stat()
            stat(path, &info)
            #expect(info.st_mode & 0o777 == 0o640)
            var buffer = [UInt8](repeating: 0, count: 16)
            let count = getxattr(path, "me.pedrosousa.scrunch.test", &buffer, buffer.count, 0, 0)
            #expect(count == value.count)
        }
    }

    /// A link repointed while the app works (#267): the file it led to when opened is replaced,
    /// never the file it leads to after.
    @Test func aLinkRepointedDuringTheShrinkReplacesTheFileItFirstLedTo() async throws {
        try await withTemporaryFolder { folder throws in
            let first = try file("first.png", in: folder)
            let second = try file("second.png", in: folder)
            let link = folder.appending(path: "a.png")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: first)
            let connection = FakeConnection { request, handles in
                try FileManager.default.removeItem(at: link)
                try FileManager.default.createSymbolicLink(at: link, withDestinationURL: second)
                return try Self.answer(request, handles, shrinkingTo: Data("tiny".utf8), from: 8)
            }

            let output = await run(["a.png"], in: folder, connection)

            #expect(output.status == 0)
            #expect(try Data(contentsOf: first) == Data("tiny".utf8))
            #expect(try Data(contentsOf: second) == Data("original".utf8))
            #expect(try names(in: folder) == ["a.png", "first.png", "second.png"])
            #expect(ShrunkMark.isMarked(first))
            #expect(!ShrunkMark.isMarked(second))
        }
    }

    /// The file the link led to is gone when the app is done (#267): a failure, and no new file.
    @Test func aResolvedFileGoneDuringTheShrinkFailsAndTheNewFileGoes() async throws {
        try await withTemporaryFolder { folder throws in
            let first = try file("first.png", in: folder)
            let link = folder.appending(path: "a.png")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: first)
            let connection = FakeConnection { request, handles in
                try FileManager.default.removeItem(at: first)
                return try Self.answer(request, handles, shrinkingTo: Data("tiny".utf8), from: 8)
            }

            let output = await run(["a.png"], in: folder, connection)

            let files = try json(output).files
            #expect(files.map(\.status) == [.failed])
            #expect(files.first?.reason == "could not find the file: No such file or directory")
            #expect(output.status == 1)
            #expect(try names(in: folder) == ["a.png"])
        }
    }

    /// The app wrote part of the result, then the connection broke: the original is as it was.
    @Test func whenTheRunFailsInPlaceTheOriginalStaysAndTheNewFileGoes() async throws {
        try await withTemporaryFolder { folder throws in
            let input = try file("a.png", in: folder)
            let connection = FakeConnection { request, handles in
                try handles[request.files[0].output].write(contentsOf: Data("ti".utf8))
                throw ShrinkServiceFailure(message: "the connection to Scrunch broke")
            }

            let output = await run(["a.png"], in: folder, connection)

            #expect(try json(output) == ShrinkResponse(error: "the connection to Scrunch broke"))
            #expect(output.status == 1)
            #expect(try Data(contentsOf: input) == Data("original".utf8))
            #expect(try names(in: folder) == ["a.png"])
        }
    }

    /// Ctrl-C or kill while the app works: the signal handler removes the new files, in place and
    /// in the output folder, and the originals stay.
    @Test func anInterruptWhileTheAppWorksRemovesTheNewFiles() async throws {
        try await withTemporaryFolder { folder throws in
            let input = try file("a.png", in: folder)
            let out = folder.appending(path: "out")
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            let newFiles = newFiles
            let seen = Mutex<[Set<String>]>([])
            let connection = FakeConnection { _, _ in
                newFiles.removeAll()
                let names = try [folder, out].map { Set(try FileManager.default.contentsOfDirectory(atPath: $0.path(percentEncoded: false))) }
                seen.withLock { $0 += names }
                throw ShrinkServiceFailure(message: "interrupted")
            }

            _ = await run(["a.png"], in: folder, connection)
            _ = await run(["a.png", "--output", "out"], in: folder, connection)

            #expect(seen.withLock { $0 } == [["a.png", "out"], [], ["a.png", "out"], []])
            #expect(try Data(contentsOf: input) == Data("original".utf8))
        }
    }

    /// Once a run ends, its files are its results: a signal then removes nothing.
    @Test func anInterruptAfterTheRunLeavesItsResults() async throws {
        try await withTemporaryFolder { folder throws in
            let input = try file("a.png", in: folder)
            let out = folder.appending(path: "out")
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            let connection = Self.shrinking(to: Data("ti".utf8), from: 8)

            _ = await run(["a.png", "--output", "out"], in: folder, connection)
            _ = await run(["a.png"], in: folder, connection)
            newFiles.removeAll()

            #expect(try Data(contentsOf: input) == Data("ti".utf8))
            #expect(try names(in: out) == ["a.png"])
        }
    }

    @Test func aFileThatFailsInPlaceStaysAndItsNewFileGoes() async throws {
        try await withTemporaryFolder { folder throws in
            let input = try file("a.png", in: folder)
            let connection = FakeConnection { request, handles in
                try handles[request.files[0].output].write(contentsOf: Data("ti".utf8))
                return ShrinkResponse(files: [.failed("could not write the file")])
            }

            let output = await run(["a.png"], in: folder, connection)

            #expect(try json(output).files.map(\.status) == [.failed])
            #expect(try Data(contentsOf: input) == Data("original".utf8))
            #expect(try names(in: folder) == ["a.png"])
        }
    }

    @Test func aFileThatDoesNotShrinkInPlaceStaysAndItsNewFileGoes() async throws {
        try await withTemporaryFolder { folder throws in
            let input = try file("a.png", in: folder)
            let connection = FakeConnection { _, _ in ShrinkResponse(files: [.unchanged("already optimal", inputSize: 8)]) }

            let output = await run(["a.png"], in: folder, connection)

            #expect(try json(output).files.map(\.status) == [.unchanged])
            #expect(output.status == 0)
            #expect(try Data(contentsOf: input) == Data("original".utf8))
            #expect(try names(in: folder) == ["a.png"])
            #expect(!ShrunkMark.isMarked(input))
        }
    }

    /// The command checks the size itself: a result that is not smaller never replaces the
    /// original, whatever the answer says.
    @Test func aResultThatIsNotSmallerNeverReplacesTheOriginal() async throws {
        try await withTemporaryFolder { folder throws in
            let input = try file("a.png", in: folder)

            let output = await run(["a.png"], in: folder, Self.shrinking(to: Data("much larger".utf8), from: 8))

            #expect(try json(output).files.map(\.status) == [.unchanged])
            #expect(try Data(contentsOf: input) == Data("original".utf8))
            #expect(try names(in: folder) == ["a.png"])
        }
    }

    @Test func aFileShrunkIntoTheOutputFolderIsANewFileUnderItsName() async throws {
        try await withTemporaryFolder { folder throws in
            let input = try file("a.png", in: folder)
            let out = folder.appending(path: "out")
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
            let connection = Self.shrinking(to: Data("tiny".utf8), from: 8)

            let output = await run(["--output", out.path(percentEncoded: false), "a.png"], in: folder, connection)

            #expect(connection.received.withLock { $0?.request.files } == [.init(input: 0, output: 1)])
            let written = out.appending(path: "a.png")
            #expect(try json(output).files.first?.output == written.path(percentEncoded: false))
            #expect(try Data(contentsOf: written) == Data("tiny".utf8))
            #expect(try Data(contentsOf: input) == Data("original".utf8))
            #expect(output.status == 0)
        }
    }

    @Test func aNameTakenInTheOutputFolderGetsANumber() async throws {
        try await withTemporaryFolder { folder throws in
            _ = try file("a.png", in: folder)
            let out = folder.appending(path: "out")
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
            let taken = try file("a.png", in: out, Data("taken".utf8))

            let output = await run(["-o", "out", "a.png"], in: folder, Self.shrinking(to: Data("tiny".utf8), from: 8))

            #expect(try json(output).files.first?.output == out.appending(path: "a 2.png").path(percentEncoded: false))
            #expect(try Data(contentsOf: taken) == Data("taken".utf8))
        }
    }

    @Test func aFileThatDoesNotShrinkLeavesNoNewFileInTheOutputFolder() async throws {
        try await withTemporaryFolder { folder throws in
            _ = try file("a.png", in: folder)
            let out = folder.appending(path: "out")
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
            let connection = FakeConnection { _, _ in ShrinkResponse(files: [.unchanged("already optimal", inputSize: 8)]) }

            let output = await run(["-o", "out", "a.png"], in: folder, connection)

            #expect(try json(output).files.first?.output == nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: out.path(percentEncoded: false)).isEmpty)
            #expect(output.status == 0)
        }
    }

    @Test func aFileWrittenGetsTheShrunkMark() async throws {
        try await withTemporaryFolder { folder throws in
            let input = try file("a.png", in: folder)
            let out = folder.appending(path: "out")
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)

            _ = await run(["a.png"], in: folder, Self.shrinking(to: Data("tiny".utf8), from: 8))
            let second = try file("b.png", in: folder)
            _ = await run(["-o", "out", "b.png"], in: folder, Self.shrinking(to: Data("tiny".utf8), from: 8))

            #expect(ShrunkMark.isMarked(input))
            #expect(ShrunkMark.isMarked(out.appending(path: "b.png")))
            #expect(!ShrunkMark.isMarked(second))
        }
    }

    @Test func aFileScrunchAlreadyShrankIsSkippedWithoutAskingTheApp() async throws {
        try await withTemporaryFolder { folder throws in
            let input = try file("a.png", in: folder)
            ShrunkMark.mark(input)
            let connection = Self.shrinking(to: Data("tiny".utf8), from: 8)

            let output = await run(["a.png"], in: folder, connection)

            #expect(try json(output) == ShrinkResponse(files: [
                ShrinkFileResult(status: .skipped, input: input.path(percentEncoded: false), inputSize: 8, reason: "already shrunk"),
            ]))
            #expect(output.status == 0)
            #expect(connection.received.withLock { $0 == nil })
            #expect(try Data(contentsOf: input) == Data("original".utf8))
        }
    }

    @Test func forceShrinksAFileScrunchAlreadyShrank() async throws {
        try await withTemporaryFolder { folder throws in
            let input = try file("a.png", in: folder)
            ShrunkMark.mark(input)

            let output = await run(["--force", "a.png"], in: folder, Self.shrinking(to: Data("tiny".utf8), from: 8))

            #expect(try json(output).files.map(\.status) == [.shrunk])
            #expect(try Data(contentsOf: input) == Data("tiny".utf8))
        }
    }

    @Test func aFileThatFailsMakesTheRunFail() async throws {
        try await withTemporaryFolder { folder throws in
            _ = try file("a.png", in: folder)
            _ = try file("b.png", in: folder)
            let connection = FakeConnection { _, _ in
                ShrinkResponse(files: [.shrunk(inputSize: 8, outputSize: 4), .failed("could not write the file")])
            }

            let output = await run(["a.png", "b.png"], in: folder, connection)

            #expect(try json(output).files.map(\.status) == [.shrunk, .failed])
            #expect(output.status == 1)
        }
    }

    @Test func aFileThatCannotBeOpenedFailsWithoutTheOthers() async throws {
        try await withTemporaryFolder { folder throws in
            _ = try file("a.png", in: folder)
            let connection = Self.shrinking(to: Data("tiny".utf8), from: 8)

            let output = await run(["missing.png", "a.png"], in: folder, connection)

            let files = try json(output).files
            #expect(files.map(\.status) == [.failed, .shrunk])
            #expect(files.first?.input == folder.appending(path: "missing.png").path(percentEncoded: false))
            #expect(files.first?.reason == "could not open the file: No such file or directory")
            #expect(connection.received.withLock { $0?.request.files } == [.init(input: 0, output: 1)])
            #expect(output.status == 1)
        }
    }

    @Test func anOutputFolderThatIsNotThereIsAnError() async throws {
        try await withTemporaryFolder { folder throws in
            _ = try file("a.png", in: folder)
            let connection = Self.shrinking(to: Data("tiny".utf8), from: 8)

            let output = await run(["-o", "nowhere", "a.png"], in: folder, connection)

            #expect(try json(output) == ShrinkResponse(error: "the output folder is not a folder: nowhere"))
            #expect(output.status == 1)
            #expect(connection.received.withLock { $0 == nil })
        }
    }

    @Test func wrongArgumentsPrintAJSONErrorAndExitWithTwo() async throws {
        try await withTemporaryFolder { folder throws in
            let output = await run(["--fast"], in: folder, Self.shrinking(to: Data(), from: 0))

            #expect(try json(output) == ShrinkResponse(error: "unknown option: --fast; see scrunch --help"))
            #expect(output.status == 2)
        }
    }

    @Test func helpPrintsTheHelp() async throws {
        try await withTemporaryFolder { folder throws in
            let output = await run(["--help"], in: folder, Self.shrinking(to: Data(), from: 0))

            #expect(output.standardOutput == CommandLineArguments.help + "\n")
            #expect(output.status == 0)
        }
    }
}
