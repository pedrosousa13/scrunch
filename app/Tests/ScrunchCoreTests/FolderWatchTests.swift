import Foundation
import ScrunchCore
import ScrunchServiceProtocol
import Testing

/// #108: what a **Watched folder** runs, decided from its listing and a `TestClock`; no real
/// file system and no real time.
@Suite struct FolderWatchTests {
    /// A folder listing that a test changes by hand.
    private final class FakeFolders {
        var entries: [URL: [FolderWatch<TestClock.Instant>.Entry]] = [:]
        var marked: Set<URL> = []
        /// What each file's first bytes say it is (`ImageType(signatureOf:)`).
        var types: [URL: ImageType] = [:]

        /// Puts a file in `folder`; `type` is what its first bytes say it is.
        func put(
            _ name: String, in folder: URL, size: Int64, modified: TimeInterval = 0, isFile: Bool = true,
            type: ImageType? = nil
        ) {
            let url = folder.appending(path: name, directoryHint: .notDirectory)
            types[url] = type ?? types[url]
            var list = entries[folder] ?? []
            list.removeAll { $0.name == name }
            list.append(.init(name: name, isFile: isFile, size: size, modified: Date(timeIntervalSince1970: modified)))
            entries[folder] = list
        }

        func remove(_ name: String, from folder: URL) {
            entries[folder]?.removeAll { $0.name == name }
        }
    }

    private let folder = URL(filePath: "/Watched", directoryHint: .isDirectory)
    private let clock = TestClock()
    private let folders = FakeFolders()

    private func makeWatch() -> FolderWatch<TestClock.Instant> {
        folders.entries[folder] = folders.entries[folder] ?? []
        return FolderWatch(
            list: { [folders] in folders.entries[$0] }, isScrunchsOwn: { [folders] in folders.marked.contains($0) },
            signature: { [folders] in folders.types[$0] }
        )
    }

    private func file(_ name: String) -> URL { folder.appending(path: name, directoryHint: .notDirectory) }

    @Test func aFileThatKeepsGrowingRunsOneSecondAfterItsLastChange() {
        let watch = makeWatch()
        _ = watch.watch(folder)

        folders.put("Shot.png", in: folder, size: 100)
        var step = watch.folderChanged(folder, at: clock.now)
        #expect(step.run.isEmpty)
        #expect(step.next == clock.now.advanced(by: .seconds(1)))

        clock.advance(by: .milliseconds(600))
        folders.put("Shot.png", in: folder, size: 200, modified: 1)
        step = watch.folderChanged(folder, at: clock.now)
        #expect(step.run.isEmpty)

        // One second after the first change, but only 400 ms after the last one.
        clock.advance(by: .milliseconds(400))
        step = watch.check(at: clock.now)
        #expect(step.run.isEmpty)
        #expect(step.next == clock.now.advanced(by: .milliseconds(600)))

        clock.advance(by: .milliseconds(600))
        step = watch.check(at: clock.now)
        #expect(step.run == [file("Shot.png")])
        #expect(step.next == nil)
    }

    /// A screenshot is written under a hidden temporary name, then renamed: it runs once, after
    /// the rename, and Scrunch's own write over it does not run it again.
    @Test func aTemporaryNameRenamedToPNGRunsOnce() {
        let watch = makeWatch()
        watch.watch(folder)

        folders.put(".Screenshot 2026-12-06.png-abc", in: folder, size: 300)
        #expect(watch.folderChanged(folder, at: clock.now).next == nil)
        clock.advance(by: .seconds(2))
        #expect(watch.check(at: clock.now).run.isEmpty)

        folders.remove(".Screenshot 2026-12-06.png-abc", from: folder)
        folders.put("Screenshot 2026-12-06.png", in: folder, size: 300)
        #expect(watch.folderChanged(folder, at: clock.now).run.isEmpty)
        clock.advance(by: .seconds(1))
        #expect(watch.check(at: clock.now).run == [file("Screenshot 2026-12-06.png")])

        // Scrunch writes the shrunk bytes over it.
        folders.put("Screenshot 2026-12-06.png", in: folder, size: 120, modified: 5)
        let step = watch.folderChanged(folder, at: clock.now)
        #expect(step.run.isEmpty)
        #expect(step.next == nil)
    }

    /// A new file with Scrunch's **Shrunk mark** (#115), such as one Scrunch wrote, does not run,
    /// and nothing says so.
    @Test func aFileWithTheShrunkMarkIsSkippedSilently() {
        let watch = makeWatch()
        watch.watch(folder)

        folders.put("Shrunk.png", in: folder, size: 120)
        folders.marked.insert(file("Shrunk.png"))
        _ = watch.folderChanged(folder, at: clock.now)
        clock.advance(by: .seconds(1))
        let step = watch.check(at: clock.now)

        #expect(step.run.isEmpty)
        #expect(step.next == nil)
    }

    /// Paused automatic mode runs nothing: not a file waiting to settle when it paused, not one
    /// that came while paused, even after the user resumes. A file after that runs.
    @Test func pausedAutomaticModeRunsNothing() {
        let watch = makeWatch()
        watch.watch(folder)
        folders.put("Before.png", in: folder, size: 100)
        _ = watch.folderChanged(folder, at: clock.now)

        watch.pause()
        folders.put("During.png", in: folder, size: 100)
        #expect(watch.folderChanged(folder, at: clock.now).next == nil)
        clock.advance(by: .seconds(2))
        #expect(watch.check(at: clock.now).run.isEmpty)

        #expect(watch.resume().next == nil)
        clock.advance(by: .seconds(2))
        #expect(watch.check(at: clock.now).run.isEmpty)

        folders.put("After.png", in: folder, size: 100)
        _ = watch.folderChanged(folder, at: clock.now)
        clock.advance(by: .seconds(1))
        #expect(watch.check(at: clock.now).run == [file("After.png")])
    }

    /// A watched folder that is gone stops: the step says so, a file waiting in it never runs,
    /// and nothing in it runs even if a folder comes back at the same place.
    @Test func aRemovedFolderStops() {
        let watch = makeWatch()
        watch.watch(folder)
        folders.put("Waiting.png", in: folder, size: 100)
        _ = watch.folderChanged(folder, at: clock.now)

        folders.entries[folder] = nil
        let step = watch.folderChanged(folder, at: clock.now)
        #expect(step.gone == [folder])
        #expect(step.next == nil)

        folders.put("Waiting.png", in: folder, size: 100)
        _ = watch.folderChanged(folder, at: clock.now)
        clock.advance(by: .seconds(2))
        #expect(watch.check(at: clock.now).run.isEmpty)
        #expect(watch.folderChanged(folder, at: clock.now).run.isEmpty)
        // Asked to watch it again, as Settings does after a folder went away: not retried.
        #expect(watch.watch(folder).gone.isEmpty)
        #expect(watch.folderChanged(folder, at: clock.now).run.isEmpty)
    }

    /// Files already in the folder when watching starts are left alone, also when they change
    /// later; only files that come while Scrunch watches run.
    @Test func filesThereBeforeWatchingStartedAreLeftAlone() {
        folders.put("Old.png", in: folder, size: 100)
        folders.put("Old.jpg", in: folder, size: 100)
        let watch = makeWatch()
        #expect(watch.watch(folder).next == nil)

        folders.put("Old.png", in: folder, size: 90, modified: 3)
        #expect(watch.folderChanged(folder, at: clock.now).next == nil)
        clock.advance(by: .seconds(2))
        #expect(watch.check(at: clock.now).run.isEmpty)
    }

    /// Only visible PNG and JPEG files at the top level run: not hidden files, not a folder (even
    /// one named like an image), not other formats.
    @Test func hiddenFilesSubfoldersAndOtherFilesAreIgnored() {
        let watch = makeWatch()
        watch.watch(folder)

        folders.put(".hidden.png", in: folder, size: 100)
        folders.put("Album.png", in: folder, size: 0, isFile: false)
        folders.put("Notes.txt", in: folder, size: 100)
        folders.put("Clip.mp4", in: folder, size: 100)
        folders.put("Photo.JPEG", in: folder, size: 100)
        folders.put("Photo 2.jpg", in: folder, size: 100)
        _ = watch.folderChanged(folder, at: clock.now)
        clock.advance(by: .seconds(1))

        #expect(Set(watch.check(at: clock.now).run) == [file("Photo.JPEG"), file("Photo 2.jpg")])
    }

    /// HEIC (#161), WebP (#162), AVIF (#163), TIFF (#164) and GIF (#131) files run too, by their
    /// names, and so do PDF files (#134).
    @Test(arguments: [
        "Photo.heic", "Photo.HEIF", "Photo.webp", "Photo.avif", "Photo.AVIF", "Scan.tiff", "Scan.TIF", "Anim.gif", "Anim.GIF",
        "Report.pdf", "Report.PDF",
    ])
    func theOtherImageFormatsRun(_ name: String) {
        let watch = makeWatch()
        watch.watch(folder)

        folders.put(name, in: folder, size: 100)
        _ = watch.folderChanged(folder, at: clock.now)
        clock.advance(by: .seconds(1))

        #expect(watch.check(at: clock.now).run == [file(name)])
    }

    /// A file is still being written while it is empty: it runs only once it has bytes, and
    /// they stay the same for 1 s.
    @Test func anEmptyFileWaitsUntilItHasBytes() {
        let watch = makeWatch()
        watch.watch(folder)

        folders.put("Copy.png", in: folder, size: 0)
        _ = watch.folderChanged(folder, at: clock.now)
        clock.advance(by: .seconds(1))
        #expect(watch.check(at: clock.now).run.isEmpty)
        clock.advance(by: .seconds(1))
        let step = watch.check(at: clock.now)
        #expect(step.run.isEmpty)
        #expect(step.next == clock.now.advanced(by: .seconds(1)))

        // The bytes come with no event for the folder: the next check sees them.
        folders.put("Copy.png", in: folder, size: 500, modified: 2)
        clock.advance(by: .seconds(1))
        #expect(watch.check(at: clock.now).run.isEmpty)
        clock.advance(by: .seconds(1))
        #expect(watch.check(at: clock.now).run == [file("Copy.png")])
    }

    /// A folder that cannot be listed is reported once and not tried again, so nothing loops;
    /// it is tried again only when the user changes the list.
    @Test func aFolderThatCannotBeListedIsReportedOnceAndNotRetried() {
        let watch = makeWatch()
        folders.entries[folder] = nil

        #expect(watch.watch(folder).gone == [folder])
        #expect(watch.unwatchable == [folder])
        #expect(watch.watch(folder).gone.isEmpty)
        #expect(watch.folderChanged(folder, at: clock.now).gone.isEmpty)
        #expect(watch.check(at: clock.now).gone.isEmpty)

        watch.retryFailed()
        #expect(watch.watch(folder).gone == [folder])
    }

    /// A folder the adapter cannot open is reported once, and not tried again either.
    @Test func aFolderThatCannotBeOpenedIsReportedOnceAndNotRetried() {
        let watch = makeWatch()

        #expect(watch.cannotWatch(folder).gone == [folder])
        #expect(watch.watch(folder).gone.isEmpty)
        #expect(watch.unwatchable == [folder])

        // Removed from the list, then added again: tried again.
        watch.unwatch(folder)
        #expect(watch.unwatchable.isEmpty)
        #expect(watch.watch(folder).gone.isEmpty)
        #expect(watch.unwatchable.isEmpty)
    }

    /// An empty file that stays empty is checked every second for a minute, then only every
    /// minute, so it cannot keep Scrunch busy (ADR-0002).
    @Test func anEmptyFileThatStaysEmptyIsCheckedEveryMinuteAfterAMinute() {
        let watch = makeWatch()
        watch.watch(folder)
        folders.put("Empty.png", in: folder, size: 0)
        var step = watch.folderChanged(folder, at: clock.now)
        let start = clock.now
        while let next = step.next, next <= start.advanced(by: .seconds(60)) {
            clock.advance(by: clock.now.duration(to: next))
            step = watch.check(at: clock.now)
        }
        #expect(step.next == clock.now.advanced(by: .seconds(60)))

        folders.put("Empty.png", in: folder, size: 500, modified: 1)
        #expect(watch.folderChanged(folder, at: clock.now).next == clock.now.advanced(by: .seconds(1)))
    }

    /// A MOV (#124), such as a screen recording, runs alongside images: by its name, and only
    /// when its first bytes say MOV. Other videos do not run: an MP4 or M4V by its name,
    /// nor an MP4 named ".mov".
    @Test func aMOVRunsAlongsideImagesAndOtherVideosDoNot() {
        let watch = makeWatch()
        watch.watch(folder)

        folders.put("Screen Recording.mov", in: folder, size: 100, type: .mov)
        folders.put("Shot.png", in: folder, size: 100)
        folders.put("Clip.MOV", in: folder, size: 100, type: .mov)
        folders.put("Renamed.mov", in: folder, size: 100, type: .mp4)
        folders.put("Clip.mp4", in: folder, size: 100, type: .mp4)
        folders.put("Clip.m4v", in: folder, size: 100, type: .mp4)
        _ = watch.folderChanged(folder, at: clock.now)
        clock.advance(by: .seconds(1))
        #expect(watch.check(at: clock.now).run == [file("Shot.png")])
        clock.advance(by: .seconds(4))

        #expect(Set(watch.check(at: clock.now).run) == [file("Screen Recording.mov"), file("Clip.MOV")])
    }

    /// A screen recording (#124) that keeps growing does not run while it grows; once its size
    /// stops changing for 5 s it runs, exactly once, also when the folder changes again later.
    @Test func aGrowingMOVRunsOnceAfterItStopsGrowing() {
        let watch = makeWatch()
        watch.watch(folder)
        let recording = file("Screen Recording.mov")

        for second in 0..<5 {
            folders.put("Screen Recording.mov", in: folder, size: Int64(1_000 * (second + 1)), modified: Double(second), type: .mov)
            #expect(watch.folderChanged(folder, at: clock.now).run.isEmpty)
            clock.advance(by: .milliseconds(800))
            #expect(watch.check(at: clock.now).run.isEmpty)
        }
        clock.advance(by: .milliseconds(4_200))
        #expect(watch.check(at: clock.now).run == [recording])

        folders.put("Other.txt", in: folder, size: 10)
        #expect(watch.folderChanged(folder, at: clock.now).run.isEmpty)
        clock.advance(by: .seconds(6))
        let step = watch.check(at: clock.now)
        #expect(step.run.isEmpty)
        #expect(step.next == nil)
    }

    /// A recorder that stops writing for 2 s mid-recording (#124) has not finished: the MOV
    /// waits 5 s unchanged, not an image's 1 s, so it runs once, after the recording ends.
    @Test func aMOVThatStallsForTwoSecondsMidWriteDoesNotRun() {
        let watch = makeWatch()
        watch.watch(folder)

        folders.put("Screen Recording.mov", in: folder, size: 1_000, type: .mov)
        #expect(watch.folderChanged(folder, at: clock.now).next == clock.now.advanced(by: .seconds(5)))
        clock.advance(by: .seconds(2))
        #expect(watch.check(at: clock.now).run.isEmpty)

        folders.put("Screen Recording.mov", in: folder, size: 9_000, modified: 2, type: .mov)
        #expect(watch.folderChanged(folder, at: clock.now).run.isEmpty)
        clock.advance(by: .seconds(5))
        #expect(watch.check(at: clock.now).run == [file("Screen Recording.mov")])
    }

    /// A MOV whose first bytes cannot be read or do not say what it is yet (#124) is not given
    /// up: it runs once they say MOV and it has settled. Its first bytes are read again at each
    /// check, for as long as an empty file is.
    @Test func aMOVWhoseFirstBytesAreUnreadableAtFirstRunsOnceTheySayMOV() {
        let watch = makeWatch()
        watch.watch(folder)

        folders.put("Screen Recording.mov", in: folder, size: 1_000)
        _ = watch.folderChanged(folder, at: clock.now)
        clock.advance(by: .seconds(5))
        var step = watch.check(at: clock.now)
        #expect(step.run.isEmpty)
        #expect(step.next == clock.now.advanced(by: .seconds(5)))

        folders.types[file("Screen Recording.mov")] = .mov
        clock.advance(by: .seconds(5))
        step = watch.check(at: clock.now)
        #expect(step.run == [file("Screen Recording.mov")])
        #expect(step.next == nil)
    }

    /// A settled MOV whose first bytes never say what it is is read every 5 s for a minute,
    /// then only every minute.
    @Test func aMOVWhoseFirstBytesNeverSayWhatItIsIsGivenUpAfterAMinute() {
        let watch = makeWatch()
        watch.watch(folder)

        folders.put("Unknown.mov", in: folder, size: 1_000)
        var step = watch.folderChanged(folder, at: clock.now)
        for _ in 1...20 {
            guard let next = step.next else { break }
            clock.advance(by: clock.now.duration(to: next))
            step = watch.check(at: clock.now)
            #expect(step.run.isEmpty)
        }
        #expect(step.next == clock.now.advanced(by: .seconds(60)))
    }

    /// A MOV given up after a minute (#124) is still looked at every minute while it is there:
    /// a recorder writes in place, which does not change the folder's entries, so once its first
    /// bytes say MOV it settles and runs, once, with no `folderChanged`.
    @Test func aGivenUpMOVRunsOnceItsFirstBytesSayMOVWithNoFolderChange() {
        let watch = makeWatch()
        watch.watch(folder)
        let recording = file("Screen Recording.mov")

        folders.put("Screen Recording.mov", in: folder, size: 1_000)
        var step = watch.folderChanged(folder, at: clock.now)
        let start = clock.now
        while let next = step.next, next <= start.advanced(by: .seconds(60)) {
            clock.advance(by: clock.now.duration(to: next))
            step = watch.check(at: clock.now)
            #expect(step.run.isEmpty)
        }
        let givenUpAt = clock.now
        #expect(step.next == givenUpAt.advanced(by: .seconds(60)))

        folders.types[recording] = .mov
        var runs: [URL] = []
        for _ in 1...5 {
            guard let next = step.next else { break }
            clock.advance(by: clock.now.duration(to: next))
            step = watch.check(at: clock.now)
            runs += step.run
        }
        #expect(runs == [recording])
        #expect(step.next == nil)
    }
}
