import EventKit
import LauncherCore
import SwiftUI
import XCTest
@testable import JevLauncher

/// Launcher calendar search and scheduled briefs with a connected Google account. Events are invented
/// and saved in a temporary folder. Reading them must never ask Google.
@MainActor
final class CalendarGoogleReadingTests: XCTestCase {
    private var folder: URL!
    private var suite = ""
    private var defaults: UserDefaults!
    private let requests = LockedBox(0)
    private let calendar = Calendar.current
    private var today: Date { calendar.startOfDay(for: Date()) }
    private var tomorrowNine: Date { calendar.date(bySettingHour: 9, minute: 0, second: 0, of: day(1))! }
    private func day(_ offset: Int) -> Date { calendar.date(byAdding: .day, value: offset, to: today)! }

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("jevcal-reading-" + UUID().uuidString, isDirectory: true)
        suite = "CalendarTests." + UUID().uuidString
        defaults = UserDefaults(suiteName: suite)!
        defaults.set("fixture.apps.googleusercontent.com", forKey: GoogleCalendarAccount.clientKey)
    }
    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    /// One connected account with "Dentist" tomorrow at 09:00. `savedDays` is how far its saved events go; nil saves none.
    private func accounts(savedDays: Int? = 40) async throws -> GoogleCalendarAccounts {
        defaults.set(true, forKey: "calendarGoogleConnected")
        defaults.set(UUID().uuidString, forKey: "calendarGoogleIdentity")
        let formatter = ISO8601DateFormatter()
        let first = formatter.string(from: tomorrowNine), last = formatter.string(from: tomorrowNine.addingTimeInterval(3600))
        let token = MailOAuthToken(accessToken: "fixture", refreshToken: "fixture", expiresAt: .distantFuture, clientID: "fixture.apps.googleusercontent.com")
        let requests = requests
        let api = GoogleCalendarAPI { request in
            requests.mutate { $0 += 1 }
            let list = request.url!.path.hasSuffix("calendarList")
            let json = list ? #"{"items":[{"id":"work","summary":"Work","selected":true}]}"#
                : "{\"items\":[{\"id\":\"e\",\"iCalUID\":\"uid-1\",\"summary\":\"Dentist\",\"location\":\"Main Street\",\"start\":{\"dateTime\":\"\(first)\"},\"end\":{\"dateTime\":\"\(last)\"}}]}"
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let account = GoogleCalendarAccount(defaults: defaults, api: api, cache: GoogleCalendarCache(folder: folder), readToken: { token },
                                            saveToken: { _ in }, deleteToken: {}, readSecret: { nil })
        if let savedDays {
            let range = DateInterval(start: day(-1), end: day(savedDays))
            account.saveEvents(try await account.load(range), in: range)
        }
        requests.mutate { $0 = 0 }
        return GoogleCalendarAccounts(primary: account, defaults: nil, make: { _ in account })
    }

    private func macEvent(uid: String?) -> CalendarPage.Event {
        CalendarPage.Event(id: "mac", title: "Dentist", start: tomorrowNine, end: tomorrowNine.addingTimeInterval(3600), allDay: false, color: .blue,
                           localID: "mac", uid: uid)
    }

    // MARK: Launcher search

    func testGoogleAloneListsSavedEventsWithoutMacAccessOrARequest() async throws {
        let source = CalendarSource(google: try await accounts(), access: { .denied })
        for filter in ["tomorrow", "week", "dentist"] {
            let rows = try await source.load(filter)
            XCTAssertEqual(rows.map(\.title), ["Dentist"], filter)
            XCTAssertTrue(rows[0].detail.contains("Work"))
            guard case .thing(let thing) = rows[0].action else { return XCTFail("Expected a thing") }
            XCTAssertEqual(thing.verbs.map(\.title), ["Open in Google Calendar", "Copy Details"])
        }
        let other = try await source.load("zzqx")
        XCTAssertTrue(other.isEmpty)
        XCTAssertEqual(requests.value, 0)
    }

    func testASearchPastTheSavedDaysStillFindsWhatIsSaved() async throws {
        let source = CalendarSource(google: try await accounts(savedDays: 5), access: { .denied })
        let rows = try await source.load("dentist")
        XCTAssertEqual(rows.map(\.title), ["Dentist"])
    }

    func testMissingAccessAndMissingSavedEventsSayDifferentThings() async throws {
        do { _ = try await CalendarSource(access: { .denied }).load(""); XCTFail("Expected a problem") }
        catch { XCTAssertEqual((error as? SourceProblem)?.access, .calendars) }
        let google = try await accounts(savedDays: nil)
        do { _ = try await CalendarSource(google: google, access: { .denied }).load(""); XCTFail("Expected a problem") }
        catch {
            let problem = try XCTUnwrap(error as? SourceProblem)
            XCTAssertNil(problem.access, "Google alone does not ask for this Mac's calendars")
            XCTAssertTrue(problem.text.contains("Open Calendar"))
        }
        XCTAssertEqual(requests.value, 0)
    }

    func testMissingSavedEventsKeepOpenCalendarAvailableForAnUnfilteredSearch() async throws {
        let preferences = Preferences(defaults: defaults)
        preferences.voiceEnabled = false; preferences.jevEnabled = false; preferences.fileFolders = []
        let model = LauncherModel(preferences: preferences, catalogue: AppCatalogue(loadCache: false),
                                  keys: JevKeyCache(key: nil), clipboard: ClipboardHistory(pasteboard: FakePasteboard()))
        model.sources[.calendar] = CalendarSource(google: try await accounts(savedDays: nil), access: { .denied })
        model.makePage = { _ in nil }
        var opened: String?
        model.openView = { opened = $0 }
        model.begin(); defer { model.end() }
        model.updateQuery("calendar", typed: true)
        try await until { model.sourceProblem != nil }
        XCTAssertTrue(model.notice?.text.contains("Open Calendar") == true)
        guard model.selected?.id == "view:calendar" else { return XCTFail("Open Calendar should be selected") }
        model.execute()
        try await until { opened == "calendar" }
        model.updateQuery("calendar dentist", typed: true)
        try await until { model.sourceProblem != nil }
        XCTAssertTrue(model.sourceRows.isEmpty)
        XCTAssertEqual(requests.value, 0)
    }

    func testATurnedOffCalendarAndASignedOutAccountAreNotRead() async throws {
        let google = try await accounts(), account = google.all[0]
        let range = DateInterval(start: today, end: day(2))
        let before = await CalendarPage.savedGoogleEvents([account], in: range, covering: range)
        XCTAssertEqual(before.events.map(\.title), ["Dentist"])
        account.setEnabled("work", enabled: false)
        let off = await CalendarPage.savedGoogleEvents([account], in: range, covering: range)
        XCTAssertTrue(off.events.isEmpty)
        account.setEnabled("work", enabled: true)
        try account.disconnect()
        let gone = await CalendarPage.savedGoogleEvents([account], in: range, covering: range)
        XCTAssertTrue(gone.events.isEmpty)
    }

    func testAnEventInBothKeepsTheMacCopy() {
        var google = CalendarPage.Event(id: "google", title: "Dentist", start: tomorrowNine, end: tomorrowNine.addingTimeInterval(3600), allDay: false, color: .red)
        google.uid = "uid-1"; google.editable = true
        google.googleTarget = GoogleCalendarTarget(calendarID: "work", eventID: "e", etag: "\"1\"")
        XCTAssertTrue(CalendarPage.addedByGoogle([google], to: [macEvent(uid: "uid-1")]).isEmpty)
        XCTAssertTrue(CalendarPage.addedByGoogle([google, google], to: [macEvent(uid: "uid-1")]).isEmpty)
        XCTAssertEqual(CalendarPage.addedByGoogle([google, google], to: []).count, 1)
        XCTAssertEqual(CalendarPage.addedByGoogle([google], to: [macEvent(uid: "other")]).map(\.id), ["google"], "The same title is not the same event")
    }

    // MARK: Scheduled briefs

    private func request(_ allowed: Set<AIWritingContext>, google: GoogleCalendarAccounts, mac: [CalendarPage.Event]?) async throws -> (AIWritingRequest, Bool) {
        let sent = LockedBox<[AIWritingRequest]>([])
        let center = ScheduledBriefCenter(defaults: defaults, folder: folder.appendingPathComponent("briefs"), send: { request in
            sent.mutate { $0.append(request) }
            return AIWritingReply(text: "Done.", inputTokens: 1, outputTokens: 1, cost: nil)
        }, allowed: { allowed }, google: google, macEvents: { _ in mac })
        let brief = ScheduledBrief(name: "Morning", prompt: "brief me on my meetings", schedule: .everyHours(24), contexts: [.calendar])
        let earlier = center.runs.count
        center.run(brief)
        try await until { center.runs.count > earlier }
        return (try XCTUnwrap(sent.value.first), center.leavesOutGoogle(brief))
    }

    func testABriefAllowedToReadTheCalendarLeavesGoogleOutUntilItsOwnSwitchIsOn() async throws {
        let google = try await accounts()
        let (before, left) = try await request([.typedText, .calendar], google: google, mac: [])
        XCTAssertFalse(before.user.contains("Dentist"))
        XCTAssertFalse(before.user.contains("Google"))
        XCTAssertEqual(before.sent, [.typedText, .calendar])
        XCTAssertTrue(left)
        let (after, leftAfter) = try await request([.typedText, .calendar, .googleCalendar], google: google, mac: [])
        XCTAssertTrue(after.user.contains("Dentist (Main Street)"))
        XCTAssertEqual(after.sent, [.typedText, .calendar, .googleCalendar])
        XCTAssertFalse(leftAfter)
        XCTAssertEqual(requests.value, 0)
    }

    func testABriefWorksWithGoogleAloneAndListsASharedEventOnce() async throws {
        let google = try await accounts(), all: Set<AIWritingContext> = [.typedText, .calendar, .googleCalendar]
        let (alone, _) = try await request(all, google: google, mac: nil)
        XCTAssertTrue(alone.user.contains("Dentist"))
        XCTAssertFalse(alone.user.contains("Calendar access is off"))
        let (shared, _) = try await request(all, google: google, mac: [macEvent(uid: "uid-1")])
        XCTAssertEqual(shared.user.components(separatedBy: "Dentist").count, 2)
        XCTAssertEqual(shared.sent, [.typedText, .calendar], "Nothing came from Google alone")
    }

    func testABriefSaysWhenGoogleEventsAreMissing() async throws {
        let google = try await accounts(savedDays: nil)
        let (missing, _) = try await request([.typedText, .calendar, .googleCalendar], google: google, mac: [])
        XCTAssertTrue(missing.user.contains("Some Google events could not be read"))
        XCTAssertFalse(missing.user.contains("No events today or tomorrow"))
        XCTAssertEqual(requests.value, 0)
    }

    func testTheCalendarSwitchDoesNotAllowGoogleAndASendWithoutItIsRefused() async throws {
        let preferences = Preferences(defaults: defaults); preferences.voiceEnabled = false; preferences.jevEnabled = false
        preferences.aiWritingEnabled = true; preferences.aiWritingSendsCalendar = true
        let model = LauncherModel(preferences: preferences, catalogue: AppCatalogue(loadCache: false), keys: JevKeyCache(key: nil),
                                  clipboard: ClipboardHistory(pasteboard: FakePasteboard()))
        XCTAssertFalse(model.allowedAIWritingContext.contains(.googleCalendar))
        let brief = ScheduledBrief(name: "Morning", prompt: "brief me", schedule: .everyHours(24), contexts: [.calendar])
        do { _ = try await model.sendAIWriting(.task(brief, sections: [], sent: [.calendar, .googleCalendar])); XCTFail("Expected a refusal") }
        catch { XCTAssertTrue(error.localizedDescription.contains("google calendar")) }
        preferences.aiWritingSendsGoogleCalendar = true
        XCTAssertTrue(model.allowedAIWritingContext.contains(.googleCalendar))
        XCTAssertTrue(Preferences(defaults: defaults).aiWritingSendsGoogleCalendar)
        preferences.aiWritingSendsCalendar = false
        XCTAssertFalse(model.allowedAIWritingContext.contains(.googleCalendar))
    }
}
