import Foundation
import ScrunchDecoderProtocol

/// The image formats Scrunch optimizes on the clipboard; see `ScrunchDecoderProtocol.ImageType`.
public typealias ImageType = ScrunchDecoderProtocol.ImageType

/// An image read from the clipboard, with the change count seen when it was read.
public struct ClipboardImage: Equatable, Sendable {
    public let data: Data
    public let type: ImageType
    public let changeCount: Int

    public init(data: Data, type: ImageType, changeCount: Int) {
        self.data = data
        self.type = type
        self.changeCount = changeCount
    }
}

/// The clipboard as the optimizer sees it. The app uses `SystemPasteboard`; tests use a fake.
/// Each read also returns the change count it saw, so a later write can refuse a newer copy.
public protocol Pasteboard: Sendable {
    /// The change count now; cheap enough to poll.
    var changeCount: Int { get async }
    /// The type identifiers of each item on the pasteboard.
    func itemTypes() async -> (types: [[String]], changeCount: Int)
    /// The image of the first item that has a PNG or a JPEG, PNG first, or nil when there is none.
    func readImage() async -> ClipboardImage?
    /// Replaces every image type of that item with this image, keeps every non-image type,
    /// and adds `ClipboardPolicy.markerType`. With `promising`, the image types are promised
    /// instead, made when an app pastes them, and `data` is not written. Returns the change count right after the
    /// write, so a later write can refuse anything copied since. Writes nothing and returns nil when the
    /// change count is no longer `changeCount`, so a newer copy is never overwritten.
    func replaceImage(_ data: Data, type: ImageType, promising: PromisedFormats?, ifChangeCountIs changeCount: Int) async -> Int?
}

extension Pasteboard {
    public func replaceImage(_ data: Data, type: ImageType, ifChangeCountIs changeCount: Int) async -> Int? {
        await replaceImage(data, type: type, promising: nil, ifChangeCountIs: changeCount)
    }
}
