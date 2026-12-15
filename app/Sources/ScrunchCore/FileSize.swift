import Foundation

/// Sizes as Scrunch shows them everywhere: "2.4 MB", "380 KB".
public enum FileSize {
    public static func string(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    /// The percent change of a shrink, with a true minus: "−84%". A saving that rounds to 0%
    /// shows as −1%. A larger result, as Convert (#122) can make, shows with a plus: "+35%".
    public static func change(from before: Int, to after: Int) -> String {
        // Larger: a conversion (#122) or a capped image (#119) can be.
        "\(after > before ? "+" : "−")\(percentChange(from: before, to: after))%"
    }

    /// The size of the change, in percent of `before`, with no sign; at least 1.
    private static func percentChange(from before: Int, to after: Int) -> Int {
        max(1, Int((Double(abs(before - after)) / Double(before) * 100).rounded()))
    }

    /// What VoiceOver reads for a size: "2.4 megabytes", not "2.4 MB".
    public static func spoken(_ bytes: Int) -> String {
        spoken(formatted: string(bytes))
    }

    /// What VoiceOver reads for a shrink: "84 percent smaller", with no minus sign; "35 percent
    /// larger" for a larger result (#122).
    public static func spokenChange(from before: Int, to after: Int) -> String {
        "\(percentChange(from: before, to: after)) percent \(after > before ? "larger" : "smaller")"
    }

    /// "2.4 MB" as "2.4 megabytes".
    static func spoken(formatted size: String) -> String {
        let words = ["bytes": "bytes", "KB": "kilobytes", "MB": "megabytes", "GB": "gigabytes", "TB": "terabytes"]
        let parts = size.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2, let unit = words[parts[1]] else { return size }
        return "\(parts[0]) \(unit)"
    }
}
