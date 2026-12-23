import EventKit
import LauncherCore
import XCTest
@testable import JevLauncher

/// How Calendar fills in from Google: saved events first, then each account as it answers. Every
/// response is invented, and the saved events are in a temporary folder.
@MainActor
final class CalendarLoadingTests: XCTestCase {
    private var folder: URL!
    private var suites: [(String, UserDefaults)] = []

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("jevcal-page-" + UUID().uuidString, isDirectory: true)
        CalendarPage.clearCache()
    }
    override func tearDown() async throws {
        CalendarPage.clearCache()
        for (name, defaults) in suites { defaults.removePersistentDomain(forName: name) }
        suites = []
        try? FileManager.default.removeItem(at: folder)
    }

    private func makeDefaults() -> UserDefaults {
        let name = "CalendarTests." + UUID().uuidString, defaults = UserDefaults(suiteName: name)!
        suites.append((name, defaults))
        defaults.set("Google", forKey: "calendarSource")
        defaults.set("fixture.apps.googleusercontent.com", forKey: GoogleCalendarAccount.clientKey)
        return defaults
    }

    /// What the invented Google sends, which a test can change or hold.
    private final class Reply: @unchecked Sendable {
        private let lock = NSLock()
        private var _title: String?, _status = 200, _held = false, _requests = 0
        init(_ title: String?) { _title = title }
        var title: String? { get { lock.withLock { _title } } set { lock.withLock { _title = newValue } } }
        var status: Int { get { lock.withLock { _status } } set { lock.withLock { _status = newValue } } }
        var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
        var requests: Int { lock.withLock { _requests } }
        func count() { lock.withLock { _requests += 1 } }
    }

    private func account(_ slot: String, _ reply: Reply, _ defaults: UserDefaults, identity: UUID, cache: GoogleCalendarCache?) -> GoogleCalendarAccount {
        let suffix = GoogleCalendarAccount.suffix(slot)
        defaults.set(true, forKey: "calendarGoogleConnected" + suffix)
        defaults.set(identity.uuidString, forKey: "calendarGoogleIdentity" + suffix)
        let token = MailOAuthToken(accessToken: "fixture", refreshToken: "fixture", expiresAt: .distantFuture, clientID: "fixture.apps.googleusercontent.com")
        let start = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: Date())!
        let formatter = ISO8601DateFormatter(), first = formatter.string(from: start), last = formatter.string(from: start.addingTimeInterval(3600))
        let api = GoogleCalendarAPI { request in
            reply.count()
            while reply.held { try await Task.sleep(nanoseconds: 5_000_000) }
            let list = request.url!.path.hasSuffix("calendarList")
            let event = reply.title.map { "{\"id\":\"e-\(slot)\",\"summary\":\"\($0)\",\"start\":{\"dateTime\":\"\(first)\"},\"end\":{\"dateTime\":\"\(last)\"}}" } ?? ""
            let json = list ? #"{"items":[{"id":"work","summary":"Work","selected":true}]}"# : "{\"items\":[\(event)]}"
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: nil)!)
        }
        return GoogleCalendarAccount(slot: slot, defaults: defaults, api: api, cache: cache, readToken: { token }, saveToken: { _ in }, deleteToken: {}, readSecret: { nil })
    }

    private func page(_ defaults: UserDefaults, _ all: [GoogleCalendarAccount]) -> CalendarPage {
        let preferences = Preferences(defaults: defaults); preferences.voiceEnabled = false; preferences.jevEnabled = false
        let model = LauncherModel(preferences: preferences, catalogue: AppCatalogue(loadCache: false), keys: JevKeyCache(key: nil), clipboard: ClipboardHistory(pasteboard: FakePasteboard()))
        defaults.set(all.dropFirst().map(\.slot), forKey: "calendarGoogleSlots")
        let accounts = GoogleCalendarAccounts(primary: all[0], defaults: defaults, make: { slot in all.first { $0.slot == slot }! })
        return CalendarPage(list: SourcePage(.calendar, source: nil, model: model, hasDetail: true, emptyText: ""), readsEvents: true,
                            google: all[0], defaults: defaults, accounts: accounts)
    }

    private func wait(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<400 { if condition() { return }; try await Task.sleep(nanoseconds: 10_000_000) }
        XCTFail("Timed out waiting for \(what)")
    }
    private func titles(_ page: CalendarPage) -> [String] { page.displayedEvents.map(\.title).sorted() }

    func testASlowAccountDoesNotHoldBackTheOther() async throws {
        let defaults = makeDefaults(), quick = Reply("Quick"), slow = Reply("Slow")
        slow.held = true
        let page = page(defaults, [account("", quick, defaults, identity: UUID(), cache: nil), account("second", slow, defaults, identity: UUID(), cache: nil)])
        page.opened(); defer { slow.held = false; page.closed(handingOff: false) }
        try await wait("the quick account") { self.titles(page) == ["Quick"] }
        XCTAssertTrue(page.loading, "The slow account still loads")
        slow.held = false
        try await wait("both accounts") { self.titles(page) == ["Quick", "Slow"] && !page.loading }
    }

    func testSavedEventsShowBeforeGoogleAnswersAndCannotBeEditedYet() async throws {
        let defaults = makeDefaults(), identity = UUID(), reply = Reply("Planning")
        let first = page(defaults, [account("", reply, defaults, identity: identity, cache: GoogleCalendarCache(folder: folder))])
        first.opened()
        try await wait("the first load") { !first.loading && self.titles(first) == ["Planning"] }
        first.closed(handingOff: false)
        // A new launch: nothing in memory, and Google does not answer yet.
        CalendarPage.clearCache()
        reply.title = "Planning, moved"; reply.held = true
        let next = page(defaults, [account("", reply, defaults, identity: identity, cache: GoogleCalendarCache(folder: folder))])
        next.opened(); defer { reply.held = false; next.closed(handingOff: false) }
        try await wait("the saved events") { self.titles(next) == ["Planning"] }
        XCTAssertTrue(next.loading)
        XCTAssertEqual(next.displayedEvents.first?.editable, false)
        reply.held = false
        try await wait("the current events") { self.titles(next) == ["Planning, moved"] && !next.loading }
    }

    func testARefusedSignInAsksAgainInsteadOfShowingSavedEvents() async throws {
        let defaults = makeDefaults(), identity = UUID(), reply = Reply("Planning")
        let first = page(defaults, [account("", reply, defaults, identity: identity, cache: GoogleCalendarCache(folder: folder))])
        first.opened()
        try await wait("the first load") { !first.loading && self.titles(first) == ["Planning"] }
        first.closed(handingOff: false)
        CalendarPage.clearCache()
        reply.status = 401
        let next = page(defaults, [account("", reply, defaults, identity: identity, cache: GoogleCalendarCache(folder: folder))])
        next.opened(); defer { next.closed(handingOff: false) }
        try await wait("the sign-in message") { next.errorMessage != nil }
        XCTAssertEqual(next.errorMessage, GoogleCalendarError.signInRequired.localizedDescription)
        XCTAssertTrue(next.displayedEvents.isEmpty)
        let left = await GoogleCalendarCache(folder: folder).read(slot: "")
        XCTAssertNil(left)
    }

    func testWithoutGoogleTheSavedEventsStayWithANote() async throws {
        let defaults = makeDefaults(), identity = UUID(), reply = Reply("Planning")
        let first = page(defaults, [account("", reply, defaults, identity: identity, cache: GoogleCalendarCache(folder: folder))])
        first.opened()
        try await wait("the first load") { !first.loading && self.titles(first) == ["Planning"] }
        first.closed(handingOff: false)
        CalendarPage.clearCache()
        reply.status = 503
        let next = page(defaults, [account("", reply, defaults, identity: identity, cache: GoogleCalendarCache(folder: folder))])
        next.opened(); defer { next.closed(handingOff: false) }
        try await wait("the note") { next.notice != nil }
        XCTAssertEqual(titles(next), ["Planning"]); XCTAssertNil(next.errorMessage)
    }

    func testARefreshThatFindsTheSameEventsDrawsNothing() async throws {
        let defaults = makeDefaults(), reply = Reply("Planning")
        let page = page(defaults, [account("", reply, defaults, identity: UUID(), cache: nil)])
        page.opened(); defer { page.closed(handingOff: false) }
        try await wait("the first load") { !page.loading && self.titles(page) == ["Planning"] }
        var changes = 0
        let watch = page.objectWillChange.sink { changes += 1 }
        let requests = reply.requests
        page.refresh()
        try await wait("the refresh") { reply.requests > requests }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(changes, 0)
        reply.title = "Planning, moved"
        page.refresh()
        try await wait("the change") { self.titles(page) == ["Planning, moved"] }
        XCTAssertGreaterThan(changes, 0)
        watch.cancel()
    }

    func testEventsOnScreenStayWhileTheyAreReadAgain() async throws {
        let defaults = makeDefaults(), reply = Reply("Planning"), cache = GoogleCalendarCache(folder: folder)
        let google = account("", reply, defaults, identity: UUID(), cache: cache)
        let page = page(defaults, [google])
        page.opened(); defer { reply.held = false; page.closed(handingOff: false) }
        try await wait("the first load") { !page.loading && self.titles(page) == ["Planning"] }
        // As after an edit: nothing in memory, and the saved copy is out of date.
        CalendarPage.clearCache(); google.dropSavedEvents()
        reply.title = "Planning, moved"; reply.held = true
        page.reload()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(titles(page), ["Planning"])
        let saved = await cache.read(slot: "")
        XCTAssertNil(saved, "Opening again never shows the event as it was")
        reply.held = false
        try await wait("the change") { self.titles(page) == ["Planning, moved"] }
    }

    func testOnlyWhatTheDaysShowDrawsThemAgain() async throws {
        let defaults = makeDefaults()
        let page = page(defaults, [account("", Reply("Planning"), defaults, identity: UUID(), cache: nil)])
        page.opened(); defer { page.closed(handingOff: false) }
        try await wait("the first load") { !page.loading && self.titles(page) == ["Planning"] }
        let before = CalendarGridState(page)
        page.saving = true; page.editProblem = "Add a title."
        var draft = CalendarEventDraft.new(on: Date(), minute: 600)
        page.editing = CalendarEditing(draft: draft)
        draft.title = "Lunch"; page.editing?.draft = draft
        XCTAssertEqual(CalendarGridState(page), before, "Typing in the editor leaves the events alone")
        page.editing = nil
        page.select(try XCTUnwrap(page.displayedEvents.first))
        XCTAssertNotEqual(CalendarGridState(page), before)
    }

    func testDisconnectingRemovesTheSavedEventsAndAnotherSignInNeverSeesThem() async throws {
        let defaults = makeDefaults(), identity = UUID(), cache = GoogleCalendarCache(folder: folder)
        let mine = account("", Reply("Private"), defaults, identity: identity, cache: cache)
        let range = DateInterval(start: Date().addingTimeInterval(-86_400), duration: 3 * 86_400)
        mine.saveEvents(try await mine.load(range), in: range)
        let kept = await mine.savedEvents(covering: DateInterval(start: Date(), duration: 60))
        XCTAssertEqual(kept?.events.map(\.title), ["Private"])
        let outside = await mine.savedEvents(covering: DateInterval(start: Date(), duration: 9 * 86_400))
        XCTAssertNil(outside, "Saved events never stand in for days they do not cover")
        let other = account("", Reply("Other"), makeDefaults(), identity: UUID(), cache: cache)
        let seen = await other.savedEvents(covering: DateInterval(start: Date(), duration: 60))
        XCTAssertNil(seen)
        try mine.disconnect()
        let left = await cache.read(slot: "")
        XCTAssertNil(left)
    }

    func testAChangeInMacCalendarsKeepsGoogleEvents() async throws {
        let defaults = makeDefaults(), reply = Reply("Planning")
        let page = page(defaults, [account("", reply, defaults, identity: UUID(), cache: nil)])
        page.opened()
        try await wait("the first load") { !page.loading && self.titles(page) == ["Planning"] }
        page.closed(handingOff: false)
        page.opened()
        page.closed(handingOff: false)
        let requests = reply.requests
        NotificationCenter.default.post(name: .EKEventStoreChanged, object: nil)
        page.opened(); defer { page.closed(handingOff: false) }
        XCTAssertEqual(titles(page), ["Planning"])
        XCTAssertFalse(page.loading)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(reply.requests, requests, "Events under two minutes old are not read again")
    }
}
