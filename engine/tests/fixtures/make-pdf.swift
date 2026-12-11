// Writes the PDF fixtures for the PDF tests (#134), byte by byte, so each holds exactly what the
// tests need:
// - scanned.pdf: two pages, each a photo scanned at 300 dpi (sky.jpg, then beach.jpg, as JPEG
//   images) with an invisible text layer over it, as OCR software writes one (text render mode 3).
// - text.pdf: one page of text in Helvetica, already as small as a PDF gets.
// - location.pdf: one page with photo.jpg, its JPEG carrying a GPS location in EXIF and in XMP,
//   and document XMP and document information with a GPS location, as a phone's scan app could
//   write it; the document information also has a title, author, subject, keywords, creator and
//   producer. Beside the photo, the same photo as an uncompressed image, so the PDF shrinks at
//   every preset.
// Usage, in app/Tests/ScrunchCoreTests/Fixtures (the fixtures are documented in Fixtures.swift):
// swift ../../../../engine/tests/fixtures/make-pdf.swift ../../../../engine/tests/fixtures/photos
//   photo.jpg .
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let arguments = CommandLine.arguments
let photos = URL(fileURLWithPath: arguments[1])
let photo = URL(fileURLWithPath: arguments[2])
let out = URL(fileURLWithPath: arguments[3])

/// A PDF written object by object: `add` returns each object's number.
struct PDF {
    var objects: [Data] = []

    mutating func add(_ body: String) -> Int { add(Data(body.utf8)) }

    mutating func add(_ body: Data) -> Int {
        objects.append(body)
        return objects.count
    }

    /// A stream object: `dictionary` (without its brackets) and the length, then the data.
    mutating func stream(_ dictionary: String, _ data: Data) -> Int {
        add(Data("<< \(dictionary) /Length \(data.count) >>\nstream\n".utf8) + data + Data("\nendstream".utf8))
    }

    /// The file: header, objects, cross-reference table and trailer, with `trailer` (without
    /// its brackets) naming the root and any info.
    func bytes(trailer: String) -> Data {
        var file = Data("%PDF-1.7\n%\u{E2}\u{E3}\u{CF}\u{D3}\n".utf8)
        var offsets: [Int] = []
        for (index, object) in objects.enumerated() {
            offsets.append(file.count)
            file += Data("\(index + 1) 0 obj\n".utf8) + object + Data("\nendobj\n".utf8)
        }
        let xref = file.count
        file += Data("xref\n0 \(objects.count + 1)\n0000000000 65535 f \n".utf8)
        for offset in offsets { file += Data(String(format: "%010d 00000 n \n", offset).utf8) }
        file += Data("trailer\n<< /Size \(objects.count + 1) \(trailer) >>\nstartxref\n\(xref)\n%%EOF\n".utf8)
        return file
    }
}

/// The width and height of a JPEG, read by ImageIO.
func size(of jpeg: Data) -> (Int, Int) {
    let source = CGImageSourceCreateWithData(jpeg as CFData, nil)!
    let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as! [CFString: Any]
    return (properties[kCGImagePropertyPixelWidth] as! Int, properties[kCGImagePropertyPixelHeight] as! Int)
}

/// Pages, each a JPEG at `dpi` with `text` in invisible text over it; one Helvetica font. With
/// `extra`, an image object drawn below each JPEG at its size, on a page twice as tall.
func pages(_ pdf: inout PDF, _ images: [(jpeg: Data, text: String)], dpi: Double, extra: Int? = nil) -> String {
    let font = pdf.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>")
    // Pages come first in the numbering: the page tree is the next object.
    let tree = pdf.objects.count + 1 + images.count * 3
    var kids: [Int] = []
    for (jpeg, text) in images {
        let (width, height) = size(of: jpeg)
        let image = pdf.stream(
            "/Type /XObject /Subtype /Image /Width \(width) /Height \(height) /ColorSpace /DeviceRGB "
                + "/BitsPerComponent 8 /Filter /DCTDecode", jpeg)
        let (w, h) = (Double(width) * 72 / dpi, Double(height) * 72 / dpi)
        let below = extra.map { _ in "q \(w) 0 0 \(h) 0 0 cm /Im1 Do Q\n" } ?? ""
        let top = extra == nil ? 0 : h
        let content = pdf.stream("", Data("""
            \(below)q \(w) 0 0 \(h) 0 \(top) cm /Im0 Do Q
            BT 3 Tr /F1 18 Tf 36 \(top + h / 2) Td (\(text)) Tj ET
            """.utf8))
        let objects = "/Im0 \(image) 0 R" + (extra.map { " /Im1 \($0) 0 R" } ?? "")
        kids.append(pdf.add("""
            << /Type /Page /Parent \(tree) 0 R /MediaBox [0 0 \(w) \(top + h)] /Contents \(content) 0 R
            /Resources << /XObject << \(objects) >> /Font << /F1 \(font) 0 R >> >> >>
            """))
    }
    let added = pdf.add("<< /Type /Pages /Kids [\(kids.map { "\($0) 0 R" }.joined(separator: " "))] /Count \(kids.count) >>")
    precondition(added == tree)
    return "\(tree) 0 R"
}

/// An XMP packet with a GPS position in the EXIF namespace, as `engine/tests/common`'s `xmp`.
let locationXMP = """
    <?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?><x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF \
    xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about="" \
    xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmlns:exif="http://ns.adobe.com/exif/1.0/" \
    xmp:CreatorTool="Acme Scanner" exif:GPSLatitude="38,43.2057N" exif:GPSLongitude="9,8.9463W"/>\
    </rdf:RDF></x:xmpmeta><?xpacket end="w"?>
    """

/// `jpeg` saved again by ImageIO at quality 0.9 with a GPS location in its EXIF, then an XMP
/// segment with a GPS location put right after its start of image.
func withLocation(_ jpeg: Data) -> Data {
    let source = CGImageSourceCreateWithData(jpeg as CFData, nil)!
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
    let gps: [CFString: Any] = [
        kCGImagePropertyGPSLatitude: 38.7, kCGImagePropertyGPSLatitudeRef: "N",
        kCGImagePropertyGPSLongitude: 9.1, kCGImagePropertyGPSLongitudeRef: "W",
    ]
    let properties: [CFString: Any] = [kCGImagePropertyGPSDictionary: gps, kCGImageDestinationLossyCompressionQuality: 0.9]
    CGImageDestinationAddImageFromSource(destination, source, 0, properties as CFDictionary)
    precondition(CGImageDestinationFinalize(destination))
    let segment = Data("http://ns.adobe.com/xap/1.0/\0".utf8) + Data(locationXMP.utf8)
    let length = UInt16(segment.count + 2)
    let saved = data as Data
    return saved.prefix(2) + Data([0xFF, 0xE1, UInt8(length >> 8), UInt8(length & 0xFF)]) + segment + saved.dropFirst(2)
}

var scanned = PDF()
let scannedPages = pages(&scanned, [
    (try! Data(contentsOf: photos.appending(path: "sky.jpg")), "Scanned by Scrunch page one"),
    (try! Data(contentsOf: photos.appending(path: "beach.jpg")), "Second page of the scan"),
], dpi: 300)
let scannedRoot = scanned.add("<< /Type /Catalog /Pages \(scannedPages) >>")
try! scanned.bytes(trailer: "/Root \(scannedRoot) 0 R").write(to: out.appending(path: "scanned.pdf"))

var text = PDF()
let font = text.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")
let content = text.stream("", Data("BT /F1 12 Tf 72 720 Td (Hello) Tj ET".utf8))
let page = text.add("<< /Type /Page /Parent 4 0 R /MediaBox [0 0 612 792] /Contents \(content) 0 R /Resources << /Font << /F1 \(font) 0 R >> >> >>")
let tree = text.add("<< /Type /Pages /Kids [\(page) 0 R] /Count 1 >>")
let textRoot = text.add("<< /Type /Catalog /Pages \(tree) 0 R >>")
try! text.bytes(trailer: "/Root \(textRoot) 0 R").write(to: out.appending(path: "text.pdf"))

/// The pixels of `jpeg` as 8-bit RGB, rows top to bottom, as an uncompressed PDF image holds them.
func rgb(_ jpeg: Data) -> Data {
    let image = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(jpeg as CFData, nil)!, 0, nil)!
    let context = CGContext(
        data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let pixels = Data(bytes: context.data!, count: image.width * image.height * 4)
    return Data(pixels.enumerated().filter { $0.offset % 4 != 3 }.map(\.element))
}

var location = PDF()
let photoJPEG = try! Data(contentsOf: photo)
let (photoWidth, photoHeight) = size(of: photoJPEG)
let raw = location.stream(
    "/Type /XObject /Subtype /Image /Width \(photoWidth) /Height \(photoHeight) /ColorSpace /DeviceRGB /BitsPerComponent 8",
    rgb(photoJPEG))
let locationPages = pages(&location, [(withLocation(photoJPEG), "A photo with a location")], dpi: 72, extra: raw)
let metadata = location.stream("/Type /Metadata /Subtype /XML", Data(locationXMP.utf8))
let locationRoot = location.add("<< /Type /Catalog /Pages \(locationPages) /Metadata \(metadata) 0 R >>")
let info = location.add("""
    << /Title (A photo with a location) /Author (Ana Lisboa) /Subject (Holiday scan) \
    /Keywords (beach, Lisbon) /Creator (Acme Scan App) /Producer (Acme PDF Library) \
    /GPSPosition (38.7 N 9.1 W) >>
    """)
try! location.bytes(trailer: "/Root \(locationRoot) 0 R /Info \(info) 0 R").write(to: out.appending(path: "location.pdf"))
