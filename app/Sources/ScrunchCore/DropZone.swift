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
    /// Settings > General: "Show drop zone while dragging files". Off, only Option shows it.
    public var showsWhileDragging: Bool
    /// The drag in progress carries at least one file URL.
    private var isFileDrag = false

    public init(showsWhileDragging: Bool) {
        self.showsWhileDragging = showsWhileDragging
    }

    /// A drag started anywhere on screen.
    public mutating func dragStarted(carriesFiles: Bool) {
        isFileDrag = carriesFiles
        placement = carriesFiles && showsWhileDragging ? .nearPointer : .hidden
    }

    /// The user tapped Option during the drag: a file drag's drop zone shows at the pointer.
    public mutating func optionTapped() {
        guard isFileDrag else { return }
        placement = .atPointer
    }

    /// The drag ended, dropped here, elsewhere or nowhere: the drop zone goes away.
    public mutating func dragEnded() {
        isFileDrag = false
        placement = .hidden
    }
}
