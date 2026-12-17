import AppKit
import Foundation
@testable import ScrunchCore
import ScrunchServiceProtocol
import Synchronization
import Testing

/// Files dropped on the menu bar icon (#103): each PNG or JPEG shrinks in place, in the same
/// file, after a backup of its original, and only when it gets smaller.
@Suite struct DroppedFileShrinkerTests {
    /// The backups and History in `folder/Store`, the dropped files in `folder`.
    private struct Setup {
        let folder: URL
        let backups: BackupStore
        let history: HistoryStore

        init(_ folder: URL, retention: HistoryRetention = .sevenDays) {
            self.folder = folder
            backups = BackupStore(directory: folder.appending(path: "Store/Backups"))
            history = HistoryStore(
                directory: folder.appending(path: "Store/History"), limits: HistoryLimits(retention: retention, maximumSize: 500_000_000),
                backups: backups, copies: ShrunkCopyStore(directory: folder.appending(path: "Store/Copies"))
            )
        }

        func shrinker(
            engine: any Engine = LocalEngine(), write: @escaping @Sendable (Data, URL) throws -> Void = DroppedFileShrinker.writeInPlace,
            access: any BackupFileAccess = SecurityScopedFileAccess(),
            cancelWaitsForAWrite: @escaping @Sendable () -> Void = {}
        ) -> DroppedFileShrinker {
            DroppedFileShrinker(
                engine: engine, backups: backups, history: history, write: write, access: access,
                cancelWaitsForAWrite: cancelWaitsForAWrite
            )
        }

        /// A file named `name` in the folder, holding `data`.
        func file(_ name: String, _ data: Data) throws -> URL {
            let file = folder.appending(path: name)
            try data.write(to: file)
            return file
        }
    }

    private func drop(_ urls: [URL], on shrinker: DroppedFileShrinker) async -> DroppedFileShrinker.Result {
        await shrinker.enqueue(urls, quality: .balanced, metadata: MetadataPolicy()).value
    }

    @Test func aSmallerResultOverwritesTheFileInPlaceAfterABackup() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            let before = try #require(inode(of: file))
            let backedUpAtWrite = Mutex<Data?>(nil)
            let shrinker = setup.shrinker { data, url in
                // The backup's original is on disk before the file is written.
                let backup = folders(in: setup.backups.directory).first.map {
                    setup.backups.directory.appending(path: $0).appending(path: "original")
                }
                backedUpAtWrite.withLock { $0 = backup.flatMap { try? Data(contentsOf: $0) } }
                try DroppedFileShrinker.writeInPlace(data, into: url)
            }

            let result = await drop([file], on: shrinker)

            let written = try Data(contentsOf: file)
            #expect(written.count < Fixture.compressible.count)
            #expect(written.starts(with: [0x89, 0x50, 0x4E, 0x47]))
            #expect(inode(of: file) == before)
            #expect(backedUpAtWrite.withLock { $0 } == Fixture.compressible)
            guard case let .replaced(beforeSize, afterSize, entry, _, _) = result.outcome else {
                Issue.record("expected replaced, got \(result.outcome)")
                return
            }
            #expect(beforeSize == Fixture.compressible.count)
            #expect(afterSize == written.count)
            #expect(entry != nil)
            #expect(result.userFileRuns.count == 1)
        }
    }

    /// A shrunk file keeps its Finder tags, creation date, modification date and Date Added (#110).
    @Test func aShrunkFileKeepsItsTagsAndDates() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            try tagAndBackDate(file)
            let before = try FinderAttributes(of: file)

            let result = await drop([file], on: setup.shrinker())

            guard case .replaced = result.outcome else {
                Issue.record("expected replaced, got \(result.outcome)")
                return
            }
            #expect(try FinderAttributes(of: file) == before)
        }
    }

    /// With "Keep file dates and tags" off, the modification date is the time of the write (#110).
    @Test func withKeepingDatesOffTheModificationDateIsTheWriteTime() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            try tagAndBackDate(file)
            let start = Date()

            _ = await setup.shrinker().enqueue(
                [file], quality: .balanced, metadata: MetadataPolicy(), encoders: EncoderSwitches(),
                keepFileAttributes: false
            ).value

            let modified = try #require(try FinderAttributes(of: file).modified)
            #expect(modified >= start.addingTimeInterval(-1))
        }
    }

    /// An HDR image that gets smaller and stays HDR (#171) is written over its file like any
    /// other image, and recorded with its real sizes, HDR kept.
    @Test func aSmallerHDRImageOverwritesTheFile() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("HDR.jpg", Fixture.photoJPEG)
            let blanked = Data(repeating: 7, count: Fixture.photoJPEG.count)
            let shrunk = Fixture.photoJPEG.prefix(Fixture.photoJPEG.count / 2)
            let engine = HDRFileEngine(hdr: Fixture.photoJPEG, answer: .hdrShrunk(shrunk), fast: .hdrMetadataRemoved(blanked))

            let result = await drop([file], on: setup.shrinker(engine: engine))
            await setup.history.finishWrites()

            #expect(try Data(contentsOf: file) == shrunk)
            let entry = try #require(result.outcome.historyEntry, "expected an entry, got \(result.outcome)")
            #expect(result.outcome == .replaced(before: Fixture.photoJPEG.count, after: shrunk.count, historyEntry: entry, hdr: .kept))
            #expect(result.userFileRuns.count == 1)
            let recorded = try #require(await setup.history.entry(entry))
            #expect(recorded.hdr == .kept)
            #expect(recorded.optimizedSize == shrunk.count)
        }
    }

    /// "Pure-Rust PNG compression" (#183) reaches both tiers' engine requests, on or off.
    @Test(arguments: [true, false])
    func pureRustPNGCompressionReachesBothTiers(pureRustPNG: Bool) async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Screenshot.png", Fixture.compressible)
            let smaller = Fixture.compressible.prefix(Fixture.compressible.count / 2)
            let engine = TwoTierEngine(fast: .changed(smaller, transparent: false), final: .changed(smaller, transparent: false))

            _ = await setup.shrinker(engine: engine)
                .enqueue([file], options: DroppedFileShrinker.Options(
                    quality: .balanced, metadata: MetadataPolicy(), encoders: EncoderSwitches(pureRustPNG: pureRustPNG), destination: .inPlace
                )).value

            #expect(await engine.pureRustPNG == [pureRustPNG, pureRustPNG])
        }
    }

    /// A drop and Shrink with Scrunch (#107) both enqueue with `Settings`: each request gets
    /// its preset, metadata policy, "Shrink HDR images", "Pure-Rust PNG compression" and "Own PNG
    /// quantizer", and the file goes where Save shrunk files says, with "Keep file dates and
    /// tags".
    @Test func settingsReachEveryEngineRequest() async throws {
        let name = "scrunch-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = Settings(defaults: defaults)
        settings.quality = .smallest
        settings.keepOtherMetadata = true
        settings.removeLocation = false
        settings.shrinkHDRImages = false
        settings.pureRustPNGCompression = true
        settings.ownPNGQuantizer = true
        settings.pureRustJPEG = true
        settings.keepFileDatesAndTags = true
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Screenshot.png", Fixture.compressible)
            let modified = Date(timeIntervalSince1970: 1_000_000_000)
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
            let (output, destination) = try outputFolder("Out", in: folder)
            settings.destination = destination
            let smaller = Fixture.compressible.prefix(Fixture.compressible.count / 2)
            let engine = TwoTierEngine(fast: .changed(smaller, transparent: false), final: .changed(smaller, transparent: false))

            _ = await setup.shrinker(engine: engine).enqueue([file], settings: settings).value

            let metadata = MetadataPolicy(removeLocation: false, keepOther: true)
            #expect(await engine.finalQuality == [.smallest])
            #expect(await engine.finalShrinkHDR == [false])
            #expect(await engine.metadata == [metadata, metadata])
            #expect(await engine.pureRustPNG == [true, true])
            #expect(await engine.ownPNGQuantizer == [true])
            #expect(await engine.pureRustJPEG == [true])
            // Save shrunk files and "Keep file dates and tags" (#109, #110): the new file is in
            // the output folder, with its original's modification date.
            let written = output.appending(path: "Screenshot.png")
            #expect(try Data(contentsOf: written) == smaller)
            #expect(try Data(contentsOf: file) == Fixture.compressible)
            let writtenDate = try written.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            #expect(writtenDate == modified)
        }
    }

    /// A new image in a **Watched folder** (#108) is written in place, after a backup, even when
    /// Save shrunk files has an output folder chosen; the folder gets nothing.
    @Test func aWatchedFileIsWrittenInPlaceEvenWithAnOutputFolderChosen() async throws {
        let name = "scrunch-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = Settings(defaults: defaults)
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Screenshot.png", Fixture.compressible)
            let (output, destination) = try outputFolder("Out", in: folder)
            settings.destination = destination

            let result = await setup.shrinker().enqueue([file], settings: settings, alwaysInPlace: true).value

            #expect(try Data(contentsOf: file).count < Fixture.compressible.count)
            #expect(folders(in: setup.backups.directory).count == 1)
            #expect(try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty)
            #expect(result.userFileRuns.count == 1)
        }
    }

    /// ⌘ while dropping (#209), files saved in place: the drop goes to the output folder last
    /// chosen, and the original stays. The setting does not change.
    @Test func aDropWithCommandGoesToTheOutputFolderWhileSavingInPlace() async throws {
        try await withSettings { settings in
            try await withTemporaryFolder { folder in
                let setup = Setup(folder)
                let file = try setup.file("Screenshot.png", Fixture.compressible)
                let (output, destination) = try outputFolder("Out", in: folder)
                settings.destination = destination
                settings.destination = .inPlace

                let result = await setup.shrinker().enqueue(
                    [file], settings: settings, commandHeld: true, outputFolder: settings.outputFolder
                ).value

                #expect(try Data(contentsOf: file) == Fixture.compressible)
                #expect(try Data(contentsOf: output.appending(path: "Screenshot.png")).count < Fixture.compressible.count)
                #expect(result.userFileRuns.count == 1)
                #expect(settings.destination == .inPlace)
            }
        }
    }

    /// ⌘ while dropping (#209), files saved in the output folder: the drop shrinks in place after
    /// a backup, the folder gets nothing, and Undo puts the original back.
    @Test func aDropWithCommandShrinksInPlaceWhileSavingToTheFolder() async throws {
        try await withSettings { settings in
            try await withTemporaryFolder { folder in
                let setup = Setup(folder)
                let file = try setup.file("Screenshot.png", Fixture.compressible)
                let (output, destination) = try outputFolder("Out", in: folder)
                settings.destination = destination

                let result = await setup.shrinker().enqueue(
                    [file], settings: settings, commandHeld: true, outputFolder: settings.outputFolder
                ).value

                #expect(try Data(contentsOf: file).count < Fixture.compressible.count)
                #expect(folders(in: setup.backups.directory).count == 1)
                #expect(try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty)
                #expect(settings.destination == destination)
                await setup.history.finishWrites()

                let undo = await setup.history.undo(result.userFileRuns, to: FakePasteboard(png: Fixture.minimal)) { false }

                #expect(undo == .restoredInFile)
                #expect(try Data(contentsOf: file) == Fixture.compressible)
            }
        }
    }

    /// ⌘ while dropping (#209), files saved in place, and the output folder last chosen is gone
    /// since: the drop shrinks in place, as with no key, and is not skipped.
    @Test func aDropWithCommandShrinksInPlaceWhenTheOutputFolderIsGone() async throws {
        try await withSettings { settings in
            try await withTemporaryFolder { folder in
                let setup = Setup(folder)
                let file = try setup.file("Screenshot.png", Fixture.compressible)
                let (output, destination) = try outputFolder("Out", in: folder)
                settings.destination = destination
                settings.destination = .inPlace
                try FileManager.default.removeItem(at: output)

                let result = await setup.shrinker().enqueue(
                    [file], settings: settings, commandHeld: true, outputFolder: settings.outputFolder
                ).value

                #expect(result.outcome != .skipped(.outputFolderNotFound))
                #expect(try Data(contentsOf: file).count < Fixture.compressible.count)
                #expect(folders(in: setup.backups.directory).count == 1)
            }
        }
    }

    /// Shrink with Scrunch (#107) takes no ⌘ (#209): files saved in place stay in place, also
    /// with an output folder chosen before.
    @Test func filesSentByShrinkWithScrunchIgnoreCommandAndFollowTheSetting() async throws {
        try await withSettings { settings in
            try await withTemporaryFolder { folder in
                let setup = Setup(folder)
                let file = try setup.file("Screenshot.png", Fixture.compressible)
                let (output, destination) = try outputFolder("Out", in: folder)
                settings.destination = destination
                settings.destination = .inPlace

                _ = await setup.shrinker().enqueue([file], settings: settings).value

                #expect(try Data(contentsOf: file).count < Fixture.compressible.count)
                #expect(try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty)
            }
        }
    }

    /// Settings in a private suite, removed after `body`.
    private func withSettings(_ body: (Settings) async throws -> Void) async throws {
        let name = "scrunch-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try await body(Settings(defaults: defaults))
    }

    /// "Own PNG quantizer" (#184) reaches the final search, on or off.
    @Test(arguments: [true, false])
    func ownPNGQuantizerReachesTheFinalSearch(ownPNGQuantizer: Bool) async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Screenshot.png", Fixture.compressible)
            let smaller = Fixture.compressible.prefix(Fixture.compressible.count / 2)
            let engine = TwoTierEngine(fast: .changed(smaller, transparent: false), final: .changed(smaller, transparent: false))

            _ = await setup.shrinker(engine: engine)
                .enqueue([file], options: DroppedFileShrinker.Options(
                    quality: .balanced, metadata: MetadataPolicy(), encoders: EncoderSwitches(ownPNGQuantizer: ownPNGQuantizer), keepFileAttributes: true, destination: .inPlace
                )).value

            #expect(await engine.ownPNGQuantizer == [ownPNGQuantizer])
        }
    }

    /// "Pure-Rust JPEG encoder" (#186) reaches the final search, on or off.
    @Test(arguments: [true, false])
    func pureRustJPEGReachesTheFinalSearch(pureRustJPEG: Bool) async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.jpg", Fixture.photoJPEG)
            let smaller = Fixture.photoJPEG.prefix(Fixture.photoJPEG.count / 2)
            let engine = TwoTierEngine(fast: .changed(smaller, transparent: false), final: .changed(smaller, transparent: false))

            _ = await setup.shrinker(engine: engine)
                .enqueue([file], options: DroppedFileShrinker.Options(
                    quality: .balanced, metadata: MetadataPolicy(), encoders: EncoderSwitches(pureRustJPEG: pureRustJPEG), keepFileAttributes: true, destination: .inPlace
                )).value

            #expect(await engine.pureRustJPEG == [pureRustJPEG])
        }
    }

    /// With "Shrink HDR images" off (#171), an HDR image that would get smaller is not written,
    /// as before #171.
    @Test func withShrinkHDRImagesOffASmallerHDRImageLeavesTheFileAsItIs() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("HDR.jpg", Fixture.photoJPEG)
            let blanked = Data(repeating: 7, count: Fixture.photoJPEG.count)
            let shrunk = Fixture.photoJPEG.prefix(Fixture.photoJPEG.count / 2)
            let engine = HDRFileEngine(hdr: Fixture.photoJPEG, answer: .hdrShrunk(shrunk), fast: .hdrMetadataRemoved(blanked))

            let result = await setup.shrinker(engine: engine)
                .enqueue([file], quality: .balanced, metadata: MetadataPolicy(), encoders: EncoderSwitches(shrinkHDR: false)).value

            #expect(try Data(contentsOf: file) == Fixture.photoJPEG)
            #expect(result.outcome == .unchanged(size: Fixture.photoJPEG.count, reason: .hdr))
            #expect(result.userFileRuns.isEmpty)
        }
    }

    @Test func aFileThatDoesNotGetSmallerKeepsItsBytesAndModificationDate() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Tiny.png", Fixture.minimal)
            let date = Date(timeIntervalSince1970: 1_000_000_000)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path(percentEncoded: false))

            let result = await drop([file], on: setup.shrinker())

            #expect(result.outcome == .unchanged(size: Fixture.minimal.count, reason: .alreadyOptimal))
            #expect(result.userFileRuns.isEmpty)
            #expect(try Data(contentsOf: file) == Fixture.minimal)
            let modified = try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))[.modificationDate] as? Date
            #expect(modified == date)
            #expect(folders(in: setup.backups.directory).isEmpty)
        }
    }

    /// A folder, a non-image, an unsupported image and an unreadable file each give the skip
    /// reason a copied file gets, and nothing is written.
    @Test(arguments: [
        ("folder", SkipReason.folder),
        ("text", SkipReason.notImageFile),
        ("bmp", SkipReason.unsupportedImage),
        ("unreadable", SkipReason.fileNotAvailable),
    ])
    func anUnsupportedItemIsSkippedWithItsReason(_ kind: String, _ reason: SkipReason) async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let item: URL
            switch kind {
            case "folder":
                item = folder.appending(path: "Photos", directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: item, withIntermediateDirectories: false)
                try Fixture.compressible.write(to: item.appending(path: "Inside.png"))
            case "text": item = try setup.file("Notes.txt", Data("hello".utf8))
            case "bmp": item = try setup.file("Scan.bmp", Data("BM".utf8))
            default:
                item = try setup.file("Locked.png", Fixture.compressible)
                try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: item.path(percentEncoded: false))
            }
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: item.path(percentEncoded: false)) }

            let result = await drop([item], on: setup.shrinker())

            #expect(result.outcome == .skipped(reason))
            #expect(result.userFileRuns.isEmpty)
            #expect(folders(in: setup.backups.directory).isEmpty)
            if kind == "folder" {
                #expect(try Data(contentsOf: item.appending(path: "Inside.png")) == Fixture.compressible)
            }
        }
    }

    @Test func threeFilesRunInDropOrder() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let inputs = [Fixture.photoJPEG, Fixture.compressible, try Fixture.transparentPNG]
            let files = try inputs.enumerated().map { try setup.file("File \($0.offset).\($0.element.first == 0xFF ? "jpg" : "png")", $0.element) }
            let engine = RecordingEngine()

            let result = await drop(files, on: setup.shrinker(engine: engine))

            #expect(engine.optimized == inputs)
            guard case let .filesReplaced(shrunk, count, _, _) = result.outcome else {
                Issue.record("expected filesReplaced, got \(result.outcome)")
                return
            }
            #expect(count == 3)
            #expect(shrunk == result.userFileRuns.count)
        }
    }

    /// A drop during a run waits for it, then runs: it does not cancel the first.
    @Test func aSecondDropQueuesBehindTheFirst() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let first = try setup.file("First.png", Fixture.compressible)
            let second = try setup.file("Second.jpg", Fixture.photoJPEG)
            let engine = RecordingEngine(holdFirstCall: true)
            let shrinker = setup.shrinker(engine: engine)

            let firstRun = shrinker.enqueue([first], quality: .balanced, metadata: MetadataPolicy())
            await engine.firstCallStarted()
            let secondRun = shrinker.enqueue([second], quality: .balanced, metadata: MetadataPolicy())
            // Time for the second drop to start, if it did not wait.
            try await Task.sleep(for: .milliseconds(200))
            #expect(engine.optimized == [Fixture.compressible])
            engine.release()

            let results = await (firstRun.value, secondRun.value)

            #expect(engine.optimized == [Fixture.compressible, Fixture.photoJPEG])
            #expect(results.0.userFileRuns.count == 1)
            #expect(results.1.userFileRuns.count == 1)
            #expect(try Data(contentsOf: first).count < Fixture.compressible.count)
            #expect(try Data(contentsOf: second).count < Fixture.photoJPEG.count)
        }
    }

    /// The user's Cancel (#172) during a drop: the file in progress is not written, even with a
    /// smaller fast result, and no file after it, in its drop or a queued one, is shrunk.
    /// Both drops report the files left as they were, not the clipboard (#175).
    @Test func cancelLeavesTheFileInProgressAndSkipsTheQueue() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let inProgress = try setup.file("First.png", Fixture.compressible)
            let next = try setup.file("Next.jpg", Fixture.photoJPEG)
            let queued = try setup.file("Queued.png", Fixture.compressible)
            let engine = RecordingEngine(holdFirstCall: true)
            let shrinker = setup.shrinker(engine: engine)

            let firstRun = shrinker.enqueue([inProgress, next], quality: .balanced, metadata: MetadataPolicy())
            let queuedRun = shrinker.enqueue([queued], quality: .balanced, metadata: MetadataPolicy())
            await engine.firstCallStarted()
            shrinker.cancel()
            engine.release()
            let results = await (firstRun.value, queuedRun.value)

            #expect(engine.optimized == [Fixture.compressible])
            #expect(try Data(contentsOf: inProgress) == Fixture.compressible)
            #expect(try Data(contentsOf: next) == Fixture.photoJPEG)
            #expect(try Data(contentsOf: queued) == Fixture.compressible)
            #expect(results.0.outcome == .filesCancelled && results.0.userFileRuns.isEmpty)
            #expect(results.1.outcome == .filesCancelled && results.1.userFileRuns.isEmpty)
            #expect(folders(in: setup.backups.directory).isEmpty)
        }
    }

    /// A Cancel never lands between the check for it and the write (#172): one that comes while a
    /// file is written waits for that write, and once it returns nothing more is written.
    @Test func cancelDuringAWriteWaitsForItThenNothingMoreIsWritten() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let first = try setup.file("First.png", Fixture.compressible)
            let second = try setup.file("Second.png", Fixture.compressible)
            let smaller = Fixture.compressible.prefix(Fixture.compressible.count / 2)
            let (writing, release) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
            let cancelReturned = DispatchSemaphore(value: 0)
            let writes = Mutex(0)
            let firstWritten = Mutex(false)
            // The second file's final search waits until Cancel returns, so the run never reaches
            // the second write before the Cancel, however slowly the Cancel's thread starts (#192).
            let engine = TwoTierEngine(
                fast: .changed(smaller, transparent: false), final: .changed(smaller, transparent: false),
                beforeFinal: { if writes.withLock({ $0 }) > 0 { await wait(cancelReturned) } }
            )
            // The first write goes on once Cancel is blocked by it, or once Cancel has returned
            // without waiting: then the write ends after Cancel returned, and the test fails.
            let shrinker = setup.shrinker(
                engine: engine,
                write: { data, url in
                    let number = writes.withLock { $0 += 1; return $0 }
                    if number == 1 {
                        writing.signal()
                        release.wait()
                    }
                    try DroppedFileShrinker.writeInPlace(data, into: url)
                    if number == 1 { firstWritten.withLock { $0 = true } }
                },
                cancelWaitsForAWrite: { release.signal() }
            )

            let run = shrinker.enqueue([first, second], quality: .balanced, metadata: MetadataPolicy())
            await wait(writing)
            let returnedAfterTheWrite = Mutex(false)
            DispatchQueue.global().async {
                shrinker.cancel()
                returnedAfterTheWrite.withLock { $0 = firstWritten.withLock { $0 } }
                release.signal()
                cancelReturned.signal()
            }
            let result = await run.value

            #expect(returnedAfterTheWrite.withLock { $0 })
            #expect(try Data(contentsOf: first) == smaller)
            #expect(try Data(contentsOf: second) == Fixture.compressible)
            #expect(result.userFileRuns.count == 1)
            #expect(writes.withLock { $0 } == 1)
        }
    }

    @Test func aDropAfterCancelRuns() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Later.png", Fixture.compressible)
            let shrinker = setup.shrinker()
            shrinker.cancel()

            let result = await drop([file], on: shrinker)

            #expect(result.userFileRuns.count == 1)
            #expect(try Data(contentsOf: file).count < Fixture.compressible.count)
        }
    }

    @Test func aFailedWriteLeavesTheOriginalBytes() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            struct DiskFull: Error {}
            let shrinker = setup.shrinker { data, url in
                // Part of the bytes, then a failure.
                try DroppedFileShrinker.writeInPlace(data.prefix(10), into: url)
                throw DiskFull()
            }

            let result = await drop([file], on: shrinker)

            #expect(try Data(contentsOf: file) == Fixture.compressible)
            #expect(result.userFileRuns.isEmpty)
            guard case .failed = result.outcome else {
                Issue.record("expected failed, got \(result.outcome)")
                return
            }
        }
    }

    /// Also with Keep history Off, when only Undo keeps the backups.
    @Test(arguments: [HistoryRetention.sevenDays, .off])
    func undoPutsEveryOriginalBackByteForByte(_ retention: HistoryRetention) async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder, retention: retention)
            let inputs = [Fixture.compressible, Fixture.photoJPEG]
            let files = try inputs.enumerated().map { try setup.file("File \($0.offset).\($0.element.first == 0xFF ? "jpg" : "png")", $0.element) }
            let inodes = files.map(inode(of:))
            let result = await drop(files, on: setup.shrinker())
            #expect(result.userFileRuns.count == 2)
            await setup.history.finishWrites()

            let undo = await setup.history.undo(result.userFileRuns, to: FakePasteboard(png: Fixture.minimal)) { false }

            #expect(undo == .restoredInFile)
            #expect(try files.map { try Data(contentsOf: $0) } == inputs)
            #expect(files.map(inode(of:)) == inodes)
        }
    }

    /// With Keep history Off, a clipboard run that records between two files of a drop does not
    /// take the drop's backups: Undo of the drop still puts every original back.
    @Test func aClipboardRunDuringADropKeepsTheDropsBackupsForUndo() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder, retention: .off)
            let inputs = [Fixture.compressible, Fixture.photoJPEG]
            let files = try inputs.enumerated().map { try setup.file("File \($0.offset).\($0.element.first == 0xFF ? "jpg" : "png")", $0.element) }
            let writes = Mutex(0)
            let shrinker = setup.shrinker { data, url in
                // Between the drop's first and second file, a clipboard run records.
                if writes.withLock({ $0 += 1; return $0 }) == 2 {
                    setup.history.recordLater(
                        original: Fixture.compressible, originalType: .png, optimized: Fixture.minimal, optimizedType: .png,
                        preset: .balanced
                    )
                }
                try DroppedFileShrinker.writeInPlace(data, into: url)
            }

            let result = await drop(files, on: shrinker)
            await setup.history.finishWrites()
            #expect(result.userFileRuns.count == 2)

            let undo = await setup.history.undo(result.userFileRuns, to: FakePasteboard(png: Fixture.minimal)) { false }

            #expect(undo == .restoredInFile)
            #expect(try files.map { try Data(contentsOf: $0) } == inputs)
        }
    }

    /// Undo of a drop where two files changed or went since: the one left as Scrunch wrote it
    /// gets its original back, and both other originals go on the clipboard together, as new
    /// files. The result says how many went each way.
    @Test func undoPutsEveryOriginalItCannotRestoreOnTheClipboardTogether() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let inputs = [Fixture.compressible, Fixture.photoJPEG, try Fixture.transparentPNG]
            let files = try inputs.enumerated().map { try setup.file("File \($0.offset).\($0.element.first == 0xFF ? "jpg" : "png")", $0.element) }
            let result = await drop(files, on: setup.shrinker())
            #expect(result.userFileRuns.count == 3)
            await setup.history.finishWrites()
            try DroppedFileShrinker.writeInPlace(Data("edited".utf8), into: files[0])
            try FileManager.default.removeItem(at: files[1])
            let pasteboard = FakePasteboard(png: Fixture.minimal)

            let undo = await setup.history.undo(result.userFileRuns, to: pasteboard) { false }

            #expect(undo == .restoredFiles(inFile: 1, onClipboard: 2, lost: 0))
            #expect(undo.putsNewFile)
            #expect(try Data(contentsOf: files[0]) == Data("edited".utf8))
            #expect(try Data(contentsOf: files[2]) == inputs[2])
            let items = await pasteboard.contents ?? []
            let urls = items.compactMap { item in
                item.first.flatMap { URL(string: String(decoding: $0.data, as: UTF8.self)) }
            }
            #expect(urls.count == 2)
            #expect(try urls.map { try Data(contentsOf: $0) } == [inputs[0], inputs[1]])
        }
    }

    // MARK: Save shrunk files in a folder you choose (#109)

    /// A folder named `name` in `folder`, and the bookmark Settings keeps for it.
    private func outputFolder(_ name: String, in folder: URL) throws -> (URL, ShrunkFileDestination) {
        let output = folder.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        return (output, .folder(bookmark: try SecurityScopedFileAccess().bookmark(for: output)))
    }

    private func drop(
        _ urls: [URL], on shrinker: DroppedFileShrinker, to destination: ShrunkFileDestination, keepFileAttributes: Bool = true
    ) async -> DroppedFileShrinker.Result {
        let options = DroppedFileShrinker.Options(
            quality: .balanced, metadata: MetadataPolicy(), encoders: EncoderSwitches(),
            keepFileAttributes: keepFileAttributes, destination: destination
        )
        return await shrinker.enqueue(urls, options: options).value
    }

    @Test func aFolderGetsTheShrunkFileUnderItsNameAndTheOriginalStays() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            let (output, destination) = try outputFolder("Out", in: folder)

            let result = await drop([file], on: setup.shrinker(), to: destination)

            #expect(try Data(contentsOf: file) == Fixture.compressible)
            let written = try Data(contentsOf: output.appending(path: "Photo.png"))
            #expect(written.count < Fixture.compressible.count)
            #expect(written.starts(with: [0x89, 0x50, 0x4E, 0x47]))
            #expect(folders(in: output) == ["Photo.png"])
            guard case let .replaced(_, afterSize, entry, _, _) = result.outcome else {
                Issue.record("expected replaced, got \(result.outcome)")
                return
            }
            #expect(afterSize == written.count)
            #expect(entry != nil)
            #expect(result.userFileRuns.count == 1)
        }
    }

    /// With "Keep file dates and tags" on (#110), the new file gets its original's Finder tags,
    /// creation date and modification date; its Date Added is its own. Restore still finds it as
    /// Scrunch left it, and deletes it.
    @Test func aNewFileInTheFolderGetsTheOriginalsTagsAndDates() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            try tagAndBackDate(file)
            let source = try FinderAttributes(of: file)
            let (output, destination) = try outputFolder("Out", in: folder)

            let result = await drop([file], on: setup.shrinker(), to: destination)

            let copy = try FinderAttributes(of: output.appending(path: "Photo.png"))
            #expect(copy.tags == source.tags)
            #expect(copy.created == source.created)
            #expect(copy.modified == source.modified)
            #expect(copy.added != source.added)
            #expect(try FinderAttributes(of: file) == source)
            await setup.history.finishWrites()
            let undo = await setup.history.undo(result.userFileRuns, to: FakePasteboard(png: Fixture.minimal)) { false }
            #expect(undo == .restoredInFile)
            #expect(folders(in: output).isEmpty)
        }
    }

    /// With "Keep file dates and tags" off (#110), the new file gets no tags and its own dates.
    @Test func withKeepingDatesOffANewFileInTheFolderGetsNoTagsAndItsOwnDates() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            try tagAndBackDate(file)
            let (output, destination) = try outputFolder("Out", in: folder)
            let start = Date()

            _ = await drop([file], on: setup.shrinker(), to: destination, keepFileAttributes: false)

            let copy = try FinderAttributes(of: output.appending(path: "Photo.png"))
            #expect(copy.tags.isEmpty)
            #expect(try #require(copy.created) >= start.addingTimeInterval(-1))
            #expect(try #require(copy.modified) >= start.addingTimeInterval(-1))
        }
    }

    @Test func aNameAlreadyInTheFolderGetsANumberAndNothingIsOverwritten() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            let (output, destination) = try outputFolder("Out", in: folder)
            try Data("mine".utf8).write(to: output.appending(path: "Photo.png"))

            _ = await drop([file], on: setup.shrinker(), to: destination)
            _ = await drop([file], on: setup.shrinker(), to: destination)

            #expect(try Data(contentsOf: output.appending(path: "Photo.png")) == Data("mine".utf8))
            #expect(Set(folders(in: output)) == ["Photo.png", "Photo 2.png", "Photo 3.png"])
            #expect(try Data(contentsOf: output.appending(path: "Photo 3.png")).count < Fixture.compressible.count)
        }
    }

    /// A write that fails part way, as when the disk fills, is not a taken name: the part-written
    /// file is deleted and no next name is tried.
    @Test func aFailedWriteInTheFolderLeavesNoFileAndTriesNoOtherName() async throws {
        try await withTemporaryFolder { folder in
            struct DiskFull: Error {}
            let attempts = Mutex(0)

            #expect(throws: DiskFull.self) {
                try DroppedFileShrinker.writeNew(Fixture.compressible, named: "Photo.png", in: folder) { handle, data in
                    attempts.withLock { $0 += 1 }
                    try handle.write(contentsOf: data.prefix(data.count / 2))
                    throw DiskFull()
                }
            }

            #expect(attempts.withLock { $0 } == 1)
            #expect(folders(in: folder).isEmpty)
        }
    }

    /// While its bytes are written, the new file has only a hidden temporary name, so a crash
    /// part way leaves nothing under a name the user sees; once whole, it gets the first free
    /// name, and the temporary name is gone.
    @Test func aNewFileGetsItsNameOnlyOnceWhole() async throws {
        try await withTemporaryFolder { folder in
            try Data("mine".utf8).write(to: folder.appending(path: "Photo.png"))
            let namesWhileWriting = Mutex<[String]>([])

            let file = try DroppedFileShrinker.writeNew(Fixture.compressible, named: "Photo.png", in: folder) { handle, data in
                try handle.write(contentsOf: data.prefix(data.count / 2))
                namesWhileWriting.withLock { $0 = folders(in: folder).filter { !$0.hasPrefix(".") } }
                try handle.write(contentsOf: data.dropFirst(data.count / 2))
            }

            #expect(namesWhileWriting.withLock { $0 } == ["Photo.png"])
            #expect(file.lastPathComponent == "Photo 2.png")
            #expect(try Data(contentsOf: file) == Fixture.compressible)
            #expect(try Data(contentsOf: folder.appending(path: "Photo.png")) == Data("mine".utf8))
            #expect(Set(folders(in: folder)) == ["Photo.png", "Photo 2.png"])
        }
    }

    @Test func aMissingFolderSkipsEveryFileAndWritesNothingInPlace() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            let (output, destination) = try outputFolder("Out", in: folder)
            try FileManager.default.removeItem(at: output)
            let engine = RecordingEngine()

            let result = await drop([file], on: setup.shrinker(engine: engine), to: destination)

            #expect(result.outcome == .skipped(.outputFolderNotFound))
            #expect(result.userFileRuns.isEmpty)
            #expect(engine.optimized.isEmpty)
            #expect(try Data(contentsOf: file) == Fixture.compressible)
            #expect(folders(in: setup.backups.directory).isEmpty)
        }
    }

    /// A folder moved to the Trash counts as not found: nothing goes in the Trash.
    @Test func aFolderInTheTrashSkipsEveryFile() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            let (output, destination) = try outputFolder("Out", in: folder)
            let trash = folder.appending(path: ".Trash", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false)
            try FileManager.default.moveItem(at: output, to: trash.appending(path: "Out"))

            let result = await drop([file], on: setup.shrinker(), to: destination)

            #expect(result.outcome == .skipped(.outputFolderNotFound))
            #expect(folders(in: trash.appending(path: "Out")).isEmpty)
            #expect(try Data(contentsOf: file) == Fixture.compressible)
        }
    }

    /// A stale bookmark that still resolves finds the folder: the file is written there.
    @Test func aStaleBookmarkStillFindsTheFolder() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            let (output, destination) = try outputFolder("Out", in: folder)

            let result = await drop([file], on: setup.shrinker(access: StaleBookmarkAccess()), to: destination)

            #expect(result.userFileRuns.count == 1)
            #expect(folders(in: output) == ["Photo.png"])
        }
    }

    /// A Cancel that came before a queued drop's run wins over its missing folder.
    @Test func aCancelledDropWithAMissingFolderIsCancelledNotSkipped() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let first = try setup.file("First.png", Fixture.compressible)
            let queued = try setup.file("Queued.png", Fixture.compressible)
            let (output, destination) = try outputFolder("Out", in: folder)
            try FileManager.default.removeItem(at: output)
            let engine = RecordingEngine(holdFirstCall: true)
            let shrinker = setup.shrinker(engine: engine)

            let firstRun = shrinker.enqueue([first], quality: .balanced, metadata: MetadataPolicy())
            let queuedRun = shrinker.enqueue([queued], options: DroppedFileShrinker.Options(
                quality: .balanced, metadata: MetadataPolicy(), encoders: EncoderSwitches(),
                destination: destination
            ))
            await engine.firstCallStarted()
            shrinker.cancel()
            engine.release()
            _ = await firstRun.value

            #expect(await queuedRun.value.outcome == .filesCancelled)
        }
    }

    @Test func aFileThatIsNotSmallerIsNotWrittenInTheFolder() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Tiny.png", Fixture.minimal)
            let (output, destination) = try outputFolder("Out", in: folder)

            let result = await drop([file], on: setup.shrinker(), to: destination)

            #expect(result.outcome == .unchanged(size: Fixture.minimal.count, reason: .alreadyOptimal))
            #expect(folders(in: output).isEmpty)
        }
    }

    /// Also with Keep history Off, when only Undo keeps the record of the copy.
    @Test(arguments: [HistoryRetention.sevenDays, .off])
    func undoDeletesTheCopiesInTheFolder(_ retention: HistoryRetention) async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder, retention: retention)
            let inputs = [Fixture.compressible, Fixture.photoJPEG]
            let files = try inputs.enumerated().map { try setup.file("File \($0.offset).\($0.element.first == 0xFF ? "jpg" : "png")", $0.element) }
            let (output, destination) = try outputFolder("Out", in: folder)
            let result = await drop(files, on: setup.shrinker(), to: destination)
            #expect(result.userFileRuns.count == 2)
            #expect(folders(in: output).count == 2)
            await setup.history.finishWrites()

            let undo = await setup.history.undo(result.userFileRuns, to: FakePasteboard(png: Fixture.minimal)) { false }

            #expect(undo == .restoredInFile)
            #expect(folders(in: output).isEmpty)
            #expect(try files.map { try Data(contentsOf: $0) } == inputs)
        }
    }

    /// History > Restore of a copy in the folder deletes it; the original was never changed.
    @Test func historyRestoreDeletesTheCopyInTheFolder() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            let (output, destination) = try outputFolder("Out", in: folder)
            _ = await drop([file], on: setup.shrinker(), to: destination)
            await setup.history.finishWrites()
            let entry = try #require(await setup.history.pruneAndList().first)

            let restore = await setup.history.copyOriginal(of: entry, to: FakePasteboard(png: Fixture.minimal))

            #expect(restore == .restoredInFile)
            #expect(folders(in: output).isEmpty)
            #expect(try Data(contentsOf: file) == Fixture.compressible)
        }
    }

    /// A copy the user changed since Scrunch wrote it is theirs now: Restore keeps it, says so.
    @Test func restoreLeavesACopyThatChangedSince() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            let (output, destination) = try outputFolder("Out", in: folder)
            let result = await drop([file], on: setup.shrinker(), to: destination)
            await setup.history.finishWrites()
            let copy = output.appending(path: "Photo.png")
            try Data("edited".utf8).write(to: copy)

            let undo = await setup.history.undo(result.userFileRuns, to: FakePasteboard(png: Fixture.minimal)) { false }

            #expect(undo == .restoredCopyKept)
            #expect(try Data(contentsOf: copy) == Data("edited".utf8))
        }
    }

    /// Undo of a drop of several files, one copy edited since: the edited one is kept, the rest
    /// deleted, and the result says a copy was kept.
    @Test func undoOfSeveralSaysAnEditedCopyWasKept() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let files = try [setup.file("A.png", Fixture.compressible), setup.file("B.jpg", Fixture.photoJPEG)]
            let (output, destination) = try outputFolder("Out", in: folder)
            let result = await drop(files, on: setup.shrinker(), to: destination)
            await setup.history.finishWrites()
            try Data("edited".utf8).write(to: output.appending(path: "A.png"))

            let undo = await setup.history.undo(result.userFileRuns, to: FakePasteboard(png: Fixture.minimal)) { false }

            #expect(undo == .restoredCopyKept)
            #expect(folders(in: output) == ["A.png"])
        }
    }

    /// Undo of a drop of several files, one copy moved since: it is kept, the rest deleted.
    @Test func undoOfSeveralKeepsAMovedCopy() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let files = try [setup.file("A.png", Fixture.compressible), setup.file("B.jpg", Fixture.photoJPEG)]
            let (output, destination) = try outputFolder("Out", in: folder)
            let result = await drop(files, on: setup.shrinker(), to: destination)
            await setup.history.finishWrites()
            try FileManager.default.moveItem(at: output.appending(path: "A.png"), to: output.appending(path: "Mine.png"))

            let undo = await setup.history.undo(result.userFileRuns, to: FakePasteboard(png: Fixture.minimal)) { false }

            #expect(undo == .restoredCopyKept)
            #expect(folders(in: output) == ["Mine.png"])
        }
    }

    /// Undo of a drop of several files where one copy is deleted and one cannot be: the result
    /// says how many could not be deleted.
    @Test func undoOfSeveralSaysHowManyCopiesCouldNotBeDeleted() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let files = try [setup.file("A.png", Fixture.compressible), setup.file("B.jpg", Fixture.photoJPEG)]
            let (output, destination) = try outputFolder("Out", in: folder)
            let locked = folder.appending(path: "Locked", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
            let lockedDestination = ShrunkFileDestination.folder(bookmark: try SecurityScopedFileAccess().bookmark(for: locked))
            let first = await drop([files[0]], on: setup.shrinker(), to: destination)
            let second = await drop([files[1]], on: setup.shrinker(), to: lockedDestination)
            await setup.history.finishWrites()
            let path = locked.path(percentEncoded: false)
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path) }

            let runs = first.userFileRuns + second.userFileRuns
            let undo = await setup.history.undo(runs, to: FakePasteboard(png: Fixture.minimal)) { false }

            #expect(undo == .copiesNotDeleted(count: 1))
            #expect(folders(in: output).isEmpty)
            #expect(folders(in: locked) == ["B.jpg"])
        }
    }

    /// A copy that cannot be deleted stays, and Restore does not say it went.
    @Test func undoSaysWhenACopyCouldNotBeDeleted() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            let (output, destination) = try outputFolder("Out", in: folder)
            let result = await drop([file], on: setup.shrinker(), to: destination)
            await setup.history.finishWrites()
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: output.path(percentEncoded: false))
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: output.path(percentEncoded: false)) }

            let undo = await setup.history.undo(result.userFileRuns, to: FakePasteboard(png: Fixture.minimal)) { false }

            #expect(undo == .copyNotDeleted)
            #expect(folders(in: output) == ["Photo.png"])
        }
    }

    @Test func fiftyFilesAllRunWithNoCap() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let files = try (0..<50).map { try setup.file("File \($0).png", Fixture.compressible) }
            let engine = RecordingEngine()

            let result = await drop(files, on: setup.shrinker(engine: engine))

            #expect(engine.optimized.count == 50)
            #expect(result.userFileRuns.count == 50)
            #expect(result.outcome.isFilesReplaced(shrunk: 50, files: 50))
            for file in files { #expect(try Data(contentsOf: file).count < Fixture.compressible.count) }
        }
    }

    /// "Shrink with Scrunch" (#107): the Finder selection arrives on the Service's pasteboard as
    /// file URLs, and goes the way of a drop. The images shrink in selection order; a text file
    /// between them is skipped.
    @Test func filesOnAServicePasteboardShrinkInSelectionOrder() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let jpeg = try setup.file("Photo.jpg", Fixture.photoJPEG)
            let text = try setup.file("Notes.txt", Data("hello".utf8))
            let png = try setup.file("Shot.png", Fixture.compressible)
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("ScrunchTests.\(UUID().uuidString)"))
            defer { pasteboard.releaseGlobally() }
            pasteboard.clearContents()
            pasteboard.writeObjects([jpeg, text, png] as [NSURL])
            let engine = RecordingEngine()

            let urls = FileURLPasteboard.fileURLs(on: pasteboard)
            let result = await drop(urls, on: setup.shrinker(engine: engine))

            #expect(urls.map(\.lastPathComponent) == ["Photo.jpg", "Notes.txt", "Shot.png"])
            #expect(engine.optimized == [Fixture.photoJPEG, Fixture.compressible])
            #expect(try Data(contentsOf: text) == Data("hello".utf8))
            #expect(result.outcome.isFilesReplaced(shrunk: result.userFileRuns.count, files: 3))
            #expect(try Data(contentsOf: png).count < Fixture.compressible.count)
        }
    }

    /// A Service pasteboard with no image file: nothing shrinks, and the outcome says why.
    @Test func aServicePasteboardWithNoImageFileIsSkippedWithItsReason() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let text = try setup.file("Notes.txt", Data("hello".utf8))
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("ScrunchTests.\(UUID().uuidString)"))
            defer { pasteboard.releaseGlobally() }
            pasteboard.clearContents()
            pasteboard.writeObjects([text as NSURL, URL(string: "https://example.com/a.png")! as NSURL])

            let urls = FileURLPasteboard.fileURLs(on: pasteboard)
            let result = await drop(urls, on: setup.shrinker())

            #expect(urls == [text])
            #expect(result.outcome == .skipped(.notImageFile))
            #expect(result.userFileRuns.isEmpty)
        }
    }

    // MARK: - Files Scrunch already shrank (#115)

    private func drop(
        _ urls: [URL], on shrinker: DroppedFileShrinker, skipShrunkFiles: Bool,
        to destination: ShrunkFileDestination = .inPlace
    ) async -> DroppedFileShrinker.Result {
        let options = DroppedFileShrinker.Options(
            quality: .balanced, metadata: MetadataPolicy(), encoders: EncoderSwitches(),
            keepFileAttributes: true, destination: destination, skipShrunkFiles: skipShrunkFiles
        )
        return await shrinker.enqueue(urls, options: options).value
    }

    /// Whether `file` has Scrunch's extended attribute at all, matching or not.
    private func hasMark(_ file: URL) -> Bool {
        getxattr(file.path(percentEncoded: false), ShrunkMark.name, nil, 0, 0, 0) >= 0
    }

    @Test func theSameFileDroppedTwiceShrinksOnce() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            let shrinker = setup.shrinker()
            let first = await drop([file], on: shrinker, skipShrunkFiles: true)
            guard case .replaced = first.outcome else {
                Issue.record("expected replaced, got \(first.outcome)")
                return
            }
            let shrunk = try Data(contentsOf: file)
            #expect(ShrunkMark.isMarked(file))

            let second = await drop([file], on: shrinker, skipShrunkFiles: true)

            #expect(second.outcome == .skipped(.alreadyShrunk))
            #expect(second.userFileRuns.isEmpty)
            #expect(try Data(contentsOf: file) == shrunk)
        }
    }

    /// A file edited in another app since Scrunch wrote it no longer matches its mark.
    @Test func aFileEditedSinceItShrankShrinksAgain() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            let shrinker = setup.shrinker()
            _ = await drop([file], on: shrinker, skipShrunkFiles: true)
            #expect(ShrunkMark.isMarked(file))

            // As an editor that saves in place: the mark stays, but the file changed.
            try DroppedFileShrinker.writeInPlace(Fixture.compressible, into: file)
            #expect(hasMark(file))

            let second = await drop([file], on: shrinker, skipShrunkFiles: true)

            guard case .replaced = second.outcome else {
                Issue.record("expected replaced, got \(second.outcome)")
                return
            }
        }
    }

    /// With "Skip files Scrunch already shrank" off, a marked file goes through the search again.
    @Test func withTheSettingOffAMarkedFileShrinksAgain() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            let shrinker = setup.shrinker()
            _ = await drop([file], on: shrinker, skipShrunkFiles: true)
            #expect(ShrunkMark.isMarked(file))

            let second = await drop([file], on: shrinker, skipShrunkFiles: false)

            switch second.outcome {
            case .replaced, .unchanged: break
            default: Issue.record("expected the search to run, got \(second.outcome)")
            }
        }
    }

    /// Undo puts the original back with no mark, so the next drop shrinks it.
    @Test func undoRemovesTheMark() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            let shrinker = setup.shrinker()
            let result = await drop([file], on: shrinker, skipShrunkFiles: true)
            #expect(ShrunkMark.isMarked(file))
            await setup.history.finishWrites()

            let undo = await setup.history.undo(result.userFileRuns, to: FakePasteboard(png: Fixture.minimal)) { false }

            #expect(undo == .restoredInFile)
            #expect(try Data(contentsOf: file) == Fixture.compressible)
            #expect(!hasMark(file))
            guard case .replaced = await drop([file], on: shrinker, skipShrunkFiles: true).outcome else {
                Issue.record("expected the restored original to shrink again")
                return
            }
        }
    }

    /// A new file in the output folder (#109) gets the mark; its original, not written, gets none.
    @Test func aNewFileInTheFolderIsMarkedAndItsOriginalIsNot() async throws {
        try await withTemporaryFolder { folder in
            let setup = Setup(folder)
            let file = try setup.file("Photo.png", Fixture.compressible)
            let (output, destination) = try outputFolder("Out", in: folder)
            let shrinker = setup.shrinker()

            _ = await drop([file], on: shrinker, skipShrunkFiles: true, to: destination)

            let copy = output.appending(path: "Photo.png")
            #expect(ShrunkMark.isMarked(copy))
            #expect(!hasMark(file))
            #expect(await drop([copy], on: shrinker, skipShrunkFiles: true).outcome == .skipped(.alreadyShrunk))
        }
    }
}

/// Returns once `semaphore` is signalled, without blocking a thread of the cooperative pool.
private func wait(_ semaphore: DispatchSemaphore) async {
    await withCheckedContinuation { done in DispatchQueue.global().async { semaphore.wait(); done.resume() } }
}

private extension ClipboardOutcome {
    func isFilesReplaced(shrunk: Int, files: Int) -> Bool {
        if case let .filesReplaced(s, f, _, _) = self { return s == shrunk && f == files }
        return false
    }
}

/// `LocalEngine`, recording the input of each full search in order, when it starts. With
/// `holdFirstCall`, every full search waits for `release()`.
private final class RecordingEngine: Engine, Sendable {
    private let engine = LocalEngine()
    private let calls = Mutex<[Data]>([])
    private let held: Mutex<(isHeld: Bool, waiting: [CheckedContinuation<Void, Never>])>

    init(holdFirstCall: Bool = false) {
        held = Mutex((holdFirstCall, []))
    }

    var optimized: [Data] { calls.withLock { $0 } }

    /// Returns once a full search has started.
    func firstCallStarted() async {
        while optimized.isEmpty { await Task.yield() }
    }

    func release() {
        let waiting = held.withLock { state in
            state.isHeld = false
            defer { state.waiting = [] }
            return state.waiting
        }
        waiting.forEach { $0.resume() }
    }

    private func waitIfHeld() async {
        await withCheckedContinuation { continuation in
            let isHeld = held.withLock { state in
                if state.isHeld { state.waiting.append(continuation) }
                return state.isHeld
            }
            if !isHeld { continuation.resume() }
        }
    }

    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> OptimizeOutcome {
        calls.withLock { $0.append(image) }
        await waitIfHeld()
        return try await engine.optimize(
            image, quality: quality, metadata: metadata, budget: budget, encoders: encoders
        )
    }

    func optimizeFast(_ image: Data, metadata: MetadataPolicy, encoders: EncoderSwitches) async throws(EngineFailure) -> OptimizeOutcome {
        try await engine.optimizeFast(image, metadata: metadata, encoders: encoders)
    }

    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        encoders: EncoderSwitches
    ) async throws(EngineFailure) -> Data {
        try await engine.convert(
            image, to: format, quality: quality, metadata: metadata, encoders: encoders
        )
    }

    func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        try await engine.decode(image)
    }
}
