import Foundation

public struct GoogleCalendarTarget: Equatable, Sendable, Codable {
    public let calendarID: String
    public let eventID: String
    public let etag: String
    public init(calendarID: String, eventID: String, etag: String) {
        self.calendarID = calendarID; self.eventID = eventID; self.etag = etag
    }
}

public enum GoogleCalendarChange: Sendable {
    case create(calendarID: String, draft: CalendarEventDraft, id: UUID)
    case edit(GoogleCalendarTarget, before: CalendarEventDraft, after: CalendarEventDraft)
    case remove(GoogleCalendarTarget)
    case respond(GoogleCalendarTarget, address: String, answer: CalendarInvite.Response)

    public var calendarID: String {
        switch self {
        case .create(let id, _, _): return id
        case .edit(let target, _, _), .remove(let target), .respond(let target, _, _): return target.calendarID
        }
    }
}

extension GoogleCalendarAPI {
    /// Fixed endpoint, validated single path components. No arbitrary API paths or blind overwrites.
    static func validMutation(_ request: URLRequest) -> Bool {
        guard let url = request.url, url.fragment == nil else { return false }
        let parts = url.pathComponents
        guard (6...7).contains(parts.count), parts[3] == "calendars", parts[5] == "events",
              !parts.contains("."), !parts.contains("..") else { return false }
        if request.httpMethod == "POST" { return parts.count == 6 && request.httpBody != nil }
        guard parts.count == 7, ["PATCH","DELETE"].contains(request.httpMethod ?? ""),
              let tag = request.value(forHTTPHeaderField: "If-Match") else { return false }
        return validTag(tag)
    }

    private static func validTag(_ value: String) -> Bool {
        value.count <= 512 && value.range(of: #"^"[a-zA-Z0-9_+/=-]+"$"#, options: .regularExpression) != nil
            && value.utf8.allSatisfy { $0 > 32 && $0 < 127 }
    }

    static func segment(_ id: String) throws -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        guard !id.isEmpty, id != ".", id != "..", id.utf8.count <= 1024,
              !id.contains("/"), !id.contains("\\"), !id.contains("%"),
              id.unicodeScalars.allSatisfy({ $0.value > 32 && $0.value != 127 }),
              let encoded = id.addingPercentEncoding(withAllowedCharacters: safe) else { throw GoogleCalendarError.invalidResponse }
        return encoded
    }

    /// Never retry an ambiguous mutation. A retried create uses the same client-assigned ID.
    @discardableResult
    public func change(_ change: GoogleCalendarChange, token: String) async throws -> GoogleCalendarTarget? {
        guard !token.isEmpty, token.count < 32_768, token.unicodeScalars.allSatisfy({ $0.value > 32 && $0.value != 127 }) else {
            throw GoogleCalendarError.signInRequired
        }
        let path = "https://www.googleapis.com/calendar/v3/calendars/" + (try Self.segment(change.calendarID)) + "/events"
        var target: GoogleCalendarTarget?, body: [String: Any]?, method: String
        switch change {
        case .create(_, let draft, let id):
            method = "POST"; body = try Self.values(draft, before: nil)
            body?["id"] = id.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        case .edit(let ref, let before, let after):
            target = ref; method = "PATCH"; body = try Self.values(after, before: before)
            if body?.isEmpty == true { return nil }
            if before.guests != after.guests {
                body?["attendees"] = try await attendees(ref, before: before, after: after, token: token)
            }
        case .remove(let ref):
            target = ref; method = "DELETE"
        case .respond(let ref, let address, let answer):
            guard address.contains("@"), address.count <= 254 else { throw GoogleCalendarError.invalidResponse }
            target = ref; method = "PATCH"
            let status = answer == .accepted ? "accepted" : answer == .declined ? "declined" : "tentative"
            body = ["attendeesOmitted": true, "attendees": [["email": address, "responseStatus": status]]]
        }
        let endpoint = try target.map { path + "/" + (try Self.segment($0.eventID)) } ?? path
        guard var parts = URLComponents(string: endpoint) else { throw GoogleCalendarError.invalidResponse }
        parts.queryItems = [URLQueryItem(name: "sendUpdates", value: "all")]
        if body?["conferenceData"] != nil { parts.queryItems?.append(.init(name: "conferenceDataVersion", value: "1")) }
        guard let url = parts.url else { throw GoogleCalendarError.invalidResponse }
        var req = URLRequest(url: url); req.httpMethod = method
        if let target {
            guard Self.validTag(target.etag) else { throw GoogleCalendarError.changed }
            req.setValue(target.etag, forHTTPHeaderField: "If-Match")
        }
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        guard Self.validMutation(req) else { throw GoogleCalendarError.invalidResponse }
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        try Task.checkCancellation()
        let response: HTTPURLResponse, data: Data
        do { (data, response) = try await request(req) }
        catch GoogleCalendarError.offline { throw GoogleCalendarError.offline }
        catch { throw GoogleCalendarError.uncertain }
        guard response.url == url else { throw GoogleCalendarError.uncertain }
        switch response.statusCode {
        case 200, 201, 204:
            // Only the returned version is safe to undo. A subsequent GET could already include
            // someone else's changes. An incomplete receipt disables Undo, not the successful save.
            guard case .edit(let old, let before, let after) = change,
                  before.guests.isEmpty, after.guests.isEmpty, data.count <= 2_000_000,
                  let saved = try? JSONDecoder().decode(GoogleEventPayload.self, from: data),
                  saved.id == old.eventID, let tag = saved.etag, tag != old.etag, Self.validTag(tag),
                  saved.attendeesOmitted != true, (saved.attendees ?? []).isEmpty, saved.recurrence == nil,
                  saved.organizer?.isCurrentUser == true else { return nil }
            return .init(calendarID: old.calendarID, eventID: old.eventID, etag: tag)
        case 401: throw GoogleCalendarError.signInRequired
        case 403: throw GoogleCalendarError.permissionDenied
        case 404, 409, 410, 412: throw GoogleCalendarError.changed
        case 400, 422: throw GoogleCalendarError.rejected
        default: throw GoogleCalendarError.uncertain
        }
    }

    /// A PATCH replaces the entire attendees array. Retain each unchanged guest's response,
    /// comment, optional/resource flags and additional guest count from this exact revision.
    private func attendees(_ ref: GoogleCalendarTarget, before: CalendarEventDraft, after: CalendarEventDraft,
                           token: String) async throws -> [[String: Any]] {
        struct Revision: Decodable {
            struct Person: Codable {
                let email: String
                let responseStatus: String?
                let comment: String?
                let additionalGuests: Int?
                let optional: Bool?
                let resource: Bool?
                let displayName: String?
            }
            let etag: String
            let attendeesOmitted: Bool?
            let attendees: [Person]?
        }
        guard Self.validTag(ref.etag) else { throw GoogleCalendarError.changed }
        let path = try "calendars/" + Self.segment(ref.calendarID) + "/events/" + Self.segment(ref.eventID)
        let revision: Revision = try await get(path: path, query: [.init(name: "fields", value: "etag,attendeesOmitted,attendees")],
                                               page: nil, token: token)
        guard revision.etag == ref.etag, revision.attendeesOmitted != true else { throw GoogleCalendarError.changed }
        let people = revision.attendees ?? []
        let previous = Dictionary(grouping: people, by: { $0.email.lowercased() })
        guard previous.count == people.count, Set(previous.keys) == Set(before.guestEmails.map { $0.lowercased() }) else {
            throw GoogleCalendarError.changed
        }
        return try after.guestEmails.map { email in
            guard let person = previous[email.lowercased()]?.first else { return ["email": email] }
            let data = try JSONEncoder().encode(person)
            guard let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw GoogleCalendarError.invalidResponse }
            return result
        }
    }

    private static func values(_ draft: CalendarEventDraft, before: CalendarEventDraft?) throws -> [String: Any] {
        guard draft.problem == nil else { throw GoogleCalendarError.rejected }
        var fields: [String: Any] = [:]
        if draft.title != before?.title { fields["summary"] = draft.trimmedTitle }
        if draft.location != before?.location { fields["location"] = draft.location }
        if draft.notes != before?.notes { fields["description"] = draft.notes }
        if draft.guests != before?.guests {
            fields["attendees"] = draft.guestEmails.map { ["email": $0] }
        }
        if draft.start != before?.start || draft.end != before?.end || draft.allDay != before?.allDay || draft.timeZoneID != before?.timeZoneID {
            let times = draft.storedTimes()
            if draft.allDay {
                let format = DateFormatter()
                format.calendar = Calendar(identifier: .gregorian); format.locale = Locale(identifier: "en_US_POSIX")
                format.timeZone = .current; format.dateFormat = "yyyy-MM-dd"
                fields["start"] = ["date": format.string(from: times.start)]
                fields["end"] = ["date": format.string(from: times.end)]
            } else {
                let format = ISO8601DateFormatter()
                fields["start"] = ["dateTime": format.string(from: times.start), "timeZone": draft.timeZoneID]
                fields["end"] = ["dateTime": format.string(from: times.end), "timeZone": draft.timeZoneID]
            }
        }
        if draft.repeatEvery != .never, before == nil || draft.repeatEvery != before?.repeatEvery ||
            draft.repeatInterval != before?.repeatInterval || draft.repeatCount != before?.repeatCount {
            var rule = "RRULE:FREQ=" + draft.repeatEvery.rawValue.uppercased() + ";INTERVAL=\(draft.repeatInterval)"
            if let count = draft.repeatCount { rule += ";COUNT=\(count)" }
            fields["recurrence"] = [rule]
        }
        if let minutes = draft.reminderMinutes {
            let overrides: [[String: Any]] = minutes < 0 ? [] : [["method": "popup", "minutes": minutes]]
            fields["reminders"] = ["useDefault": false, "overrides": overrides] as [String: Any]
        }
        if draft.addMeet {
            fields["conferenceData"] = ["createRequest": ["requestId": UUID().uuidString, "conferenceSolutionKey": ["type": "hangoutsMeet"]] as [String: Any]]
        }
        return fields
    }
}
