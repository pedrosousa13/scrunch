import AppKit

/// Reads the files the user sent Scrunch from a pasteboard: a drag's, for a drop on the menu bar
/// icon (#103), or a Service's, for Shrink with Scrunch (#107).
public enum FileURLPasteboard {
    /// The file URLs on `pasteboard`, in order; every other item is left out. On a Service's
    /// pasteboard, reading them gives the sandboxed app access to the files, as a drop does.
    public static func fileURLs(on pasteboard: NSPasteboard) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        return pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
    }
}
