import Foundation
import ScrunchCore
import Testing

/// Runs inside Scrunch.app: its Info.plist declares the "Shrink with Scrunch" Service (#107),
/// for PNG, JPEG, HEIC (#161), WebP (#162), AVIF (#163), TIFF (#164) and GIF (#131) files, with
/// ⌘⇧J as its default shortcut, on a port of its own build.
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
        // The bundle ID, which AppKit registers the provider under: each build's Service
        // reaches its own app (#7).
        #expect(service["NSPortName"] as? String == "me.pedrosousa.scrunch.debug")
        #expect(service["NSPortName"] as? String == Bundle.main.bundleIdentifier)
        #expect(ShrinkService.title() == "Shrink with \(name)")
        #expect(service["NSSendFileTypes"] as? [String] == [
            "public.png", "public.jpeg", "public.heic", "public.heif", "org.webmproject.webp", "public.avif", "public.tiff",
            "com.compuserve.gif", "public.mpeg-4", "com.apple.quicktime-movie", "com.microsoft.waveform-audio",
            "public.aiff-audio", "public.aifc-audio", "org.xiph.flac", "com.adobe.pdf",
        ])
        // Uppercase: ⌘⇧J.
        #expect((service["NSKeyEquivalent"] as? [String: String])?["default"] == "J")
        #expect(service["NSReturnTypes"] == nil)
    }
}
