import AppKit
import ScrunchCore
import Testing

/// Runs inside Scrunch.app: the onboarding icon comes from the app's own bundle, never the
/// generic app icon (#40).
@MainActor @Suite struct AppIconBundleTests {
    @Test func theAppIconIsScrunchsOwnIconNotTheGenericOne() throws {
        let generic = NSWorkspace.shared.icon(for: .applicationBundle)
        let icon = AppIcon.image(in: .main)

        #expect(Bundle.main.bundleURL.lastPathComponent == "Scrunch.app")
        #expect(NSImage(named: "AppIcon") != nil, "the asset catalog has no AppIcon")
        #expect(icon.tiffRepresentation != generic.tiffRepresentation)
    }
}
