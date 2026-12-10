import Foundation
import ScrunchEngine

/// Fit under (#121) for the formats the helper reads with ImageIO: HEIC, WebP, AVIF and TIFF,
/// kept in their own format. The quality goes lower first: the shrink at the run's preset, then
/// at each lower preset. Only when Smallest is still too large does the image get smaller, in
/// the minus button's steps (#116), each written at Smallest by `ImageIODownscale`. A TIFF is
/// lossless at every preset, so only a smaller size makes it much smaller. A file already under
/// the limit still gets the shrink at the run's preset, as the run gave; it stays only when that
/// finds nothing smaller. An animated or multi-page file does not fit: it is not flattened. An
/// HDR file does not fit either, as `ImageIOInput.still` finds it HDR; the app offers no Fit
/// under for an HDR result anyway (`ResultDownscaler`).
enum ImageIOFit {
    enum Outcome: Equatable {
        case fitted(Data, downscaled: Bool)
        case underLimit
        case doesNotFit
        /// `stopped` said to stop, between two steps.
        case stopped
    }

    /// The presets from the best down.
    private static let presets: [Quality] = [.lossless, .balanced, .smallest]
    /// The shares of the width and height the downscale tries, in percent: the minus button's
    /// steps.
    private static let percents = [75, 50, 40, 30, 20, 10]

    /// - Parameters:
    ///   - options: the run's preset and metadata policy; the time budget is ignored.
    ///   - stopped: checked between steps; true ends the fit, as after a cancel.
    static func fit(
        _ data: Data, as format: ImageIOInput.Format, maxBytes: Int, options: OptimizeOptions,
        conversion: DecoderService.Conversion, cancellation: Cancellation, stopped: () -> Bool
    ) throws -> Outcome {
        guard case .image = try ImageIOInput.still(data, as: format) else {
            return data.count <= maxBytes ? .underLimit : .doesNotFit
        }
        var options = options
        options.timeBudgetMs = nil
        for quality in presets.drop(while: { $0 != options.quality }) {
            if stopped() { return .stopped }
            options.quality = quality
            if case let .shrunk(shrunk, _) = try shrink(data, as: format, options: options, conversion: conversion, cancellation: cancellation),
               shrunk.count <= maxBytes {
                return .fitted(shrunk, downscaled: false)
            }
            // At the run's preset: a file already under the limit that it leaves as it is.
            if data.count <= maxBytes { return .underLimit }
            // A TIFF is written the same way at every preset.
            if format == .tiff { break }
        }
        options.quality = .smallest
        for percent in percents {
            if stopped() { return .stopped }
            let smaller = try ImageIODownscale.downscale(
                data, as: format, crop: nil, percent: percent, longestSide: nil, options: options, conversion: conversion
            )
            if smaller.data.count <= maxBytes { return .fitted(smaller.data, downscaled: true) }
        }
        return .doesNotFit
    }

    /// The shrink of `data` in its format at `options`, as an `optimize` request with no time
    /// limit makes it.
    private static func shrink(
        _ data: Data, as format: ImageIOInput.Format, options: OptimizeOptions, conversion: DecoderService.Conversion,
        cancellation: Cancellation
    ) throws -> ImageIOInput.Outcome {
        switch format {
        case .heic:
            try HEIC.optimize(
                data, quality: options.quality, policy: options.metadata, budgetMilliseconds: nil, cancellation: cancellation
            )
        case .tiff:
            try TIFF.optimize(data, policy: options.metadata, budgetMilliseconds: nil, cancellation: cancellation)
        case .webp, .avif:
            try ImageIOInput.optimize(data, as: format, options: options, conversion: conversion)
        }
    }
}
