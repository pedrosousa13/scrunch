import AppKit

/// `Pasteboard` backed by an `NSPasteboard` (the general pasteboard by default).
@MainActor
public final class SystemPasteboard: Pasteboard {
    private let pasteboard: NSPasteboard

    public init(_ pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    public var changeCount: Int { pasteboard.changeCount }

    public func readPNG() -> Data? {
        pasteboard.data(forType: .png)
    }

    public func writePNG(_ data: Data) {
        pasteboard.clearContents()
        pasteboard.setData(data, forType: .png)
    }
}
