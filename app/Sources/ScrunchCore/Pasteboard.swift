import Foundation

/// The clipboard as the optimizer sees it. The app uses `SystemPasteboard`; tests use a fake.
/// Each read also returns the change count it saw, so a later write can refuse a newer copy.
public protocol Pasteboard: Sendable {
    /// The type identifiers of each item on the pasteboard.
    func itemTypes() async -> (types: [[String]], changeCount: Int)
    /// The PNG of the first item that has one, or nil when there is none.
    func readPNG() async -> (png: Data, changeCount: Int)?
    /// Replaces that PNG with this one, keeps every non-image type, and adds
    /// `ClipboardPolicy.markerType`. Writes nothing and returns false when the change count
    /// is no longer `changeCount`, so a newer copy is never overwritten.
    func replacePNG(_ data: Data, ifChangeCountIs changeCount: Int) async -> Bool
}
