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
        _ image: Data, quality: QualityPreset, metadata: ScrunchCore.MetadataPolicy, budget: Duration?,
        encoders: EncoderSwitches
    ) async throws(EngineFailure) -> OptimizeOutcome {
        do {
            let options = OptimizeOptions(
                quality: quality.engineQuality, timeBudgetMs: nil, metadata: Self.engine(metadata),
                shrinkHdr: encoders.shrinkHDR, pureRustPng: encoders.pureRustPNG,
                ownPngQuantizer: encoders.ownPNGQuantizer, pureRustWebp: false, pureRustJpeg: encoders.pureRustJPEG
            )
            let result = try ScrunchEngine.optimize(input: image, options: options)
            guard result.report.changed else {
                return .unchanged(ScrunchDecoderProtocol.UnchangedReason(result.report.unchangedReason))
            }
            return .changed(result.bytes, transparent: result.transparent, score: result.report.score)
        } catch {
            throw .rejected("\(error)")
        }
    }

    func optimizeFast(
        _ image: Data, metadata: ScrunchCore.MetadataPolicy, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> OptimizeOutcome {
        do {
            let result = try ScrunchEngine.optimizeFast(
                input: image, metadata: Self.engine(metadata), pureRustPng: encoders.pureRustPNG
            )
            guard result.report.changed else {
                return .unchanged(ScrunchDecoderProtocol.UnchangedReason(result.report.unchangedReason))
            }
            return .changed(result.bytes, transparent: result.transparent, score: result.report.score)
        } catch {
            throw .rejected("\(error)")
        }
    }

    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: ScrunchCore.MetadataPolicy,
        encoders: EncoderSwitches
    ) async throws(EngineFailure) -> Data {
        let target = try Self.imageFormat(format)
        do {
            let options = OptimizeOptions(
                quality: quality.engineQuality, timeBudgetMs: nil, metadata: Self.engine(metadata),
                pureRustPng: encoders.pureRustPNG, ownPngQuantizer: encoders.ownPNGQuantizer,
                pureRustWebp: encoders.pureRustWebP, pureRustJpeg: encoders.pureRustJPEG
            )
            return try ScrunchEngine.convert(input: image, format: target, options: options)
        } catch {
            throw .rejected("\(error)")
        }
    }

    func fit(
        _ image: Data, under maxBytes: Int, as format: ImageType, quality: QualityPreset,
        metadata: ScrunchCore.MetadataPolicy, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> ScrunchCore.FitOutcome {
        do {
            let options = OptimizeOptions(
                quality: quality.engineQuality, timeBudgetMs: nil, metadata: Self.engine(metadata),
                pureRustPng: encoders.pureRustPNG, ownPngQuantizer: encoders.ownPNGQuantizer, pureRustWebp: false,
                pureRustJpeg: encoders.pureRustJPEG
            )
            let result = try ScrunchEngine.fitUnderAs(
                input: image, format: try Self.imageFormat(format), maxBytes: UInt64(maxBytes), options: options,
                cancellation: Cancellation()
            )
            switch result.outcome {
            case let .fitted(downscaled): return .fitted(result.bytes, downscaled: downscaled)
            case .underLimit: return .underLimit
            case .doesNotFit: return .doesNotFit
            case .cancelled: throw EngineFailure.cancelled
            }
        } catch let failure as EngineFailure {
            throw failure
        } catch {
            throw .rejected("\(error)")
        }
    }

    func decode(_ image: Data) async throws(EngineFailure) -> ScrunchCore.DecodedImage {
        do {
            let decoded = try ScrunchEngine.decode(input: image)
            return ScrunchCore.DecodedImage(width: Int(decoded.width), height: Int(decoded.height), rgba: decoded.rgba)
        } catch {
            throw .rejected("\(error)")
        }
    }

    func downscale(
        _ image: Data, cropTo crop: PixelRect?, toPercent percent: Int, longestSide: Int?, quality: QualityPreset,
        metadata: ScrunchCore.MetadataPolicy, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> DownscaledImage {
        do {
            let options = OptimizeOptions(
                quality: quality.engineQuality, timeBudgetMs: nil, metadata: Self.engine(metadata),
                pureRustPng: encoders.pureRustPNG, ownPngQuantizer: encoders.ownPNGQuantizer, pureRustWebp: false,
                pureRustJpeg: encoders.pureRustJPEG
            )
            let rect = crop.map {
                ScrunchEngine.CropRect(x: UInt32($0.x), y: UInt32($0.y), width: UInt32($0.width), height: UInt32($0.height))
            }
            let resized = try ScrunchEngine.optimizeResized(
                input: image, resize: Resize(crop: rect, percent: UInt8(percent), maxSide: longestSide.map(UInt32.init)),
                options: options
            )
            return DownscaledImage(
                data: resized.bytes, width: Int(resized.width), height: Int(resized.height), transparent: resized.transparent
            )
        } catch {
            throw .rejected("\(error)")
        }
    }

    /// The helper's own PDF shrink (`DecoderService.shrinkPDF`), in the test process: the engine's
    /// signature check and Ghostscript, through the two handles.
    func shrinkPDF(
        input: FileHandle, output: FileHandle, quality: QualityPreset, metadata: ScrunchCore.MetadataPolicy,
        shrinkSigned: Bool
    ) async throws(EngineFailure) -> PDFOutcome {
        let request = PDFRequest(
            input: input, output: output, quality: quality, metadata: metadata, shrinkSigned: shrinkSigned
        )
        let reply: (PDFReply?, String?) = await withCheckedContinuation { continuation in
            DecoderService().shrinkPDF(request) { continuation.resume(returning: ($0, $1)) }
        }
        guard let outcome = reply.0?.outcome else { throw .rejected(reply.1 ?? "the decoder sent no PDF") }
        return outcome
    }

    /// The helper's own Fit under for a PDF (`DecoderService.fitPDF`, #136), in the test process:
    /// the engine's ladder and Ghostscript, through the two handles.
    func fitPDF(
        input: FileHandle, output: FileHandle, under maxBytes: Int, quality: QualityPreset,
        metadata: ScrunchCore.MetadataPolicy, shrinkSigned: Bool
    ) async throws(EngineFailure) -> PDFFitOutcome {
        let request = PDFRequest(
            input: input, output: output, quality: quality, metadata: metadata, shrinkSigned: shrinkSigned
        )
        let reply: (PDFFitReply?, String?) = await withCheckedContinuation { continuation in
            DecoderService().fitPDF(request, maxBytes: maxBytes) { continuation.resume(returning: ($0, $1)) }
        }
        guard let outcome = reply.0?.outcome else { throw .rejected(reply.1 ?? "the decoder sent no PDF") }
        return outcome
    }

    func shownSize(of image: Data) async throws(EngineFailure) -> PixelSize {
        do {
            let size = try ScrunchEngine.shownSize(input: image)
            return PixelSize(width: Int(size.width), height: Int(size.height))
        } catch {
            throw .rejected("\(error)")
        }
    }

    /// The engine's format for an image output format.
    private static func imageFormat(_ format: ImageType) throws(EngineFailure) -> ImageFormat {
        switch format {
        case .png: .png
        case .jpeg: .jpeg
        case .webp: .webP
        case .avif: .avif
        case .heic, .tiff, .gif, .mp4, .mov, .wav, .aiff, .flac, .mp3, .m4a, .pdf, .webm:
            throw .rejected("\(format.name) is not an image output format")
        }
    }

    private static func engine(_ metadata: ScrunchCore.MetadataPolicy) -> ScrunchEngine.MetadataPolicy {
        ScrunchEngine.MetadataPolicy(removeLocation: metadata.removeLocation, keepOther: metadata.keepOther)
    }
}

extension Engine {
    /// The test engines that only shrink do not fit (#121); `LocalEngine` does, with the real
    /// engine.
    func fit(
        _ image: Data, under maxBytes: Int, as format: ImageType, quality: QualityPreset,
        metadata: ScrunchCore.MetadataPolicy, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> ScrunchCore.FitOutcome {
        throw .rejected("this test engine does not fit")
    }
}
