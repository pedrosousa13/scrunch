import Foundation

/// The ratios of the result capsule's Crop menu (#118), in the menu's order. A crop keeps the
/// largest centred part of the picture with the ratio. Not only for images: a video crop (#129)
/// uses the same ratios.
public enum CropRatio: CaseIterable, Equatable, Sendable {
    /// 16:9.
    case wide
    /// 4:3.
    case standard
    /// 1:1.
    case square
    /// 9:16.
    case tall

    /// The width and height terms: 16 and 9 for 16:9.
    public var terms: (width: Int, height: Int) {
        switch self {
        case .wide: (16, 9)
        case .standard: (4, 3)
        case .square: (1, 1)
        case .tall: (9, 16)
        }
    }

    /// "16:9", as the menu shows it.
    public var label: String { "\(terms.width):\(terms.height)" }

    /// The largest centred rectangle of `size` with this ratio, as the picture shows (upright),
    /// rounded to the nearest pixel; nil when `size` has the ratio already, so there is nothing
    /// to crop.
    public func rect(in size: PixelSize) -> PixelRect? {
        let (across, down) = terms
        let (width, height): (Int, Int)
        if size.width * down > size.height * across {
            // Too wide: the full height, and less width.
            (width, height) = (max(1, (size.height * across * 2 + down) / (down * 2)), size.height)
        } else {
            (width, height) = (size.width, max(1, (size.width * down * 2 + across) / (across * 2)))
        }
        guard (width, height) != (size.width, size.height) else { return nil }
        return PixelRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height)
    }
}

/// A rectangle of an image in pixels, from its top left corner, as the image shows (upright).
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
