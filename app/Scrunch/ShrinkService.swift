import AppKit
import ScrunchCore

/// The "Shrink with Scrunch" Service (#107), declared in Info.plist (`NSServices`). Thin glue:
/// it reads the file URLs from the Service's pasteboard, which gives the sandboxed app access
/// to them, and hands them to the same entry point as a drop on the menu bar icon. It returns at
/// once; the shrink runs off the main actor.
@MainActor
final class ShrinkService: NSObject {
    private let model: AppModel

    init(model: AppModel) {
        self.model = model
    }

    /// NSMessage `shrinkWithScrunch`. With the setting off, nothing shrinks, and macOS gets the
    /// reason.
    @objc func shrinkWithScrunch(
        _ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        guard model.shrinkWithScrunchService else {
            error.pointee = "Shrink with Scrunch is off in Scrunch Settings."
            return
        }
        let urls = DroppedFileShrinker.fileURLs(on: pasteboard)
        guard !urls.isEmpty else {
            error.pointee = "No files to shrink."
            return
        }
        model.shrinkFiles(urls)
    }
}
