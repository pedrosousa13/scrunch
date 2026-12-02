import AppKit
import ScrunchCore
import Testing

/// Which source the app icon comes from (#40). NSApp.applicationIconImage depends on Launch
/// Services' view of the running app and can be the generic icon, so the bundle's own icon wins.
@Suite struct AppIconTests {
    let catalog = NSImage(size: NSSize(width: 1, height: 1))
    let icns = NSImage(size: NSSize(width: 2, height: 2))
    let running = NSImage(size: NSSize(width: 3, height: 3))

    @Test func theAssetCatalogIconComesFirst() {
        let image = AppIcon.image(assetCatalog: { catalog }, icns: { icns }, runningApp: { running })
        #expect(image === catalog)
    }

    @Test func theBundledIcnsComesNextWhenTheAssetCatalogHasNoIcon() {
        let image = AppIcon.image(assetCatalog: { nil }, icns: { icns }, runningApp: { running })
        #expect(image === icns)
    }

    @Test func theRunningAppsIconIsTheLastFallback() {
        let image = AppIcon.image(assetCatalog: { nil }, icns: { nil }, runningApp: { running })
        #expect(image === running)
    }
}
