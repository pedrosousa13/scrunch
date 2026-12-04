import Foundation

/// A running app, as `NSWorkspace.runningApplications` lists it.
public struct RunningApp: Equatable, Sendable {
    public var bundleID: String?
    public var pid: pid_t

    public init(bundleID: String?, pid: pid_t) {
        self.bundleID = bundleID
        self.pid = pid
    }
}

/// Only one Scrunch runs at a time (#91). At launch, the new Scrunch asks every other running
/// Scrunch, Release or Debug, at any path, to quit. The new one stays.
///
/// An instance never decides anything when it is asked to quit: it only quits. It decides only
/// at its own launch, from the apps running then, so it never asks a newer instance to quit, and
/// relaunching the same build does not loop.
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
        running.filter { app in
            app.pid != ownPID && app.bundleID.map(appBundleIDs.contains) == true
        }
    }

    /// Asks every other Scrunch instance in `running` to quit, through `quit`.
    public static func quitOthers(running: [RunningApp], ownPID: pid_t, quit: (RunningApp) -> Void) {
        appsToQuit(in: running, ownPID: ownPID).forEach(quit)
    }

    /// The object of a `quitRequest` notification that asks the instance with `pid` to quit.
    public static func quitRequestObject(for pid: pid_t) -> String {
        String(pid)
    }

    /// Whether a `quitRequest` notification with `object` asks the instance with `ownPID` to quit.
    public static func isQuitRequest(_ object: Any?, for ownPID: pid_t) -> Bool {
        (object as? String) == quitRequestObject(for: ownPID)
    }
}
