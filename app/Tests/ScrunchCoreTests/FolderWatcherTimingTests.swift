import Foundation
import ScrunchCore
import Testing

/// #108, on a real folder and real time: a file renamed into a watched folder runs once, within
/// the 2 s budget (ADR-0002), and a file that was there first does not.
@MainActor
@Suite struct FolderWatcherTimingTests {
    @Test func aFileRenamedIntoAWatchedFolderRunsOnceWithinTwoSeconds() async throws {
        let folder = URL.temporaryDirectory.appending(path: "watched-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data([1, 2, 3]).write(to: folder.appending(path: "Old.png"))
        var runs: [URL] = []
        let watcher = FolderWatcher(onRun: { runs += $0 }, onGone: { _ in })
        watcher.watch([folder])
        defer { watcher.watch([]) }

        let start = ContinuousClock.now
        try Data(repeating: 7, count: 1_000).write(to: folder.appending(path: ".Screenshot.png-tmp"))
        try FileManager.default.moveItem(
            at: folder.appending(path: ".Screenshot.png-tmp"), to: folder.appending(path: "Screenshot.png")
        )
        while runs.isEmpty && ContinuousClock.now - start < .seconds(3) {
            try await Task.sleep(for: .milliseconds(50))
        }
        let elapsed = ContinuousClock.now - start
        try await Task.sleep(for: .milliseconds(1_500))

        #expect(runs.map(\.lastPathComponent) == ["Screenshot.png"])
        #expect(elapsed < .seconds(2))
    }
}
