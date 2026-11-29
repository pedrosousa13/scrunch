import Foundation

/// Sizes as Scrunch shows them everywhere: "2.4 MB", "380 KB".
public enum FileSize {
    public static func string(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    /// The percent change of a shrink, with a true minus: "−84%". The clipboard only ever gets
    /// smaller, so a saving that rounds to 0% shows as −1%.
    public static func change(from before: Int, to after: Int) -> String {
        let percent = max(1, Int((Double(before - after) / Double(before) * 100).rounded()))
        return "−\(percent)%"
    }
}
