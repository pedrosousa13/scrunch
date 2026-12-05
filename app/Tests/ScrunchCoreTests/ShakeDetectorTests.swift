import Foundation
import ScrunchCore
import Testing

/// #104: shaking the pointer during a drag shows the drop zone. The detector sees timestamped
/// pointer positions, sampled about every 16 ms, as the app does during a drag.
@Suite struct ShakeDetectorTests {
    /// Feeds the detector samples every `step` seconds along straight lines through `xs`, from
    /// time 0, and says whether any sample detected a shake.
    private func shakes(through xs: [Double], segment duration: TimeInterval, y: Double = 0) -> Bool {
        var detector = ShakeDetector()
        let step = 0.016
        var time = 0.0
        var shook = false
        for (from, to) in zip(xs, xs.dropFirst()) {
            let samples = max(1, Int((duration / step).rounded()))
            for index in 1...samples {
                let x = from + (to - from) * Double(index) / Double(samples)
                time += step
                if detector.pointerMoved(to: CGPoint(x: x, y: y), at: time) { shook = true }
            }
        }
        return shook
    }

    @Test func aQuickBackAndForthShakeIsDetected() {
        #expect(shakes(through: [0, 80, 0, 80, 0], segment: 0.1))
    }

    @Test func aStraightDragIsNotAShake() {
        #expect(!shakes(through: [0, 400, 900], segment: 0.3))
    }

    @Test func aDragThatOvershootsAndComesBackIsNotAShake() {
        #expect(!shakes(through: [0, 500, 420, 460], segment: 0.15))
    }

    @Test func aSlowWiggleIsNotAShake() {
        #expect(!shakes(through: [0, 80, 0, 80, 0, 80], segment: 0.4))
    }

    @Test func smallJitterIsNotAShake() {
        #expect(!shakes(through: [0, 12, 0, 12, 0, 12, 0, 12, 0], segment: 0.05))
    }

    @Test func upAndDownIsNotAShake() {
        var detector = ShakeDetector()
        var shook = false
        for (index, y) in [0.0, 80, 0, 80, 0].enumerated() {
            if detector.pointerMoved(to: CGPoint(x: 100, y: y), at: Double(index) * 0.1) { shook = true }
        }
        #expect(!shook)
    }
}
