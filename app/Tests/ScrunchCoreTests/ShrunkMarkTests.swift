import Foundation
import ScrunchCore
import ScrunchServiceProtocol
import Testing

/// The size and modification date of `file`, to the nanosecond, as `stat` reads them.
private func sizeAndDate(of file: URL) throws -> (size: off_t, date: timespec) {
    var info = stat()
    guard stat(file.path(percentEncoded: false), &info) == 0 else { throw POSIXError(.ENOENT) }
    return (info.st_size, info.st_mtimespec)
}

/// Sets the modification date of `file` to `date`, to the nanosecond.
private func setModificationDate(of file: URL, to date: timespec) throws {
    let times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), date]
    guard utimensat(AT_FDCWD, file.path(percentEncoded: false), times, 0) == 0 else { throw POSIXError(.EIO) }
}

/// The extended attribute Scrunch puts on each file it writes for a user file (#115).
@Suite struct ShrunkMarkTests {
    @Test func aMarkedFileMatches() async throws {
        try await withTemporaryFolder { folder in
            let file = folder.appending(path: "Photo.png")
            try Data([1, 2, 3]).write(to: file)

            ShrunkMark.mark(file)

            #expect(ShrunkMark.isMarked(file))
        }
    }

    @Test func aFileWithNoMarkDoesNotMatch() async throws {
        try await withTemporaryFolder { folder in
            let file = folder.appending(path: "Photo.png")
            try Data([1, 2, 3]).write(to: file)

            #expect(!ShrunkMark.isMarked(file))
        }
    }

    @Test func aMissingFileDoesNotMatch() async throws {
        try await withTemporaryFolder { folder in
            #expect(!ShrunkMark.isMarked(folder.appending(path: "Gone.png")))
        }
    }

    /// An edit that keeps the modification date, but not the size.
    @Test func aChangedSizeDoesNotMatch() async throws {
        try await withTemporaryFolder { folder in
            let file = folder.appending(path: "Photo.png")
            try Data([1, 2, 3]).write(to: file)
            ShrunkMark.mark(file)
            let date = try sizeAndDate(of: file).date

            let handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data([4]))
            try handle.close()
            try setModificationDate(of: file, to: date)

            #expect(try sizeAndDate(of: file).date.tv_nsec == date.tv_nsec)
            #expect(!ShrunkMark.isMarked(file))
        }
    }

    /// An edit that keeps the size, but not the modification date.
    @Test func aChangedModificationDateDoesNotMatch() async throws {
        try await withTemporaryFolder { folder in
            let file = folder.appending(path: "Photo.png")
            try Data([1, 2, 3]).write(to: file)
            ShrunkMark.mark(file)
            var date = try sizeAndDate(of: file).date
            date.tv_sec -= 60

            try setModificationDate(of: file, to: date)

            #expect(!ShrunkMark.isMarked(file))
        }
    }

    @Test func anUnmarkedFileNoLongerMatches() async throws {
        try await withTemporaryFolder { folder in
            let file = folder.appending(path: "Photo.png")
            try Data([1, 2, 3]).write(to: file)
            ShrunkMark.mark(file)

            ShrunkMark.unmark(file)

            #expect(!ShrunkMark.isMarked(file))
            #expect(getxattr(file.path(percentEncoded: false), ShrunkMark.name, nil, 0, 0, 0) == -1)
        }
    }

    /// The mark keeps the file's bytes and modification date as they were.
    @Test func markingChangesNeitherTheBytesNorTheModificationDate() async throws {
        try await withTemporaryFolder { folder in
            let file = folder.appending(path: "Photo.png")
            try Data([1, 2, 3]).write(to: file)
            let before = try sizeAndDate(of: file)

            ShrunkMark.mark(file)

            let after = try sizeAndDate(of: file)
            #expect(try Data(contentsOf: file) == Data([1, 2, 3]))
            #expect(after.date.tv_sec == before.date.tv_sec && after.date.tv_nsec == before.date.tv_nsec)
        }
    }
}

/// The #115 budget (ADR-0002): reading the mark takes under 1 ms per file. A Swift timing test
/// lives in a suite whose name ends in `TimingTests`: scripts/test.sh runs those only in Timing.
@Suite struct ShrunkMarkTimingTests {
    @Test func readingTheMarkTakesUnder1ms() async throws {
        try await withTemporaryFolder { folder in
            let file = folder.appending(path: "Photo.png")
            try Data(count: 20_000_000).write(to: file)
            ShrunkMark.mark(file)
            let clock = ContinuousClock()

            var matched = false
            let elapsed = clock.measure { matched = ShrunkMark.isMarked(file) }

            #expect(matched)
            #expect(elapsed < .milliseconds(1))
        }
    }
}
