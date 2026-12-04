import AppKit

/// The Scrunch app icon, for any surface that shows it (the onboarding welcome step).
public enum AppIcon {
    /// The icon set's name in Assets.xcassets, and the `.icns` the build compiles from it.
    static let name = "AppIcon"

    /// `bundle`'s own icon: its asset catalog's, then its `.icns`, and only then the running
    /// app's.
    @MainActor public static func image(in bundle: Bundle = .main) -> NSImage {
        image(
            assetCatalog: { bundle.image(forResource: name) },
            icns: { bundle.url(forResource: name, withExtension: "icns").flatMap(NSImage.init(contentsOf:)) }, // decode-allowed #156
            runningApp: { NSApp.applicationIconImage }
        )
    }

    /// The icon from the first source that has one: the asset catalog, then the bundled
    /// `.icns`, then the running app's icon. The last depends on Launch Services' view of the
    /// running app and can be the generic app icon (#40), so it is only the fallback.
    public static func image(
        assetCatalog: () -> NSImage?,
        icns: () -> NSImage?,
        runningApp: () -> NSImage
    ) -> NSImage {
        assetCatalog() ?? icns() ?? runningApp()
    }
}
