import AppIntents
import ScrunchCore

/// The Shortcuts actions (#142), defined in ScrunchCore: Xcode reads their metadata into the app
/// through this package.
struct ScrunchAppIntents: AppIntentsPackage {
    static var includedPackages: [any AppIntentsPackage.Type] { [ScrunchCoreAppIntents.self] }
}

/// Shrink Files, Convert Files and Resize Images, under Scrunch in the Shortcuts app and in
/// Spotlight (#142).
struct ScrunchShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ShrinkFilesIntent(), phrases: ["Shrink files with \(.applicationName)"], shortTitle: "Shrink Files",
            systemImageName: "arrow.down.right.and.arrow.up.left"
        )
        AppShortcut(
            intent: ConvertFilesIntent(), phrases: ["Convert files with \(.applicationName)"], shortTitle: "Convert Files",
            systemImageName: "arrow.triangle.2.circlepath"
        )
        AppShortcut(
            intent: ResizeImagesIntent(), phrases: ["Resize images with \(.applicationName)"], shortTitle: "Resize Images",
            systemImageName: "arrow.up.left.and.arrow.down.right"
        )
    }
}
