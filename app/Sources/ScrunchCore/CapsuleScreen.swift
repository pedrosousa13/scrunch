import CoreGraphics

/// A menu bar status item window: with several displays, each menu bar has its own Scrunch icon.
public struct StatusItemWindow: Equatable, Sendable {
    /// The window's frame, in screen coordinates.
    public var frame: CGRect
    /// The frame of the screen the window is on, or `nil` when it is on none.
    public var screenFrame: CGRect?

    public init(frame: CGRect, screenFrame: CGRect?) {
        self.frame = frame
        self.screenFrame = screenFrame
    }
}

/// Which Scrunch icon the result capsule shows under (#97).
public enum CapsuleScreen {
    /// The index in `windows` of the icon to show the capsule under: the one on the screen with
    /// the pointer at `mouse`; else the one on `mainScreen`; else the first. `nil` when there is
    /// no status item window.
    public static func statusItem(in windows: [StatusItemWindow], mouse: CGPoint, mainScreen: CGRect?) -> Int? {
        windows.firstIndex { $0.screenFrame.map { contains($0, mouse) } == true }
            ?? windows.firstIndex { $0.screenFrame != nil && $0.screenFrame == mainScreen }
            ?? windows.indices.first
    }

    /// Whether `point` is on `screen`, edges included: at the top of a screen, in its menu bar,
    /// the pointer's y is the screen's maxY, which `CGRect.contains` leaves out.
    private static func contains(_ screen: CGRect, _ point: CGPoint) -> Bool {
        (screen.minX...screen.maxX).contains(point.x) && (screen.minY...screen.maxY).contains(point.y)
    }
}
