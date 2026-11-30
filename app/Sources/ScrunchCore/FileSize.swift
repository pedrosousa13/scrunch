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

    /// What VoiceOver reads for a size: "2.4 megabytes", not "2.4 MB".
    public static func spoken(_ bytes: Int) -> String {
        spoken(formatted: string(bytes))
    }

    /// What VoiceOver reads for a shrink: "84 percent smaller", with no minus sign.
    public static func spokenChange(from before: Int, to after: Int) -> String {
        let percent = change(from: before, to: after).trimmingCharacters(in: CharacterSet(charactersIn: "−%"))
        return "\(percent) percent smaller"
    }

    /// "2.4 MB" as "2.4 megabytes".
    static func spoken(formatted size: String) -> String {
        let words = ["bytes": "bytes", "KB": "kilobytes", "MB": "megabytes", "GB": "gigabytes", "TB": "terabytes"]
        let parts = size.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2, let unit = words[parts[1]] else { return size }
        return "\(parts[0]) \(unit)"
    }
}
