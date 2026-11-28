/// What Scrunch hands an app for one image type it asks the clipboard for.
public enum PasteFormat: Equatable, Hashable, Sendable {
    /// PNG at the user's quality preset; converted when the copy was a JPEG.
    case png
    /// PNG with every pixel of the copy.
    case losslessPNG
    /// JPEG at the user's quality preset; converted when the copy was a PNG.
    case jpeg

    /// The pasteboard type these bytes go out as.
    public var imageType: ImageType {
        switch self {
        case .png, .losslessPNG: return .png
        case .jpeg: return .jpeg
        }
    }
}

/// Which formats each paste target prefers, best first. Pure data: a later Settings > Formats
/// pane lets users edit it. Only PNG and JPEG for now; WebP and AVIF come with #6.
///
/// Every format is made on demand, for the first app that pastes it (`PromisedFormats`).
///
/// The target is the app a paste goes to, by bundle ID. It is used only in memory, to choose
/// the bytes for one paste: never stored, logged or shown.
public struct PasteTargetFormats: Equatable, Sendable {
    /// Bundle ID to preferred formats, best first. Apps not listed prefer the copied format,
    /// then the other one, both at the user's preset.
    public var preferences: [String: [PasteFormat]]

    public init(preferences: [String: [PasteFormat]]) {
        self.preferences = preferences
    }

    public static let standard: PasteTargetFormats = {
        let sharing: [PasteFormat] = [.jpeg, .png]
        let lossless: [PasteFormat] = [.losslessPNG]
        let documents: [PasteFormat] = [.png, .jpeg]
        return PasteTargetFormats(preferences: [
            // Chat, mail and the web: small files upload and send faster.
            "com.tinyspeck.slackmacgap": sharing,
            "com.apple.mail": sharing,
            "com.apple.MobileSMS": sharing,
            "com.hnc.Discord": sharing,
            "notion.id": sharing,
            "com.apple.Safari": sharing,
            "com.google.Chrome": sharing,
            "org.mozilla.firefox": sharing,
            "company.thebrowser.Browser": sharing,
            "com.microsoft.edgemac": sharing,
            // Design tools and image editors: a PNG made for them keeps every pixel of the copy.
            "com.figma.Desktop": lossless,
            "com.bohemiancoding.sketch3": lossless,
            "com.pixelmatorteam.pixelmator.x": lossless,
            "com.adobe.Photoshop": lossless,
            "com.seriflabs.affinityphoto2": lossless,
            "com.seriflabs.affinitydesigner2": lossless,
            "com.apple.Preview": lossless,
            // Documents: PNG first, so screenshots stay crisp.
            "com.apple.iWork.Keynote": documents,
            "com.apple.iWork.Pages": documents,
        ])
    }()

    /// The formats `target` prefers, best first; nil is an unknown app.
    public func preferred(by target: String?, copied: ImageType) -> [PasteFormat] {
        if let target, let listed = preferences[target] { return listed }
        let copiedFirst: [PasteFormat] = [.png, .jpeg]
        return copied == .png ? copiedFirst : copiedFirst.reversed()
    }

    /// What to hand `target` when it asks for `requested`: its most preferred format that goes
    /// out as that type, or that type at the user's preset when it lists none.
    public func format(for requested: ImageType, copied: ImageType, target: String?) -> PasteFormat {
        preferred(by: target, copied: copied).first { $0.imageType == requested }
            ?? (requested == .png ? .png : .jpeg)
    }
}
