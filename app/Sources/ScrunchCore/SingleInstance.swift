import Foundation

/// A running app, as `NSWorkspace.runningApplications` lists it.
public struct RunningApp: Equatable, Sendable {
    public let bundleID: String?
    public let pid: pid_t
    /// When the app launched; nil when macOS does not know, which counts as the oldest.
    public let launchDate: Date?

    public init(bundleID: String?, pid: pid_t, launchDate: Date? = nil) {
        self.bundleID = bundleID
        self.pid = pid
        self.launchDate = launchDate
    }

    var isScrunch: Bool { bundleID.map(SingleInstance.appBundleIDs.contains) == true }

    /// Whether this app launched after `other`: by launch date, then by PID on a tie, so of any
    /// two apps exactly one is the newer.
    func launched(after other: RunningApp) -> Bool {
        let (mine, theirs) = (launchDate ?? .distantPast, other.launchDate ?? .distantPast)
        return mine != theirs ? mine > theirs : pid > other.pid
    }
}

/// Only one Scrunch runs at a time (#91). At launch, the new Scrunch asks every other running
/// Scrunch, Release or Debug, at any path, to quit. The new one stays.
///
/// An instance asks others to quit only at its own launch, from the apps running then, so
/// relaunching the same build does not loop. When asked to quit, it quits only if a Scrunch that
/// launched after it is running: when two start at nearly the same time and ask each other, only
/// the older one quits. A request from any other process quits nothing while no newer Scrunch
/// runs.
public enum SingleInstance {
    /// The bundle IDs of the Scrunch app: Release and Debug (app/project.yml). The decoder
    /// helpers and the integration-test bundle share the prefix but are not the app.
    public static let appBundleIDs: Set<String> = ["me.pedrosousa.scrunch", "me.pedrosousa.scrunch.debug"]

    /// The distributed notification that asks one Scrunch to quit. Its object is the PID of the
    /// instance to quit, as a string. A sandboxed app cannot quit another app with
    /// `NSRunningApplication.terminate()` (it returns false), but it can post this notification.
    public static let quitRequest = Notification.Name("me.pedrosousa.scrunch.quit-request")

    /// The other Scrunch instances in `running`, which the instance with `ownPID` asks to quit.
    public static func appsToQuit(in running: [RunningApp], ownPID: pid_t) -> [RunningApp] {
        running.filter { $0.pid != ownPID && $0.isScrunch }
    }

    /// Asks every other Scrunch instance in `running` to quit, through `quit`.
    public static func quitOthers(running: [RunningApp], ownPID: pid_t, quit: (RunningApp) -> Void) {
        appsToQuit(in: running, ownPID: ownPID).forEach(quit)
    }

    /// The object of a `quitRequest` notification that asks the instance with `pid` to quit.
    public static func quitRequestObject(for pid: pid_t) -> String {
        String(pid)
    }

    /// Whether `own`, asked to quit, obeys: only when a Scrunch in `running` launched after it.
    public static func shouldObeyQuitRequest(running: [RunningApp], own: RunningApp) -> Bool {
        running.contains { $0.pid != own.pid && $0.isScrunch && $0.launched(after: own) }
    }

    /// Whether a `quitRequest` notification with `object` asks the instance with `ownPID` to quit.
    public static func isQuitRequest(_ object: Any?, for ownPID: pid_t) -> Bool {
        (object as? String) == quitRequestObject(for: ownPID)
    }
}
