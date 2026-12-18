import Foundation
@testable import ScrunchCore
import ScrunchDecoderProtocol
import ScrunchServiceProtocol
import Synchronization
import Testing

/// MP4 and MOV files sent to Scrunch (#125), by a drop or Shrink with Scrunch, take the path an
/// image file takes: the helper shrinks the video through file handles, and a smaller result is
/// written in place after a backup, or as a new file in the output folder; Undo puts the
/// original back.
@Suite struct VideoFileTests {
    /// A movie's first bytes, then filler: the app reads only the signature.
    private static let movie = Data([0, 0, 0, 20]) + Data("ftypqt  ".utf8) + Data([0, 0, 0, 0]) + Data("qt  ".utf8)
        + Data(repeating: 7, count: 5_000)
    private static let mp4 = Data([0, 0, 0, 20]) + Data("ftypisom".utf8) + Data([0, 0, 2, 0]) + Data("isom".utf8)
        + Data(repeating: 9, count: 5_000)
    private static let shrunk = Data(repeating: 3, count: 2_000)

    private struct Setup {
        let folder: URL
        let backups: BackupStore
        let history: HistoryStore

        /// `copies` is where an original goes as a new file; by default a folder in `folder`.
        init(_ folder: URL, copies: URL? = nil) {
            self.folder = folder
            backups = BackupStore(directory: folder.appending(path: "Store/Backups"))
            history = HistoryStore(
                directory: folder.appending(path: "Store/History"),
                limits: HistoryLimits(retention: .sevenDays, maximumSize: 500_000_000), backups: backups,
                copies: ShrunkCopyStore(directory: copies ?? folder.appending(path: "Store/Copies"))
            )
        }

        func shrinker(_ engine: any Engine) -> DroppedFileShrinker {
            DroppedFileShrinker(engine: engine, backups: backups, history: history)
        }

        func file(_ name: String, _ data: Data) throws -> URL {
            let file = folder.appending(path: name)
            try data.write(to: file)
            return file
        }
    }

    private func options(_ destination: ShrunkFileDestination = .inPlace) -> DroppedFileShrinker.Options {
        DroppedFileShrinker.Options(
            quality: .balanced, metadata: MetadataPolicy(), encoders: EncoderSwitches(), keepFileAttributes: true,
            destination: destination
        )
    }

    @Test func aDroppedMOVIsWrittenInPlaceAfterABackupAndUndoPutsItBack() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Clip.mov", Self.movie)
            let before = try #require(inode(of: file))
            let engine = VideoEngine(writes: Self.shrunk)

            let result = await setup.shrinker(engine).enqueue([file], options: options()).value

            #expect(try Data(contentsOf: file) == Self.shrunk)
            #expect(inode(of: file) == before)
            #expect(result.outcome == .replaced(before: Self.movie.count, after: Self.shrunk.count))
            #expect(result.userFileRuns.map(\.originalType) == [.mov])
            // The helper read the video through its handle and got the drop's settings.
            let request = try #require(engine.requests.first)
            #expect(request.input == Self.movie)
            #expect(request.type == .mov)
            #expect(request.quality == .balanced)
            #expect(request.metadata == MetadataPolicy())
            await setup.history.finishWrites()
            let entry = try #require(await setup.history.pruneAndList().first)
            #expect(entry.originalType == .mov)
            #expect(entry.optimizedSize == Self.shrunk.count)
            #expect(entry.backup != nil)

            let undo = await setup.history.undo(result.userFileRuns, to: FakePasteboard(files: [])) { false }

            #expect(undo == .restoredInFile)
            #expect(try Data(contentsOf: file) == Self.movie)
            #expect(inode(of: file) == before)
        }
    }

    /// With an output folder (#109), the shrunk MP4 is a new file there and the original stays.
    @Test func aDroppedMP4GoesToTheOutputFolder() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Clip.mp4", Self.mp4)
            let output = folder.appending(path: "Out", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
            let destination = ShrunkFileDestination.folder(bookmark: try SecurityScopedFileAccess().bookmark(for: output))
            let engine = VideoEngine(writes: Self.shrunk)

            let result = await setup.shrinker(engine).enqueue([file], options: options(destination)).value

            #expect(try Data(contentsOf: file) == Self.mp4)
            #expect(try Data(contentsOf: output.appending(path: "Clip.mp4")) == Self.shrunk)
            #expect(engine.requests.first?.type == .mp4)
            #expect(result.userFileRuns.count == 1)
            await setup.history.finishWrites()
            let undo = await setup.history.undo(result.userFileRuns, to: FakePasteboard(files: [])) { false }
            #expect(undo == .restoredInFile)
            #expect(folders(in: output).isEmpty)
        }
    }

    /// Shrink with Scrunch (the Finder Service) sends files with Settings, as a drop does.
    @Test func aMOVSentWithSettingsGetsThePresetAndPolicy() async throws {
        let name = "scrunch-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = Settings(defaults: defaults)
        settings.quality = .smallest
        settings.removeLocation = true
        settings.keepOtherMetadata = true
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Clip.mov", Self.movie)
            let engine = VideoEngine(writes: Self.shrunk)

            let result = await setup.shrinker(engine).enqueue([file], settings: settings).value

            #expect(result.outcome == .replaced(before: Self.movie.count, after: Self.shrunk.count))
            #expect(engine.requests.first?.quality == .smallest)
            #expect(engine.requests.first?.metadata == MetadataPolicy(removeLocation: true, keepOther: true))
        }
    }

    /// A new MOV in a **Watched folder** (#124), such as a screen recording, shrinks as a drop
    /// does, in place and at the folder's preset, not Settings'; the capsule shows its result.
    @Test func aMOVInAWatchedFolderShrinksAtTheFoldersPreset() async throws {
        let name = "scrunch-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = Settings(defaults: defaults)
        settings.quality = .balanced
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Screen Recording.mov", Self.movie)
            let engine = VideoEngine(writes: Self.shrunk)
            let watched = WatchedFolder(bookmark: Data([1]), preset: .smallest, format: .webp)

            let result = await setup.shrinker(engine).enqueue([file], settings: settings, watchedFolder: watched).value

            #expect(engine.requests.map(\.type) == [.mov])
            #expect(engine.requests.first?.quality == .smallest)
            #expect(try Data(contentsOf: file) == Self.shrunk)
            #expect(result.outcome == .replaced(before: Self.movie.count, after: Self.shrunk.count))
            #expect(ResultCapsule(result.outcome) != nil)
            #expect(result.userFileRuns.map(\.originalType) == [.mov])
        }
    }

    /// A video the helper leaves as it is, or a result that is not smaller, is never written, and
    /// nothing is backed up.
    @Test(arguments: [VideoEngine.Answer.unchanged, .larger])
    func aVideoThatDoesNotGetSmallerStaysAsItIs(_ answer: VideoEngine.Answer) async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Clip.mov", Self.movie)
            let engine = VideoEngine(writes: Data(repeating: 1, count: Self.movie.count + 1), answer: answer)

            let result = await setup.shrinker(engine).enqueue([file], options: options()).value

            #expect(result.outcome == .unchanged(size: Self.movie.count, reason: .alreadyOptimal))
            #expect(try Data(contentsOf: file) == Self.movie)
            #expect(result.userFileRuns.isEmpty)
            #expect(folders(in: setup.backups.directory).isEmpty)
        }
    }

    /// In a drop of a video and a file that is neither an image nor a video, the video shrinks
    /// and the other file is left as it is.
    @Test func aDroppedVideoAndImageEachGoTheirWay() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let video = try setup.file("Clip.mov", Self.movie)
            let text = try setup.file("Notes.txt", Data("notes".utf8))
            let engine = VideoEngine(writes: Self.shrunk)

            let result = await setup.shrinker(engine).enqueue([text, video], options: options()).value

            #expect(engine.requests.count == 1)
            #expect(try Data(contentsOf: video) == Self.shrunk)
            #expect(result.userFileRuns.count == 1)
        }
    }

    /// A dropped video is opened as an image file or a PDF is: never through a symbolic link.
    /// The engine never gets the file the link points to, and that file stays as it is.
    @Test func aDroppedVideoIsNeverOpenedThroughASymbolicLink() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Clip.mov", Self.movie)
            let link = folder.appending(path: "Link.mov")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
            let engine = VideoEngine(writes: Self.shrunk)

            let result = await setup.shrinker(engine).enqueue([link], options: options()).value

            #expect(result.outcome == .skipped(.fileNotAvailable))
            #expect(engine.requests.isEmpty)
            #expect(try Data(contentsOf: file) == Self.movie)
            #expect(result.userFileRuns.isEmpty)
        }
    }

    /// A MOV sent as an open handle (#141) is skipped as an unsupported format: a video shrinks
    /// only through its file's URL. The engine never gets it, and nothing is written.
    @Test func aMOVSentAsAHandleIsSkipped() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Clip.mov", Self.movie)
            let output = try setup.file("Out.mov", Data())
            let open = DroppedFileShrinker.OpenFile(
                input: try FileHandle(forReadingFrom: file), output: try FileHandle(forUpdating: output)
            )
            let engine = VideoEngine(writes: Self.shrunk)

            let outcomes = await setup.shrinker(engine).enqueue([open], options: options()).value

            #expect(outcomes == [.skipped(.unsupportedImage)])
            #expect(engine.requests.isEmpty)
            #expect(try Data(contentsOf: output).isEmpty)
        }
    }

    /// A MOV sent as bytes by a Shortcuts action (#142) is refused as not an image.
    @Test func aMOVSentAsBytesIsRefused() async throws {
        try await withTemporaryFolder { folder in
            let engine = VideoEngine(writes: Self.shrunk)

            let returned = await Setup(folder).shrinker(engine).enqueue([Self.movie], options: options()).value

            guard case .refused(.notAnImage) = try #require(returned.first) else {
                Issue.record("expected .refused(.notAnImage), got \(returned)")
                return
            }
            #expect(returned.count == 1)
            #expect(engine.requests.isEmpty)
        }
    }

    /// When the original cannot be saved as a new file, a video's bytes never go on the
    /// clipboard: nothing is written, and Undo says the original could not be restored.
    @Test func aVideoThatCannotBeSavedAsANewFileIsNotPutOnTheClipboard() async throws {
        try await withTemporaryFolder { folder in
            // A file where the copies' folder should be: no copy can be saved.
            let blocked = folder.appending(path: "Blocked")
            try Data().write(to: blocked)
            let setup = Setup(folder, copies: blocked)
            let file = try setup.file("Clip.mov", Self.movie)
            let result = await setup.shrinker(VideoEngine(writes: Self.shrunk)).enqueue([file], options: options()).value
            try Data(repeating: 5, count: 1_000).write(to: file)
            let pasteboard = FakePasteboard(files: [])

            let undo = await setup.history.undo(result.userFileRuns, to: pasteboard) { false }

            #expect(undo == .restoredFiles(inFile: 0, onClipboard: 0, lost: 1))
            #expect(await pasteboard.writeCount == 0)
            #expect(await pasteboard.contents?.isEmpty ?? true)
        }
    }

    /// A copied MOV (#65) is shrunk into a new copy, which goes on the clipboard as a file only:
    /// its bytes are not put there. The copied file is left as it is.
    @Test func aCopiedMOVIsShrunkIntoACopyOnTheClipboard() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Clip.mov", Self.movie)
            let pasteboard = FakePasteboard(files: [file])
            let copies = ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            let engine = VideoEngine(writes: Self.shrunk)
            let optimizer = ClipboardOptimizer(
                pasteboard: pasteboard, engine: engine, metadata: MetadataPolicy(), history: setup.history, copies: copies,
                encoders: EncoderSwitches()
            )

            let outcome = await optimizer.runAutomatic(sourceApp: "com.apple.finder", rules: ClipboardRules(), quality: .smallest)

            #expect(outcome == .replaced(before: Self.movie.count, after: Self.shrunk.count))
            let copy = try #require(await pasteboard.writtenFile)
            #expect(try Data(contentsOf: copy) == Self.shrunk)
            #expect(copy.lastPathComponent == "Clip.mov")
            #expect(ShrunkMark.isMarked(copy))
            #expect(await pasteboard.types == [[FakePasteboard.fileURLType, ClipboardPolicy.markerType]])
            #expect(try Data(contentsOf: file) == Self.movie)
            #expect(engine.requests.first?.quality == .smallest)
            await setup.history.finishWrites()
            #expect(await setup.history.pruneAndList().first?.originalType == .mov)
        }
    }

    /// Cancel during a copied video's shrink (#133): the clipboard is not written, the copied
    /// file keeps its bytes, and no shrunk copy or temporary file is left.
    @Test func cancelDuringACopiedVideosShrinkLeavesTheClipboardAndTheFileAsTheyWere() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Clip.mov", Self.movie)
            let pasteboard = FakePasteboard(files: [file])
            let copies = folder.appending(path: "Copies", directoryHint: .isDirectory)
            let engine = EncodesUntilCancelled()
            let optimizer = ClipboardOptimizer(
                pasteboard: pasteboard, engine: engine, metadata: MetadataPolicy(), history: setup.history,
                copies: ShrunkCopyStore(directory: copies), encoders: EncoderSwitches()
            )

            let run = Task {
                await optimizer.runAutomatic(sourceApp: "com.apple.finder", rules: ClipboardRules(), quality: .balanced)
            }
            try await XPCEngineTests.eventually { engine.temporaryFile != nil }
            run.cancel()
            let outcome = await run.value

            #expect(outcome == .cancelled)
            #expect(await pasteboard.writeCount == 0)
            #expect(try Data(contentsOf: file) == Self.movie)
            let temporary = try #require(engine.temporaryFile)
            #expect(!FileManager.default.fileExists(atPath: temporary.path))
            #expect(try FileManager.default.contentsOfDirectory(atPath: copies.path).isEmpty)
        }
    }

    /// Cancel during a video's shrink (#133): the original keeps its bytes and its modification
    /// date, the output folder and the run's temporary file are gone or empty, and the run ends
    /// as cancelled, with the files left as they were.
    @Test func cancelDuringAVideoShrinkLeavesTheOriginalAndNoPartialFile() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Clip.mov", Self.movie)
            let modified = Date(timeIntervalSince1970: 1_700_000_000)
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
            let output = folder.appending(path: "Out", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
            let destination = ShrunkFileDestination.folder(bookmark: try SecurityScopedFileAccess().bookmark(for: output))
            let engine = EncodesUntilCancelled()
            let shrinker = setup.shrinker(engine)

            let run = shrinker.enqueue([file], options: options(destination))
            try await XPCEngineTests.eventually { engine.temporaryFile != nil }
            shrinker.cancel()
            let result = await run.value

            #expect(try Data(contentsOf: file) == Self.movie)
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            #expect(attributes[.modificationDate] as? Date == modified)
            #expect(try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty)
            let temporary = try #require(engine.temporaryFile)
            #expect(!FileManager.default.fileExists(atPath: temporary.path))
            #expect(result.outcome == .filesCancelled)
            #expect(result.outcome.summary == "Cancelled; files left as they were")
            #expect(result.userFileRuns.isEmpty)
            #expect(folders(in: setup.backups.directory).isEmpty)
        }
    }

    /// The menu bar glyph's fill is 0 once a cancelled video run ends (#72, #133), as after any
    /// run: the run ends when its task ends, whatever its end, and a fill that comes after the end
    /// does not show.
    @Test func theGlyphFillIsZeroAfterACancelledVideoRun() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Clip.mov", Self.movie)
            let engine = EncodesUntilCancelled()
            let shrinker = setup.shrinker(engine)
            let runs = await RunsInProgress()

            let run = shrinker.enqueue([file], options: options())
            let tracked = await runs.track(run) { _ in }
            await runs.setFill(0.5)
            try await XPCEngineTests.eventually { engine.temporaryFile != nil }
            #expect(await runs.isRunning)
            #expect(await runs.fill == 0.5)
            shrinker.cancel()
            await tracked.value
            await runs.setFill(0.6)

            #expect(await run.value.outcome == .filesCancelled)
            #expect(await !runs.isRunning)
            #expect(await runs.fill == 0)
            #expect(MenuBarGlyph.Appearance(automaticMode: true, fill: await runs.fill) == .normal)
        }
    }

    /// The fill stays while another run is in progress, and is 0 once the last one ends.
    @MainActor @Test func theGlyphKeepsFillingUntilTheLastRunEnds() {
        let runs = RunsInProgress()

        #expect(runs.start())
        #expect(!runs.start())
        runs.setFill(0.25)
        #expect(!runs.end())

        #expect(runs.isRunning)
        #expect(runs.fill == 0.25)
        #expect(runs.end())
        #expect(runs.fill == 0)
    }

    /// The Mac stays awake until the shrunk video is in place, not only while the helper works
    /// on it (#132).
    @Test func aDroppedVideoHoldsTheActivityUntilItsResultIsPlaced() async throws {
        try await withTemporaryFolder { folder in
            let activity = FakeSystemActivity()
            let access = ActivityAtAccess(activity)
            let backups = BackupStore(directory: folder.appending(path: "Store/Backups"), access: access)
            let shrinker = DroppedFileShrinker(
                engine: VideoEngine(writes: Self.shrunk), backups: backups, keepAwake: KeepAwake(activity: activity)
            )
            let file = folder.appending(path: "Clip.mov")
            try Self.movie.write(to: file)

            let result = await shrinker.enqueue([file], options: options()).value

            #expect(result.outcome == .replaced(before: Self.movie.count, after: Self.shrunk.count))
            #expect(access.eventsAtAccess == [videoActivityBegan])
            #expect(activity.events == [videoActivityBegan, "end"])
        }
    }

    /// A copied video keeps the Mac awake until its shrunk copy is on the clipboard, not only
    /// while the helper works on it (#132).
    @Test func aCopiedVideoHoldsTheActivityUntilItsCopyIsOnTheClipboard() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Clip.mov", Self.movie)
            let activity = FakeSystemActivity()
            let pasteboard = ActivityAtWrite(FakePasteboard(files: [file]), activity)
            let optimizer = ClipboardOptimizer(
                pasteboard: pasteboard, engine: VideoEngine(writes: Self.shrunk), metadata: MetadataPolicy(),
                history: setup.history, copies: ShrunkCopyStore(directory: folder.appending(path: "Copies")),
                encoders: EncoderSwitches(), keepAwake: KeepAwake(activity: activity)
            )

            let outcome = await optimizer.runAutomatic(sourceApp: "com.apple.finder", rules: ClipboardRules(), quality: .balanced)

            #expect(outcome == .replaced(before: Self.movie.count, after: Self.shrunk.count))
            #expect(pasteboard.eventsAtWrite == [videoActivityBegan])
            #expect(activity.events == [videoActivityBegan, "end"])
        }
    }

    /// A copied video replaced by a symbolic link to another video after its first bytes were
    /// read (#299): it is not shrunk, the link's target is not read, and the clipboard stays.
    @Test func aCopiedVideoReplacedByASymbolicLinkIsNotShrunk() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Clip.mov", Self.movie)
            let other = try setup.file("Other.mp4", Self.mp4)
            let swap = SwappingSystemActivity {
                try? FileManager.default.removeItem(at: file)
                try? FileManager.default.createSymbolicLink(at: file, withDestinationURL: other)
            }
            let pasteboard = FakePasteboard(files: [file])
            let engine = VideoEngine(writes: Self.shrunk)
            let optimizer = ClipboardOptimizer(
                pasteboard: pasteboard, engine: engine, metadata: MetadataPolicy(), history: setup.history,
                copies: ShrunkCopyStore(directory: folder.appending(path: "Copies")), encoders: EncoderSwitches(),
                keepAwake: KeepAwake(activity: swap)
            )

            let outcome = await optimizer.runAutomatic(sourceApp: "com.apple.finder", rules: ClipboardRules(), quality: .balanced)

            #expect(swap.swapped)
            var info = stat()
            #expect(lstat(file.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK)
            #expect(outcome == .skipped(.fileNotAvailable))
            #expect(engine.requests.isEmpty)
            #expect(await pasteboard.writeCount == 0)
            #expect(try Data(contentsOf: other) == Self.mp4)
        }
    }

    /// A copied video replaced by a named pipe with no writer after its first bytes were read
    /// (#299): the run ends without waiting for a writer, the helper is not called, and the
    /// clipboard stays.
    @Test func aCopiedVideoReplacedByANamedPipeIsSkippedWithoutBlocking() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Clip.mov", Self.movie)
            let swap = SwappingSystemActivity {
                try? FileManager.default.removeItem(at: file)
                _ = file.withUnsafeFileSystemRepresentation { mkfifo($0!, 0o600) }
            }
            let pasteboard = FakePasteboard(files: [file])
            let engine = VideoEngine(writes: Self.shrunk)
            let optimizer = ClipboardOptimizer(
                pasteboard: pasteboard, engine: engine, metadata: MetadataPolicy(), history: setup.history,
                copies: ShrunkCopyStore(directory: folder.appending(path: "Copies")), encoders: EncoderSwitches(),
                keepAwake: KeepAwake(activity: swap)
            )

            let outcome = await optimizer.runAutomatic(sourceApp: "com.apple.finder", rules: ClipboardRules(), quality: .balanced)

            #expect(swap.swapped)
            var info = stat()
            #expect(lstat(file.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFIFO)
            #expect(outcome == .skipped(.fileNotAvailable))
            #expect(engine.requests.isEmpty)
            #expect(await pasteboard.writeCount == 0)
        }
    }
}

/// A system activity that runs `swap` once, at its first `begin`: when a copied video's shrink
/// starts, after its first bytes were read (#299).
final class SwappingSystemActivity: SystemActivity, @unchecked Sendable {
    private let swap: @Sendable () -> Void
    private let done = Mutex(false)
    var swapped: Bool { done.withLock { $0 } }

    init(_ swap: @escaping @Sendable () -> Void) {
        self.swap = swap
    }

    func begin(reason: String) {
        let first = done.withLock { done in
            defer { done = true }
            return !done
        }
        if first { swap() }
    }

    func end() {}
}

/// Shrinks videos only: writes `writes` to the output and answers as `answer` says.
final class VideoEngine: Engine, @unchecked Sendable {
    enum Answer: Sendable {
        /// The bytes are written, and reported as a smaller video.
        case shrunk
        /// Nothing is written: the video stays as it is.
        case unchanged
        /// The bytes are written and reported, though they are not smaller.
        case larger
    }

    struct Request: Sendable {
        let input: Data
        let type: ImageType
        let quality: QualityPreset
        let metadata: MetadataPolicy
    }

    private let writes: Data
    private let answer: Answer
    private let received = Mutex<[Request]>([])

    init(writes: Data, answer: Answer = .shrunk) {
        self.writes = writes
        self.answer = answer
    }

    var requests: [Request] { received.withLock { $0 } }

    func shrinkVideo(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset, metadata: MetadataPolicy
    ) async throws(EngineFailure) -> VideoOutcome {
        let data = (try? input.readToEnd()) ?? Data()
        received.withLock { $0.append(Request(input: data, type: type, quality: quality, metadata: metadata)) }
        if answer == .unchanged { return .unchanged(.alreadyOptimal, VideoFacts(duration: 1, isHDR: false)) }
        try? output.write(contentsOf: writes)
        return .shrunk(VideoResult(
            size: writes.count, codec: "hvc1", scores: [95], duration: 1, width: 1920, height: 1080, hasAudio: true
        ))
    }

    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> OptimizeOutcome {
        throw .rejected("images are not this engine's")
    }

    func optimizeFast(_ image: Data, metadata: MetadataPolicy, encoders: EncoderSwitches) async throws(EngineFailure) -> OptimizeOutcome {
        throw .rejected("images are not this engine's")
    }

    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> Data {
        throw .rejected("images are not this engine's")
    }

    func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        throw .rejected("images are not this engine's")
    }

    func fit(
        _ image: Data, under maxBytes: Int, as format: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        encoders: EncoderSwitches
    ) async throws(EngineFailure) -> FitOutcome {
        throw .rejected("images are not this engine's")
    }
}

/// Encodes a video as the helper does, until the task is cancelled (#133): writes part of a
/// result to the output, then waits, and fails as cancelled, as `XPCEngine` does on Cancel.
final class EncodesUntilCancelled: Engine, @unchecked Sendable {
    private let output = Mutex<URL?>(nil)

    /// The file the encode writes into, once it has started writing.
    var temporaryFile: URL? { output.withLock { $0 } }

    func shrinkVideo(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset, metadata: MetadataPolicy
    ) async throws(EngineFailure) -> VideoOutcome {
        try? output.write(contentsOf: Data(repeating: 3, count: 500))
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let url = fcntl(output.fileDescriptor, F_GETPATH, &path) == 0 ? URL(filePath: String(cString: path)) : nil
        self.output.withLock { $0 = url }
        try? await Task.sleep(for: InProcessHelper.hangGuard)
        throw .cancelled
    }

    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> OptimizeOutcome {
        throw .rejected("images are not this engine's")
    }

    func optimizeFast(_ image: Data, metadata: MetadataPolicy, encoders: EncoderSwitches) async throws(EngineFailure) -> OptimizeOutcome {
        throw .rejected("images are not this engine's")
    }

    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> Data {
        throw .rejected("images are not this engine's")
    }

    func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        throw .rejected("images are not this engine's")
    }

    func fit(
        _ image: Data, under maxBytes: Int, as format: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        encoders: EncoderSwitches
    ) async throws(EngineFailure) -> FitOutcome {
        throw .rejected("images are not this engine's")
    }
}

/// Real bookmarks; records the system activity's events when the backup first asks for access
/// to a file, as the result is placed.
final class ActivityAtAccess: BackupFileAccess, Sendable {
    private let real = SecurityScopedFileAccess()
    private let activity: FakeSystemActivity
    private let seen = Mutex<[String]?>(nil)

    init(_ activity: FakeSystemActivity) { self.activity = activity }

    var eventsAtAccess: [String]? { seen.withLock { $0 } }

    func bookmark(for file: URL) throws -> Data { try real.bookmark(for: file) }
    func resolve(_ bookmark: Data) -> URL? { real.resolve(bookmark) }
    func resolveAllowingStale(_ bookmark: Data) -> (url: URL, isStale: Bool)? { real.resolveAllowingStale(bookmark) }
    func withAccess<T>(to file: URL, _ body: () throws -> T) rethrows -> T {
        let events = activity.events
        seen.withLock { if $0 == nil { $0 = events } }
        return try body()
    }
}

/// A pasteboard that records the system activity's events when files are written to it, as a
/// copied video's result is placed.
final class ActivityAtWrite: Pasteboard, Sendable {
    private let real: FakePasteboard
    private let activity: FakeSystemActivity
    private let seen = Mutex<[String]?>(nil)

    init(_ real: FakePasteboard, _ activity: FakeSystemActivity) {
        self.real = real
        self.activity = activity
    }

    var eventsAtWrite: [String]? { seen.withLock { $0 } }

    var changeCount: Int { get async { await real.changeCount } }
    func itemTypes() async -> (types: [[String]], changeCount: Int) { await real.itemTypes() }
    func readImage() async -> ClipboardImage? { await real.readImage() }
    func replaceImage(_ data: Data, type: ImageType, promising: PromisedFormats?, ifChangeCountIs changeCount: Int) async -> Int? {
        await real.replaceImage(data, type: type, promising: promising, ifChangeCountIs: changeCount)
    }
    func readContents() async -> PasteboardContents? { await real.readContents() }
    func writeContents(_ items: [[PasteboardEntry]], ifChangeCountIs changeCount: Int) async -> Int? {
        await real.writeContents(items, ifChangeCountIs: changeCount)
    }
    func fileURLs() async -> (urls: [URL], changeCount: Int) { await real.fileURLs() }
    func writeFiles(_ copies: [Int: ShrunkFile], ifChangeCountIs changeCount: Int) async -> Int? {
        let events = activity.events
        seen.withLock { if $0 == nil { $0 = events } }
        return await real.writeFiles(copies, ifChangeCountIs: changeCount)
    }
}
