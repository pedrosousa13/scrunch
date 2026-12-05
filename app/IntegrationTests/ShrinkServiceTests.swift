import Foundation
import Testing

/// Runs inside Scrunch.app: its Info.plist declares the "Shrink with Scrunch" Service (#107),
/// for PNG and JPEG files, with ⌘⇧J as its default shortcut.
@Suite struct ShrinkServiceTests {
    @Test func theAppDeclaresTheShrinkWithScrunchService() throws {
        #expect(Bundle.main.bundleURL.lastPathComponent == "Scrunch.app")
        let services = try #require(Bundle.main.infoDictionary?["NSServices"] as? [[String: Any]])
        #expect(services.count == 1)
        let service = try #require(services.first)
        #expect((service["NSMenuItem"] as? [String: String])?["default"] == "Shrink with Scrunch")
        #expect(service["NSMessage"] as? String == "shrinkWithScrunch")
        #expect(service["NSPortName"] as? String == "Scrunch")
        #expect(service["NSSendFileTypes"] as? [String] == ["public.png", "public.jpeg"])
        // Uppercase: ⌘⇧J.
        #expect((service["NSKeyEquivalent"] as? [String: String])?["default"] == "J")
        #expect(service["NSReturnTypes"] == nil)
    }
}
