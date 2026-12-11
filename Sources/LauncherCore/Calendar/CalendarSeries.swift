import Foundation

public extension GoogleCalendarAPI {
    /// Only the organizer's master with the same UID can open the whole-series editor.
    /// Fetch its own dates and ETag, never patch it with a single occurrence's dates or version.
    func series(calendar: GoogleCalendarInfo, seriesID: String, uid: String, token: String) async throws -> GoogleCalendarEvent {
        guard calendar.writable, !uid.isEmpty else { throw GoogleCalendarError.editingDisabled }
        let path = try "calendars/" + Self.segment(calendar.id) + "/events/" + Self.segment(seriesID)
        let payload: GoogleEventPayload = try await get(path: path, query: [], page: nil, token: token)
        guard payload.id == seriesID, payload.iCalUID == uid, payload.etag != nil, payload.recurringEventId == nil,
              let rules = payload.recurrence, !rules.isEmpty,
              let event = try payload.event(calendar: calendar, displayCalendar: .current), event.isOrganizer else {
            throw GoogleCalendarError.changed
        }
        return event
    }
}

public extension CalendarEventDraft {
    /// Only expose controls that round-trip the complete rule. Leave BYDAY, EXDATE, UNTIL
    /// and other unsupported constraints intact when the user edits the event's other fields.
    mutating func readSimpleRecurrence(_ rules: [String]) -> Bool {
        guard rules.count == 1, let line = rules.first, line.hasPrefix("RRULE:") else { return false }
        var fields: [String: String] = [:]
        for item in line.dropFirst(6).split(separator: ";", omittingEmptySubsequences: false) {
            let terms = item.split(separator: "=", omittingEmptySubsequences: false)
            guard terms.count == 2, ["FREQ", "INTERVAL", "COUNT"].contains(String(terms[0])),
                  fields[String(terms[0])] == nil else { return false }
            fields[String(terms[0])] = String(terms[1])
        }
        guard let frequency = CalendarRepeat.allCases.first(where: { $0.rawValue.uppercased() == fields["FREQ"] }),
              frequency != .never, let interval = Int(fields["INTERVAL"] ?? "1"), (1...99).contains(interval) else { return false }
        var count: Int?
        if let value = fields["COUNT"] {
            guard let n = Int(value), (2...999).contains(n) else { return false }
            count = n
        }
        repeatEvery = frequency; repeatInterval = interval; repeatCount = count
        return true
    }
}
