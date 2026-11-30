import Foundation

/// Times in Recent and History, from the design note: "just now", "12 min ago", "1 hr ago".
/// Older than a day, the date and time.
public enum RelativeTime {
    public static func string(_ date: Date, now: Date) -> String {
        let seconds = now.timeIntervalSince(date)
        switch seconds {
        case ..<60: return "just now"
        case ..<3_600: return "\(Int(seconds / 60)) min ago"
        case ..<86_400: return "\(Int(seconds / 3_600)) hr ago"
        default: return date.formatted(date: .abbreviated, time: .shortened)
        }
    }
}
