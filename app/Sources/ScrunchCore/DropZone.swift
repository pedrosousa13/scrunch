import Foundation
import UniformTypeIdentifiers

/// The drop zone that shows while the user drags files (#104). No AppKit: the app feeds it the
/// drag's events and shows the panel where `placement` says.
public struct DropZone: Equatable {
    /// Where the drop zone shows.
    public enum Placement: Equatable, Sendable {
        case hidden
        /// A short distance from the pointer, so it does not cover the drop point.
        case nearPointer
        /// Under the pointer: the user tapped Option.
        case atPointer
    }

    public private(set) var placement = Placement.hidden
    /// A file drag is over the menu bar icon: the icon shows a highlight.
    public private(set) var isIconHighlighted = false
    /// Settings > General: "Show drop zone while dragging files". Off, only Option shows it.
    public var showsWhileDragging: Bool
    /// The drag in progress carries at least one file URL.
    private var isFileDrag = false

    public init(showsWhileDragging: Bool) {
        self.showsWhileDragging = showsWhileDragging
    }

    /// Whether a drag of `fileURLs` may show the drop zone and highlight the icon: at least one
    /// file is an image Scrunch can shrink, as `ClipboardPolicy.decideFile` decides. Decided from
    /// the URLs alone, never by reading a file: the type comes from the name's extension, and a
    /// URL that ends in a slash is a folder.
    public static func isEligible(fileURLs: [URL]) -> Bool {
        fileURLs.contains { url in
            let type = url.hasDirectoryPath ? UTType.folder : UTType(filenameExtension: url.pathExtension)
            return ClipboardPolicy.decideFile(contentType: type?.identifier) == .optimize
        }
    }

    /// A drag started anywhere on screen.
    public mutating func dragStarted(carriesFiles: Bool) {
        isFileDrag = carriesFiles
        placement = carriesFiles && showsWhileDragging ? .nearPointer : .hidden
    }

    /// The user tapped Option during the drag: a file drag's drop zone shows at the pointer.
    /// Returns true when the zone must move to the pointer: each tap brings it there, also when
    /// it shows at the pointer already, so `placement` alone does not change.
    @discardableResult
    public mutating func optionTapped() -> Bool {
        guard isFileDrag else { return false }
        placement = .atPointer
        return true
    }

    /// The drag ended, dropped here, elsewhere or nowhere: the drop zone goes away.
    public mutating func dragEnded() {
        isFileDrag = false
        placement = .hidden
        isIconHighlighted = false
    }

    /// A drag entered the menu bar icon.
    public mutating func dragEnteredIcon(carriesFiles: Bool) {
        isIconHighlighted = carriesFiles
    }

    /// The drag left the menu bar icon.
    public mutating func dragExitedIcon() {
        isIconHighlighted = false
    }
}
