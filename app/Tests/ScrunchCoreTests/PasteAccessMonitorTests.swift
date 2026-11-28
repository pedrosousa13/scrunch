import AppKit
import ScrunchCore
import Testing

@MainActor
final class MonitorHarness {
    let timer = FakePollTimer()
    var behavior: NSPasteboard.AccessBehavior
    private(set) var changes: [PasteAccessState] = []
    lazy var monitor = PasteAccessMonitor(
        accessBehavior: { [unowned self] in behavior },
        recheckTimer: timer,
        onChange: { [unowned self] in changes.append($0) }
    )

    init(_ behavior: NSPasteboard.AccessBehavior) { self.behavior = behavior }
}

@MainActor
@Suite struct PasteAccessMonitorTests {
    @Test func readableAccessNeedsNoRecheck() {
        let h = MonitorHarness(.ask)
        #expect(h.monitor.state == .asks)
        #expect(!h.timer.isStarted)
    }

    @Test func deniedAtLaunchRechecksUntilAccessIsBack() {
        let h = MonitorHarness(.alwaysDeny)
        #expect(h.monitor.state == .denied)
        #expect(h.timer.isStarted)

        h.timer.fire()
        #expect(h.changes.isEmpty)

        h.behavior = .alwaysAllow
        h.timer.fire()
        #expect(h.monitor.state == .allowed)
        #expect(h.changes == [.allowed])
        #expect(!h.timer.isStarted)
    }

    @Test func refreshReportsOnlyChanges() {
        let h = MonitorHarness(.alwaysAllow)
        h.monitor.refresh()
        #expect(h.changes.isEmpty)

        h.behavior = .alwaysDeny
        h.monitor.refresh()
        #expect(h.changes == [.denied])
        #expect(h.timer.isStarted)

        h.behavior = .ask
        h.monitor.refresh()
        #expect(h.changes == [.denied, .asks])
        #expect(!h.timer.isStarted)
    }
}
