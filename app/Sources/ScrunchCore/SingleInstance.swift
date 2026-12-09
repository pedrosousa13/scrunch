import Foundation

/// A running app, as `NSWorkspace.runningApplications` lists it.
public struct RunningApp: Equatable, Sendable {
    public let bundleID: String?
    public let pid: pid_t
    /// When the app launched; nil when macOS does not know, which counts as the oldest.
    /// Trade-off: one with no date never makes another quit, so two may survive, never none.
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
/// relaunching the same build does not loop. It quits only for a Scrunch that launched after it:
/// when a newer one is already in its list at launch, or when the sender of a request is one.
/// When two start at nearly the same time, only the older one quits, even if it began to listen
/// after the newer one read its list. A request from a process that is not Scrunch quits nothing.
public enum SingleInstance {
    /// The bundle IDs of the Scrunch app: Release and Debug (app/project.yml). The decoder
    /// helpers and the integration-test bundle share the prefix but are not the app.
    public static let appBundleIDs: Set<String> = ["me.pedrosousa.scrunch", "me.pedrosousa.scrunch.debug"]

    /// The distributed notification that asks one Scrunch to quit. Its object is
    /// `quitRequestObject(target:sender:)`, as a sandboxed app can post no userInfo. A sandboxed
    /// app cannot quit another app with `NSRunningApplication.terminate()` (it returns false),
    /// but it can post this notification.
    public static let quitRequest = Notification.Name("me.pedrosousa.scrunch.quit-request")

    /// The variables XCTest sets in a test host's environment. In Xcode 26 the integration test
    /// host had all three (2026-12-09): `XCTestConfigurationFilePath` empty,
    /// `XCTestBundlePath` the test bundle, `XCTestSessionIdentifier` a UUID. The Run action sets
    /// none of them; `XCODE_SCHEME_NAME` it does set, so that one is no sign of a test host.
    static let testHostVariables = ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier"]

    /// Whether the process with `environment` takes part in the single-instance check: not when
    /// it is an XCTest host (#180). Worktrees build Debug apps with one bundle ID, so parallel
    /// test runs would quit each other's host. A test host does not quit for another Scrunch,
    /// ignores quit requests and asks none to quit. Trade-off: a Debug Scrunch launched before a
    /// test host and started again while it runs quits itself, as a newer Scrunch runs.
    public static func takesPart(environment: [String: String]) -> Bool {
        !testHostVariables.contains { environment[$0] != nil }
    }

    /// The other Scrunch instances in `running`, which the instance with `ownPID` asks to quit.
    public static func appsToQuit(in running: [RunningApp], ownPID: pid_t) -> [RunningApp] {
        running.filter { isOtherScrunch($0, ownPID: ownPID) }
    }

    /// Asks every other Scrunch instance in `running` to quit, through `quit`.
    public static func quitOthers(running: [RunningApp], ownPID: pid_t, quit: (RunningApp) -> Void) {
        appsToQuit(in: running, ownPID: ownPID).forEach(quit)
    }

    /// Whether `running`, read at launch, holds a Scrunch newer than `own`, which then quits
    /// itself: that Scrunch may have asked before `own` began to listen.
    public static func newerInstanceRuns(in running: [RunningApp], own: RunningApp) -> Bool {
        running.contains { isNewerScrunch($0, than: own) }
    }

    /// Whether `own` obeys a quit request from `sender`: only when the sender is a Scrunch newer
    /// than `own`. Nil when the sender's PID resolves to no running app.
    public static func shouldObeyQuitRequest(from sender: RunningApp?, own: RunningApp) -> Bool {
        sender.map { isNewerScrunch($0, than: own) } == true
    }

    /// The object of a `quitRequest` notification from `sender` that asks `target` to quit.
    public static func quitRequestObject(target: pid_t, sender: pid_t) -> String {
        "\(target):\(sender)"
    }

    /// The sender's PID, when `object` is a quit request addressed to the instance with `ownPID`.
    public static func quitRequestSender(_ object: Any?, for ownPID: pid_t) -> pid_t? {
        let parts = (object as? String)?.split(separator: ":", omittingEmptySubsequences: false)
        guard let parts, parts.count == 2, pid_t(parts[0]) == ownPID else { return nil }
        return pid_t(parts[1])
    }

    private static func isOtherScrunch(_ app: RunningApp, ownPID: pid_t) -> Bool {
        app.pid != ownPID && app.isScrunch
    }

    private static func isNewerScrunch(_ app: RunningApp, than own: RunningApp) -> Bool {
        isOtherScrunch(app, ownPID: own.pid) && app.launched(after: own)
    }
}
