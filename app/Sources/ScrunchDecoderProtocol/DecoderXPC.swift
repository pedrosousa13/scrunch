import Foundation

/// What the app asks the decoder helper over XPC. Every reply carries either a result or a
/// readable error message, never both.
@objc public protocol DecoderXPC {
    /// Replies with a changed image in the same format, never larger; or with no data, an
    /// `UnchangedReason` raw value and no error when the image stays as it is; or with an error
    /// alone. An HDR JPEG comes with both the image and a reason: `hdr` when its metadata was
    /// blanked in place, `hdrShrunk` when it got smaller and is still HDR (#171), `hdrFlattened`
    /// when the blanking took the HDR. With `encoders`' `shrinkHDR` off ("Shrink HDR images"),
    /// never `hdrShrunk`: an HDR JPEG only has its metadata blanked in place, as before #171. The
    /// `Bool` is true when the image has a pixel that is not fully opaque (never for a JPEG).
    /// The `NSNumber` is the engine's SSIMULACRA2 score of a changed image against the input, 100
    /// when the pixels are the same (#153); nil when the engine did not score it (a HEIC, WebP,
    /// AVIF or TIFF) and when no image goes out.
    /// `quality` is a `QualityPreset` raw value. The search stops after `budgetMilliseconds`, at
    /// most `DecoderHelper.optimizerBudget`, from when the request reaches the helper: a wait for
    /// a cancelled search to end comes off it (#42). With `DecoderHelper.noBudget` it has no time
    /// limit and runs to its end (#172); any other negative value is no time. `removeLocation` and
    /// `keepOtherMetadata` are the two halves of a `MetadataPolicy`, here and in `optimizeFast`
    /// and `convert`. `encoders` is an `EncoderSwitches.bitmask` (#198), here and in every other
    /// request that encodes; the helper reads the switches each request needs, as `Engine` says.
    /// `id` names the request for `cancelOptimize`; send a new one with each request.
    func optimize(
        _ image: Data, id: UUID, quality: String, budgetMilliseconds: Int, removeLocation: Bool, keepOtherMetadata: Bool,
        encoders: Int, reply: @escaping @Sendable (Data?, Bool, NSNumber?, String?, String?) -> Void
    )
    /// Ends the `optimize` request with this `id`, as if its budget ran out, then replies. The
    /// request returns at once, unchanged, even in a step the engine cannot interrupt (#42). That
    /// step runs on in the helper, and a later `optimize` starts only once it ends.
    /// When it has not reached the helper yet, it returns so without searching when it does.
    /// It ends a `fitUnder` or a `convert` request with this `id` the same way (#207): one cancel
    /// for every request with an `id`. Other requests and `optimizeFast` are not affected. The
    /// helper answers one connection's requests in order, so send this on another connection
    /// than the search's (#28).
    func cancelOptimize(id: UUID, reply: @escaping @Sendable () -> Void)
    /// Like `optimize`, for the first tier (#28): one fast lossless step, with no quality search.
    func optimizeFast(
        _ image: Data, removeLocation: Bool, keepOtherMetadata: Bool, encoders: Int,
        reply: @escaping @Sendable (Data?, Bool, NSNumber?, String?, String?) -> Void
    )
    /// Fit under (#121): replies with the best image in `format` (an `ImageType` raw value) of at
    /// most `maxBytes` bytes, and with true when it took a smaller size. `format` is the image's
    /// own (any format `optimize` keeps in its own), or WebP or AVIF for a PNG or a JPEG (#246);
    /// or with no data and a `FitReason` raw value when the image stays as it is; or with an
    /// error alone. It has no time limit, like an `optimize` request with
    /// `DecoderHelper.noBudget`, and `cancelOptimize` with its `id` ends it. The other arguments
    /// are as for `optimize`.
    func fitUnder(
        _ image: Data, id: UUID, maxBytes: Int, format: String, quality: String, removeLocation: Bool,
        keepOtherMetadata: Bool, encoders: Int, reply: @escaping @Sendable (Data?, Bool, String?, String?) -> Void
    )
    /// Replies with the smallest image in `format` (an `ImageType` raw value) that meets
    /// `quality`, converting when the input is in another format; or with no data and an
    /// `UnchangedReason` raw value when the image stays as it is: an HDR HEIC or AVIF (`hdr`),
    /// which another format would flatten, or an animated HEIC, WebP or AVIF (`animated`, #161,
    /// #162, #163); or with an error alone.
    /// `budgetMilliseconds` as for `optimize`, at most `DecoderHelper.optimizerBudget`: a paste
    /// target's format (#7) has the budget, and a shrunk file's output format (#159) has
    /// `DecoderHelper.noBudget`, so its search runs to its end, as a file's shrink does.
    /// `id` names the request for `cancelOptimize`, as for `optimize` (#207): a cancelled
    /// conversion replies at once with no image and an `outOfTime` reason, so the app writes
    /// nothing. The engine's conversion runs on in the helper to its end, as a cancelled search's
    /// last step does. Send a new `id` with each request.
    func convert(
        _ image: Data, id: UUID, format: String, quality: String, budgetMilliseconds: Int, removeLocation: Bool, keepOtherMetadata: Bool, encoders: Int,
        reply: @escaping @Sendable (Data?, String?, String?) -> Void
    )
    /// Exits the helper when it has no request in flight, and otherwise does nothing; there is
    /// no reply. The app sends it after `DecoderHelper.idleTimeout` with no request, and sends
    /// nothing more on that connection: its next request waits until the helper is gone (#75).
    func exitIfIdle()
    /// Replies with RGBA8 pixels and the image width and height.
    func decode(_ image: Data, reply: @escaping @Sendable (Data?, Int, Int, String?) -> Void)
    /// Replies with an image cropped (#118) and downscaled to `percent` (1 to 100) of the crop's
    /// width and height, its longest side at most `longestSide` pixels (Maximum size, #119; 0 for
    /// no limit), and optimized at `quality` in its format; its width and height as it shows; and
    /// a transparency flag. For a PNG, which the engine resizes, the flag is whether the result
    /// has a pixel that is not fully opaque; for a JPEG it is false. For a HEIC, TIFF, WebP or
    /// AVIF, which ImageIO resizes, it is whether the image has an alpha channel, even when every
    /// pixel is opaque, as `optimize` says of those formats. Or with an error alone (#116). The
    /// crop is the rectangle at `cropX`, `cropY` of `cropWidth` × `cropHeight` pixels, in the
    /// image as it shows (`shownSize`); a `cropWidth` of 0 is no crop. The color profile, the
    /// orientation and the metadata the policy keeps stay. `budgetMilliseconds` as for
    /// `optimize`: a paste's halved Retina screenshot (#120) has `DecoderHelper.optimizerBudget`,
    /// and the capsule's downscale `DecoderHelper.noBudget`, with no time limit but the search's
    /// hang guard. An HDR, animated, multi-page or CMYK image is refused, and so is a
    /// crop that is not inside the image. The other arguments are `optimize`'s.
    func downscale(
        _ image: Data, cropX: Int, cropY: Int, cropWidth: Int, cropHeight: Int, percent: Int, longestSide: Int,
        quality: String, budgetMilliseconds: Int, removeLocation: Bool, keepOtherMetadata: Bool, encoders: Int,
        reply: @escaping @Sendable (Data?, Int, Int, Bool, String?) -> Void
    )
    /// Replies with the width and height the image shows at, by its orientation (#118), read
    /// from its headers; or with an error alone.
    func shownSize(_ image: Data, reply: @escaping @Sendable (Int, Int, String?) -> Void)
    /// Shrinks an MP4 or MOV (#125) from `request`'s input file handle into its output file
    /// handle, at its preset and with what its metadata policy keeps. No video bytes cross XPC:
    /// the helper reads and writes through the handles. Replies with the outcome, or with an
    /// error alone. It has no time limit but `DecoderHelper.videoWatchdogTimeout`. With a size,
    /// the capsule's minus button or Crop (#129), the outcome is always `.shrunk`, at that size.
    /// With a size or without (#133), `cancelOptimize` with the request's `id` ends it as it ends
    /// a Convert to GIF: the reply goes at once, with `DecoderHelper.cancelled` as its error, and
    /// the helper stops encoding at the next frame and writes nothing.
    func shrinkVideo(_ request: VideoRequest, reply: @escaping @Sendable (VideoReply?, String?) -> Void)
    /// Converts an MP4 or MOV to an animated GIF (#126), from `request`'s input file handle into
    /// its output file handle, at its preset. No video or GIF bytes cross XPC. Replies with the
    /// GIF's size, or with an error alone. It has no time limit but the request's `watchdog`, a
    /// second past its `timeout`, `DecoderHelper.videoTimeout`. `cancelOptimize` with the
    /// request's `id` ends it as it ends a search: the reply goes at once, with
    /// `DecoderHelper.cancelled` as its error, and the helper stops decoding at the next frame
    /// and writes nothing.
    func convertVideoToGIF(_ request: VideoConvertRequest, reply: @escaping @Sendable (Int, String?) -> Void)
    /// Converts an MP4 or MOV to a WebM of AV1 video and Opus sound (#130), from `request`'s
    /// input file handle into its output file handle, at its preset. No video or WebM bytes cross
    /// XPC. Replies with the WebM's size, or with an error alone. It has no time limit but the
    /// request's `watchdog`, which grows with the video (`DecoderHelper.webmTimeout(for:)`).
    /// `cancelOptimize` with the request's `id` ends it as it ends a Convert to GIF.
    func convertVideoToWebM(_ request: VideoConvertRequest, reply: @escaping @Sendable (Int, String?) -> Void)
    /// Writes an MP4 or MOV again without its audio tracks (#127), from `request`'s input file
    /// handle into its output file handle: the video track's samples are copied as they are, and
    /// the movie keeps the metadata its policy keeps. No video bytes cross XPC. Replies with the
    /// new file's size, or with an error alone. It has no time limit but
    /// `DecoderHelper.videoWatchdogTimeout`. `cancelOptimize` with the request's `id` ends it as
    /// it ends a video shrink (#133).
    func removeAudio(_ request: AudioRemovalRequest, reply: @escaping @Sendable (Int, String?) -> Void)
    /// Shrinks a PDF (#134) from `request`'s input file handle into its output file handle, with
    /// Ghostscript, at its preset and with what its metadata policy keeps. No PDF bytes cross XPC:
    /// the helper reads and writes through the handles. Replies with the outcome, or with an error
    /// alone. It has no time limit but `DecoderHelper.pdfWatchdogTimeout`.
    func shrinkPDF(_ request: PDFRequest, reply: @escaping @Sendable (PDFReply?, String?) -> Void)
    /// Fit under for a PDF (#136): shrinks `request`'s input into its output, as `shrinkPDF` does,
    /// down a ladder from its preset, lower image quality first and then lower image resolution,
    /// until the result is at most `maxBytes` bytes; text and vectors are never rasterized.
    /// Replies with the outcome, or with an error alone. It has no time limit but the request's
    /// `fitWatchdog`, which grows with the PDF and its ladder's steps. `cancelOptimize` with the
    /// request's `id` ends it: the reply goes at once, with `DecoderHelper.cancelled` as its
    /// error, and the helper stops after the step it is in and writes nothing.
    func fitPDF(_ request: PDFRequest, maxBytes: Int, reply: @escaping @Sendable (PDFFitReply?, String?) -> Void)
    #if DEBUG
    // Test hooks, never compiled into release builds.
    /// Makes the helper crash, to test that the app recovers.
    func crashForTesting(reply: @escaping @Sendable () -> Void)
    /// Blocks for `seconds` before replying, like a request that runs too long.
    func stallForTesting(seconds: Double, reply: @escaping @Sendable () -> Void)
    /// Replies with the helper's process ID.
    func processIDForTesting(reply: @escaping @Sendable (Int32) -> Void)
    /// Replies with how many `stallForTesting` requests the helper process is blocked in.
    func stallsInProgressForTesting(reply: @escaping @Sendable (Int) -> Void)
    /// Replies with how many oxipng compressions of `optimize` searches run in the helper
    /// process, including those of cancelled searches.
    func compressionsRunningForTesting(reply: @escaping @Sendable (Int) -> Void)
    #endif
}

public enum DecoderHelper {
    /// The bundle ID of the XPC service embedded in the running app. It follows the app's own
    /// bundle ID, so a Debug build (`me.pedrosousa.scrunch.debug`) connects to its own helper,
    /// never to an installed Release app's (#7).
    public static var serviceName: String { serviceName(appBundleID: Bundle.main.bundleIdentifier) }

    /// The helper's bundle ID for an app with this bundle ID: the app's, with `.decoder` added,
    /// as `app/project.yml` sets it. With no bundle ID, the Release app's helper.
    public static func serviceName(appBundleID: String?) -> String {
        "\(appBundleID ?? "me.pedrosousa.scrunch").decoder"
    }
    /// The engine's time budget for one conversion (#7), and the most an optimization with a budget
    /// may ask for. The app's own optimizations have no budget since #172: the full search runs to
    /// its end (`noBudget`, ADR-0002's amendment of 2026-12-05). The budget starts when the helper
    /// passes the request to the engine, and covers validating the input as well as the search.
    /// When the budget runs out, the engine returns the best result so far, or the input unchanged.
    /// On an M3 Pro, in release builds, a 2880 × 1800 screenshot takes 0.2 s (Lossless) to 0.9 s
    /// (Smallest), and a 12 MP JPEG 0.65 s (#5). The 150 ms to the first result is `optimizeFast`,
    /// which has no budget: it is one fast step.
    public static let optimizerBudget: Duration = .seconds(1)
    /// How far past `optimizerBudget` a request may run: the step the engine cannot interrupt
    /// once started (one oxipng compression, quantization or JPEG encode), and for a conversion
    /// the encode it must finish. Measured on a 6016 × 3384 (6K) PNG of noise, the worst case
    /// for every step, on an M3 Pro: at most 1.6 s in all, so 0.6 s past the budget; the rest
    /// is headroom for a busy Mac (#26). On a 100 MP PNG of noise one oxipng compression alone
    /// takes 6 to 9 s, so the engine does not start the first step of a kind when its
    /// worst-case estimate from the pixel count would end more than 3 s (its slack, which must
    /// stay shorter than this margin) past the budget, and such a request ends within the
    /// margin too (#40). Above 6K every pixel counts at the worst case, and a conversion's JPEG
    /// fallback that could end past the slack uses the encoder's faster settings: at 100 MP
    /// about 0.7 s instead of 2 s on noise (#10).
    public static let lastStepMargin: Duration = .seconds(4)
    /// The `budgetMilliseconds` of an `optimize` request with no time limit: the full search
    /// runs to its end, however long it takes (#172). Only this value means it: any other
    /// negative value is no time, so the engine searches nothing.
    public static let noBudget = -1
    /// How long the app waits for a reply before it fails the request.
    public static let requestTimeout: Duration = optimizerBudget + lastStepMargin
    /// How long a request may run in the helper before the helper exits, so stuck work never
    /// outlives it. Longer than `requestTimeout`, so the app reports the timeout first, and so
    /// longer than the budget plus the last step: no valid image up to 6K reaches it.
    public static let watchdogTimeout: Duration = requestTimeout + .seconds(1)
    /// How long the app waits for the reply to an `optimize` request with no budget (#172)
    /// before it fails the request. Not a time limit: a hang guard, far past the longest valid
    /// search, measured on a 100 MP PNG of noise at Smallest (ADR-0002, amendment of 2026-12-05).
    public static let searchTimeout: Duration = .seconds(10 * 60)
    /// The helper's watchdog for an `optimize` request with no budget: as `watchdogTimeout`,
    /// past `searchTimeout`, so the app reports the timeout first.
    public static let searchWatchdogTimeout: Duration = searchTimeout + .seconds(1)
    /// How long the app waits for the reply to a video shrink (#125) before it fails the request.
    /// Not a time limit: a hang guard. A video takes about as long to encode again as to play,
    /// or less; one hour covers a feature-length video, encoded twice.
    public static let videoTimeout: Duration = .seconds(60 * 60)
    /// The longest video, in seconds, that Convert to GIF (#126) takes: the capsule offers it
    /// only up to this, and the helper refuses a longer one. A constant, not a setting
    /// (ADR-0002): at 15 fps a GIF of a longer video holds too many frames in memory.
    public static let gifMaximumDuration: Double = 60
    /// The error a Convert to GIF (#126) or to WebM (#130), a video shrink or resize (#129, #133),
    /// or a Remove audio (#133) replies with when `cancelOptimize` ended it: the app reports it
    /// as a cancel, not as a failure.
    public static let cancelled = "cancelled"
    /// The helper's watchdog for a video shrink: as `watchdogTimeout`, past `videoTimeout`.
    public static let videoWatchdogTimeout: Duration = videoTimeout + .seconds(1)
    /// The frame rate `webmTimeout(for:)` allows for: the video's own is not known before the
    /// helper reads it, and few videos are faster.
    static let webmFrameRate: Double = 60
    /// The pixels a second `webmTimeout(for:)` allows rav1e to encode at the app's speed: about
    /// a third of its slowest measured rate, 1.2 million on 1080p noise (ADR-0002, amendment of
    /// 2026-12-16 for #130).
    static let webmPixelsPerSecond: Double = 400_000
    /// The pixels of a frame `webmTimeout(for:)` counts for a video whose size is not known: 4K's.
    static let webmUnknownFramePixels: Double = 3840 * 2160
    /// The longest `webmTimeout(for:)`, 30 days, so a nonsensical duration still gives a time.
    public static let webmLongestTimeout: Duration = .seconds(30 * 24 * 60 * 60)

    /// How long the app waits for the reply to a Convert to WebM (#130) of a video with `facts`
    /// before it fails the request; the helper's watchdog is a second past it
    /// (`VideoConvertRequest.watchdog`). Not a time limit: a hang guard that grows with the work,
    /// since rav1e encodes slower than the video plays: about 3 times rav1e's worst measured
    /// time (ADR-0002, amendment of 2026-12-16 for #130). It allows every frame at
    /// `webmFrameRate` to take its pixels' share of `webmPixelsPerSecond`, and is never shorter
    /// than `videoTimeout` nor longer than `webmLongestTimeout`. A video whose size is not known
    /// counts as 4K (`webmUnknownFramePixels`).
    public static func webmTimeout(for facts: VideoFacts) -> Duration {
        let pixels = facts.width > 0 && facts.height > 0
            ? Double(facts.width) * Double(facts.height) : webmUnknownFramePixels
        let duration = facts.duration.isFinite ? max(facts.duration, 0) : .infinity
        let seconds = duration * webmFrameRate * pixels / webmPixelsPerSecond
        let longest = Double(webmLongestTimeout.components.seconds)
        return max(videoTimeout, .seconds(min(seconds, longest).rounded(.up)))
    }
    /// How long the app waits for the reply to a PDF shrink (#134) before it fails the request.
    /// Not a time limit: a hang guard, for a document of thousands of scanned pages.
    public static let pdfTimeout: Duration = .seconds(30 * 60)
    /// The helper's watchdog for a PDF shrink: as `watchdogTimeout`, past `pdfTimeout`.
    public static let pdfWatchdogTimeout: Duration = pdfTimeout + .seconds(1)
    /// The time `pdfFitTimeout(bytes:quality:)` allows each step of Fit under's ladder for each
    /// megabyte of the PDF, in milliseconds: about 3 times the slowest step measured, 3.9 s on a
    /// 40.9 MB scan (ADR-0002, amendment of 2026-12-16 for #136).
    static let pdfFitMillisecondsPerMegabyteStep: Double = 300

    /// The steps of Fit under's ladder for a PDF (#136) at `quality`, as the engine's `fit_ladder`
    /// runs them when none fits: the preset's own shrink, each lower JPEG quality, then each
    /// resolution from 300 down to 72 dpi at or below the preset's. The engine's
    /// `pdf_fit_steps` counts them too; a test holds the two the same, as the app never links the
    /// engine.
    public static func pdfFitSteps(for quality: QualityPreset) -> Int {
        switch quality {
        case .lossless: 11
        case .balanced: 6
        case .smallest: 4
        }
    }

    /// How long the app waits for the reply to a PDF's Fit under (#136) of `bytes` at `quality`
    /// before it fails the request; the helper's watchdog is a second past it
    /// (`PDFRequest.fitWatchdog`). Not a time limit: a hang guard that grows with the work, as the
    /// ladder runs Ghostscript once for each of its steps (`pdfFitSteps(for:)`). It allows each
    /// step `pdfFitMillisecondsPerMegabyteStep` for each megabyte, and is never shorter than one
    /// shrink's `pdfTimeout` (ADR-0002, amendment of 2026-12-16 for #136).
    public static func pdfFitTimeout(bytes: Int, quality: QualityPreset) -> Duration {
        let megabytes = Double(max(bytes, 0)) / 1_000_000
        let milliseconds = megabytes * Double(pdfFitSteps(for: quality)) * pdfFitMillisecondsPerMegabyteStep
        return max(pdfTimeout, .milliseconds(milliseconds.rounded(.up)))
    }
    /// How long the app sends no request before it asks the helper to exit, to free the memory
    /// the helper keeps after a run (#75). The first copy after that pays the helper's launch:
    /// see ADR-0002's amendment of 2026-12-04.
    public static let idleTimeout: Duration = .seconds(5 * 60)
}

/// The image formats Scrunch works with, by pasteboard type identifier.
/// PNG, JPEG, HEIC (#161), WebP (#162), AVIF (#163), TIFF (#164) and GIF (#131) are read; WebP and
/// AVIF are also what a shrunk file becomes with an output format chosen in Settings > Formats
/// (#159). HEIC, WebP, AVIF, TIFF and GIF are read from files only, never from a clipboard image
/// (#114). MP4 and MOV videos (#125) are read from files only too, and shrink in their own
/// container. The sound formats (#139) are read from files only too: a WAV becomes an MP3, and
/// an AIFF or a FLAC an AAC file (M4A). MP3 and M4A are never read. PDF files (#134) are read
/// from files only too, and stay PDFs.
public enum ImageType: String, CaseIterable, Codable, Sendable {
    case png = "public.png"
    case jpeg = "public.jpeg"
    case webp = "org.webmproject.webp"
    case avif = "public.avif"
    case heic = "public.heic"
    case tiff = "public.tiff"
    case gif = "com.compuserve.gif"
    case mp4 = "public.mpeg-4"
    case mov = "com.apple.quicktime-movie"
    case wav = "com.microsoft.waveform-audio"
    case aiff = "public.aiff-audio"
    case flac = "org.xiph.flac"
    case mp3 = "public.mp3"
    case m4a = "com.apple.m4a-audio"
    case pdf = "com.adobe.pdf"
    /// A WebM of AV1 video and Opus sound (#130): output only, what a video converts to.
    case webm = "org.webmproject.webm"

    /// An MP4 or MOV video (#125): the helper shrinks it from a file handle, never from bytes.
    public var isVideo: Bool { self == .mp4 || self == .mov }

    /// A PDF (#134): the helper shrinks it from a file handle, never from bytes.
    public var isPDF: Bool { self == .pdf }
}

extension ImageType {
    /// The format Scrunch reads that `data` is in, from its first bytes: PNG, JPEG, HEIC, WebP,
    /// AVIF, TIFF, GIF, MP4 or MOV, a WAV, AIFF or FLAC sound (#139), or a PDF (#134). Nil for
    /// anything else. It reads only the signature, never the image, the video, the sound or the
    /// document: the helper decodes it.
    public init?(signatureOf data: Data) {
        let bytes = [UInt8](data.prefix(Self.signatureBytes))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) {
            self = .png
        } else if bytes.starts(with: [0xFF, 0xD8, 0xFF]) {
            self = .jpeg
        } else if Self.isHEIC(bytes) {
            self = .heic
        } else if bytes.count >= 12, bytes.starts(with: Array("RIFF".utf8)), bytes[8..<12].elementsEqual("WEBP".utf8) {
            // A RIFF file whose form type is WebP; the size between them is the helper's to check.
            self = .webp
        } else if bytes.count >= 12, bytes.starts(with: Array("RIFF".utf8)), bytes[8..<12].elementsEqual("WAVE".utf8) {
            self = .wav
        } else if bytes.count >= 12, bytes.starts(with: Array("FORM".utf8)),
            ["AIFF", "AIFC"].contains(where: { bytes[8..<12].elementsEqual($0.utf8) }) {
            // An IFF file whose form type is AIFF, or AIFC for a compressed or little-endian AIFF.
            self = .aiff
        } else if bytes.starts(with: Array("fLaC".utf8)) {
            self = .flac
        } else if Self.hasBrand(bytes, in: Self.avifBrands) {
            self = .avif
        } else if Self.tiffHeaders.contains(where: bytes.starts(with:)) {
            self = .tiff
        } else if Self.gifSignatures.contains(where: bytes.starts(with:)) {
            self = .gif
        } else if bytes.starts(with: Array("%PDF-".utf8)) {
            // The PDF header; the version after it and the file behind it are the helper's to read.
            self = .pdf
        } else if let video = Self.videoType(bytes) {
            self = video
        } else {
            return nil
        }
    }

    /// The major brands of an MPEG-4 video's file type box: the ISO base media brands and the
    /// MP4 ones (ISO/IEC 14496-12 and 14496-14), and the MPEG-4 videos of cameras ("XAVC") and
    /// iTunes ("M4V ", "M4VH", "M4VP"). "M4A " (sound) and the HEIF brands are not, nor are 3GPP,
    /// 3GPP2, DASH and Flash: they are other containers, and writing them as MP4 would change it.
    private static let mp4Brands: Set<String> = [
        "isom", "iso2", "iso3", "iso4", "iso5", "iso6", "mp41", "mp42", "avc1", "XAVC", "M4V ", "M4VH", "M4VP",
    ]

    /// The first atom of a QuickTime movie written before file type boxes: the movie or its
    /// media data.
    private static let quickTimeAtoms: Set<String> = ["moov", "mdat"]

    /// The atoms that can come before the file type box or the movie: the padding atom
    /// QuickTime puts before the media data ("wide"), the preview atom ("pnot") and free space
    /// ("free", "skip"). Only "wide" and "pnot" are QuickTime's own; free space can lead any
    /// ISO base media file.
    private static let leadingAtoms: Set<String> = ["wide", "pnot", "free", "skip"]

    /// MOV for a file type box whose major brand is QuickTime's ("qt  ") or a QuickTime movie with
    /// no file type box; MP4 for one whose major brand is an MPEG-4 brand. Leading atoms are
    /// walked past, within the bytes read, to the atom that tells; if it lies beyond them, only
    /// a QuickTime leading atom makes the file a MOV. The boxes behind it are the helper's to
    /// check (#125).
    private static func videoType(_ bytes: [UInt8]) -> ImageType? {
        var offset = 0
        var quickTimeLead = false
        while offset + 8 <= bytes.count {
            let size = Int(bytes[offset..<offset + 4].bigEndianValue)
            let type = String(decoding: bytes[offset + 4..<offset + 8], as: UTF8.self)
            if type == "ftyp" {
                guard offset + 12 <= bytes.count else { break }
                let major = String(decoding: bytes[offset + 8..<offset + 12], as: UTF8.self)
                if major == "qt  " { return .mov }
                return mp4Brands.contains(major) ? .mp4 : nil
            }
            if quickTimeAtoms.contains(type) { return .mov }
            guard leadingAtoms.contains(type), size >= 8 else { break }
            quickTimeLead = quickTimeLead || type == "wide" || type == "pnot"
            offset += size
        }
        return quickTimeLead ? .mov : nil
    }

    /// How many bytes the signature check reads at most: a file type box with a few brands.
    private static let signatureBytes = 64

    /// A TIFF's first 4 bytes: the byte order, little-endian ("II") or big-endian ("MM"), then 42
    /// in that order, or 43 for a BigTIFF. The directories behind them are the helper's to check.
    private static let tiffHeaders: [[UInt8]] = [
        [0x49, 0x49, 0x2A, 0x00], [0x4D, 0x4D, 0x00, 0x2A], [0x49, 0x49, 0x2B, 0x00], [0x4D, 0x4D, 0x00, 0x2B],
    ]

    /// A GIF's first 6 bytes: "GIF" and its version, 87a or 89a. The blocks behind them are the
    /// helper's to check.
    private static let gifSignatures: [[UInt8]] = [Array("GIF87a".utf8), Array("GIF89a".utf8)]

    /// The HEVC brands of a HEIF file type box (ISO/IEC 23008-12): a HEIC image, or an image
    /// sequence (an animated HEIC).
    private static let heicBrands: Set<String> = ["heic", "heix", "heim", "heis", "hevc", "hevx", "hevm", "hevs"]

    /// The AV1 brands of a HEIF file type box (AV1 Image File Format): an AVIF image, or an image
    /// sequence (an animated AVIF).
    private static let avifBrands: Set<String> = ["avif", "avis"]

    /// Whether this is a sound format (#139), not an image.
    public var isAudio: Bool { [.wav, .aiff, .flac, .mp3, .m4a].contains(self) }

    /// Whether `bytes` start with an ISO base media file type box ("ftyp") whose major brand is a
    /// HEIC brand, or the general HEIF brand ("mif1", "msf1") with a HEIC brand among the
    /// compatible ones. An AVIF file is HEIF too, with AV1 brands: it is not HEIC.
    private static func isHEIC(_ bytes: [UInt8]) -> Bool { hasBrand(bytes, in: heicBrands) }

    /// Whether `bytes` start with an ISO base media file type box ("ftyp") whose major brand is
    /// one of `brands`, or the general HEIF brand ("mif1", "msf1") with one of `brands` among the
    /// compatible ones.
    private static func hasBrand(_ bytes: [UInt8], in brands: Set<String>) -> Bool {
        guard bytes.count >= 12, String(decoding: bytes[4..<8], as: UTF8.self) == "ftyp" else { return false }
        let size = Int(bytes[0..<4].bigEndianValue)
        func brand(at offset: Int) -> String { String(decoding: bytes[offset..<offset + 4], as: UTF8.self) }
        let major = brand(at: 8)
        if brands.contains(major) { return true }
        guard major == "mif1" || major == "msf1" else { return false }
        // The compatible brands follow the major brand and the minor version.
        let end = min(size, bytes.count)
        return stride(from: 16, to: end - 3, by: 4).contains { brands.contains(brand(at: $0)) }
    }
}

extension Sequence<UInt8> {
    /// The bytes read as one unsigned big-endian number, as ISO base media file boxes store their
    /// sizes. Only the last 8 bytes count when there are more.
    public var bigEndianValue: UInt64 { reduce(0) { $0 << 8 | UInt64($1) } }
}

/// Why the helper left an image as it was.
public enum UnchangedReason: String, Sendable {
    /// Nothing smaller meets the quality.
    case alreadyOptimal
    /// The time budget ran out before anything smaller was found.
    case outOfTime
    /// The encoder failed before anything smaller was found.
    case encodeFailed
    /// An HDR JPEG that stays as it is, or comes back at the same size with the metadata the
    /// policy removes blanked where it is. An HDR HEIC (#161) or AVIF (#163) always stays as it
    /// is: Scrunch cannot encode it again and keep its HDR.
    case hdr
    /// An HDR JPEG that came back smaller and still HDR: its primary image and gain map
    /// re-encoded (#171).
    case hdrShrunk
    /// An HDR JPEG whose metadata, blanked where it was, took with it what makes the image HDR:
    /// the image that comes back, at the same size, shows as SDR.
    case hdrFlattened
    /// An animated image: a HEIC image sequence, or a HEIC file with more than one image (#161),
    /// an animated WebP (#162), or an AVIF image sequence (#163). It stays as it is: Scrunch never
    /// keeps one frame of it.
    case animated
    /// A TIFF with more than one page (#164). It stays as it is: Scrunch never keeps one page of
    /// it.
    case multiPage
    /// A PDF with an attachment, with Remove location on (#134). It stays as it is: Ghostscript
    /// keeps an attachment as it is, and an attached photo can hold a location.
    case hasAttachment
}

/// Why a Fit under request (#121) left the image as it was.
public enum FitReason: String, Sendable {
    /// The image is already at or under the limit.
    case underLimit
    /// Nothing fits: not the lowest quality, not the smallest size, nor an HDR image.
    case doesNotFit
    /// The request was cancelled (`cancelOptimize`). Its raw value is the one every search's
    /// cancel replies with (`UnchangedReason.outOfTime`): a fit is cancelled as a search is.
    case cancelled = "outOfTime"
}

/// What optimized and converted images keep of the original's metadata, from Settings >
/// Advanced. The EXIF orientation and the color profile are always kept.
public struct MetadataPolicy: Equatable, Sendable {
    /// Remove where the photo was taken: GPS data in EXIF and XMP. On by default.
    public var removeLocation: Bool
    /// Keep every other kind of metadata, such as the camera, the date and comments. Off by default.
    public var keepOther: Bool

    public init(removeLocation: Bool = true, keepOther: Bool = false) {
        self.removeLocation = removeLocation
        self.keepOther = keepOther
    }

    /// The policy keeps every metadata, so there is nothing to remove.
    public var keepsEverything: Bool { !removeLocation && keepOther }
}

/// How small the user wants images, from Settings > Quality. Each preset maps to an engine
/// quality: Lossless keeps every pixel; Balanced and Smallest have SSIMULACRA2 targets
/// (90 and 70) set in the engine.
public enum QualityPreset: String, CaseIterable, Codable, Sendable {
    case lossless
    case balanced
    case smallest
}

/// A size in pixels: an image's as it shows (#116), or a video's (#129).
public struct PixelSize: Equatable, Sendable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

/// A rectangle of an image or a video in pixels, from its top left corner, as the picture shows
/// (upright): a crop (#118, #129).
public struct PixelRect: Equatable, Sendable {
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}
