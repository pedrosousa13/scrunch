/// The mouse press the drop zone watches for a drag (#104). No AppKit: the app tells it when the
/// left button goes down or up, when the press drags, and what a poll of the drag pasteboard saw.
///
/// A press polls from its first drag event until a drag starts in it or the press ends. Presses
/// are told apart by the button going down or up, not by the events' numbers: another app's drag
/// session can swallow the button going up, and a press must never stay marked as dragging after
/// it ended.
public struct DragPress: Equatable, Sendable {
    private enum Phase: Equatable, Sendable {
        /// No poll yet: the next drag event starts one.
        case waiting
        case polling
        /// A drag started in this press: no more polls until the next press.
        case dragging
    }

    private var phase = Phase.waiting
    /// Changes at each poll's start and at each press boundary, so a poll that ended reports in
    /// vain.
    private var generation = 0

    public init() {}

    /// The left button went down or up: a press starts or ends, and any poll of the last one ends.
    public mutating func buttonChanged() {
        phase = .waiting
        generation += 1
    }

    /// The press dragged. Returns the new poll's number when a poll must start, nil when one is
    /// polling already or a drag started in this press.
    public mutating func dragged() -> Int? {
        guard phase == .waiting else { return nil }
        phase = .polling
        generation += 1
        return generation
    }

    /// The poll numbered `poll` saw a new drag start (`dragStarted`), or saw no drag. Returns
    /// false when that poll already ended, so what it saw must be ignored.
    public mutating func pollEnded(_ poll: Int, dragStarted: Bool) -> Bool {
        guard phase == .polling, poll == generation else { return false }
        phase = dragStarted ? .dragging : .waiting
        generation += 1
        return true
    }
}
