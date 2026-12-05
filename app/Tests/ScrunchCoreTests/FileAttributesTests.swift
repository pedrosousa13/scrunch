import Foundation
import ScrunchCore
import Testing

/// The Finder tags and dates of a test file, read with the system's own keys.
struct FinderAttributes: Equatable {
    var tags: [String]
    var created: Date?
    var modified: Date?
    var added: Date?

    init(of file: URL) throws {
        var file = file
        file.removeAllCachedResourceValues()
        let values = try file.resourceValues(forKeys: [
            .tagNamesKey, .creationDateKey, .contentModificationDateKey, .addedToDirectoryDateKey,
        ])
        tags = values.tagNames ?? []
        created = values.creationDate
        modified = values.contentModificationDate
        added = values.addedToDirectoryDate
    }
}

/// Gives `file` two Finder tags and dates far in the past: created in 2001, modified in 2004,
/// added to its folder in 1998.
func tagAndBackDate(_ file: URL) throws {
    var file = file
    var values = URLResourceValues()
    values.tagNames = ["Red", "Work"]
    values.creationDate = Date(timeIntervalSince1970: 1_000_000_000)
    values.contentModificationDate = Date(timeIntervalSince1970: 1_100_000_000)
    try file.setResourceValues(values)
    var list = attrlist(
        bitmapcount: u_short(ATTR_BIT_MAP_COUNT), reserved: 0, commonattr: attrgroup_t(bitPattern: ATTR_CMN_ADDEDTIME),
        volattr: 0, dirattr: 0, fileattr: 0, forkattr: 0
    )
    var added = timespec(tv_sec: 900_000_000, tv_nsec: 0)
    guard setattrlist(file.path(percentEncoded: false), &list, &added, MemoryLayout<timespec>.size, 0) == 0 else {
        throw CocoaError(.fileWriteUnknown)
    }
}

/// Finder tags and dates kept across a write (#110).
@Suite struct FileAttributesTests {
    @Test func aNewFileGetsTheTagsAndDatesOfItsSource() async throws {
        try await withTemporaryFolder { folder in
            let source = folder.appending(path: "Photo.png")
            try Data([1, 2, 3]).write(to: source)
            try tagAndBackDate(source)
            let expected = try FinderAttributes(of: source)
            let captured = FileAttributes.capture(source)

            let output = folder.appending(path: "Out/Photo.png")
            try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([4, 5]).write(to: output)
            captured?.apply(to: output)

            let written = try FinderAttributes(of: output)
            #expect(written.tags == ["Red", "Work"])
            #expect(written.created == expected.created)
            #expect(written.modified == expected.modified)
            #expect(written.added == expected.added)
        }
    }
}

/// The #110 budget: capture and apply take under 5 ms per file. A Swift timing test lives in a
/// suite whose name ends in `TimingTests`: scripts/test.sh runs those only in its Timing step.
@Suite struct FileAttributesTimingTests {
    @Test func captureAndApplyTakeUnder5ms() async throws {
        try await withTemporaryFolder { folder in
            let file = folder.appending(path: "Photo.png")
            try Data([1, 2, 3]).write(to: file)
            try tagAndBackDate(file)
            let clock = ContinuousClock()

            let elapsed = clock.measure { FileAttributes.capture(file)?.apply(to: file) }

            #expect(elapsed < .milliseconds(5))
        }
    }
}
