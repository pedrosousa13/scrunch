import AppKit
import ScrunchCore
import Testing

/// Runs inside Scrunch.app: the onboarding icon comes from the app's own asset catalog, not
/// from the running app's icon, which can be the generic app icon (#40).
@MainActor @Suite struct AppIconTests {
    @Test func theAppIconComesFromTheAppsOwnAssetCatalog() {
        #expect(Bundle.main.bundleURL.lastPathComponent == "Scrunch.app")
        let catalog = Bundle.main.image(forResource: "AppIcon")
        #expect(catalog != nil, "the asset catalog has no AppIcon")
        #expect(AppIcon.image(in: .main) !== NSApp.applicationIconImage)
    }
}
