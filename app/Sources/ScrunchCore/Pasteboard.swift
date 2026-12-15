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

/// A shrunk copy of a copied file, as it goes on the clipboard (#65): the file URL to the copy
/// and the copy's image. A video's copy (#125) goes on the clipboard as its file URL only, and
/// `image` is empty.
public struct ShrunkFile: Equatable, Sendable {
    public let url: URL
    public let image: Data
    public let type: ImageType

    public init(url: URL, image: Data, type: ImageType) {
        self.url = url
        self.image = image
        self.type = type
    }
}

/// One type of a pasteboard item, with its bytes.
public struct PasteboardEntry: Equatable, Sendable {
    public let type: String
    public let data: Data

    public init(type: String, data: Data) {
        self.type = type
        self.data = data
    }
}

/// Every item on the pasteboard, each as its types and bytes in order, with the change count
/// seen when they were read.
public struct PasteboardContents: Equatable, Sendable {
    public let items: [[PasteboardEntry]]
    public let changeCount: Int

    public init(items: [[PasteboardEntry]], changeCount: Int) {
        self.items = items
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
    /// The image of the first item that has a PNG, a JPEG, a HEIC or an AVIF, in that order of
    /// preference (#114), or nil when there is none.
    func readImage() async -> ClipboardImage?
    /// Replaces every image type of that item with this image, keeps every non-image type,
    /// and adds `ClipboardPolicy.markerType`. With `promising`, the image types are promised
    /// instead, made when an app pastes them, and `data` is not written; the caller starts the promise's warming
    /// (`PromisedFormats.prepare()`) before it calls this. Returns the change count right after the
    /// write, so a later write can refuse anything copied since. Writes nothing and returns nil when the
    /// change count is no longer `changeCount`, so a newer copy is never overwritten.
    func replaceImage(_ data: Data, type: ImageType, promising: PromisedFormats?, ifChangeCountIs changeCount: Int) async -> Int?
    /// Every type of every item, with its bytes, for Restore Original. Nil when the clipboard
    /// changed while reading, holds Scrunch's own promises, or has a type whose data cannot be
    /// read: the original could not be put back exactly.
    func readContents() async -> PasteboardContents?
    /// Replaces the clipboard with these items as they are, with one deliberate difference: it
    /// adds `ClipboardPolicy.markerType` to each item, so automatic mode does not optimize them
    /// again. Every other type keeps its exact bytes. Returns the change count right after the
    /// write; writes nothing and returns nil when the change count is no longer `changeCount`.
    func writeContents(_ items: [[PasteboardEntry]], ifChangeCountIs changeCount: Int) async -> Int?
    /// The file URLs on the pasteboard, one for each item that has one, with the change count
    /// seen when they were read (#65).
    func fileURLs() async -> (urls: [URL], changeCount: Int)
    /// Rewrites the clipboard with its items in the same order (#65, #73). The item at each index
    /// in `copies` becomes one item: a file URL to the copy, its image, and
    /// `ClipboardPolicy.markerType`. Every other item stays as it is now, every type with its
    /// bytes. Returns the change count right after the write; writes nothing and returns nil
    /// when the change count is no longer `changeCount`.
    func writeFiles(_ copies: [Int: ShrunkFile], ifChangeCountIs changeCount: Int) async -> Int?
}

extension Pasteboard {
    public func replaceImage(_ data: Data, type: ImageType, ifChangeCountIs changeCount: Int) async -> Int? {
        await replaceImage(data, type: type, promising: nil, ifChangeCountIs: changeCount)
    }
}
