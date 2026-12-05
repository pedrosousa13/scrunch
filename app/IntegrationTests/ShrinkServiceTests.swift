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
        // "Scrunch Debug" in the Debug build these tests run in (#7).
        let name = try #require(Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String)
        #expect(name.hasPrefix("Scrunch"))
        #expect((service["NSMenuItem"] as? [String: String])?["default"] == "Shrink with \(name)")
        #expect(service["NSMessage"] as? String == "shrinkWithScrunch")
        #expect(service["NSPortName"] as? String == "Scrunch")
        #expect(service["NSSendFileTypes"] as? [String] == ["public.png", "public.jpeg"])
        // Uppercase: ⌘⇧J.
        #expect((service["NSKeyEquivalent"] as? [String: String])?["default"] == "J")
        #expect(service["NSReturnTypes"] == nil)
    }
}
