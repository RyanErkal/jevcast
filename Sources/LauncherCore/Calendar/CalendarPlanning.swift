import Foundation

/// Identifies the invitation, including one occurrence of a series. A subject alone is not an identity.
public struct CalendarInvitationReference: Equatable, Sendable {
    public let uid: String
    public let start: Date
    public let title: String
    public var organizer: String?
    public var accountEmail: String?

    public init(uid: String, start: Date, title: String, organizer: String? = nil, accountEmail: String? = nil) {
        self.uid = uid; self.start = start; self.title = title
        self.organizer = organizer; self.accountEmail = accountEmail
    }
}

public enum CalendarRepeat: String, CaseIterable, Sendable, Codable {
    case never = "Never", daily = "Daily", weekly = "Weekly", monthly = "Monthly", yearly = "Yearly"
}

public extension CalendarEventDraft {
    var guestEmails: [String] {
        guests.split(whereSeparator: { $0 == "," || $0 == ";" || $0.isWhitespace }).map(String.init)
    }

    /// Interpret an optional duration and a date in a new title. The editor previews the
    /// resulting times. There is no write until the user saves the preview.
    static func quick(_ text: String, now: Date = Date(), calendar: Calendar = .current) -> Self? {
        var title = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard title.count <= 500 else { return nil }
        func suffix(_ pattern: String) -> [String]? {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
                  let range = Range(match.range, in: title) else { return nil }
            let parts = (1..<match.numberOfRanges).map { index in
                Range(match.range(at: index), in: title).map { String(title[$0]).lowercased() } ?? ""
            }
            title.removeSubrange(range)
            return parts
        }
        var duration = 60
        if let amount = suffix(#"\s+for\s+(\d{1,4})\s*(minutes?|mins?|m|hours?|hrs?|h)[.?!]?$"#), let n = Int(amount[0]) {
            duration = n * (amount[1].hasPrefix("h") ? 60 : 1)
            guard (1...1440).contains(duration) else { return nil }
        }
        guard let time = suffix(#"\s+(?:at\s+)?(\d{1,2})(?::(\d{2}))?\s*([ap]\.?m\.?)?[.?!]?$"#),
              var hour = Int(time[0]), hour < 24 else { return nil }
        let minute = Int(time[1]) ?? 0
        guard minute < 60 else { return nil }
        if !time[2].isEmpty {
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + (time[2].first == "p" ? 12 : 0)
        } else if (1...6).contains(hour), time[0].count == 1 { hour += 12 }
        let date = suffix(#"\s+(?:on\s+)?(next\s+)?(today|tomorrow|monday|tuesday|wednesday|thursday|friday|saturday|sunday)$"#)
        guard !title.isEmpty, date != nil || !time[2].isEmpty || !time[1].isEmpty else { return nil }
        var days = 0
        if let word = date?.last {
            if word == "tomorrow" { days = 1 }
            else if let day = ["sunday","monday","tuesday","wednesday","thursday","friday","saturday"].firstIndex(of: word) {
                days = (day + 8 - calendar.component(.weekday, from: now)) % 7
                if days == 0 { days = 7 }
            }
        }
        guard let day = calendar.date(byAdding: .day, value: days, to: now),
              var start = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day) else { return nil }
        if date == nil, start <= now { start = calendar.date(byAdding: .day, value: 1, to: start) ?? start }
        return Self(title: title, start: start, end: start.addingTimeInterval(Double(duration) * 60))
    }

    /// Suggest a slot only inside the loaded interval. Back-to-back meetings are allowed.
    func nextAvailable(busy: [DateInterval], until: Date, calendar: Calendar = .current) -> Date? {
        guard end > start, !allDay else { return nil }
        let length = end.timeIntervalSince(start)
        var next = start
        for interval in busy.sorted(by: { $0.start < $1.start }) {
            if interval.start >= next.addingTimeInterval(length) { break }
            if interval.end > next { next = interval.end }
        }
        return next > start && next.addingTimeInterval(length) <= until ? next : nil
    }
}
