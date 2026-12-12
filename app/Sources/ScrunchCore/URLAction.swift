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
