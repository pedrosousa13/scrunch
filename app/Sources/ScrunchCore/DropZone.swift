import Foundation
import UniformTypeIdentifiers

/// The drop zone that shows while the user drags files Scrunch can shrink (#104). No AppKit: the
/// app feeds it the drag's events and shows the panel where `placement` says. A drag shows
/// nothing by itself: a shake shows the zone near the pointer, and Option shows it at the
/// pointer. Settings > General turns each of these on and off.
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
    /// An eligible drag is over the menu bar icon: the icon shows a highlight.
    public private(set) var isIconHighlighted = false
    /// A drag is over the shown drop zone: the zone shows its hover response.
    public private(set) var isHovered = false
    /// Settings > General: "Shake while dragging to show drop zone". Off, a shake does nothing.
    public var shakeToShow: Bool
    /// Settings > General: "Option shows the drop zone while dragging". Off, Option does nothing.
    public var optionShows: Bool
    /// Whether the drag in progress carries a file Scrunch can shrink (`isEligible(fileURLs:)`),
    /// as the app decided off the main thread when the drag started. Nil when no drag started
    /// that the app saw: with neither trigger on it does not look.
    private var dragEligibility: Bool?

    public init(shakeToShow: Bool, optionShows: Bool = true) {
        self.shakeToShow = shakeToShow
        self.optionShows = optionShows
    }

    /// Whether the app must watch presses for a drag at all: only a shake or Option shows the
    /// zone, so with both off it does not. The icon's highlight does not need it
    /// (`dragEnteredIcon(readEligibility:)`).
    public var watchesDrags: Bool {
        shakeToShow || optionShows
    }

    /// Whether the app must look for a shake now: during an eligible drag, with the setting on,
    /// until the zone shows.
    public var watchesForShake: Bool {
        dragEligibility == true && shakeToShow && placement == .hidden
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

    /// The zone's label when ⌘ changes nothing.
    public static let defaultCaption = "Drop to shrink"

    /// The zone's one label: `defaultCaption`, or with ⌘ held (#209), the destination the drop
    /// will use instead of Save shrunk files' (`ShrunkFileDestination.ofDrop`). When ⌘ changes
    /// nothing, the label does not change.
    public static func caption(setting: ShrunkFileDestination, commandHeld: Bool, outputFolder: Data?) -> String {
        let destination = ShrunkFileDestination.ofDrop(setting: setting, commandHeld: commandHeld, outputFolder: outputFolder)
        guard destination != setting else { return defaultCaption }
        return destination == .inPlace ? "Shrink in place" : "Save to output folder"
    }

    /// A drag started anywhere on screen. It shows nothing yet.
    public mutating func dragStarted(isEligible: Bool) {
        dragEligibility = isEligible
        placement = .hidden
        isHovered = false
    }

    /// The user shook the pointer during the drag: an eligible drag's zone shows near it.
    public mutating func shaken() {
        guard watchesForShake else { return }
        placement = .nearPointer
    }

    /// The user tapped Option during the drag: an eligible drag's drop zone shows at the pointer,
    /// with the setting on.
    /// Returns true when the zone must move to the pointer: each tap brings it there, also when
    /// it shows at the pointer already, so `placement` alone does not change.
    @discardableResult
    public mutating func optionTapped() -> Bool {
        guard dragEligibility == true, optionShows else { return false }
        placement = .atPointer
        return true
    }

    /// The drag ended, dropped here, elsewhere or nowhere: the drop zone goes away.
    public mutating func dragEnded() {
        dragEligibility = nil
        placement = .hidden
        isIconHighlighted = false
        isHovered = false
    }

    /// A drag entered the menu bar icon: only an eligible drag highlights it. The icon takes a
    /// drag only while "Shrink files dropped on the menu bar icon" is on. The eligibility
    /// decided when the drag started is used when there is one; only otherwise is
    /// `readEligibility` called, which reads the dragged URLs on the main thread (ADR-0002).
    public mutating func dragEnteredIcon(readEligibility: () -> Bool) {
        isIconHighlighted = dragEligibility ?? readEligibility()
    }

    /// The drag left the menu bar icon.
    public mutating func dragExitedIcon() {
        isIconHighlighted = false
    }

    /// A drag entered the drop zone: a shown zone shows its hover response.
    public mutating func dragEnteredZone() {
        isHovered = placement != .hidden
    }

    /// The drag left the drop zone.
    public mutating func dragExitedZone() {
        isHovered = false
    }
}
