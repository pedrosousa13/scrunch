import Foundation

/// A URL action (#147): what another app or a script asks Scrunch to do by opening a
/// `scrunch://` URL. An action carries no file path: the sandboxed app has no access to a path a
/// URL names, so other apps shrink files through the **Local interface** instead.
public enum URLAction: String, CaseIterable, Sendable {
    /// `scrunch://shrink-clipboard`: shrinks the clipboard, as Optimize Clipboard does.
    case shrinkClipboard = "shrink-clipboard"
    /// `scrunch://pause`: pauses automatic mode.
    case pause
    /// `scrunch://resume`: resumes automatic mode.
    case resume
    /// `scrunch://settings`: opens Settings.
    case settings

    /// The URL scheme `bundle`'s Info.plist declares: `scrunch`, or `scrunch-debug` in the Debug
    /// build (#7).
    public static func scheme(in bundle: Bundle = .main) -> String? {
        let types = bundle.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]]
        return (types?.first?["CFBundleURLSchemes"] as? [String])?.first
    }

    /// The action `url` names, or nil when it names none. `scheme` is the app's URL scheme. The
    /// scheme and the action are read in any case, as URL schemes and hosts are. A URL with
    /// anything past the action, such as a path (even `/`), a query or a fragment, names none.
    public init?(url: URL, scheme: String) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == scheme.lowercased(),
              let host = parts.host, parts.user == nil, parts.password == nil, parts.port == nil,
              parts.path.isEmpty, parts.query == nil, parts.fragment == nil
        else { return nil }
        self.init(rawValue: host.lowercased())
    }
}

/// Runs the URL action a `scrunch://` URL names (#147) with the command the menu uses for it,
/// with no prompt: nothing leaves the Mac, and a shrunk clipboard has Undo. A URL that names no
/// action, such as one with a file path, runs nothing and goes to `ignored`, to be logged.
@MainActor
public struct URLActionDispatcher {
    private let scheme: String
    private let shrinkClipboard: () -> Void
    private let setAutomaticMode: (Bool) -> Void
    private let showSettings: () -> Void
    private let ignored: (URL) -> Void

    /// - Parameters:
    ///   - scheme: the app's URL scheme, from its Info.plist.
    ///   - shrinkClipboard: Optimize Clipboard.
    ///   - setAutomaticMode: Pause Automatic Mode, off (false) or on (true).
    ///   - showSettings: Settings….
    ///   - ignored: called with each URL that names no action.
    public init(
        scheme: String, shrinkClipboard: @escaping () -> Void, setAutomaticMode: @escaping (Bool) -> Void,
        showSettings: @escaping () -> Void, ignored: @escaping (URL) -> Void
    ) {
        self.scheme = scheme
        self.shrinkClipboard = shrinkClipboard
        self.setAutomaticMode = setAutomaticMode
        self.showSettings = showSettings
        self.ignored = ignored
    }

    public func open(_ url: URL) {
        switch URLAction(url: url, scheme: scheme) {
        case .shrinkClipboard: shrinkClipboard()
        case .pause: setAutomaticMode(false)
        case .resume: setAutomaticMode(true)
        case .settings: showSettings()
        case nil: ignored(url)
        }
    }
}
