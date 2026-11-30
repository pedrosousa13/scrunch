import Foundation

/// Settings > Advanced > Keep history for: how long History keeps an entry. One control for
/// History and Recent (#24). With `off`, nothing is stored; Restore Original then covers only
/// the current clipboard.
public enum HistoryRetention: String, CaseIterable, Sendable {
    case oneDay
    case sevenDays
    case thirtyDays
    case untilCleared
    case off

    /// The oldest an entry may be; nil for no age limit.
    public var maximumAge: TimeInterval? {
        switch self {
        case .oneDay: return 86_400
        case .sevenDays: return 7 * 86_400
        case .thirtyDays: return 30 * 86_400
        case .untilCleared, .off: return nil
        }
    }

    public var title: String {
        switch self {
        case .oneDay: return "1 day"
        case .sevenDays: return "7 days"
        case .thirtyDays: return "30 days"
        case .untilCleared: return "Until I clear it"
        case .off: return "Off"
        }
    }
}

/// Settings > Advanced > Maximum stored: how much image data History may keep. Over it, the
/// oldest entries go first.
public enum HistoryMaximumSize: Int, CaseIterable, Sendable {
    case megabytes100 = 100
    case megabytes500 = 500
    case gigabytes1 = 1000
    case gigabytes5 = 5000

    /// In bytes, with 1 MB = 1,000,000 bytes, as `FileSize` shows sizes.
    public var bytes: Int { rawValue * 1_000_000 }

    /// "100 MB", "1 GB".
    public var title: String { FileSize.string(bytes) }
}

/// Both History settings together, as the store applies them.
public struct HistoryLimits: Equatable, Sendable {
    public var retention: HistoryRetention
    /// In bytes.
    public var maximumSize: Int

    public init(retention: HistoryRetention, maximumSize: Int) {
        self.retention = retention
        self.maximumSize = maximumSize
    }

    public init(retention: HistoryRetention, maximumSize: HistoryMaximumSize) {
        self.init(retention: retention, maximumSize: maximumSize.bytes)
    }
}
