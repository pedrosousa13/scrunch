import AppKit
import ScrunchCore
import Testing

@MainActor
final class MonitorHarness {
    let timer = FakePollTimer()
    var behavior: NSPasteboard.AccessBehavior
    private(set) var changes: [PasteAccessState] = []
    private(set) var monitor: PasteAccessMonitor!

    private init(_ behavior: NSPasteboard.AccessBehavior) { self.behavior = behavior }

    static func make(_ behavior: NSPasteboard.AccessBehavior) async -> MonitorHarness {
        let h = MonitorHarness(behavior)
        h.monitor = await PasteAccessMonitor(
            accessBehavior: { [unowned h] in h.behavior },
            recheckTimer: h.timer,
            onChange: { [unowned h] in h.changes.append($0) }
        )
        return h
    }

    /// Fires the recheck timer and lets the read it started come back.
    func fire() async {
        timer.fire()
        for _ in 0..<20 { await Task.yield() }
    }
}

@MainActor
@Suite struct PasteAccessMonitorTests {
    @Test func readableAccessNeedsNoRecheck() async {
        let h = await MonitorHarness.make(.ask)
        #expect(h.monitor.state == .asks)
        #expect(!h.timer.isStarted)
    }

    @Test func deniedAtLaunchRechecksUntilAccessIsBack() async {
        let h = await MonitorHarness.make(.alwaysDeny)
        #expect(h.monitor.state == .denied)
        #expect(h.timer.isStarted)

        await h.fire()
        #expect(h.changes.isEmpty)

        h.behavior = .alwaysAllow
        await h.fire()
        #expect(h.monitor.state == .allowed)
        #expect(h.changes == [.allowed])
        #expect(!h.timer.isStarted)
    }

    @Test func refreshReportsOnlyChanges() async {
        let h = await MonitorHarness.make(.alwaysAllow)
        await h.monitor.refresh()
        #expect(h.changes.isEmpty)

        h.behavior = .alwaysDeny
        await h.monitor.refresh()
        #expect(h.changes == [.denied])
        #expect(h.timer.isStarted)

        h.behavior = .ask
        await h.monitor.refresh()
        #expect(h.changes == [.denied, .asks])
        #expect(!h.timer.isStarted)
    }
}
