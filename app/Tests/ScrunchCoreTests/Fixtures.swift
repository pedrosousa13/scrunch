import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum Fixture {
    /// 64x64 RGBA PNG stored with no deflate compression.
    static let compressible = load("compressible")
    /// 67-byte 1x1 grayscale PNG that cannot get smaller.
    static let minimal = load("minimal")
    /// 256x192 JPEG saved at quality 100, with EXIF: shrinks at every lossy preset.
    static let photoJPEG = load("photo", "jpg")

    /// 256x192 HEIC in Display P3 at ImageIO's top quality (#161): `photoJPEG` with a red 16x16
    /// square (191, 64, 64) in the top left corner and a blue one (64, 64, 191) in the top right.
    /// EXIF orientation 6, a GPS location and a lens model. 87 KB. Drawn with Core Graphics and
    /// saved by ImageIO by `engine/tests/fixtures/make-heic.swift`, run in `Fixtures`:
    /// `swift ../../../../engine/tests/fixtures/make-heic.swift photo.jpg photo.heic`. Part of
    /// this repository.
    static let photoHEIC = load("photo", "heic")

    /// `photoHEIC`'s pixels as a 256x192 lossless WebP (#162), at libwebp's fastest level so the
    /// engine's own lossless encode is smaller, with its Display P3 profile and its EXIF:
    /// orientation 6, a GPS location and a lens model. 92 KB. Made by
    /// `engine/tests/fixtures/make-webp.swift` with libwebp's tools (ImageIO does not write WebP),
    /// run in `Fixtures`: `swift ../../../../engine/tests/fixtures/make-webp.swift photo.heic
    /// photo.webp animated.webp`. Part of this repository.
    static let photoWebP = load("photo", "webp")

    /// Two 16x12 frames from `photoHEIC` as a lossless animated WebP (#162), made with `photoWebP`.
    static let animatedWebP = load("animated", "webp")

    /// `photoHEIC`'s pixels as a 256x192 lossless AVIF (#163), so the engine's own encode is
    /// smaller, with its Display P3 profile, its EXIF (a GPS location and a lens model) and an
    /// XMP keyword (Dublin Core's subject, `WebPDecoderTests.keyword`). Its
    /// orientation 6 is an irot property. 120 KB. Made by `engine/tests/fixtures/make-avif.swift`
    /// with libavif's avifenc, run in `Fixtures`: `swift
    /// ../../../../engine/tests/fixtures/make-avif.swift photo.heic photo.avif animated.avif
    /// hdr.avif`. Part of this repository.
    static let photoAVIF = load("photo", "avif")

    /// Two 16x12 frames from `photoHEIC` as a lossless AVIF image sequence (#163), made with
    /// `photoAVIF`.
    static let animatedAVIF = load("animated", "avif")

    /// The first of `animatedAVIF`'s frames as a 10-bit AVIF with the PQ transfer: an HDR image
    /// (#163), made with `photoAVIF`.
    static let hdrAVIF = load("hdr", "avif")

    /// `photoHEIC`'s pixels as a 256x192 uncompressed TIFF (#164), so a compressed one is smaller,
    /// with its Display P3 profile, orientation 6, its EXIF (a GPS location and a lens model) and
    /// an XMP keyword (Dublin Core's subject, `WebPDecoderTests.keyword`). 148 KB. Made by
    /// `engine/tests/fixtures/make-tiff.swift` with ImageIO, run in `Fixtures`: `swift
    /// ../../../../engine/tests/fixtures/make-tiff.swift photo.heic photo.tiff multipage.tiff
    /// ../../../../engine/fuzz/corpus/untrusted_input`. Part of this repository.
    static let photoTIFF = load("photo", "tiff")

    /// A 48x32 GIF of 4 frames, a red square moving over a gradient, looping twice (#131), as
    /// ImageIO writes it: every frame whole. 2 KB. Made by `engine/tests/fixtures/make-gif.swift`,
    /// run in `Fixtures`: `swift ../../../../engine/tests/fixtures/make-gif.swift animated.gif
    /// ../../../../engine/fuzz/corpus/untrusted_input`. Part of this repository.
    static let animatedGIF = load("animated", "gif")

    /// The PDF fixtures (#134), by name, written byte by byte by
    /// `engine/tests/fixtures/make-pdf.swift`, run in `Fixtures`: `swift
    /// ../../../../engine/tests/fixtures/make-pdf.swift ../../../../engine/tests/fixtures/photos
    /// photo.jpg .`. Part of this repository.
    /// - `scanned`: two pages, each a photo scanned at 300 dpi (`sky.jpg`, then `beach.jpg`) with
    ///   invisible text over it, as OCR software writes it. 597 KB.
    /// - `text`: one page of text in Helvetica, smaller than Ghostscript writes it. 591 bytes.
    /// - `location`: one page with `photoJPEG`, its JPEG carrying a GPS location in EXIF and in
    ///   XMP, under the same photo as an uncompressed image; document XMP and document
    ///   information with a location, and a title, author, subject, keywords, creator and
    ///   producer. 198 KB.
    static func pdf(_ name: String) -> Data { load(name, "pdf") }

    /// 1 s of a 440 Hz tone with pink noise, 44.1 kHz stereo, 16-bit (#139), with RIFF INFO tags:
    /// title "Test Tone", artist "Scrunch", album "Fixtures", track 3. 177 KB. Made with the other
    /// sounds by `engine/tests/fixtures/make-audio.sh`, run as `../../../../engine/tests/fixtures/
    /// make-audio.sh .` in `Fixtures`. Part of this repository.
    static let songWAV = load("song", "wav")
    /// `songWAV`'s sound and tags in an AIFF, with an ID3 chunk that holds them and a 256x256 JPEG
    /// cover saved at ffmpeg's top quality. 187 KB.
    static let songAIFF = load("song", "aiff")
    /// The size of the cover in `songAIFF` and `songFLAC`, as ffmpeg wrote it.
    static let songCoverSize = 10_854
    /// `songWAV`'s sound in a FLAC, with its tags and LOCATION=Lisbon as Vorbis comments, and the
    /// same cover as a FLAC picture. 71 KB.
    static let songFLAC = load("song", "flac")
    /// 1 s of silence in a FLAC with no tags and no padding, 264 bytes: no AAC file is smaller.
    static let silenceFLAC = load("silence", "flac")

    /// Two 16x12 pages from `photoHEIC` in one TIFF (#164), made with `photoTIFF`.
    static let multipageTIFF = load("multipage", "tiff")

    /// A 128x96 uncompressed TIFF with 16 bits per sample (RGB, Display P3) (#164): a flat color
    /// that 8 bits cannot hold, and `photoHEIC` drawn at 64x48 in the middle. 74 KB. Made with
    /// `photoTIFF`.
    static let photo16BitTIFF = load("photo-16bit", "tiff")

    /// `photoHEIC` drawn at 128x96 as an uncompressed CMYK TIFF with no ICC profile (#164).
    /// 49 KB. Made with `photoTIFF`.
    static let untaggedCMYKTIFF = load("untagged-cmyk", "tiff")

    // The HEIC fixtures below are encoded on first use, under the HEVC encoder's lock (#306), so
    // no video test encodes at the same time. Each one that cannot be made fails the tests that
    // use it, with its name.

    /// `isoGainMapJPEG`'s SDR image and ISO gain map, saved as an HDR HEIC (#161).
    static var isoGainMapHEIC: Data { get async throws { try await HEVCEncoder.exclusively { try madeISOGainMapHEIC.get() } } }
    private static let madeISOGainMapHEIC = make("isoGainMapHEIC", drawGainMapHEIC)

    /// `photoHEIC`'s image in the PQ color space (BT.2100), an HDR HEIC with no gain map (#161).
    static var pqHEIC: Data { get async throws { try await HEVCEncoder.exclusively { try madePQHEIC.get() } } }
    private static let madePQHEIC = make("pqHEIC") {
        try heic([decodedHEIC(photoHEIC)], space: try required(CGColorSpace(name: CGColorSpace.itur_2100_PQ), "CGColorSpace"))
    }

    /// Two frames of `photoHEIC` as a HEIC image sequence: an animated HEIC (#161).
    static var animatedHEIC: Data { get async throws { try await HEVCEncoder.exclusively { try madeAnimatedHEIC.get() } } }
    private static let madeAnimatedHEIC = make("animatedHEIC") {
        try heic(Array(repeating: decodedHEIC(photoHEIC), count: 2), type: "public.heics")
    }

    /// `photoHEIC` with XMP that has a location nested in it (#161): an IPTC `LocationCreated`
    /// structure with a GPS latitude and a city, and a `LocationShown` list of one structure with
    /// a GPS longitude. Its EXIF GPS location and lens model stay.
    static var nestedLocationHEIC: Data {
        get async throws { try await HEVCEncoder.exclusively { try madeNestedLocationHEIC.get() } }
    }
    private static let madeNestedLocationHEIC = make("nestedLocationHEIC") { try addNestedLocation(photoHEIC) }

    /// 256x192 grayscale HEIC in Generic Gray Gamma 2.2 at ImageIO's top quality (#161): a
    /// horizontal ramp from black to white, with a mid gray (128) square of 32x32 in the middle.
    static var grayHEIC: Data { get async throws { try await HEVCEncoder.exclusively { try madeGrayHEIC.get() } } }
    private static let madeGrayHEIC = make("grayHEIC", drawGrayHEIC)

    /// `draw`'s image, or the error that names `name` and what failed (#306): a fixture that
    /// cannot be made fails the tests that use it, not the whole run.
    static func make(_ name: String, _ draw: () throws -> Data) -> Result<Data, FixtureError> {
        Result { try draw() }.mapError { FixtureError(fixture: name, $0) }
    }

    /// `value`, or an error that names the `call` that gave none.
    private static func required<T>(_ value: T?, _ call: String) throws -> T {
        guard let value else { throw FixtureError(call) }
        return value
    }

    /// Throws an error that names `call` when it failed.
    private static func check(_ succeeded: Bool, _ call: String) throws {
        guard succeeded else { throw FixtureError(call) }
    }

    /// The names of the GPS tags ImageIO finds anywhere in `image`'s metadata, nested or not.
    static func locationTags(_ image: Data) -> [String] {
        guard let source = CGImageSourceCreateWithData(image as CFData, nil),
              let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil)
        else { return [] }
        var names: [String] = []
        let options = [kCGImageMetadataEnumerateRecursively: true] as CFDictionary
        CGImageMetadataEnumerateTagsUsingBlock(metadata, nil, options) { path, _ in
            if (path as String).uppercased().contains("GPS") { names.append(path as String) }
            return true
        }
        return names
    }

    /// 64x64 PNG saved by ImageIO, transparent but for a red square in the middle.
    static var transparentPNG: Data { get throws { try madeTransparentPNG.get() } }
    private static let madeTransparentPNG = make("transparentPNG", drawTransparent)

    /// 2880x1800 screenshot-like PNG: its quality search runs the whole 1 s budget, in steps
    /// short enough to stop between (#28).
    static var screenshot: Data { get throws { try madeScreenshot.get() } }
    private static let madeScreenshot = make("screenshot") { try drawScreenshot(width: 2880, height: 1800) }

    /// 4000x3000 PNG of opaque noise: one Lossless oxipng compression of it takes about 1.2 s
    /// on an M3 Pro, longer than the search can be stopped in (#42).
    static var noise: Data { get throws { try madeNoise.get() } }
    private static let madeNoise = make("noise") { try drawNoise(width: 4000, height: 3000) }

    /// `image` saved again by ImageIO as `type`, with a GPS location. A HEIC is encoded with the
    /// HEVC encoder: call it under `HEVCEncoder`'s lock (#306).
    static func withLocation(_ image: Data, as type: UTType) throws -> Data {
        let source = try required(CGImageSourceCreateWithData(image as CFData, nil), "CGImageSourceCreateWithData")
        let data = NSMutableData()
        let destination = try required(
            CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil), "CGImageDestinationCreateWithData")
        let gps: [CFString: Any] = [
            kCGImagePropertyGPSLatitude: 38.7, kCGImagePropertyGPSLatitudeRef: "N",
            kCGImagePropertyGPSLongitude: 9.1, kCGImagePropertyGPSLongitudeRef: "W",
        ]
        let properties: [CFString: Any] = [kCGImagePropertyGPSDictionary: gps]
        CGImageDestinationAddImageFromSource(destination, source, 0, properties as CFDictionary)
        try check(CGImageDestinationFinalize(destination), "CGImageDestinationFinalize")
        return data as Data
    }

    /// Whether ImageIO finds a GPS location in `image`.
    static func hasLocation(_ image: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(image as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return false }
        return properties[kCGImagePropertyGPSDictionary] != nil
    }

    /// 256x192 HDR JPEG with an ISO 21496-1 gain map, as ImageIO writes one, at quality 1: it
    /// shrinks at every lossy preset and stays HDR (#171).
    static var isoGainMapJPEG: Data { get throws { try madeISOGainMapJPEG.get() } }
    private static let madeISOGainMapJPEG = make("isoGainMapJPEG", drawISOGainMap)

    /// The same image with an Apple gain map (iOS 14 to 17): the gain map as an auxiliary image
    /// with Apple's XMP, and the headroom in maker note tags 33 and 48 (#171).
    static var appleGainMapJPEG: Data { get throws { try madeAppleGainMapJPEG.get() } }
    private static let madeAppleGainMapJPEG = make("appleGainMapJPEG", drawAppleGainMap)

    /// The same image in the Ultra HDR layout, which ImageIO reads but does not write (#171):
    /// built as `engine/tests/common`'s `ultra_hdr` builds one. The SDR image with the container
    /// XMP and a Multi-Picture Format index, then a gray gain map with its hdrgm XMP.
    static var ultraHDRJPEG: Data { get throws { try madeUltraHDRJPEG.get() } }
    private static let madeUltraHDRJPEG = make("ultraHDRJPEG", drawUltraHDR)

    /// The headroom `appleGainMapJPEG` has in its maker note.
    static let appleHeadroom: [String: Double] = ["33": 1.01, "48": 0.008]

    private static func load(_ name: String, _ ext: String = "png") -> Data {
        let url = Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures")!
        return try! Data(contentsOf: url)
    }

    private static func drawTransparent() throws -> Data {
        let context = try required(CGContext(
            data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
            space: try required(CGColorSpace(name: CGColorSpace.sRGB), "CGColorSpace"),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), "CGContext")
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 16, y: 16, width: 32, height: 32))
        let data = NSMutableData()
        let destination = try required(
            CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil), "CGImageDestinationCreateWithData")
        CGImageDestinationAddImage(destination, try required(context.makeImage(), "makeImage"), nil)
        try check(CGImageDestinationFinalize(destination), "CGImageDestinationFinalize")
        return data as Data
    }

    /// Opaque random pixels, which nothing compresses.
    private static func drawNoise(width: Int, height: Int) throws -> Data {
        let context = try required(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: try required(CGColorSpace(name: CGColorSpace.sRGB), "CGColorSpace"),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue), "CGContext")
        let words = try required(context.data, "CGContext.data").bindMemory(to: UInt64.self, capacity: width * height / 2)
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        for i in 0..<(width * height / 2) {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            words[i] = state
        }
        let data = NSMutableData()
        let destination = try required(
            CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil), "CGImageDestinationCreateWithData")
        CGImageDestinationAddImage(destination, try required(context.makeImage(), "makeImage"), nil)
        try check(CGImageDestinationFinalize(destination), "CGImageDestinationFinalize")
        return data as Data
    }

    private static func drawGrayHEIC() throws -> Data {
        let (width, height) = (256, 192)
        let context = try required(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
            space: try required(CGColorSpace(name: CGColorSpace.genericGrayGamma2_2), "CGColorSpace"), bitmapInfo: CGImageAlphaInfo.none.rawValue), "CGContext")
        let pixels = try required(context.data, "CGContext.data").bindMemory(to: UInt8.self, capacity: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let square = (112..<144).contains(x) && (80..<112).contains(y)
                pixels[y * width + x] = square ? 128 : UInt8(x)
            }
        }
        let data = NSMutableData()
        let destination = try required(
            CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 1, nil), "CGImageDestinationCreateWithData")
        let options = [kCGImageDestinationLossyCompressionQuality: 1.0] as CFDictionary
        CGImageDestinationAddImage(destination, try required(context.makeImage(), "makeImage"), options)
        try check(CGImageDestinationFinalize(destination), "CGImageDestinationFinalize")
        return data as Data
    }

    private static func addNestedLocation(_ heic: Data) throws -> Data {
        let iptc = "http://iptc.org/std/Iptc4xmpExt/2008-02-29/" as CFString
        func tag(_ namespace: CFString, _ prefix: CFString, _ name: String, _ type: CGImageMetadataType, _ value: CFTypeRef)
            throws -> CGImageMetadataTag
        {
            try required(CGImageMetadataTagCreate(namespace, prefix, name as CFString, type, value), "CGImageMetadataTagCreate")
        }
        let exif = (kCGImageMetadataNamespaceExif, kCGImageMetadataPrefixExif)
        let created = try tag(iptc, "Iptc4xmpExt" as CFString, "LocationCreated", .structure, [
            "GPSLatitude": tag(exif.0, exif.1, "GPSLatitude", .string, "38,42.0N" as CFString),
            "City": tag(iptc, "Iptc4xmpExt" as CFString, "City", .string, "Lisbon" as CFString),
        ] as CFDictionary)
        let shownPlace = try tag(iptc, "Iptc4xmpExt" as CFString, "LocationShown", .structure, [
            "GPSLongitude": tag(exif.0, exif.1, "GPSLongitude", .string, "9,6.0W" as CFString),
        ] as CFDictionary)
        let shown = try tag(iptc, "Iptc4xmpExt" as CFString, "LocationShown", .arrayUnordered, [shownPlace] as CFArray)
        let metadata = CGImageMetadataCreateMutable()
        try check(CGImageMetadataRegisterNamespaceForPrefix(metadata, iptc, "Iptc4xmpExt" as CFString, nil), "CGImageMetadataRegisterNamespaceForPrefix")
        try check(CGImageMetadataSetTagWithPath(metadata, nil, "Iptc4xmpExt:LocationCreated" as CFString, created), "CGImageMetadataSetTagWithPath")
        try check(CGImageMetadataSetTagWithPath(metadata, nil, "Iptc4xmpExt:LocationShown" as CFString, shown), "CGImageMetadataSetTagWithPath")
        let source = try required(CGImageSourceCreateWithData(heic as CFData, nil), "CGImageSourceCreateWithData")
        let data = NSMutableData()
        let destination = try required(
            CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 1, nil), "CGImageDestinationCreateWithData")
        let options: [CFString: Any] = [kCGImageDestinationMetadata: metadata, kCGImageDestinationMergeMetadata: true]
        try check(
            CGImageDestinationCopyImageSource(destination, source, options as CFDictionary, nil), "CGImageDestinationCopyImageSource")
        return data as Data
    }

    /// Text-like rows over a flat background with a gradient strip.
    private static func drawScreenshot(width: Int, height: Int) throws -> Data {
        let context = try required(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: try required(CGColorSpace(name: CGColorSpace.sRGB), "CGColorSpace"),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), "CGContext")
        context.setFillColor(CGColor(gray: 0.96, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for row in stride(from: 40, to: height - 200, by: 28) {
            for word in stride(from: 60, to: width - 300, by: 97) where (row ^ word) % 5 != 0 {
                context.setFillColor(CGColor(red: 0.1, green: 0.1, blue: CGFloat(word % 255) / 255, alpha: 1))
                context.fill(CGRect(x: word, y: row, width: 40 + (row * word) % 50, height: 14))
            }
        }
        for x in 0..<width {
            context.setFillColor(CGColor(red: CGFloat(x) / CGFloat(width), green: 0.4, blue: 0.8, alpha: 1))
            context.fill(CGRect(x: x, y: height - 150, width: 1, height: 150))
        }
        let data = NSMutableData()
        let destination = try required(
            CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil), "CGImageDestinationCreateWithData")
        CGImageDestinationAddImage(destination, try required(context.makeImage(), "makeImage"), nil)
        try check(CGImageDestinationFinalize(destination), "CGImageDestinationFinalize")
        return data as Data
    }

    /// A gradient up to 4 times brighter than SDR white, in extended linear Display P3, saved by
    /// ImageIO as an SDR image with an ISO gain map.
    private static func drawISOGainMap() throws -> Data {
        let space = try required(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3), "CGColorSpace")
        let context = try required(CGContext(
            data: nil, width: 256, height: 192, bitsPerComponent: 16, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue
                | CGBitmapInfo.byteOrder16Little.rawValue), "CGContext")
        let colors = try ([[0.0, 0.05, 0.1, 1], [1.0, 0.6, 0.3, 1], [4.0, 3.0, 2.0, 1]] as [[CGFloat]]).map {
            try required(CGColor(colorSpace: space, components: $0), "CGColor")
        }
        let gradient = try required(
            CGGradient(colorsSpace: space, colors: colors as CFArray, locations: [0, 0.6, 1]), "CGGradient")
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 256, y: 192), options: [])
        let data = NSMutableData()
        let destination = try required(
            CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil), "CGImageDestinationCreateWithData")
        let options: [CFString: Any] = [
            kCGImageDestinationEncodeRequest: kCGImageDestinationEncodeToISOGainmap,
            kCGImageDestinationLossyCompressionQuality: 1.0,
        ]
        // Content headroom tells ImageIO that values above 1 are HDR, to keep in the gain map.
        let image = try required(
            CGImageCreateCopyWithContentHeadroom(4, required(context.makeImage(), "makeImage")),
            "CGImageCreateCopyWithContentHeadroom")
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        try check(CGImageDestinationFinalize(destination), "CGImageDestinationFinalize")
        return data as Data
    }

    private static func decodedHEIC(_ data: Data) throws -> CGImage {
        let source = try required(CGImageSourceCreateWithData(data as CFData, nil), "CGImageSourceCreateWithData")
        return try required(CGImageSourceCreateImageAtIndex(source, 0, nil), "CGImageSourceCreateImageAtIndex")
    }

    /// `images` saved by ImageIO as `type`, HEIC unless given, each redrawn in `space` when given.
    private static func heic(_ images: [CGImage], type: String = UTType.heic.identifier, space: CGColorSpace? = nil) throws -> Data {
        let data = NSMutableData()
        let destination = try required(
            CGImageDestinationCreateWithData(data, type as CFString, images.count, nil), "CGImageDestinationCreateWithData")
        for image in images {
            let redrawn = try space.map { try required(image.copy(colorSpace: $0), "CGImage.copy(colorSpace:)") }
            CGImageDestinationAddImage(destination, redrawn ?? image, nil)
        }
        try check(CGImageDestinationFinalize(destination), "CGImageDestinationFinalize")
        return data as Data
    }

    private static func drawGainMapHEIC() throws -> Data {
        let source = try required(CGImageSourceCreateWithData(try isoGainMapJPEG as CFData, nil), "CGImageSourceCreateWithData")
        let gainMap = try required(
            CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeISOGainMap),
            "CGImageSourceCopyAuxiliaryDataInfoAtIndex")
        let data = NSMutableData()
        let destination = try required(
            CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 1, nil), "CGImageDestinationCreateWithData")
        CGImageDestinationAddImage(destination, try required(CGImageSourceCreateImageAtIndex(source, 0, nil), "CGImageSourceCreateImageAtIndex"), nil)
        CGImageDestinationAddAuxiliaryDataInfo(destination, kCGImageAuxiliaryDataTypeISOGainMap, gainMap)
        try check(CGImageDestinationFinalize(destination), "CGImageDestinationFinalize")
        return data as Data
    }

    /// `isoGainMapJPEG`'s SDR image and gain map, saved again with Apple's gain map metadata.
    private static func drawAppleGainMap() throws -> Data {
        let source = try required(CGImageSourceCreateWithData(try isoGainMapJPEG as CFData, nil), "CGImageSourceCreateWithData")
        var gainMap = try required(
            CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeISOGainMap) as? [CFString: Any],
            "CGImageSourceCopyAuxiliaryDataInfoAtIndex")
        let metadata = CGImageMetadataCreateMutable()
        let namespace = "http://ns.apple.com/HDRGainMap/1.0/" as CFString
        try check(CGImageMetadataRegisterNamespaceForPrefix(metadata, namespace, "HDRGainMap" as CFString, nil), "CGImageMetadataRegisterNamespaceForPrefix")
        try check(
            CGImageMetadataSetValueWithPath(metadata, nil, "HDRGainMap:HDRGainMapVersion" as CFString, 65536 as CFNumber),
            "CGImageMetadataSetValueWithPath")
        gainMap[kCGImageAuxiliaryDataInfoMetadata] = metadata
        gainMap[kCGImageAuxiliaryDataInfoColorSpace] = nil
        let data = NSMutableData()
        let destination = try required(
            CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil), "CGImageDestinationCreateWithData")
        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 1.0, kCGImagePropertyMakerAppleDictionary: appleHeadroom,
        ]
        CGImageDestinationAddImage(destination, try required(CGImageSourceCreateImageAtIndex(source, 0, nil), "CGImageSourceCreateImageAtIndex"), properties as CFDictionary)
        CGImageDestinationAddAuxiliaryDataInfo(destination, kCGImageAuxiliaryDataTypeHDRGainMap, gainMap as CFDictionary)
        try check(CGImageDestinationFinalize(destination), "CGImageDestinationFinalize")
        return data as Data
    }

    /// `image` as a JPEG at quality 1, with no metadata.
    private static func jpeg(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        let destination = try required(
            CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil), "CGImageDestinationCreateWithData")
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 1.0]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        try check(CGImageDestinationFinalize(destination), "CGImageDestinationFinalize")
        return data as Data
    }

    /// `jpeg` with `segments` (marker, data) right after its start of image.
    private static func inserting(_ segments: [(UInt8, Data)], into jpeg: Data) -> Data {
        var inserted = Data()
        for (marker, data) in segments {
            let length = UInt16(data.count + 2)
            inserted += Data([0xFF, marker, UInt8(length >> 8), UInt8(length & 0xFF)]) + data
        }
        return jpeg.prefix(2) + inserted + jpeg.dropFirst(2)
    }

    /// A Multi-Picture Format index (APP2 data, big-endian) listing the primary, `primarySize`
    /// bytes, and one gain map of `gainMapSize` bytes at `offset` from the index's TIFF header.
    private static func mpfIndex(primarySize: UInt32, gainMapSize: UInt32, offset: UInt32) -> Data {
        func be32(_ value: UInt32) -> [UInt8] { withUnsafeBytes(of: value.bigEndian, Array.init) }
        var index = Data("MPF\0MM\0\u{2A}\0\0\0\u{08}".utf8)
        index += [0, 3]
        index += [0xB0, 0x00, 0, 7, 0, 0, 0, 4] + Array("0100".utf8)
        index += [0xB0, 0x01, 0, 4, 0, 0, 0, 1] + be32(2)
        index += [0xB0, 0x02, 0, 7] + be32(32) + be32(8 + 2 + 3 * 12 + 4)
        index += be32(0)
        index += be32(0x03_0000) + be32(primarySize) + be32(0) + be32(0)
        index += be32(0) + be32(gainMapSize) + be32(offset) + be32(0)
        return index
    }

    private static func drawUltraHDR() throws -> Data {
        let xmpTag = Data("http://ns.adobe.com/xap/1.0/\0".utf8)
        let source = try required(CGImageSourceCreateWithData(try isoGainMapJPEG as CFData, nil), "CGImageSourceCreateWithData")
        let primary = try jpeg(try required(CGImageSourceCreateImageAtIndex(source, 0, nil), "CGImageSourceCreateImageAtIndex"))
        let context = try required(CGContext(
            data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue), "CGContext")
        let gradient = try required(CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceGray(), colors: [CGColor(gray: 0, alpha: 1), CGColor(gray: 1, alpha: 1)] as CFArray,
            locations: [0, 1]), "CGGradient")
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 64, y: 48), options: [])
        let gainMapXMP = xmpTag + Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">\
            <rdf:Description xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/" hdrgm:Version="1.0" \
            hdrgm:GainMapMin="0" hdrgm:GainMapMax="2" hdrgm:Gamma="1" hdrgm:OffsetSDR="0.015625" \
            hdrgm:OffsetHDR="0.015625" hdrgm:HDRCapacityMin="0" hdrgm:HDRCapacityMax="2" \
            hdrgm:BaseRenditionIsHDR="False"/></rdf:RDF></x:xmpmeta>
            """.utf8)
        let gainMap = inserting([(0xE1, gainMapXMP)], into: try jpeg(try required(context.makeImage(), "makeImage")))
        let containerXMP = xmpTag + Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">\
            <rdf:Description xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/" \
            xmlns:Container="http://ns.google.com/photos/1.0/container/" \
            xmlns:Item="http://ns.google.com/photos/1.0/container/item/" hdrgm:Version="1.0"><Container:Directory><rdf:Seq>\
            <rdf:li rdf:parseType="Resource"><Container:Item Item:Semantic="Primary" Item:Mime="image/jpeg"/></rdf:li>\
            <rdf:li rdf:parseType="Resource"><Container:Item Item:Semantic="GainMap" Item:Mime="image/jpeg" \
            Item:Length="\(gainMap.count)"/></rdf:li></rdf:Seq></Container:Directory></rdf:Description></rdf:RDF></x:xmpmeta>
            """.utf8)
        // The index's size does not depend on its values: build it once to learn where it goes.
        let placeholder = inserting([(0xE1, containerXMP), (0xE2, mpfIndex(primarySize: 0, gainMapSize: 0, offset: 0))], into: primary)
        let header = placeholder.range(of: Data("MPF\0".utf8))!.upperBound - placeholder.startIndex
        let index = mpfIndex(
            primarySize: UInt32(placeholder.count), gainMapSize: UInt32(gainMap.count), offset: UInt32(placeholder.count - header))
        return inserting([(0xE1, containerXMP), (0xE2, index)], into: primary) + gainMap
    }
}

/// A test fixture that could not be made (#306): the tests that use it fail with this, and the
/// rest of the run still reports.
struct FixtureError: Error, CustomStringConvertible {
    let description: String

    /// `call`, an ImageIO or Core Graphics call, returned no result or false.
    init(_ call: String) { description = "\(call) failed" }

    init(fixture: String, _ error: any Error) { description = "Fixture \(fixture) could not be made: \(error)" }
}

/// SplitMix64: a small seeded generator, so every run of a fuzz pass makes the same inputs.
struct Seeded: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
