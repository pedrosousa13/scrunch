import Foundation

/// The clipboard as the optimizer sees it. The app uses `SystemPasteboard`; tests use a fake.
/// All access happens on the main actor.
@MainActor
public protocol Pasteboard: AnyObject {
    /// Increases every time the pasteboard contents change.
    var changeCount: Int { get }
    /// The PNG data on the pasteboard, or nil when there is none.
    func readPNG() -> Data?
    /// Replaces the pasteboard contents with this PNG.
    func writePNG(_ data: Data)
}
