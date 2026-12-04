import Foundation
import ScrunchCore
import Testing

/// Only one Scrunch runs at a time (#91): the new one asks every other one to quit.
@Suite struct SingleInstanceTests {
    private let ownPID: pid_t = 500

    @Test func quitsOtherReleaseAndDebugInstances() {
        let running = [
            RunningApp(bundleID: "me.pedrosousa.scrunch", pid: 100),
            RunningApp(bundleID: "me.pedrosousa.scrunch.debug", pid: 200),
            RunningApp(bundleID: "me.pedrosousa.scrunch.debug", pid: ownPID),
        ]

        #expect(SingleInstance.appsToQuit(in: running, ownPID: ownPID).map(\.pid) == [100, 200])
    }

    @Test func neverQuitsItself() {
        let running = [RunningApp(bundleID: "me.pedrosousa.scrunch", pid: ownPID)]

        #expect(SingleInstance.appsToQuit(in: running, ownPID: ownPID).isEmpty)
    }

    @Test func ignoresUnrelatedAppsAndLookAlikeBundleIDs() {
        let running = [
            RunningApp(bundleID: "com.apple.finder", pid: 1),
            RunningApp(bundleID: nil, pid: 2),
            RunningApp(bundleID: "me.pedrosousa.scrunch.decoder", pid: 3),
            RunningApp(bundleID: "me.pedrosousa.scrunch.debug.decoder", pid: 4),
            RunningApp(bundleID: "me.pedrosousa.scrunch.integration-tests", pid: 5),
            RunningApp(bundleID: "me.pedrosousa.scrunch.optimized", pid: 6),
            RunningApp(bundleID: "me.pedrosousa.scrunchy", pid: 7),
            RunningApp(bundleID: "ME.PEDROSOUSA.SCRUNCH", pid: 8),
        ]

        #expect(SingleInstance.appsToQuit(in: running, ownPID: ownPID).isEmpty)
    }

    @Test func quitsSeveralWhenSeveralRun() {
        let running = (1...4).map { RunningApp(bundleID: "me.pedrosousa.scrunch", pid: pid_t($0)) }

        #expect(SingleInstance.appsToQuit(in: running, ownPID: ownPID).map(\.pid) == [1, 2, 3, 4])
    }

    /// Relaunching the same build: the older instance decided only at its own launch, before the
    /// newcomer existed, so the newcomer is never in what the older one acts on. The newcomer's
    /// decision includes the older one.
    @Test func relaunchingTheSameBuildDoesNotLoop() {
        let older = RunningApp(bundleID: "me.pedrosousa.scrunch", pid: 100)
        let newer = RunningApp(bundleID: "me.pedrosousa.scrunch", pid: 200)

        #expect(SingleInstance.appsToQuit(in: [older], ownPID: older.pid).isEmpty)
        #expect(SingleInstance.appsToQuit(in: [older, newer], ownPID: newer.pid) == [older])
    }

    @Test func atLaunchTheQuitActionGetsExactlyTheOtherInstances() {
        let running = [
            RunningApp(bundleID: "me.pedrosousa.scrunch", pid: 100),
            RunningApp(bundleID: "me.pedrosousa.scrunch.decoder", pid: 101),
            RunningApp(bundleID: "me.pedrosousa.scrunch.debug", pid: 200),
            RunningApp(bundleID: "me.pedrosousa.scrunch.debug", pid: ownPID),
        ]
        var quit: [RunningApp] = []

        SingleInstance.quitOthers(running: running, ownPID: ownPID) { quit.append($0) }

        #expect(quit == SingleInstance.appsToQuit(in: running, ownPID: ownPID))
        #expect(quit.map(\.pid) == [100, 200])
    }

    @Test func aQuitRequestAddressesOnlyTheInstanceWithItsPID() {
        let request = SingleInstance.quitRequestObject(for: 100)

        #expect(SingleInstance.isQuitRequest(request, for: 100))
        #expect(!SingleInstance.isQuitRequest(request, for: 200))
        #expect(!SingleInstance.isQuitRequest(nil, for: 100))
    }
}
