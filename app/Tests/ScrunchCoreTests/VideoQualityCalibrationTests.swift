import AVFoundation
import Foundation
@testable import ScrunchDecoderService
import ScrunchDecoderProtocol
import Testing

/// The benchmark that makes the video quality table (#125), and the check that the table in the
/// code is the one it made. docs/benchmarks/2026-12-10-video-quality.md has how to run it and its
/// last result.
@Suite struct VideoQualityCalibrationTests {
    /// The qualities tried, from the lowest: VideoToolbox's `AVVideoQualityKey` in steps of 0.05.
    static let grid = stride(from: 0.30, through: 1.0, by: 0.05).map { ($0 * 100).rounded() / 100 }

    /// The table in the code is the one the benchmark wrote in its report.
    @Test func theTableIsTheBenchmarksOutput() throws {
        let report = URL(filePath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent()
            .appending(path: "../../../docs/benchmarks/2026-12-10-video-quality.md")
        let rows = try String(contentsOf: report, encoding: .utf8).split(separator: "\n")
            .filter { $0.hasPrefix("| hevc |") || $0.hasPrefix("| h264 |") }
            .map { $0.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) } }
        var reported = VideoQuality(hevc: [:], h264: [:])
        for row in rows {
            guard let preset = QualityPreset(rawValue: row[1]), let value = Double(row[2]) else { continue }
            if row[0] == "hevc" { reported.hevc[preset] = value } else { reported.h264[preset] = value }
        }
        #expect(reported == VideoQuality.calibrated)
    }

    /// Each lossy preset has a value from the grid for each codec, Smallest's no higher than
    /// Balanced's; Lossless has none: it copies the samples.
    @Test(arguments: VideoQuality.Codec.allCases)
    func eachPresetMapsToAValueFromTheTable(_ codec: VideoQuality.Codec) throws {
        let table = VideoQuality.calibrated
        #expect(table.value(for: .lossless, codec: codec) == nil)
        let balanced = try #require(table.value(for: .balanced, codec: codec))
        let smallest = try #require(table.value(for: .smallest, codec: codec))
        #expect(Self.grid.contains(balanced))
        #expect(Self.grid.contains(smallest))
        #expect(smallest <= balanced)
    }

    /// The benchmark. Runs only with SCRUNCH_VIDEO_CALIBRATION=1, and prints the table.
    ///
    /// For each codec and lossy preset it finds, on each clip, the lowest quality on the grid
    /// whose sampled frames all meet the preset's target (a bisection: quality only rises with
    /// the setting), and keeps the highest of those over the clips, so every clip passes.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SCRUNCH_VIDEO_CALIBRATION"] == "1"))
    func calibrate() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "VideoCalibration-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var clips: [URL] = []
        for scene in 0..<3 {
            let clip = folder.appending(path: "clip-\(scene).mov")
            var options = VideoFixture.Options(audio: false)
            options.scene = scene
            try await VideoFixture.write(to: clip, options)
            clips.append(clip)
        }
        var table = VideoQuality(hevc: [:], h264: [:])
        var lines: [String] = []
        for codec in VideoQuality.Codec.allCases {
            for preset in [QualityPreset.balanced, .smallest] {
                let target = try #require(VideoQuality.target(for: preset))
                var needed = Self.grid[0]
                for (index, clip) in clips.enumerated() {
                    let (quality, note) = try await lowestPassing(clip, codec: codec, target: target, in: folder)
                    lines.append("| \(codec.rawValue) | \(preset.rawValue) | clip \(index) | \(note) |")
                    needed = max(needed, quality)
                }
                if codec == .hevc { table.hevc[preset] = needed } else { table.h264[preset] = needed }
                lines.append("| \(codec.rawValue) | \(preset.rawValue) | \(needed) |")
            }
        }
        print(lines.joined(separator: "\n"))
        print("hevc: \(table.hevc), h264: \(table.h264)")
    }

    /// The lowest grid quality whose sampled frames of `clip` all meet `target`, and a note of
    /// the size and lowest score there; the top of the grid when none does.
    private func lowestPassing(
        _ clip: URL, codec: VideoQuality.Codec, target: Double, in folder: URL
    ) async throws -> (Double, String) {
        var (low, high) = (-1, Self.grid.count - 1)
        var notes: [Int: String] = [:]
        // Invariant: high passes (or is the top), low fails (or is below the grid).
        while high - low > 1 {
            let middle = (low + high) / 2
            let (passes, note) = try await trial(clip, codec: codec, quality: Self.grid[middle], target: target, in: folder)
            notes[middle] = note
            if passes { high = middle } else { low = middle }
        }
        if notes[high] == nil {
            notes[high] = try await trial(clip, codec: codec, quality: Self.grid[high], target: target, in: folder).1
        }
        return (Self.grid[high], "q \(Self.grid[high]): \(notes[high] ?? "")")
    }

    private func trial(
        _ clip: URL, codec: VideoQuality.Codec, quality: Double, target: Double, in folder: URL
    ) async throws -> (Bool, String) {
        let output = folder.appending(path: "trial.mov")
        try? FileManager.default.removeItem(at: output)
        try await Video.encode(clip, to: output, as: .mov, codec: codec, quality: quality)
        let scores = try await VideoFrameScore.scores(
            of: AVURLAsset(url: output), against: AVURLAsset(url: clip), target: target
        )
        let size = try FileManager.default.attributesOfItem(atPath: output.path)[.size] as? Int ?? 0
        let original = try FileManager.default.attributesOfItem(atPath: clip.path)[.size] as? Int ?? 0
        let lowest = scores.min() ?? 0
        return (lowest >= target, "\(size * 100 / max(original, 1))% of the original, lowest score \(lowest)")
    }
}
