import Foundation
import ScrunchCore
import Testing

@Suite struct StatisticsTests {
    private func withPrivateDefaults(_ body: (UserDefaults) -> Void) {
        let name = "scrunch-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        body(defaults)
    }

    @Test func totalsStartAtZero() {
        withPrivateDefaults { defaults in
            let statistics = Statistics(defaults: defaults)

            #expect(statistics.imagesOptimized == 0)
            #expect(statistics.bytesSaved == 0)
        }
    }

    @Test func eachShrunkImageAddsToTheTotalsAndTheyPersist() {
        withPrivateDefaults { defaults in
            Statistics(defaults: defaults).record(.replaced(before: 2_400_000, after: 380_000))
            Statistics(defaults: defaults).record(.replaced(before: 1_000, after: 400))

            let statistics = Statistics(defaults: defaults)
            #expect(statistics.imagesOptimized == 2)
            #expect(statistics.bytesSaved == 2_020_600)
        }
    }

    /// Several copied files (#73): each shrunk file counts.
    @Test func eachShrunkFileOfSeveralCounts() {
        withPrivateDefaults { defaults in
            Statistics(defaults: defaults).record(.filesReplaced(shrunk: 3, files: 5, before: 3_000, after: 1_000))

            let statistics = Statistics(defaults: defaults)
            #expect(statistics.imagesOptimized == 3)
            #expect(statistics.bytesSaved == 2_000)
        }
    }

    /// Removing the location where it is changes the image but not its size.
    @Test func anImageReplacedAtTheSameSizeCountsWithNothingSaved() {
        withPrivateDefaults { defaults in
            Statistics(defaults: defaults).record(.replaced(before: 1_000, after: 1_000))

            let statistics = Statistics(defaults: defaults)
            #expect(statistics.imagesOptimized == 1)
            #expect(statistics.bytesSaved == 0)
        }
    }

    @Test func runsThatDidNotShrinkTheImageCountNothing() {
        withPrivateDefaults { defaults in
            let statistics = Statistics(defaults: defaults)
            let outcomes: [ClipboardOutcome] = [
                .unchanged(size: 1_000, reason: .alreadyOptimal), .skipped(.concealed), .noImage,
                .cancelled, .clipboardChanged, .failed(reason: "bad"), .accessDenied,
            ]
            outcomes.forEach(statistics.record)

            #expect(statistics.imagesOptimized == 0)
            #expect(statistics.bytesSaved == 0)
        }
    }

    @Test func resetSetsTheTotalsBackToZero() {
        withPrivateDefaults { defaults in
            Statistics(defaults: defaults).record(.replaced(before: 2_000, after: 500))

            Statistics(defaults: defaults).reset()

            let statistics = Statistics(defaults: defaults)
            #expect(statistics.imagesOptimized == 0)
            #expect(statistics.bytesSaved == 0)
        }
    }

    /// The words after the count, in the menu's totals and in Settings.
    @Test func oneImageIsSingular() {
        #expect(Statistics.imagesOptimizedLabel(1) == "image optimized")
        #expect(Statistics.imagesOptimizedLabel(0) == "images optimized")
        #expect(Statistics.imagesOptimizedLabel(12) == "images optimized")
    }
}
