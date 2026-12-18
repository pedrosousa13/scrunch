import Foundation
import ScrunchCore
import ScrunchDecoderProtocol
import Testing

/// What `FakeSystemActivity` records when a video job begins the activity.
let videoActivityBegan = "begin: Working on a video"

/// Records each begin and end of the system activity, in order.
final class FakeSystemActivity: SystemActivity, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var events: [String] { lock.withLock { recorded } }

    func begin(reason: String) { lock.withLock { recorded.append("begin: \(reason)") } }
    func end() { lock.withLock { recorded.append("end") } }
}

/// Keeps the Mac from idle sleep while a video job runs (#132).
@Suite struct KeepAwakeTests {
    private struct Failure: Error {}

    @Test func theFirstJobBeginsTheActivityAndItsEndEndsIt() async {
        let activity = FakeSystemActivity()
        let keepAwake = KeepAwake(activity: activity)

        let seen = await keepAwake.run { activity.events }

        #expect(seen == [videoActivityBegan])
        #expect(activity.events == [videoActivityBegan, "end"])
    }

    @Test func twoJobsAtOnceHoldOneActivityUntilTheLastEnds() async throws {
        let activity = FakeSystemActivity()
        let keepAwake = KeepAwake(activity: activity)
        let (firstStarted, startFirst) = AsyncStream.makeStream(of: Void.self)
        let (firstReleased, releaseFirst) = AsyncStream.makeStream(of: Void.self)
        let (secondReleased, releaseSecond) = AsyncStream.makeStream(of: Void.self)

        let first = Task {
            await keepAwake.run {
                startFirst.yield()
                for await _ in firstReleased { break }
            }
        }
        for await _ in firstStarted { break }
        let (secondStarted, startSecond) = AsyncStream.makeStream(of: Void.self)
        let second = Task {
            await keepAwake.run {
                startSecond.yield()
                for await _ in secondReleased { break }
            }
        }
        for await _ in secondStarted { break }
        #expect(activity.events == [videoActivityBegan])

        releaseFirst.yield()
        await first.value
        #expect(activity.events == [videoActivityBegan])

        releaseSecond.yield()
        await second.value
        #expect(activity.events == [videoActivityBegan, "end"])
    }

    @Test func aJobThatFailsEndsTheActivity() async {
        let activity = FakeSystemActivity()
        let keepAwake = KeepAwake(activity: activity)

        await #expect(throws: Failure.self) {
            try await keepAwake.run { throw Failure() }
        }

        #expect(activity.events == [videoActivityBegan, "end"])
    }

    @Test func aCancelledJobEndsTheActivity() async {
        let activity = FakeSystemActivity()
        let keepAwake = KeepAwake(activity: activity)
        let (started, start) = AsyncStream.makeStream(of: Void.self)

        let job = Task {
            try await keepAwake.run {
                start.yield()
                try await Task.sleep(for: .seconds(3_600))
            }
        }
        for await _ in started { break }
        job.cancel()

        await #expect(throws: CancellationError.self) { try await job.value }
        #expect(activity.events == [videoActivityBegan, "end"])
    }

    @Test func aJobAfterTheLastEndedBeginsTheActivityAgain() async {
        let activity = FakeSystemActivity()
        let keepAwake = KeepAwake(activity: activity)

        await keepAwake.run {}
        await keepAwake.run {}

        #expect(activity.events == [videoActivityBegan, "end", videoActivityBegan, "end"])
    }
}

/// A helper that refuses every request at once, and records whether the app held the system
/// activity when each request arrived.
final class RecordsTheActivity: NSObject, DecoderXPC, @unchecked Sendable {
    private let activity: FakeSystemActivity
    private let lock = NSLock()
    private var seen: [String: [String]] = [:]
    /// The activity's events as each kind of request arrived.
    var eventsAtArrival: [String: [String]] { lock.withLock { seen } }

    init(_ activity: FakeSystemActivity) { self.activity = activity }

    private func arrived(_ request: String) {
        let events = activity.events
        lock.withLock { seen[request] = events }
    }

    func optimize(
        _ image: Data, id: UUID, quality: String, budgetMilliseconds: Int, removeLocation: Bool, keepOtherMetadata: Bool,
        encoders: Int, reply: @escaping @Sendable (Data?, Bool, NSNumber?, String?, String?) -> Void
    ) {
        arrived("optimize")
        reply(nil, false, nil, nil, "refused")
    }
    func cancelOptimize(id: UUID, reply: @escaping @Sendable () -> Void) { reply() }
    func optimizeFast(
        _ image: Data, removeLocation: Bool, keepOtherMetadata: Bool, encoders: Int,
        reply: @escaping @Sendable (Data?, Bool, NSNumber?, String?, String?) -> Void
    ) {
        arrived("optimizeFast")
        reply(nil, false, nil, nil, "refused")
    }
    func fitUnder(
        _ image: Data, id: UUID, maxBytes: Int, format: String, quality: String, removeLocation: Bool,
        keepOtherMetadata: Bool, encoders: Int, reply: @escaping @Sendable (Data?, Bool, String?, String?) -> Void
    ) {
        arrived("fitUnder")
        reply(nil, false, nil, "refused")
    }
    func convert(
        _ image: Data, id: UUID, format: String, quality: String, budgetMilliseconds: Int, removeLocation: Bool,
        keepOtherMetadata: Bool, encoders: Int, reply: @escaping @Sendable (Data?, String?, String?) -> Void
    ) {
        arrived("convert")
        reply(nil, nil, "refused")
    }
    func exitIfIdle() {}
    func decode(_ image: Data, reply: @escaping @Sendable (Data?, Int, Int, String?) -> Void) {
        arrived("decode")
        reply(nil, 0, 0, "refused")
    }
    func downscale(
        _ image: Data, cropX: Int, cropY: Int, cropWidth: Int, cropHeight: Int, percent: Int, longestSide: Int,
        quality: String, budgetMilliseconds: Int, removeLocation: Bool, keepOtherMetadata: Bool, encoders: Int,
        reply: @escaping @Sendable (Data?, Int, Int, Bool, String?) -> Void
    ) {
        arrived("downscale")
        reply(nil, 0, 0, false, "refused")
    }
    func shownSize(_ image: Data, reply: @escaping @Sendable (Int, Int, String?) -> Void) {
        arrived("shownSize")
        reply(0, 0, "refused")
    }
    func shrinkVideo(_ request: VideoRequest, reply: @escaping @Sendable (VideoReply?, String?) -> Void) {
        arrived(request.size == nil ? "shrinkVideo" : "resizeVideo")
        reply(nil, "refused")
    }
    func convertVideoToGIF(_ request: VideoConvertRequest, reply: @escaping @Sendable (Int, String?) -> Void) {
        arrived("convertVideoToGIF")
        reply(0, "refused")
    }
    func convertVideoToWebM(_ request: VideoConvertRequest, reply: @escaping @Sendable (Int, String?) -> Void) {
        arrived("convertVideoToWebM")
        reply(0, "refused")
    }
    func removeAudio(_ request: AudioRemovalRequest, reply: @escaping @Sendable (Int, String?) -> Void) {
        arrived("removeAudio")
        reply(0, "refused")
    }
    func shrinkPDF(_ request: PDFRequest, reply: @escaping @Sendable (PDFReply?, String?) -> Void) {
        arrived("shrinkPDF")
        reply(nil, "refused")
    }
    func fitPDF(_ request: PDFRequest, maxBytes: Int, reply: @escaping @Sendable (PDFFitReply?, String?) -> Void) {
        reply(nil, "refused")
    }

    #if DEBUG
    func crashForTesting(reply: @escaping @Sendable () -> Void) {}
    func stallForTesting(seconds: Double, reply: @escaping @Sendable () -> Void) {}
    func processIDForTesting(reply: @escaping @Sendable (Int32) -> Void) {}
    func stallsInProgressForTesting(reply: @escaping @Sendable (Int) -> Void) {}
    func compressionsRunningForTesting(reply: @escaping @Sendable (Int) -> Void) {}
    #endif
}

/// Every video job the engine sends the helper holds the activity (#132); no other job does.
@Suite struct XPCEngineKeepAwakeTests {
    private static let held = [videoActivityBegan]
    private static let heldThenEnded = [videoActivityBegan, "end"]

    private static func engine(_ helper: RecordsTheActivity, _ activity: FakeSystemActivity) -> XPCEngine {
        InProcessHelper(helper).engine(keepAwake: KeepAwake(activity: activity))
    }

    private static func handles() throws -> (FileHandle, FileHandle, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "awake-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let (inputURL, outputURL) = (folder.appending(path: "in.mov"), folder.appending(path: "out"))
        try Data().write(to: inputURL)
        try Data().write(to: outputURL)
        return (try FileHandle(forReadingFrom: inputURL), try FileHandle(forUpdating: outputURL), folder)
    }

    @Test func everyVideoJobHoldsTheActivityUntilItEnds() async throws {
        let activity = FakeSystemActivity()
        let helper = RecordsTheActivity(activity)
        let engine = Self.engine(helper, activity)
        let (input, output, folder) = try Self.handles()
        defer { try? FileManager.default.removeItem(at: folder) }
        let jobs: [(String, () async throws -> Void)] = [
            ("shrinkVideo", {
                _ = try await engine.shrinkVideo(
                    input: input, output: output, type: .mov, quality: .balanced, metadata: MetadataPolicy()
                )
            }),
            ("resizeVideo", {
                _ = try await engine.resizeVideo(
                    input: input, output: output, type: .mov, quality: .balanced, metadata: MetadataPolicy(),
                    size: PixelSize(width: 640, height: 360), crop: nil
                )
            }),
            ("convertVideoToGIF", {
                _ = try await engine.convertVideoToGIF(input: input, output: output, type: .mov, quality: .balanced)
            }),
            ("convertVideoToWebM", {
                let facts = VideoFacts(duration: 10, isHDR: false, width: 640, height: 360)
                _ = try await engine.convertVideoToWebM(
                    input: input, output: output, type: .mov, quality: .balanced, facts: facts
                )
            }),
            ("removeAudio", {
                _ = try await engine.removeAudio(input: input, output: output, type: .mov, metadata: MetadataPolicy())
            }),
        ]

        for (name, job) in jobs {
            let before = activity.events.count
            await #expect(throws: EngineFailure.self) { try await job() }
            #expect(helper.eventsAtArrival[name].map { Array($0.dropFirst(before)) } == Self.held, "\(name)")
            #expect(Array(activity.events.dropFirst(before)) == Self.heldThenEnded, "\(name)")
        }
    }

    @Test func imagePDFAndSoundJobsDoNotHoldTheActivity() async throws {
        let activity = FakeSystemActivity()
        let helper = RecordsTheActivity(activity)
        let engine = Self.engine(helper, activity)
        let (input, output, folder) = try Self.handles()
        defer { try? FileManager.default.removeItem(at: folder) }

        _ = try? await engine.optimize(
            Fixture.minimal, quality: .balanced, metadata: MetadataPolicy(), budget: nil, encoders: EncoderSwitches()
        )
        _ = try? await engine.optimizeFast(Fixture.minimal, metadata: MetadataPolicy(), encoders: EncoderSwitches())
        // A sound converts through `convert` too (#139).
        _ = try? await engine.convert(
            Fixture.minimal, to: .mp3, quality: .balanced, metadata: MetadataPolicy(), encoders: EncoderSwitches()
        )
        _ = try? await engine.shrinkPDF(
            input: input, output: output, quality: .balanced, metadata: MetadataPolicy(), shrinkSigned: false
        )

        #expect(Set(helper.eventsAtArrival.keys) == ["optimize", "optimizeFast", "convert", "shrinkPDF"])
        #expect(activity.events.isEmpty)
    }
}
