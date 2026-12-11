import XCTest
@testable import LauncherCore

final class CalendarChangesTests: XCTestCase {
    private let instant = Date(timeIntervalSince1970: 1_800_000_000)

    func testMasterChangesUseOwnRevisionAndKeepComplexRules() async throws {
        let calendar = try JSONDecoder().decode(GoogleCalendarInfo.self, from: Data(#"{"id":"work","summary":"Work","accessRole":"owner"}"#.utf8))
        let api = GoogleCalendarAPI { req in
            let url = try XCTUnwrap(req.url)
            XCTAssertEqual(url.path, "/calendar/v3/calendars/work/events/master")
            let master = #"{"id":"master","iCalUID":"family","etag":"\"revision1\"","organizer":{"self":true},"summary":"Review","start":{"dateTime":"2026-11-17T10:00:00Z"},"end":{"dateTime":"2026-11-17T11:00:00Z"},"recurrence":["RRULE:FREQ=WEEKLY;INTERVAL=2;COUNT=10"]}"#
            if req.httpMethod == "PATCH" {
                XCTAssertEqual(req.value(forHTTPHeaderField: "If-Match"), "\"revision1\"")
                let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: req.httpBody!) as? [String: [String]])
                XCTAssertEqual(payload, ["recurrence": ["RRULE:FREQ=WEEKLY;INTERVAL=3;COUNT=10"]])
            }
            return (Data(master.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        do { _ = try await api.series(calendar: calendar, seriesID: "master", uid: "wrong", token: "fixture"); XCTFail() }
        catch { XCTAssertEqual(error as? GoogleCalendarError, .changed) }
        let master = try await api.series(calendar: calendar, seriesID: "master", uid: "family", token: "fixture")
        var draft = CalendarEventDraft(title: master.title, start: master.start, end: master.end)
        XCTAssertFalse(draft.readSimpleRecurrence(["RRULE:FREQ=WEEKLY;BYDAY=TU,TH"]))
        XCTAssertFalse(draft.readSimpleRecurrence(["RRULE:FREQ=WEEKLY", "EXDATE:20261027"]))
        XCTAssertTrue(draft.readSimpleRecurrence(master.recurrence ?? []))
        XCTAssertEqual(draft.repeatEvery, .weekly)
        XCTAssertEqual(draft.repeatCount, 10)
        let original = draft; draft.repeatInterval = 3
        let target = GoogleCalendarTarget(calendarID: calendar.id, eventID: master.resourceID, etag: try XCTUnwrap(master.etag))
        try await api.change(.edit(target, before: original, after: draft), token: "fixture")
    }

    func testEditReceiptIsBoundToSavedIDAndVersionAndExcludesMeetings() async throws {
        let target = GoogleCalendarTarget(calendarID: "work", eventID: "event", etag: "\"123\"")
        let before = CalendarEventDraft(title: "Review", start: instant, end: instant.addingTimeInterval(1800))
        var after = before; after.title = "Notes"
        for (json, eligible) in [
            (#"{"id":"event","etag":"\"124\"","organizer":{"self":true}}"#, true),
            (#"{"id":"event","etag":"\"123\"","organizer":{"self":true}}"#, false),
            (#"{"id":"event","etag":"\"124\"","organizer":{"self":true},"attendees":[{"email":"guest@example.org"}]}"#, false),
            (#"{"id":"different","etag":"\"124\"","organizer":{"self":true}}"#, false)
        ] {
            let api = GoogleCalendarAPI { req in
                (Data(json.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            let receipt = try await api.change(.edit(target, before: before, after: after), token: "fixture")
            XCTAssertEqual(receipt?.etag, eligible ? "\"124\"" : nil)
        }
    }

    func testCalendarQuickEntryAndAvailabilityStayInsideVisibleDates() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/London")!
        let draft = try XCTUnwrap(CalendarEventDraft.quick("Meeting with James next Tuesday at 3 for 45 minutes.", now: instant, calendar: calendar))
        XCTAssertEqual(draft.title, "Meeting with James")
        XCTAssertEqual(calendar.component(.weekday, from: draft.start), 3)
        XCTAssertEqual(calendar.component(.hour, from: draft.start), 15)
        XCTAssertEqual(draft.end.timeIntervalSince(draft.start), 2700)
        XCTAssertNil(CalendarEventDraft.quick("Planning 2026"))
        XCTAssertNil(CalendarEventDraft.quick("Planning tomorrow at 25:01"))
        let busy = [DateInterval(start: draft.start, duration: 1200),
                    DateInterval(start: draft.start.addingTimeInterval(900), duration: 1800)]
        XCTAssertNil(draft.nextAvailable(busy: busy, until: draft.end))
        XCTAssertEqual(draft.nextAvailable(busy: busy, until: draft.end.addingTimeInterval(2700)), draft.end)
    }

    func testNewCalendarMeetingHasStableIDGuestsRecurrenceAndConference() async throws {
        let id = UUID()
        var draft = CalendarEventDraft(title: "Planning", start: instant, end: instant.addingTimeInterval(1800))
        draft.guests = "sam@example.org, mia@example.org"
        draft.addMeet = true; draft.repeatEvery = .weekly; draft.repeatInterval = 2
        draft.repeatCount = 5; draft.reminderMinutes = 15
        let api = GoogleCalendarAPI { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(url.host, "www.googleapis.com")
            XCTAssertTrue(url.absoluteString.contains("work%40example.org/events?"))
            XCTAssertTrue(url.absoluteString.contains("sendUpdates=all"))
            XCTAssertTrue(url.absoluteString.contains("conferenceDataVersion=1"))
            let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
            XCTAssertEqual(payload["id"] as? String, id.uuidString.lowercased().replacingOccurrences(of: "-", with: ""))
            XCTAssertEqual(payload["recurrence"] as? [String], ["RRULE:FREQ=WEEKLY;INTERVAL=2;COUNT=5"])
            XCTAssertEqual((payload["attendees"] as? [[String: String]])?.map { $0["email"] ?? "" }, ["sam@example.org", "mia@example.org"])
            XCTAssertNotNil(payload["conferenceData"]); XCTAssertNotNil(payload["reminders"])
            return (Data(), HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil, headerFields: nil)!)
        }
        try await api.change(.create(calendarID: "work@example.org", draft: draft, id: id), token: "fixture")
    }

    func testConflictingGoogleChangeDoesNotOverwriteOtherFields() async throws {
        let target = GoogleCalendarTarget(calendarID: "work", eventID: "meeting_20261001", etag: "\"123\"")
        let before = CalendarEventDraft(title: "Review", start: instant, end: instant.addingTimeInterval(1800))
        var after = before; after.title = "Review notes"
        let api = GoogleCalendarAPI { req in
            XCTAssertEqual(req.httpMethod, "PATCH")
            XCTAssertEqual(req.value(forHTTPHeaderField: "If-Match"), "\"123\"")
            XCTAssertEqual(try JSONSerialization.jsonObject(with: req.httpBody!) as? [String: String], ["summary": "Review notes"])
            return (Data("private".utf8), HTTPURLResponse(url: req.url!, statusCode: 412, httpVersion: nil, headerFields: nil)!)
        }
        do { try await api.change(.edit(target, before: before, after: after), token: "fixture"); XCTFail() }
        catch { XCTAssertEqual(error as? GoogleCalendarError, .changed) }
    }

    func testCalendarRefusesUnboundWritesAndBadAddressesBeforeNetwork() async {
        let api = GoogleCalendarAPI { _ in XCTFail(); throw GoogleCalendarError.unavailable }
        for target in [
            GoogleCalendarTarget(calendarID: "..", eventID: "abc", etag: "\"123\""),
            GoogleCalendarTarget(calendarID: "work", eventID: "a/../../other", etag: "\"123\""),
            GoogleCalendarTarget(calendarID: "work", eventID: "abc", etag: "*")
        ] {
            do { try await api.change(.remove(target), token: "fixture"); XCTFail() }
            catch { XCTAssertTrue(error is GoogleCalendarError) }
        }
        var draft = CalendarEventDraft(title: "Review", start: instant, end: instant.addingTimeInterval(1800))
        draft.guests = "a@example.com; A@example.com"
        XCTAssertNotNil(draft.problem)
        draft.guests = "No address"
        XCTAssertNotNil(draft.problem)
    }

    func testAddingAGuestPreservesTheOtherGuestsAnswerAndOptionalFlag() async throws {
        let target = GoogleCalendarTarget(calendarID: "work", eventID: "meeting", etag: "\"123\"")
        var before = CalendarEventDraft(title: "Review", start: instant, end: instant.addingTimeInterval(1800))
        before.guests = "sam@example.org"
        var after = before; after.guests += ", alex@example.org"
        let api = GoogleCalendarAPI { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if request.httpMethod == "GET" {
                let revision = #"{"etag":"\"123\"","attendees":[{"email":"sam@example.org","optional":true,"responseStatus":"accepted"}]}"#
                return (Data(revision.utf8), response)
            }
            XCTAssertEqual(request.httpMethod, "PATCH")
            let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
            let people = try XCTUnwrap(payload["attendees"] as? [[String: Any]])
            XCTAssertEqual(people.count, 2)
            XCTAssertEqual(people.first?["responseStatus"] as? String, "accepted")
            XCTAssertEqual(people.first?["optional"] as? Bool, true)
            XCTAssertEqual(people.last?["email"] as? String, "alex@example.org")
            XCTAssertNil(people.last?["responseStatus"])
            return (Data(), response)
        }
        try await api.change(.edit(target, before: before, after: after), token: "fixture")
    }

    func testDeclineOnlyUpdatesTheCurrentGuestAndDeleteUsesSameRevision() async throws {
        let target = GoogleCalendarTarget(calendarID: "work", eventID: "meeting_20261001", etag: "\"123\"")
        let api = GoogleCalendarAPI { req in
            XCTAssertEqual(req.value(forHTTPHeaderField: "If-Match"), "\"123\"")
            if req.httpMethod == "DELETE" { XCTAssertNil(req.httpBody) }
            else {
                XCTAssertEqual(req.httpMethod, "PATCH")
                let data = try XCTUnwrap(try JSONSerialization.jsonObject(with: req.httpBody!) as? [String: Any])
                XCTAssertEqual(data["attendeesOmitted"] as? Bool, true)
                XCTAssertEqual(data["attendees"] as? [[String: String]], [["email": "me@example.org", "responseStatus": "declined"]])
            }
            return (Data(), HTTPURLResponse(url: req.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!)
        }
        try await api.change(.respond(target, address: "me@example.org", answer: .declined), token: "fixture")
        try await api.change(.remove(target), token: "fixture")
    }
}
