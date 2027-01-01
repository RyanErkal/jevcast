import XCTest
import SQLite3
import LauncherCore
@testable import JevLauncher

/// When a message on screen counts as read, and how the list keeps that state while Mail's index catches up.
/// A fake read action stands in for Apple Mail.
final class MailReadTests: XCTestCase {
    private var root = ""

    /// Read changes the model asked Mail for, in order.
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(read: Bool, rowID: Int64)] = []
        var fails = false
        func add(_ read: Bool, _ rowID: Int64) { lock.withLock { items.append((read, rowID)) } }
        var all: [(read: Bool, rowID: Int64)] { lock.withLock { items } }
        func contains(_ read: Bool, _ rowID: Int64) -> Bool { all.contains { $0.read == read && $0.rowID == rowID } }
    }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("mail-read-" + UUID().uuidString).path
        try MailFixture.build(root: root, layout: .init(gmailInbox: 20, allMailOnly: 0, sent: 0, trash: 0, exchangeInbox: 0, projects: 0, perFolder: 0))
        try write("UPDATE messages SET read = 0")
        UserDefaults.standard.set(MailReading.MarkRead.onOpen.rawValue, forKey: MailReading.markReadKey)
    }

    override func tearDownWithError() throws {
        UserDefaults.standard.removeObject(forKey: MailReading.markReadKey)
        try FileManager.default.removeItem(atPath: root)
    }

    @MainActor func testMessageShownOnOpenStaysUnreadUntilYouActOnIt() async throws {
        let calls = Calls()
        let model = try makeModel(calls)
        model.windowIsKey = true
        model.refreshStatus()
        try await wait { model.selectedID != nil && !model.isLoading }
        let top = try XCTUnwrap(model.selectedID)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(calls.all.isEmpty, "Opening Mail selects the newest message but marks nothing read.")
        XCTAssertEqual(model.selected?.read, false)
        model.noteUserAction()
        try await wait { calls.contains(true, top) }
        XCTAssertEqual(model.selected?.read, true, "Acting on it, such as scrolling it, counts.")
    }

    /// Mail opens again on the mailbox you left, at the newest message, which stays unread until you act on it.
    @MainActor func testOpeningMailAgainStartsAtTheTopAndLeavesItUnread() async throws {
        let calls = Calls()
        let model = try makeModel(calls)
        model.refreshStatus()
        try await wait { model.selectedID != nil && !model.isLoading }
        model.place = .allMail
        try await wait { model.selectedID != nil && !model.isLoading }
        let top = try XCTUnwrap(model.messages.first?.rowID)
        let second = try XCTUnwrap(model.messages.dropFirst().first?.rowID)
        UserDefaults.standard.set(MailReading.MarkRead.threeSeconds.rawValue, forKey: MailReading.markReadKey)
        model.windowIsKey = true
        model.select(second, byUser: true)
        // Mail closes before the read time. A new page opens on the same model, as the launcher does.
        model.windowIsKey = false
        UserDefaults.standard.set(MailReading.MarkRead.onOpen.rawValue, forKey: MailReading.markReadKey)
        let page = MailPage(mail: model)
        model.refreshStatus()
        page.resume()
        try await Task.sleep(nanoseconds: 50_000_000)
        try await wait { !model.isLoading }
        XCTAssertEqual(model.place, .allMail, "Mail opens on the mailbox you left")
        XCTAssertEqual(model.selectedID, top, "Mail opens on the newest message")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(calls.all.isEmpty, "Opening Mail never marks a message read")
        model.moveSelection(1)
        model.moveSelection(-1)
        try await wait { calls.contains(true, top) }
    }

    /// The list on hand can be older than the index: the first list that loads has the last word.
    @MainActor func testOpeningMailMovesOnToMailThatArrivedWhileItWasClosed() async throws {
        let model = try makeModel(Calls())
        model.refreshStatus()
        try await wait { model.selectedID != nil && !model.isLoading }
        let top = try XCTUnwrap(model.messages.first?.rowID)
        let last = try XCTUnwrap(model.messages.last?.rowID)
        try write("UPDATE messages SET date_received = (SELECT MAX(date_received) + 60 FROM messages) WHERE ROWID = \(last)")
        model.refreshStatus()
        MailPage(mail: model).resume()
        XCTAssertEqual(model.selectedID, top, "The list on hand shows at once")
        try await wait { model.selectedID == last }
    }

    @MainActor func testAMessageChosenWhileMailOpensStays() async throws {
        let model = try makeModel(Calls())
        model.refreshStatus()
        try await wait { model.selectedID != nil && !model.isLoading }
        let second = try XCTUnwrap(model.messages.dropFirst().first?.rowID)
        let generation = model.generation
        model.refreshStatus()
        MailPage(mail: model).resume()
        model.select(second, byUser: true)
        try await wait { model.generation != generation && !model.isLoading }
        XCTAssertEqual(model.selectedID, second)
    }

    @MainActor func testSeveralRowsSelectedWhileMailOpensStay() async throws {
        let model = try makeModel(Calls())
        model.refreshStatus()
        try await wait { model.selectedID != nil && !model.isLoading }
        let rows = Set(model.conversationGroups.prefix(2).map(\.latest.summary.rowID))
        let last = try XCTUnwrap(model.messages.last?.rowID)
        try write("UPDATE messages SET date_received = (SELECT MAX(date_received) + 60 FROM messages) WHERE ROWID = \(last)")
        model.refreshStatus()
        MailPage(mail: model).resume()
        model.selectConversationRows(rows)
        try await wait { model.messages.first?.rowID == last && !model.isLoading }
        XCTAssertEqual(model.selectedConversationRowIDs, rows)
        XCTAssertTrue(rows.contains(try XCTUnwrap(model.selectedConversationRowID)), "The message on screen is one of them")
    }

    /// A list the last visit asked for can end after Mail opens again. This visit's list still moves to newer mail.
    @MainActor func testALateListFromTheLastVisitDoesNotEndOpening() async throws {
        try skipLiveMailModelOnCI()
        let gate = NSLock(), fixtureRoot = root
        let model = MailModel(aiWriting: { _ in throw CancellationError() }, aiWritingAllowed: { false },
                              statusProvider: { gate.withLock { .ready(root: fixtureRoot) } }, setRead: { _, _, _, _ in }, draftStore: nil, mailDefaults: nil)
        model.refreshStatus()
        try await wait { model.selectedID != nil && !model.isLoading }
        let last = try XCTUnwrap(model.messages.last?.rowID)
        do {
            gate.lock(); defer { gate.unlock() }
            model.reload()
            model.refreshStatus()
            MailPage(mail: model).resume()
            try await wait { !model.isLoading }
            try write("UPDATE messages SET date_received = (SELECT MAX(date_received) + 60 FROM messages) WHERE ROWID = \(last)")
        }
        try await wait { model.selectedID == last }
    }

    @MainActor func testOpeningMailOnADraftClearsSeveralSelectedRows() async throws {
        let model = try makeModel(Calls())
        model.refreshStatus()
        try await wait { model.selectedID != nil && !model.isLoading }
        let second = try XCTUnwrap(model.messages.dropFirst().first?.rowID)
        model.select(second, byUser: true)
        model.selectConversationRows(Set(model.conversationGroups.prefix(3).map(\.latest.summary.rowID)))
        let shown = model.selectedID
        model.compose(to: "ann@example.com")
        MailPage(mail: model).resume()
        XCTAssertTrue(model.selectedMessageIDs.isEmpty)
        XCTAssertEqual(model.selectedID, shown, "The draft's message stays")
    }

    /// A message asked for just before Mail closed never opens, or counts as read, the next time.
    @MainActor func testClosingMailDropsTheMessageItWasOpening() async throws {
        let model = try makeModel(Calls())
        model.refreshStatus()
        try await wait { model.selectedID != nil && !model.isLoading }
        model.pending = model.messages.last
        model.stop()
        model.refreshStatus()
        MailPage(mail: model).resume()
        let generation = model.generation
        try await wait { model.generation != generation && !model.isLoading }
        XCTAssertEqual(model.selectedID, model.messages.first?.rowID)
        XCTAssertFalse(model.selectionIsUsers)
    }

    @MainActor func testAnOpenDraftKeepsItsMessageFromALaterPage() async throws {
        try FileManager.default.removeItem(atPath: root)
        try MailFixture.build(root: root, layout: .init(gmailInbox: 260, allMailOnly: 0, sent: 0, trash: 0, exchangeInbox: 0, projects: 0, perFolder: 0))
        let model = try makeModel(Calls())
        model.refreshStatus()
        try await wait { model.selectedID != nil && !model.isLoading }
        model.loadNextPage()
        try await wait { model.messages.count > 200 && !model.isLoading }
        let old = try XCTUnwrap(model.messages.last?.rowID)
        model.select(old, byUser: true)
        model.compose(to: "ann@example.com")
        let generation = model.generation
        model.refreshStatus()
        MailPage(mail: model).resume()
        try await wait { model.generation != generation && !model.isLoading }
        XCTAssertEqual(model.selectedID, old)
    }

    /// A message opened from the launcher before the mailboxes load: its mailbox is remembered.
    @MainActor func testAMessageOpenedFirstRemembersItsMailbox() async throws {
        let suite = "mail-read-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = try makeModel(Calls(), defaults: defaults)
        model.refreshStatus()
        model.open(3)
        try await wait { model.selectedID == 3 && !model.isLoading }
        let data = try XCTUnwrap(defaults.data(forKey: MailReadingPosition.key(MailBackend.current)))
        let saved = try JSONDecoder().decode(MailReadingPosition.self, from: data)
        XCTAssertEqual(saved.place(in: model.mailboxes), model.place)
        XCTAssertNotEqual(model.place, .inbox)
    }

    @MainActor func testTheModelsOwnSelectionsStayUnread() async throws {
        let calls = Calls()
        let model = try makeModel(calls)
        model.windowIsKey = true
        model.refreshStatus()
        try await wait { model.selectedID != nil && !model.isLoading }
        XCTAssertTrue(model.refresh())
        try await wait { !model.isLoading }
        model.reload()
        try await wait { !model.isLoading && model.selectedID != nil }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(calls.all.isEmpty, "A reload keeps or picks a message without marking it read")
    }

    @MainActor func testMessageCountsAsReadOnlyOnceTheWindowIsInUse() async throws {
        let calls = Calls()
        let model = try makeModel(calls)
        model.refreshStatus()
        try await wait { model.selectedID != nil && !model.isLoading }
        let top = try XCTUnwrap(model.selectedID)
        model.select(top, byUser: true)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(calls.all.isEmpty, "A window in the background marks nothing read.")
        model.windowIsKey = true
        try await wait { calls.contains(true, top) }
    }

    @MainActor func testReadChangeSurvivesRefreshUntilIndexShowsIt() async throws {
        let calls = Calls()
        let model = try makeModel(calls)
        model.windowIsKey = true
        model.refreshStatus()
        try await wait { model.selectedID != nil && !model.isLoading }
        let top = try XCTUnwrap(model.selectedID)
        model.select(top, byUser: true)
        try await wait { calls.contains(true, top) }

        // Mail has not written the change to its index yet.
        XCTAssertTrue(model.refresh())
        try await wait { !model.isLoading }
        XCTAssertEqual(model.selected?.read, true, "A refresh before the index catches up must not mark the row unread again.")

        // The index shows the change, then another device marks the message unread.
        try write("UPDATE messages SET read = 1 WHERE ROWID = \(top)")
        XCTAssertTrue(model.refresh())
        try await wait { !model.isLoading }
        try write("UPDATE messages SET read = 0 WHERE ROWID = \(top)")
        XCTAssertTrue(model.refresh())
        try await wait { !model.isLoading }
        XCTAssertEqual(model.selected?.read, false, "Once the index confirms a change, it decides again.")
    }

    @MainActor func testMarkedUnreadStaysUnreadUntilYouMoveAway() async throws {
        let calls = Calls()
        let model = try makeModel(calls)
        model.windowIsKey = true
        model.refreshStatus()
        try await wait { model.selectedID != nil && !model.isLoading }
        let top = try XCTUnwrap(model.selectedID)
        model.select(top, byUser: true)
        try await wait { calls.contains(true, top) }

        model.toggleRead()
        try await wait { calls.contains(false, top) }
        model.windowIsKey = false
        model.windowIsKey = true
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(calls.all.filter { $0.rowID == top }.map(\.read), [true, false], "Coming back to the window keeps it unread.")
        XCTAssertEqual(model.selected?.read, false)

        model.moveSelection(1)
        model.moveSelection(-1)
        try await wait { calls.all.filter { $0.rowID == top }.map(\.read) == [true, false, true] }
    }

    @MainActor func testSearchPickStaysUnreadUntilYouActOnIt() async throws {
        let calls = Calls()
        let model = try makeModel(calls)
        model.windowIsKey = true
        model.refreshStatus()
        try await wait { model.selectedID != nil && !model.isLoading }
        let top = try XCTUnwrap(model.selectedID)
        model.search = "body5."
        try await wait { model.messages.count == 1 && !model.isLoading && model.selectedID != top }
        let match = try XCTUnwrap(model.selectedID)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertFalse(calls.contains(true, match), "The first match of a search is the model's own pick.")
        model.select(match, byUser: true)
        try await wait { calls.contains(true, match) }
    }

    /// A message you ask to open, such as from the launcher's search, opens even when a filter
    /// would hide it, and the request never waits for a later reload.
    @MainActor func testOpeningAMessageClearsAFilterThatHidesIt() async throws {
        try write("UPDATE messages SET read = 1 WHERE ROWID IN (3, 4)")
        let calls = Calls()
        let model = try makeModel(calls)
        model.windowIsKey = true
        model.refreshStatus()
        try await wait { model.selectedID != nil && !model.isLoading }
        var filter = MailFilter()
        filter.unreadOnly = true
        model.filter = filter
        try await wait { !model.isLoading && model.activeFilterRows != nil && !model.messages.contains { $0.rowID == 3 } }
        let page = MailPage(mail: model)
        page.show(3)
        try await wait { model.selectedID == 3 && !model.isLoading }
        XCTAssertTrue(model.filter.isEmpty, "The Unread filter would hide it, so it went")
        XCTAssertEqual(model.banner, "Filters cleared to show this message.")
        XCTAssertTrue(model.selectionIsUsers, "You chose it")
        XCTAssertNil(model.pending, "Nothing is left for a later reload")
    }

    @MainActor func testFailedChangeShowsIndexState() async throws {
        let calls = Calls()
        calls.fails = true
        let model = try makeModel(calls)
        model.windowIsKey = true
        model.refreshStatus()
        try await wait { model.selectedID != nil && !model.isLoading }
        model.select(try XCTUnwrap(model.selectedID), byUser: true)
        try await wait { model.banner != nil }
        try await wait { !model.isLoading }
        XCTAssertEqual(model.selected?.read, false, "A change Mail refused must not stay on screen.")
    }

    // MARK: Helpers

    @MainActor private func makeModel(_ calls: Calls, defaults: UserDefaults? = nil) throws -> MailModel {
        try skipLiveMailModelOnCI()
        let fixtureRoot = root
        return MailModel(aiWriting: { _ in throw CancellationError() }, aiWritingAllowed: { false }, statusProvider: { .ready(root: fixtureRoot) },
                         setRead: { read, message, _, _ in
                             calls.add(read, message.rowID)
                             if calls.fails { throw LauncherError("Mail did not answer.") }
                         }, draftStore: nil, mailDefaults: defaults)
    }

    private func write(_ sql: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(MailStore.indexPath(root), &db) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw SQLiteReader.Failure(text: String(cString: sqlite3_errmsg(db)))
        }
    }

    @MainActor private func wait(_ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !predicate(), Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(predicate(), "Timed out waiting for the mail model")
    }
}
