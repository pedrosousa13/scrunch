import CoreGraphics
import Foundation
import ImageIO
import ScrunchDecoderProtocol
import ScrunchEngine

/// WebP input (#162), decoded with ImageIO. It runs in the decoder helper only, as every decode
/// of untrusted bytes does (ADR-0001, #156): the app reads only the RIFF signature in the first
/// 12 bytes (`ImageType(signatureOf:)`), never the image. The engine encodes the result with its
/// own WebP encoder (libwebp), from a lossless PNG of the decoded image: ImageIO does not write
/// WebP.
enum WebP {
    /// Whether `data` is a whole RIFF file of form type WebP: its RIFF size ends exactly at the end
    /// of `data`, its chunks fit in it, none cut short, and one of them holds image data (a "VP8 ",
    /// "VP8L" or animation frame chunk). Reads only the chunk headers.
    static func chunksFit(_ data: Data) -> Bool {
        let count = data.count
        func number(_ start: Int) -> UInt64 {
            data[(data.startIndex + start)..<(data.startIndex + start + 4)].reversed().bigEndianValue
        }
        func name(_ start: Int) -> String {
            String(decoding: data[(data.startIndex + start)..<(data.startIndex + start + 4)], as: UTF8.self)
        }
        guard count >= 12, name(0) == "RIFF", name(8) == "WEBP", number(4) + 8 == UInt64(count) else { return false }
        var offset = 12
        var imageData = false
        while offset < count {
            guard count - offset >= 8 else { return false }
            let size = number(offset + 4)
            imageData = imageData || ["VP8 ", "VP8L", "ANMF"].contains(name(offset))
            let remaining = UInt64(count - offset - 8)
            guard size <= remaining else { return false }
            // Chunks are padded to an even size; the last one may end without its pad byte.
            offset += 8 + Int(min(size + size % 2, remaining))
        }
        return imageData
    }

    /// Shrinks a WebP and keeps it WebP, with the engine's conversion (`conversion`) to WebP at
    /// `options`: lossless for a graphic and at Lossless, the preset's SSIMULACRA2 quality search
    /// for a photo, as for a PNG saved as WebP (#159). It keeps the **Color profile**, the
    /// **Metadata** the policy keeps of the EXIF and the XMP, and the **Orientation**, the pixels
    /// turned upright. The result only when it is smaller than `data`. The time spent making the
    /// PNG comes off the budget.
    static func optimize(
        _ data: Data, options: OptimizeOptions, conversion: DecoderService.Conversion
    ) throws -> ImageIOInput.Outcome {
        let start = ContinuousClock.now
        switch try ImageIOInput.still(data, as: .webp) {
        case let .unchanged(reason): return .unchanged(reason)
        case let .image(image, source):
            let png = try ImageIOInput.png(of: image, source: source, policy: options.metadata)
            var options = options
            let spent = UInt64((ContinuousClock.now - start) / .milliseconds(1))
            options.timeBudgetMs = options.timeBudgetMs.map { $0 > spent ? $0 - spent : 0 }
            let webp = try conversion(png, .webP, options)
            guard webp.count < data.count else { return .unchanged(.alreadyOptimal) }
            return .shrunk(webp, transparent: ImageIOInput.hasAlpha(image))
        }
    }
}
