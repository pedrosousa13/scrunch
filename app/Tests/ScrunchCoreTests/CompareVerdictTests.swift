import Foundation
@testable import ScrunchCore
import Testing

/// Compare's footer line (#153): plain words from the result's score, with the score rounded.
@Suite struct CompareVerdictTests {
    @Test(arguments: [
        (99.6, "Looks the same (score 99)"),
        (92.4, "Looks the same (score 92)"),
        (85.0, "Looks the same (score 85)"),
        (84.5, "Looks the same (score 85)"),
        (84.4, "Looks nearly the same (score 84)"),
        (80.0, "Looks nearly the same (score 80)"),
        (79.5, "Looks nearly the same (score 80)"),
        (79.4, "Small changes if you zoom in (score 79)"),
        (70.0, "Small changes if you zoom in (score 70)"),
        (69.4, "Visible changes (score 69)"),
        (41.0, "Visible changes (score 41)"),
    ])
    func aScoreReadsAsWordsAndTheRoundedScore(score: Double, line: String) {
        #expect(CompareVerdict.line(score: score, preset: .balanced) == line)
    }

    /// Identical pixels are not a grade: they read as the Lossless verdict, whatever the preset.
    @Test(arguments: QualityPreset.allCases)
    func identicalPixelsReadAsTheLosslessVerdict(preset: QualityPreset) {
        #expect(CompareVerdict.line(score: 100, preset: preset) == "Every pixel is the same")
    }

    /// An entry from before #153, or a result the engine did not score: the preset's verdict.
    @Test func withNoScoreThePresetsVerdictShows() {
        #expect(CompareVerdict.line(score: nil, preset: .lossless) == "Every pixel is the same")
        #expect(CompareVerdict.line(score: nil, preset: .balanced) == "Looks nearly the same")
        #expect(CompareVerdict.line(score: nil, preset: .smallest) == "Small changes if you zoom in")
    }

    /// The app does not link the engine, so the scale's scores are repeated here: they must be
    /// the ones engine/src/lib.rs sets (`BALANCED_SCORE`, `SMALLEST_SCORE`, and the 85 its
    /// `Quality` doc gives as no visible difference).
    @Test func theScaleIsTheEngines() throws {
        let file = URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "engine/src/lib.rs")
        let source = try String(contentsOf: file, encoding: .utf8)

        #expect(source.contains("pub const BALANCED_SCORE: f64 = \(CompareVerdict.balancedTarget);"))
        #expect(source.contains("pub const SMALLEST_SCORE: f64 = \(CompareVerdict.smallestTarget);"))
        #expect(source.contains("\(Int(CompareVerdict.noVisibleDifference)) = no visible difference"))
    }
}
