/// Scrunch is in beta while its version is below 1.0 (#80). The menu bar panel, About and the
/// onboarding welcome step show a "Beta" badge while this is true.
public enum Beta {
    /// From the app's `CFBundleShortVersionString`, such as "0.1.2". A version that is not
    /// whole numbers joined by dots is not beta: better no badge than one that never goes away.
    public static func isBeta(version: String) -> Bool {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false).map { UInt($0) }
        guard let major = parts.first ?? nil, !parts.contains(nil) else { return false }
        return major < 1
    }
}
