import Foundation
import ScrunchCore
import ScrunchDecoderProtocol
import ScrunchDecoderService
import ScrunchEngine

/// Calls the engine in the test process, for tests about what the optimizer does with results.
/// The app never does this: it uses `XPCEngine`. It ignores the time budget, so results do not
/// depend on how fast the test machine is.
struct LocalEngine: Engine {
    func optimize(
        _ image: Data, quality: QualityPreset, metadata: ScrunchCore.MetadataPolicy, budget: Duration
    ) async throws(EngineFailure) -> OptimizeOutcome {
        do {
            let options = OptimizeOptions(quality: quality.engineQuality, timeBudgetMs: nil, metadata: Self.engine(metadata))
            let result = try ScrunchEngine.optimize(input: image, options: options)
            guard result.report.changed else {
                return .unchanged(ScrunchDecoderProtocol.UnchangedReason(result.report.unchangedReason))
            }
            return .changed(result.bytes)
        } catch {
            throw .rejected("\(error)")
        }
    }

    func optimizeFast(_ image: Data, metadata: ScrunchCore.MetadataPolicy) async throws(EngineFailure) -> OptimizeOutcome {
        do {
            let result = try ScrunchEngine.optimizeFast(input: image, metadata: Self.engine(metadata))
            guard result.report.changed else {
                return .unchanged(ScrunchDecoderProtocol.UnchangedReason(result.report.unchangedReason))
            }
            return .changed(result.bytes)
        } catch {
            throw .rejected("\(error)")
        }
    }

    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: ScrunchCore.MetadataPolicy
    ) async throws(EngineFailure) -> Data {
        let target: ImageFormat = format == .png ? .png : .jpeg
        do {
            let options = OptimizeOptions(quality: quality.engineQuality, timeBudgetMs: nil, metadata: Self.engine(metadata))
            return try ScrunchEngine.convert(input: image, format: target, options: options)
        } catch {
            throw .rejected("\(error)")
        }
    }

    func isOpaque(_ image: Data) async throws(EngineFailure) -> Bool {
        do {
            return try ScrunchEngine.isOpaque(input: image)
        } catch {
            throw .rejected("\(error)")
        }
    }

    func decode(_ image: Data) async throws(EngineFailure) -> ScrunchCore.DecodedImage {
        fatalError("not used")
    }

    private static func engine(_ metadata: ScrunchCore.MetadataPolicy) -> ScrunchEngine.MetadataPolicy {
        ScrunchEngine.MetadataPolicy(removeLocation: metadata.removeLocation, keepOther: metadata.keepOther)
    }
}
