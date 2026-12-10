/// Compare's footer line (docs/design/README.md, "Compare"; #153): plain words from the
/// result's SSIMULACRA2 score, then the score rounded to a whole number, such as "Looks nearly
/// the same (score 84)". The words follow the engine's scale: 85 shows no visible difference,
/// 80 is Balanced's target and 70 Smallest's.
public enum CompareVerdict {
    /// The engine's scale, repeated from engine/src/lib.rs (the app does not link the engine);
    /// a test checks them against it.
    static let noVisibleDifference = 85.0
    static let balancedTarget = 80.0
    static let smallestTarget = 70.0

    /// Identical pixels (100) read as the Lossless verdict, not as a score. With no score (an
    /// entry from before #153, or a result the engine did not score), the preset's verdict.
    public static func line(score: Double?, preset: QualityPreset) -> String {
        guard let score else { return preset.verdict }
        if score >= 100 { return QualityPreset.lossless.verdict }
        // Below 100 the pixels differ, so the score never rounds up to 100.
        let rounded = min(Int(score.rounded()), 99)
        let words = switch Double(rounded) {
        case noVisibleDifference...: "Looks the same"
        case balancedTarget...: QualityPreset.balanced.verdict
        case smallestTarget...: QualityPreset.smallest.verdict
        default: "Visible changes"
        }
        return "\(words) (score \(rounded))"
    }
}

extension QualityPreset {
    /// What the preset promises, from its target: Compare's footer when the result has no
    /// score, and onboarding's line under each preset.
    public var verdict: String {
        switch self {
        case .lossless: return "Every pixel is the same"
        case .balanced: return "Looks nearly the same"
        case .smallest: return "Small changes if you zoom in"
        }
    }
}
