import Foundation
import ScrunchCore
import Testing

/// A new file of the watched folders (#108) takes the preset and output format of the folder it
/// is in (#144).
@Suite struct WatchedFolderTests {
    private let folderA = WatchedFolder(bookmark: Data([1]), preset: .smallest, format: .webp)
    private let folderB = WatchedFolder(bookmark: Data([2]), preset: .lossless)

    @Test func eachNewFileTakesTheChoicesOfItsOwnFolder() {
        let a = URL(filePath: "/Users/me/A", directoryHint: .isDirectory)
        let b = URL(filePath: "/Users/me/B")
        let groups = WatchedFolder.group(
            [a.appending(path: "1.png"), b.appending(path: "2.png"), a.appending(path: "3.jpg")],
            in: [(a, folderA), (b, folderB)]
        )
        #expect(groups.map(\.folder) == [folderA, folderB])
        #expect(groups.map { $0.files.map(\.lastPathComponent) } == [["1.png", "3.jpg"], ["2.png"]])
    }

    @Test func aFileInNoWatchedFolderHasNoFolder() {
        let a = URL(filePath: "/Users/me/A")
        let groups = WatchedFolder.group(
            [URL(filePath: "/Users/me/Other/1.png"), URL(filePath: "/Users/me/A/Sub/2.png")],
            in: [(a, folderA)]
        )
        #expect(groups.count == 1)
        #expect(groups.first?.folder == nil)
        #expect(groups.first?.files.map(\.lastPathComponent) == ["1.png", "2.png"])
    }
}
