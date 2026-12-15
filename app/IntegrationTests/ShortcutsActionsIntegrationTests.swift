import Foundation
import Testing

/// Runs inside Scrunch.app: the App Intents metadata Xcode wrote into the app lists the three
/// Shortcuts actions (#142), each run without opening the app, and the app's shortcuts offer
/// all three. Shortcuts and Spotlight read this metadata.
@Suite struct ShortcutsActionsIntegrationTests {
    private static let actions = ["ConvertFilesIntent", "ResizeImagesIntent", "ShrinkFilesIntent"]

    private func metadata() throws -> [String: Any] {
        let url = try #require(
            Bundle.main.url(forResource: "extract", withExtension: "actionsdata", subdirectory: "Metadata.appintents"),
            "the app has no App Intents metadata"
        )
        return try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    @Test func theAppListsTheThreeActions() throws {
        let actions = try #require(try metadata()["actions"] as? [String: [String: Any]])

        #expect(actions.keys.sorted() == Self.actions)
        for (name, action) in actions {
            #expect(action["openAppWhenRun"] as? Bool == false, "\(name) opens the app")
            #expect(action["isDiscoverable"] as? Bool == true, "\(name) is hidden")
        }
    }

    @Test func theAppsShortcutsOfferTheThreeActions() throws {
        let shortcuts = try #require(try metadata()["autoShortcuts"] as? [[String: Any]])

        #expect(shortcuts.compactMap { $0["actionIdentifier"] as? String }.sorted() == Self.actions)
    }
}
