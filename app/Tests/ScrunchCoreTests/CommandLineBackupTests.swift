import Foundation
@testable import ScrunchCommandLine
import ScrunchCore
import ScrunchServiceProtocol
import Synchronization
import Testing

/// The scrunch command's backups, format changes and dates (#256), and `scrunch restore`: a
/// command-line run works like a drop, with the backup in the command's own folder.
@Suite struct CommandLineBackupTests {
    /// Stands in for the app: answers each file with `answer`, keeps the requests, and says
    /// History uses `inUse`.
    private final class FakeApp: ShrinkServiceConnection, @unchecked Sendable {
        private let answer: @Sendable (ShrinkRequest, [FileHandle]) throws -> ShrinkResponse
        private let inUse: Set<UUID>
        let received = Mutex<ShrinkRequest?>(nil)

        init(inUse: Set<UUID> = [], _ answer: @escaping @Sendable (ShrinkRequest, [FileHandle]) throws -> ShrinkResponse) {
            self.answer = answer
            self.inUse = inUse
        }

        func shrink(_ request: ShrinkRequest, handles: [FileHandle]) async throws -> ShrinkResponse {
            received.withLock { $0 = request }
            return try answer(request, handles)
        }

        func settings() async throws -> SettingsResponse { SettingsResponse(error: "no settings") }

        func backupsInUse() async throws -> Set<UUID> { inUse }
    }

    /// The app as it answers when each file shrinks to `shrunk`, in `format` when given, with
    /// "Keep file dates and tags" `keepsDates`.
    private static func app(
        shrinkingTo shrunk: Data = Data("tiny".utf8), format: String? = nil, keepsDates: Bool = false, inUse: Set<UUID> = []
    ) -> FakeApp {
        FakeApp(inUse: inUse) { request, handles in
            ShrinkResponse(files: try request.files.map { file in
                try handles[file.output].write(contentsOf: shrunk)
                return ShrinkFileResult(status: .shrunk, inputSize: 8, outputSize: shrunk.count, format: format)
            }, keepsFileDatesAndTags: keepsDates)
        }
    }

    private struct Setup {
        /// The test's folder, with no link in its path, as the backups record paths.
        let folder: URL
        let backups: CommandBackupStore
        let cleanup = RunCleanup()

        init(_ folder: URL) {
            let real = realpath(folder.path(percentEncoded: false), nil)!
            defer { free(real) }
            self.folder = URL(filePath: String(cString: real), directoryHint: .isDirectory)
            backups = CommandBackupStore(directory: self.folder.appending(path: "CommandBackups"))
        }

        func file(_ name: String, _ data: Data = Data("original".utf8)) throws -> URL {
            let file = folder.appending(path: name)
            try data.write(to: file)
            return file
        }

        func run(_ arguments: [String], _ app: any ShrinkServiceConnection = CommandLineBackupTests.app()) async -> CommandLineTool.Output {
            await CommandLineTool.run(arguments, currentDirectory: folder, connection: app, cleanup: cleanup, backups: backups)
        }

        /// The files in the folder, hidden ones and the backups' folder left out.
        func names() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
                .filter { !$0.hasPrefix(".") && $0 != "CommandBackups" })
        }
    }

    /// A path as the command shows a path it was given: standardized, which takes `/private` off
    /// `/private/var`.
    private func shown(_ url: URL) -> String {
        url.standardizedFileURL.path(percentEncoded: false)
    }

    private func shrinkJSON(_ output: CommandLineTool.Output) throws -> ShrinkResponse {
        try JSONDecoder().decode(ShrinkResponse.self, from: Data(output.standardOutput.utf8))
    }

    private func restoreJSON(_ output: CommandLineTool.Output) throws -> RestoreResponse {
        try JSONDecoder().decode(RestoreResponse.self, from: Data(output.standardOutput.utf8))
    }

    // MARK: Backups

    /// Before it sends the request, the command backs the original up in its own folder, and
    /// sends the backup's id and the file's path for History.
    @Test func aFileShrunkInPlaceIsBackedUpAndTheRequestNamesTheBackup() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let input = try setup.file("photo.png")
            let app = Self.app()

            let output = await setup.run(["--preset", "smallest", "photo.png"], app)

            #expect(output.status == 0)
            let id = try #require(setup.backups.ids().first)
            #expect(setup.backups.ids().count == 1)
            #expect(try Data(contentsOf: setup.backups.originalURL(of: id)) == Data("original".utf8))
            let path = input.path(percentEncoded: false)
            #expect(app.received.withLock { $0?.files } == [.init(input: 0, output: 1, backup: id, path: path)])
            #expect(app.received.withLock { $0?.acceptsFormatChange } == true)
            #expect(setup.backups.record(of: id)?.path == path)
            #expect(setup.backups.isAsLeft(id))
        }
    }

    @Test func aFileThatDoesNotShrinkLeavesNoBackup() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            _ = try setup.file("photo.png")
            let app = FakeApp { _, _ in ShrinkResponse(files: [.unchanged("already optimal", inputSize: 8)]) }

            _ = await setup.run(["photo.png"], app)

            #expect(setup.backups.ids().isEmpty)
        }
    }

    @Test func aResultThatIsNotSmallerLeavesNoBackup() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            _ = try setup.file("photo.png")

            _ = await setup.run(["photo.png"], Self.app(shrinkingTo: Data("much larger".utf8)))

            #expect(setup.backups.ids().isEmpty)
        }
    }

    @Test func aRunThatCannotReachTheAppLeavesNoBackup() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            _ = try setup.file("photo.png")
            let app = FakeApp { _, _ in throw ShrinkServiceFailure(message: "Scrunch is not running") }

            _ = await setup.run(["photo.png"], app)

            #expect(setup.backups.ids().isEmpty)
        }
    }

    /// A file into the output folder is a new file, and the original is not changed: no backup.
    @Test func aFileShrunkIntoTheOutputFolderIsNotBackedUp() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            _ = try setup.file("photo.png")
            try FileManager.default.createDirectory(at: setup.folder.appending(path: "out"), withIntermediateDirectories: false)
            let app = Self.app()

            _ = await setup.run(["-o", "out", "photo.png"], app)

            #expect(setup.backups.ids().isEmpty)
            #expect(app.received.withLock { $0?.files } == [.init(input: 0, output: 1)])
        }
    }

    // MARK: Format changes

    /// In another format, the result goes beside the original under the format's extension, and
    /// the original, in the backup, is removed.
    @Test func aFileInAnotherFormatGoesBesideTheOriginalUnderItsExtension() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let input = try setup.file("photo.png")

            let output = await setup.run(["photo.png"], Self.app(format: "webp"))

            let webp = setup.folder.appending(path: "photo.webp")
            #expect(try shrinkJSON(output).files.first?.output == webp.path(percentEncoded: false))
            #expect(output.status == 0)
            #expect(try setup.names() == ["photo.webp"])
            #expect(try Data(contentsOf: webp) == Data("tiny".utf8))
            #expect(ShrunkMark.isMarked(webp))
            let id = try #require(setup.backups.ids().first)
            #expect(setup.backups.record(of: id)?.newName == "photo.webp")
            #expect(setup.backups.isAsLeft(id))
            #expect(!FileManager.default.fileExists(atPath: input.path(percentEncoded: false)))
        }
    }

    /// The new name is taken: never over that file. The run fails, the original stays as it was,
    /// and no backup is left.
    /// A format in the app's answer that is not a known format's extension never names a file:
    /// the file fails, as it was, and leaves no backup.
    @Test(arguments: [("../x", "photo..."), ("a/b", "photo.a")])
    func aReplyWithAnUnknownFormatFails(_ format: String, _ folderItWouldReach: String) async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let input = try setup.file("photo.png")
            let reached = setup.folder.appending(path: folderItWouldReach, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: reached, withIntermediateDirectories: false)

            let output = await setup.run(["photo.png"], Self.app(format: format))

            #expect(try shrinkJSON(output).files.map(\.status) == [.failed])
            #expect(output.status == 1)
            #expect(try Data(contentsOf: input) == Data("original".utf8))
            #expect(try FileManager.default.contentsOfDirectory(atPath: reached.path(percentEncoded: false)).isEmpty)
            #expect(setup.backups.ids().isEmpty)
        }
    }

    /// Into an output folder too.
    @Test func aReplyWithAnUnknownFormatFailsInTheOutputFolder() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            _ = try setup.file("photo.png")
            let out = setup.folder.appending(path: "out", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: out.appending(path: "photo.a"), withIntermediateDirectories: true)

            let output = await setup.run(["-o", "out", "photo.png"], Self.app(format: "a/b"))

            #expect(try shrinkJSON(output).files.map(\.status) == [.failed])
            #expect(try FileManager.default.contentsOfDirectory(atPath: out.path(percentEncoded: false)) == ["photo.a"])
            #expect(try FileManager.default.contentsOfDirectory(atPath: out.appending(path: "photo.a").path(percentEncoded: false)).isEmpty)
        }
    }

    @Test func aFileWhoseNewNameIsTakenFailsAndLeavesNoBackup() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let input = try setup.file("photo.png")
            let taken = try setup.file("photo.webp", Data("mine".utf8))

            let output = await setup.run(["photo.png"], Self.app(format: "webp"))

            #expect(try shrinkJSON(output).files.map(\.status) == [.failed])
            #expect(output.status == 1)
            #expect(try Data(contentsOf: input) == Data("original".utf8))
            #expect(try Data(contentsOf: taken) == Data("mine".utf8))
            #expect(try setup.names() == ["photo.png", "photo.webp"])
            #expect(setup.backups.ids().isEmpty)
        }
    }

    @Test func withAnOutputFolderTheNewFileGetsTheNewExtension() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let input = try setup.file("photo.png")
            let out = setup.folder.appending(path: "out")
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)

            let output = await setup.run(["-o", "out", "photo.png"], Self.app(format: "webp"))

            #expect(try shrinkJSON(output).files.first?.output == shown(out.appending(path: "photo.webp")))
            #expect(try FileManager.default.contentsOfDirectory(atPath: out.path(percentEncoded: false)) == ["photo.webp"])
            #expect(try Data(contentsOf: input) == Data("original".utf8))
        }
    }

    // MARK: Dates and Tags

    /// Dates far from now, to the second, so a new file never has them by chance.
    private static let created = Date(timeIntervalSince1970: 1_500_000_000)
    private static let modified = Date(timeIntervalSince1970: 1_600_000_000)
    private static let added = Date(timeIntervalSince1970: 1_650_000_000)

    private func giveOldDatesAndATag(_ file: URL) {
        FileAttributes(tags: ["Red"], creationDate: Self.created, modificationDate: Self.modified, dateAdded: Self.added)
            .apply(to: file)
    }

    /// With "Keep file dates and tags" on, the file shrunk in place keeps its created and
    /// modified dates, its Date Added and its Tags, and the Shrunk mark, written last, matches.
    @Test func withKeepFileDatesAndTagsOnAFileShrunkInPlaceKeepsThem() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let input = try setup.file("photo.png")
            giveOldDatesAndATag(input)

            _ = await setup.run(["photo.png"], Self.app(keepsDates: true))

            #expect(try Data(contentsOf: input) == Data("tiny".utf8))
            let kept = try #require(FileAttributes.capture(input))
            #expect(kept == FileAttributes(tags: ["Red"], creationDate: Self.created, modificationDate: Self.modified, dateAdded: Self.added))
            #expect(ShrunkMark.isMarked(input))
            #expect(setup.backups.isAsLeft(try #require(setup.backups.ids().first)))
        }
    }

    @Test func withKeepFileDatesAndTagsOnAFileInAnotherFormatKeepsThem() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            giveOldDatesAndATag(try setup.file("photo.png"))

            _ = await setup.run(["photo.png"], Self.app(format: "webp", keepsDates: true))

            let webp = setup.folder.appending(path: "photo.webp")
            let kept = try #require(FileAttributes.capture(webp))
            #expect(kept == FileAttributes(tags: ["Red"], creationDate: Self.created, modificationDate: Self.modified, dateAdded: Self.added))
            #expect(ShrunkMark.isMarked(webp))
        }
    }

    /// With it off, the file gets new dates; the Tags stay, as before.
    @Test func withKeepFileDatesAndTagsOffAFileGetsNewDates() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let input = try setup.file("photo.png")
            giveOldDatesAndATag(input)

            _ = await setup.run(["photo.png"], Self.app(keepsDates: false))

            let attributes = try #require(FileAttributes.capture(input))
            #expect(attributes.modificationDate != Self.modified)
            #expect(attributes.creationDate != Self.created)
            #expect(attributes.tags == ["Red"])
            #expect(ShrunkMark.isMarked(input))
        }
    }

    // MARK: Restore

    @Test func restorePutsTheOriginalBackAndDeletesTheBackup() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let input = try setup.file("photo.png")
            _ = await setup.run(["photo.png"])

            let output = await setup.run(["restore", "photo.png"])

            let path = input.path(percentEncoded: false)
            #expect(try restoreJSON(output) == RestoreResponse(files: [.init(status: .restored, input: shown(input), output: path)]))
            #expect(output.status == 0)
            #expect(try Data(contentsOf: input) == Data("original".utf8))
            #expect(!ShrunkMark.isMarked(input))
            #expect(setup.backups.ids().isEmpty)
            #expect(try setup.names() == ["photo.png"])
        }
    }

    /// The file changed since the run: it stays as it is, and the original is a new file beside
    /// it.
    @Test func restoreOfAChangedFileWritesTheOriginalBesideIt() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let input = try setup.file("photo.png")
            _ = await setup.run(["photo.png"])
            try Data("edited".utf8).write(to: input)

            let output = await setup.run(["restore", "photo.png"])

            let beside = setup.folder.appending(path: "photo 2.png")
            #expect(try restoreJSON(output) == RestoreResponse(files: [
                .init(status: .restoredAsNewFile, input: shown(input), output: beside.path(percentEncoded: false)),
            ]))
            #expect(output.status == 0)
            #expect(try Data(contentsOf: input) == Data("edited".utf8))
            #expect(try Data(contentsOf: beside) == Data("original".utf8))
            #expect(setup.backups.ids().isEmpty)
        }
    }

    @Test func restoreOfAFileThatIsGoneWritesTheOriginalAsANewFile() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let input = try setup.file("photo.png")
            _ = await setup.run(["photo.png"])
            try FileManager.default.removeItem(at: input)

            let output = await setup.run(["restore", "photo.png"])

            let path = input.path(percentEncoded: false)
            #expect(try restoreJSON(output) == RestoreResponse(files: [.init(status: .restoredAsNewFile, input: path, output: path)]))
            #expect(try Data(contentsOf: input) == Data("original".utf8))
        }
    }

    /// A link put at the path after the run is never followed: the file it leads to stays as it
    /// is, and the original is a new file beside the link.
    @Test func restoreDoesNotFollowALinkAtThePath() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let input = try setup.file("photo.png")
            _ = await setup.run(["photo.png"])
            // The file as the command left it, now behind a link: the same size, date and bytes.
            let other = setup.folder.appending(path: "other.png")
            try FileManager.default.moveItem(at: input, to: other)
            try FileManager.default.createSymbolicLink(at: input, withDestinationURL: other)

            let output = await setup.run(["restore", "photo.png"])

            let beside = setup.folder.appending(path: "photo 2.png")
            #expect(try restoreJSON(output) == RestoreResponse(files: [
                .init(status: .restoredAsNewFile, input: shown(input), output: beside.path(percentEncoded: false)),
            ]))
            #expect(try Data(contentsOf: other) == Data("tiny".utf8))
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: input.path(percentEncoded: false)) != "")
            #expect(try Data(contentsOf: beside) == Data("original".utf8))
        }
    }

    /// The original goes back in place at once: when writing it fails partway, the file is as it
    /// was, and no new file is left beside it.
    @Test func restoreInPlaceThatFailsToWriteLeavesTheFileAsItWas() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let input = try setup.file("photo.png", Data("tiny".utf8))
            let original = try setup.file("backup", Data("original".utf8))
            let before = try FileManager.default.contentsOfDirectory(atPath: setup.folder.path(percentEncoded: false))

            let failure = CommandLineTool.putBack(
                original.path(percentEncoded: false), over: input.path(percentEncoded: false)
            ) { _, destination in
                _ = "orig".withCString { write(destination, $0, 4) }
                errno = EIO
                return -1
            }

            #expect(failure != nil)
            #expect(try Data(contentsOf: input) == Data("tiny".utf8))
            #expect(try FileManager.default.contentsOfDirectory(atPath: setup.folder.path(percentEncoded: false)).sorted() == before.sorted())
        }
    }

    /// The file's attributes cannot be copied: the original still goes back with the file's
    /// permissions, never those of a new hidden file.
    @Test func restoreInPlaceKeepsThePermissionsWhenTheAttributesCannotBeCopied() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let input = try setup.file("photo.png", Data("tiny".utf8)).path(percentEncoded: false)
            let original = try setup.file("backup", Data("original".utf8))
            #expect(chmod(input, 0o644) == 0)

            let failure = CommandLineTool.putBack(original.path(percentEncoded: false), over: input, copyAttributes: { _, _ in
                errno = EIO
                return -1
            })

            #expect(failure == nil)
            var info = stat()
            #expect(stat(input, &info) == 0)
            #expect(info.st_mode & 0o7777 == 0o644)
            #expect(try Data(contentsOf: URL(filePath: input)) == Data("original".utf8))
        }
    }

    /// The original put back over a link takes the link's dates, not those of the file the link
    /// leads to.
    @Test func restoreInPlaceDoesNotTakeTheDatesOfTheFileALinkLeadsTo() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let other = try setup.file("other.png", Data("tiny".utf8))
            let old = Date(timeIntervalSinceReferenceDate: 0)
            try FileManager.default.setAttributes(
                [.creationDate: old, .modificationDate: old], ofItemAtPath: other.path(percentEncoded: false)
            )
            let link = setup.folder.appending(path: "photo.png").path(percentEncoded: false)
            try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: other.path(percentEncoded: false))
            let original = try setup.file("backup", Data("original".utf8))

            #expect(CommandLineTool.putBack(original.path(percentEncoded: false), over: link) == nil)

            let created = try #require(FileManager.default.attributesOfItem(atPath: link)[.creationDate] as? Date)
            #expect(created != old)
            #expect(try Data(contentsOf: URL(filePath: link)) == Data("original".utf8))
        }
    }

    /// The new file of a format change cannot be removed: the original is back, the result says
    /// why the new file is still there, as a warning, and the command exits 0.
    @Test func restoreThatCannotRemoveTheNewFileSaysSo() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let input = try setup.file("photo.png")
            _ = await setup.run(["photo.png"], Self.app(format: "webp"))
            let webp = setup.folder.appending(path: "photo.webp").path(percentEncoded: false)
            #expect(chflags(webp, UInt32(UF_IMMUTABLE)) == 0)
            defer { chflags(webp, 0) }

            let output = await setup.run(["restore", "photo.png"])

            let restored = try #require(try restoreJSON(output).files.first)
            #expect(restored.status == .restored)
            #expect(restored.output == input.path(percentEncoded: false))
            #expect(restored.reason?.hasPrefix("could not remove photo.webp") == true)
            #expect(output.status == 0)
            #expect(try Data(contentsOf: input) == Data("original".utf8))
        }
    }

    @Test func restoreOfAFileWithNoBackupFails() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let input = try setup.file("photo.png")

            let output = await setup.run(["restore", "photo.png"])

            #expect(try restoreJSON(output) == RestoreResponse(files: [
                .init(status: .failed, input: shown(input), reason: "no backup"),
            ]))
            #expect(output.status == 1)
            #expect(try Data(contentsOf: input) == Data("original".utf8))
        }
    }

    /// After a format change, restore by either name puts the original back under its own name
    /// and removes the new file.
    @Test(arguments: ["photo.png", "photo.webp"])
    func restoreAfterAFormatChangePutsTheOriginalBackUnderItsName(_ name: String) async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let input = try setup.file("photo.png")
            _ = await setup.run(["photo.png"], Self.app(format: "webp"))

            let output = await setup.run(["restore", name])

            let restored = try #require(try restoreJSON(output).files.first)
            #expect(restored.status == .restored)
            #expect(restored.output == input.path(percentEncoded: false))
            #expect(try setup.names() == ["photo.png"])
            #expect(try Data(contentsOf: input) == Data("original".utf8))
            #expect(setup.backups.ids().isEmpty)
        }
    }

    /// The newest backup of the file goes back: the original of the last run.
    @Test func restorePutsBackTheNewestBackup() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let input = try setup.file("photo.png")
            _ = await setup.run(["--force", "photo.png"], Self.app(shrinkingTo: Data("small".utf8)))
            _ = await setup.run(["--force", "photo.png"], Self.app(shrinkingTo: Data("tiny".utf8)))

            _ = await setup.run(["restore", "photo.png"])

            #expect(try Data(contentsOf: input) == Data("small".utf8))
            #expect(setup.backups.ids().count == 1)
        }
    }

    @Test func restoreWithNoFilesIsAUsageError() async throws {
        try await withTemporaryFolder { folder in
            let output = await Setup(folder).run(["restore"])

            #expect(output.standardOutput.contains("no files given"))
            #expect(output.status == 2)
        }
    }

    @Test func theHelpDocumentsRestore() {
        #expect(CommandLineArguments.help.contains("scrunch restore <file>..."))
        #expect(CommandLineArguments.help.contains("restoredAsNewFile"))
        #expect(CommandLineArguments.help.contains("<application group>"))
        #expect(CommandLineArguments.help.contains("\"format\""))
        #expect(CommandLineArguments.help.contains("Exits 1 when a file failed, 2 when the arguments are wrong"))
        #expect(CommandLineArguments.parse(["restore", "a.png", "--", "-b.png"]) == .success(.restore(["a.png", "-b.png"])))
        guard case let .failure(error) = CommandLineArguments.parse(["restore", "-f", "a.png"]) else {
            Issue.record("an option given to restore is not an error")
            return
        }
        #expect(error.message == "unknown option for restore: -f")
        #expect(CommandLineArguments.parse(["--", "restore"]) == .success(.shrink(.init(files: ["restore"], preset: nil, output: nil, force: false))))
    }

    // MARK: Ctrl-C

    /// Ctrl-C or kill: the backups of files whose result is not yet in place go with the new
    /// files; a file done keeps its backup.
    @Test func aSignalDeletesTheBackupsOfFilesNotDone() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let source = try setup.file("photo.png").path(percentEncoded: false)
            let cleanup = RunCleanup()
            let pending = try setup.backups.backUp(source)
            let done = try setup.backups.backUp(source)
            cleanup.addBackup(pending, in: setup.backups)
            cleanup.addBackup(done, in: setup.backups)
            cleanup.removeBackup(done)

            cleanup.removeAll()

            #expect(setup.backups.ids() == [done])
        }
    }

    /// Ctrl-C or kill just before the original is replaced or removed: the backup stays, as the
    /// original may already be gone. At worst it is left over, and a later run prunes it.
    @Test(arguments: [nil, "webp"])
    func aSignalAsTheOriginalGoesKeepsTheBackup(_ format: String?) async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            _ = try setup.file("photo.png")
            let cleanup = RunCleanup(willRemoveOriginal: { $0.removeAll() })

            _ = await CommandLineTool.run(
                ["photo.png"], currentDirectory: setup.folder, connection: Self.app(format: format), cleanup: cleanup,
                backups: setup.backups
            )

            let id = try #require(setup.backups.ids().first)
            #expect(try Data(contentsOf: setup.backups.originalURL(of: id)) == Data("original".utf8))
        }
    }

    // MARK: Prune

    /// At the end of a run, the command deletes its backups that History no longer uses, as the
    /// app says, and keeps those it uses and those of a run in progress, this one's included.
    @Test func aRunPrunesTheBackupsHistoryNoLongerUses() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let source = try setup.file("old.png")
            // Backups of runs that ended: their store is gone, and with it their locks.
            func ended() throws -> UUID {
                try CommandBackupStore(directory: setup.backups.directory).backUp(source.path(percentEncoded: false))
            }
            let used = try ended()
            let unused = try ended()
            let otherRun = CommandBackupStore(directory: setup.backups.directory)
            let inProgress = try otherRun.backUp(source.path(percentEncoded: false))
            _ = try setup.file("photo.png")

            _ = await setup.run(["photo.png"], Self.app(inUse: [used]))

            let ids = Set(setup.backups.ids())
            #expect(ids.contains(used))
            #expect(!ids.contains(unused))
            #expect(ids.contains(inProgress))
            #expect(ids.count == 3)
            withExtendedLifetime(otherRun) {}
        }
    }

    /// When the app does not say which backups History uses, nothing is pruned.
    @Test func withNoAnswerNothingIsPruned() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let source = try setup.file("old.png")
            let old = try CommandBackupStore(directory: setup.backups.directory).backUp(source.path(percentEncoded: false))
            let app = Self.app()
            _ = try setup.file("photo.png")
            let failing = FakeAppNoPrune(app)

            _ = await setup.run(["photo.png"], failing)

            #expect(setup.backups.ids().contains(old))
        }
    }

    /// `FakeApp`, but the question of which backups History uses fails.
    private struct FakeAppNoPrune: ShrinkServiceConnection {
        let app: FakeApp
        init(_ app: FakeApp) { self.app = app }
        func shrink(_ request: ShrinkRequest, handles: [FileHandle]) async throws -> ShrinkResponse {
            try await app.shrink(request, handles: handles)
        }
        func settings() async throws -> SettingsResponse { try await app.settings() }
        func backupsInUse() async throws -> Set<UUID> { throw ShrinkServiceFailure(message: "broke") }
    }
}
