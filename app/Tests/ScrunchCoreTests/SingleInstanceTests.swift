import Foundation
import ScrunchCore
import Testing

/// Only one Scrunch runs at a time (#91): the new one asks every other one to quit.
@Suite struct SingleInstanceTests {
    private let ownPID: pid_t = 500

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

    /// Both the Release and the Debug build quit, through the injected quit action.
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

    @Test func aQuitRequestNamesItsTargetAndItsSender() {
        let request = SingleInstance.quitRequestObject(target: 100, sender: 200)

        #expect(SingleInstance.quitRequestSender(request, for: 100) == 200)
        #expect(SingleInstance.quitRequestSender(request, for: 200) == nil)
        #expect(SingleInstance.quitRequestSender(nil, for: 100) == nil)
        #expect(SingleInstance.quitRequestSender("100", for: 100) == nil)
        #expect(SingleInstance.quitRequestSender("100:x", for: 100) == nil)
    }

    @Test func atLaunchQuitsItselfWhenANewerInstanceRuns() {
        let own = RunningApp(bundleID: "me.pedrosousa.scrunch", pid: 100, launchDate: date(0))
        let newer = RunningApp(bundleID: "me.pedrosousa.scrunch.debug", pid: 50, launchDate: date(1))

        #expect(SingleInstance.newerInstanceRuns(in: [own, newer], own: own))
    }

    @Test func atLaunchStaysWhenItIsTheNewest() {
        let older = RunningApp(bundleID: "me.pedrosousa.scrunch", pid: 100, launchDate: date(0))
        let own = RunningApp(bundleID: "me.pedrosousa.scrunch", pid: 50, launchDate: date(1))

        #expect(!SingleInstance.newerInstanceRuns(in: [older, own], own: own))
        #expect(!SingleInstance.newerInstanceRuns(in: [own], own: own))
    }

    @Test func atLaunchStaysWhenOnlyALookAlikeIsNewer() {
        let own = RunningApp(bundleID: "me.pedrosousa.scrunch", pid: 100, launchDate: date(0))
        let running = [own] + [
            "me.pedrosousa.scrunch.decoder", "me.pedrosousa.scrunch.debug.decoder",
            "me.pedrosousa.scrunch.integration-tests", "com.apple.finder",
        ].enumerated().map { RunningApp(bundleID: $1, pid: pid_t(200 + $0), launchDate: date(1)) }

        #expect(!SingleInstance.newerInstanceRuns(in: running, own: own))
    }

    @Test func obeysAQuitRequestFromANewerScrunch() {
        let own = RunningApp(bundleID: "me.pedrosousa.scrunch", pid: 100, launchDate: date(0))
        let sender = RunningApp(bundleID: "me.pedrosousa.scrunch.debug", pid: 50, launchDate: date(1))

        #expect(SingleInstance.shouldObeyQuitRequest(from: sender, own: own))
    }

    @Test func ignoresAQuitRequestFromAnOlderScrunch() {
        let sender = RunningApp(bundleID: "me.pedrosousa.scrunch", pid: 100, launchDate: date(0))
        let own = RunningApp(bundleID: "me.pedrosousa.scrunch", pid: 50, launchDate: date(1))

        #expect(!SingleInstance.shouldObeyQuitRequest(from: sender, own: own))
        #expect(!SingleInstance.shouldObeyQuitRequest(from: own, own: own))
    }

    @Test func ignoresAQuitRequestFromANonScrunchOrUnresolvedSender() {
        let own = RunningApp(bundleID: "me.pedrosousa.scrunch", pid: 100, launchDate: date(0))
        for bundleID in ["me.pedrosousa.scrunch.decoder", "me.pedrosousa.scrunch.integration-tests",
                         "com.apple.finder", nil] {
            let sender = RunningApp(bundleID: bundleID, pid: 200, launchDate: date(1))
            #expect(!SingleInstance.shouldObeyQuitRequest(from: sender, own: own))
        }
        #expect(!SingleInstance.shouldObeyQuitRequest(from: nil, own: own))
    }

    /// Two instances that start at nearly the same time ask each other to quit: exactly one obeys.
    @Test func aTieOnLaunchDateIsBrokenByPIDSoExactlyOneSurvives() {
        let first = RunningApp(bundleID: "me.pedrosousa.scrunch", pid: 100, launchDate: date(0))
        let second = RunningApp(bundleID: "me.pedrosousa.scrunch.debug", pid: 200, launchDate: date(0))

        #expect(SingleInstance.shouldObeyQuitRequest(from: second, own: first))
        #expect(!SingleInstance.shouldObeyQuitRequest(from: first, own: second))
        #expect(SingleInstance.newerInstanceRuns(in: [first, second], own: first))
        #expect(!SingleInstance.newerInstanceRuns(in: [first, second], own: second))
    }

    @Test func anInstanceWithoutALaunchDateCountsAsOldest() {
        let own = RunningApp(bundleID: "me.pedrosousa.scrunch", pid: 100, launchDate: date(0))
        let unknown = RunningApp(bundleID: "me.pedrosousa.scrunch", pid: 200, launchDate: nil)

        #expect(!SingleInstance.shouldObeyQuitRequest(from: unknown, own: own))
        #expect(SingleInstance.shouldObeyQuitRequest(from: own, own: unknown))
    }

    /// An XCTest host takes no part (#180), so parallel test runs do not quit each other's host.
    /// The environment as Xcode 26 set it in the integration test host, on 2026-12-09.
    @Test func anXCTestHostTakesNoPart() {
        let testHost = [
            "XCTestConfigurationFilePath": "",
            "XCTestBundlePath": "Contents/PlugIns/ScrunchIntegrationTests.xctest",
            "XCTestSessionIdentifier": "2945BFE3-476D-473C-AC7E-BB6A8037B674",
            "XCInjectBundleInto": "unused",
            "XCODE_SCHEME_NAME": "Scrunch",
            "__CFBundleIdentifier": "me.pedrosousa.scrunch.debug",
        ]

        #expect(!SingleInstance.takesPart(environment: testHost))
        #expect(!SingleInstance.takesPart(environment: ["XCTestConfigurationFilePath": ""]))
        #expect(!SingleInstance.takesPart(environment: ["XCTestSessionIdentifier": "2945BFE3"]))
    }

    /// An ordinary launch, from Finder or from Xcode's Run action, takes part.
    @Test func anOrdinaryLaunchTakesPart() {
        let launch = [
            "HOME": "/Users/someone",
            "XCODE_SCHEME_NAME": "Scrunch",
            "__CFBundleIdentifier": "me.pedrosousa.scrunch.debug",
        ]

        #expect(SingleInstance.takesPart(environment: launch))
        #expect(SingleInstance.takesPart(environment: [:]))
    }

    private func date(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSinceReferenceDate: 800_000_000 + seconds)
    }
}
