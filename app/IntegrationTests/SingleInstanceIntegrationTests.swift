import Foundation
@testable import Scrunch
import ScrunchCore
import Testing

/// The test host takes no part in the single-instance check (#180), so a Scrunch that another
/// worktree's test run launches cannot quit this run's host.
@MainActor @Suite struct SingleInstanceIntegrationTests {
    @Test func theTestHostSkipsTheSingleInstanceCheck() {
        #expect(!SingleInstance.takesPart(environment: ProcessInfo.processInfo.environment))
        // It does not listen for quit requests: a newer Scrunch's request quits nothing.
        #expect(AppDelegate.quitRequestObserver == nil)
    }
}
