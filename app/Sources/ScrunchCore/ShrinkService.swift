import AppKit

/// The Shrink with Scrunch Service (#107), declared in Info.plist (`NSServices`). Thin glue: it
/// reads the file URLs from the Service's pasteboard, which gives the sandboxed app access to
/// them, and hands them to the same entry point as a drop on the menu bar icon. It returns at
/// once; the shrink runs off the main actor.
@MainActor
public final class ShrinkService: NSObject {
    /// The Service's menu title: "Shrink with Scrunch", or "Shrink with Scrunch Debug" in the
    /// Debug build (#7).
    public let title: String
    private let isOn: () -> Bool
    private let shrinkFiles: ([URL]) -> Void

    /// - Parameters:
    ///   - title: the Service's menu title, `ShrinkService.title(in:)` in the app.
    ///   - isOn: Settings > General's switch for the Service.
    ///   - shrinkFiles: shrinks the files in place, as a drop on the menu bar icon does; returns
    ///     at once.
    public init(title: String, isOn: @escaping () -> Bool, shrinkFiles: @escaping ([URL]) -> Void) {
        self.title = title
        self.isOn = isOn
        self.shrinkFiles = shrinkFiles
    }

    /// NSMessage `shrinkWithScrunch`. With the setting off or no file URLs, nothing shrinks, and
    /// macOS gets the reason.
    @objc public func shrinkWithScrunch(
        _ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        guard isOn() else {
            error.pointee = "\(title) is off in Settings." as NSString
            return
        }
        let urls = FileURLPasteboard.fileURLs(on: pasteboard)
        guard !urls.isEmpty else {
            error.pointee = "No files to shrink."
            return
        }
        shrinkFiles(urls)
    }

    /// The Service's declaration in `bundle`'s Info.plist, if it has one.
    private nonisolated static func declaration(in bundle: Bundle) -> [String: Any]? {
        (bundle.object(forInfoDictionaryKey: "NSServices") as? [[String: Any]])?.first
    }

    /// The Service's menu title, as Info.plist declares it for this build.
    public nonisolated static func title(in bundle: Bundle = .main) -> String {
        (declaration(in: bundle)?["NSMenuItem"] as? [String: String])?["default"] ?? "Shrink with Scrunch"
    }

    /// The port the Service's requests come to, as Info.plist declares it: the bundle ID, so
    /// the Debug build's Service reaches the Debug app, not the installed one (#7).
    public nonisolated static func portName(in bundle: Bundle = .main) -> String? {
        declaration(in: bundle)?["NSPortName"] as? String
    }
}
