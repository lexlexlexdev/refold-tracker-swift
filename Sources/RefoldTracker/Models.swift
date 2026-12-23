import Foundation

enum TrackingAction: String, Codable, CaseIterable, Identifiable {
    case anki, listening, reading
    var id: String { rawValue }
    var name: String {
        switch self {
        case .anki: return "Anki"
        case .listening: return "Podcast / video listening"
        case .reading: return "문법 / 읽기 / 쓰기 / 발음"
        }
    }
    var activity: String {
        switch self {
        case .anki: return "Vocab Study"
        case .listening: return "Freeflow Listening"
        case .reading: return "Interactive Reading"
        }
    }
    var activityID: Int {
        switch self {
        case .anki: return 60202
        case .listening: return 30104
        case .reading: return 20101
        }
    }
}

enum Delivery: String, Codable {
    case pending, sending, synced, uncertain, review
    var label: String {
        switch self {
        case .pending: return "Waiting to sync"
        case .sending: return "Saving…"
        case .synced: return "Saved to Refold"
        case .uncertain: return "Not confirmed — checking Refold…"
        case .review: return "Recovered — review duration"
        }
    }
}

/// Outcome of looking for an unconfirmed save in Refold history. Stored only while it needs the user.
enum SyncProblem: String, Codable {
    case missing, conflict, unverifiable
    var label: String {
        switch self {
        case .missing: return "Out of sync — not registered in Refold"
        case .conflict: return "Similar entry already in Refold — check it there"
        case .unverifiable: return "Too old to verify — check Refold"
        }
    }
}

enum HistoryCheck: Equatable {
    case registered(String), problem(SyncProblem), tooEarly
}

/// A study day runs from 6:00 to 6:00 Seoul time. Used for totals and display only;
/// requests to Refold keep the calendar date.
enum LearningDay {
    static let startHour = 6

    static func containing(_ date: Date) -> String {
        // Seoul has no daylight saving, so a fixed shift is exact.
        LocalEntry.format(date.addingTimeInterval(-Double(startHour) * 3_600), pattern: "yyyy-MM-dd")
    }

    static func of(date: String, startTime: String) -> String? {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = TimeZone(identifier: "Asia/Seoul")!
        parser.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return parser.date(from: "\(date) \(startTime)").map(containing)
    }
}

struct LocalEntry: Codable, Identifiable {
    var id = UUID()
    var action: TrackingAction
    var startedAt: Date
    var pausedAt: Date?
    var durationMs: Int64 = 0
    var attributedDate: String
    var startTime: String
    var delivery: Delivery = .pending
    var remoteID: String?
    var error: String?
    var knownRemoteIDs: [String] = []
    var failedAt: Date?
    var problem: SyncProblem?

    var learningDay: String { LearningDay.containing(startedAt) }

    var needsAttention: Bool { delivery == .uncertain && problem != nil }

    /// A request that timed out may still finish on the server, so absence counts only after this.
    static let settleSeconds: TimeInterval = 20

    func check(against history: [RemoteEntry], now: Date = Date()) -> HistoryCheck {
        let fresh = history.filter { !knownRemoteIDs.contains($0.id) && $0.matches(self) }
        if fresh.count == 1 { return .registered(fresh[0].id) }
        // Same activity and start second is the same session, even if renamed or edited on the website.
        if history.contains(where: {
            $0.activityId == String(action.activityID) && $0.attributedDate == attributedDate
                && $0.startTime == startTime
        }) { return .problem(.conflict) }
        if let failedAt, now.timeIntervalSince(failedAt) < Self.settleSeconds { return .tooEarly }
        // History is paginated: absence is meaningful only if it reaches back past this entry's day.
        let covered = history.contains { $0.attributedDate < attributedDate }
        return .problem(covered ? .missing : .unverifiable)
    }

    init(action: TrackingAction, now: Date = Date()) {
        self.action = action
        startedAt = now
        attributedDate = Self.format(now, pattern: "yyyy-MM-dd")
        startTime = Self.format(now, pattern: "HH:mm:ss")
    }

    static func format(_ date: Date, pattern: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Seoul")!
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }
}

struct RemoteEntry: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var activityId: String
    var activityName: String
    var durationMs: Int64
    var languageCode: String
    var attributedDate: String
    var startTime: String?
    var note: String?
    var groupedDate: String?

    var learningDay: String {
        startTime.flatMap { LearningDay.of(date: attributedDate, startTime: $0) } ?? groupedDate ?? attributedDate
    }

    // Learning-day grouping is display metadata, not a change to the saved action.
    static func == (lhs: RemoteEntry, rhs: RemoteEntry) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name && lhs.activityId == rhs.activityId
            && lhs.activityName == rhs.activityName && lhs.durationMs == rhs.durationMs
            && lhs.languageCode == rhs.languageCode && lhs.attributedDate == rhs.attributedDate
            && lhs.startTime == rhs.startTime && lhs.note == rhs.note
    }

    var isInScope: Bool {
        languageCode == "ko" && TrackingAction.allCases.contains {
            $0.name == name && String($0.activityID) == activityId
        }
    }
    func matches(_ entry: LocalEntry) -> Bool {
        name == entry.action.name && activityId == String(entry.action.activityID)
            && languageCode == "ko" && attributedDate == entry.attributedDate
            && startTime == entry.startTime && abs(durationMs - entry.durationMs) <= 1_000
    }
}

struct Snapshot: Codable {
    var active: LocalEntry?
    var entries: [LocalEntry] = []
    var remoteEntries: [RemoteEntry] = []
    var remoteEdits: [RemoteEdit] = []
    var remoteDeletes: [RemoteDelete]?
}

struct RemoteDelete: Codable, Identifiable {
    var id: String { original.id }
    var original: RemoteEntry
    var error: String?
}

struct RemoteEdit: Codable, Identifiable {
    var id: String { original.id }
    var original: RemoteEntry
    var desiredDurationMs: Int64
    var error: String?
}

func durationText(_ milliseconds: Int64) -> String {
    let seconds = max(0, milliseconds / 1_000)
    return String(format: "%02lld:%02lld:%02lld", seconds / 3600, seconds / 60 % 60, seconds % 60)
}
