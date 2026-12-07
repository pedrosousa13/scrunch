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
    /// Whether `data` takes the WebP path, by its signature: the one place each request decides.
    static func isInput(_ data: Data) -> Bool { ImageType(signatureOf: data) == .webp }

    static func open(_ data: Data) throws(ImageIOInput.Failure) -> ImageIOInput.Opened {
        guard chunksFit(data) else { throw ImageIOInput.Failure(message: "not a valid WebP: the file is cut short") }
        return try ImageIOInput.open(data, format: "WebP")
    }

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

    /// The first image of `opened`, stored as it is: the orientation does not turn it.
    static func pixels(of opened: ImageIOInput.Opened) throws(ImageIOInput.Failure) -> ImageIOInput.Pixels {
        try ImageIOInput.pixels(of: ImageIOInput.firstImage(of: opened, format: "WebP"), format: "WebP")
    }

    /// The image of a WebP that Scrunch may change, or why the file stays as it is: an animated
    /// WebP is never shrunk or converted.
    static func still(_ data: Data) throws(ImageIOInput.Failure) -> ImageIOInput.Still {
        let opened = try open(data)
        if opened.animated { return .unchanged(.animated) }
        return .image(try ImageIOInput.firstImage(of: opened, format: "WebP"), source: opened.source)
    }

    /// Shrinks a WebP and keeps it WebP, with the engine's conversion (`conversion`) to WebP at
    /// `options`: lossless for a graphic and at Lossless, the preset's SSIMULACRA2 quality search
    /// for a photo, as for a PNG saved as WebP (#159). It keeps the **Color profile**, the
    /// **Metadata** the policy keeps of the EXIF, and the **Orientation**, the pixels turned
    /// upright. The result only when it is smaller than `data`. The time spent making the PNG
    /// comes off the budget.
    static func optimize(
        _ data: Data, options: OptimizeOptions, conversion: DecoderService.Conversion
    ) throws -> ImageIOInput.Outcome {
        let start = ContinuousClock.now
        switch try still(data) {
        case let .unchanged(reason): return .unchanged(reason)
        case let .image(image, source):
            let png = try ImageIOInput.png(of: image, source: source)
            var options = options
            let spent = UInt64((ContinuousClock.now - start) / .milliseconds(1))
            options.timeBudgetMs = options.timeBudgetMs.map { $0 > spent ? $0 - spent : 0 }
            let webp = try conversion(png, .webP, options)
            guard webp.count < data.count else { return .unchanged(.alreadyOptimal) }
            return .shrunk(webp, transparent: ImageIOInput.hasAlpha(image))
        }
    }

    /// The WebP's image as a PNG, for the engine to convert into another format (#159), as
    /// `ImageIOInput.png` makes it. An animated WebP is not converted: another format would keep
    /// one frame.
    static func png(of data: Data) throws -> ImageIOInput.Conversion {
        switch try still(data) {
        case let .image(image, source): return .png(try ImageIOInput.png(of: image, source: source))
        case let .unchanged(reason): return .unchanged(reason)
        }
    }
}
