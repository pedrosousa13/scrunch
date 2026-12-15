import Foundation
import ScrunchCore
import Testing

/// "Watch Screenshots Folder…" (#124) opens the folder picker at the Desktop, where screenshots
/// and screen recordings go unless the user moved them; the folder the user confirms becomes an
/// ordinary **Watched folder**. A fake picker; no open panel.
@Suite struct WatchedFolderPickerTests {
    private let home = URL(filePath: "/Users/me", directoryHint: .isDirectory)
    private let desktop = URL(filePath: "/Users/me/Desktop", directoryHint: .isDirectory)
    private let existing = WatchedFolder(bookmark: Data([1]), preset: .smallest)

    @Test func watchScreenshotsFolderOpensThePickerAtTheDesktopAndAddsTheConfirmedFolder() {
        var asked: [WatchedFolderPicker.Request] = []
        let picker = WatchedFolderPicker(
            pick: { request in
                asked.append(request)
                return request.directory
            },
            bookmark: { $0 == desktop ? Data([9]) : nil }
        )

        let folders = picker.add(.screenshots(home: home), to: [existing], watching: [])

        #expect(asked.map(\.directory) == [desktop])
        #expect(folders == [existing, WatchedFolder(bookmark: Data([9]))])
    }

    /// Cancel adds nothing, and nor does a folder already watched.
    @Test func cancelOrAFolderAlreadyWatchedAddsNothing() {
        let cancelled = WatchedFolderPicker(pick: { _ in nil }, bookmark: { _ in Data([9]) })
        #expect(cancelled.add(.screenshots(home: home), to: [existing], watching: []) == nil)

        let again = WatchedFolderPicker(pick: { $0.directory }, bookmark: { _ in Data([9]) })
        #expect(again.add(.screenshots(home: home), to: [existing], watching: [desktop]) == nil)
    }

    /// Onboarding's Screenshots row (#124) shows as watched only the folder picked through it,
    /// or the Desktop: never an unrelated watched folder.
    @Test func theScreenshotsFolderIsTheOnePickedOrTheDesktopWhenWatched() {
        let photos = URL(filePath: "/Users/me/Photos", directoryHint: .isDirectory)
        let shots = URL(filePath: "/Users/me/Shots", directoryHint: .isDirectory)

        #expect(WatchedFolderPicker.screenshotsFolder(in: [photos], picked: nil, home: home) == nil)
        #expect(WatchedFolderPicker.screenshotsFolder(in: [photos, desktop], picked: nil, home: home) == desktop)
        #expect(WatchedFolderPicker.screenshotsFolder(in: [photos, shots], picked: shots, home: home) == shots)
        // Picked, but not watched (no bookmark, or removed since): the Desktop, if watched.
        #expect(WatchedFolderPicker.screenshotsFolder(in: [photos], picked: shots, home: home) == nil)
        #expect(WatchedFolderPicker.screenshotsFolder(in: [photos, desktop], picked: shots, home: home) == desktop)
    }
}
