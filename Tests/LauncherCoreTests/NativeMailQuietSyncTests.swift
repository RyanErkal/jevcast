import XCTest
@testable import LauncherCore

/// What sync tells the app about, and bodies read ahead, against the fake IMAP server.
final class NativeMailQuietSyncTests: XCTestCase {
    private var root: URL!
    private var server: FakeIMAPServer!
    private var store: NativeMailStore!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("jevmail-quiet-" + UUID().uuidString, isDirectory: true)
        server = FakeIMAPServer()
        store = try NativeMailStore(root: root)
    }

    override func tearDownWithError() throws {
        store = nil
        try? FileManager.default.removeItem(at: root)
    }

    private let account = NativeMailAccount(id: "acct-1", provider: .yahoo, name: "Me", email: "me@yahoo.ie",
                                            imap: MailServer(host: "imap.example.com", port: 993, security: .tls),
                                            smtp: MailServer(host: "smtp.example.com", port: 465, security: .tls), savesSentCopy: true)

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 5, _ condition: () async throws -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if try await condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Timed out waiting for \(what)")
    }

    private func pass(_ sync: MailAccountSync) async {
        guard case .done = await sync.pass(.everything) else { return XCTFail("The sync pass failed") }
    }

    func testAPassThatFoundNothingNewTellsTheAppNothing() async throws {
        // Without CONDSTORE every pass reads every flag again, as with Yahoo.
        server.capabilities.removeAll { $0 == "CONDSTORE" }
        let uid = server.deliver(to: "INBOX", subject: "One", flags: ["\\Seen"])
        server.deliver(to: "INBOX", subject: "Two")
        let notices = Counter()
        let sync = MailAccountSync(account: account, store: store, credential: { .password("app-password") }, transport: server.factory,
                                   changed: { notices.add() })
        for _ in 0..<3 { await pass(sync) }
        let settled = notices.value
        XCTAssertGreaterThan(settled, 0)
        for _ in 0..<3 { await pass(sync) }
        XCTAssertEqual(notices.value, settled, "The same flags again are not a change")
        server.setFlags([], uid: uid, in: "INBOX")
        await pass(sync)
        XCTAssertGreaterThan(notices.value, settled, "A real change still shows")
        await sync.stop()
    }

    func testTheSameServerCountsAndFlagsAreNotAChange() async throws {
        let store = self.store!
        let boxes = try await store.replaceMailboxes(account: "acct-1", with: [IMAPListEntry(flags: [], delimiter: "/", rawName: "INBOX")])
        let inbox = try XCTUnwrap(boxes.first).rowID
        var message = SyncedMessage(uid: 7, date: Date(timeIntervalSince1970: 1_790_000_000))
        message.subject = "Hello"
        try await store.upsert([message], into: inbox)
        func changes(_ body: () async throws -> Void) async rethrows -> Bool {
            let before = await store.revision
            try await body()
            return await store.revision != before
        }
        let firstCounts = try await changes { try await store.setServerCounts([inbox: (5, 1)]) }
        let sameCounts = try await changes { try await store.setServerCounts([inbox: (5, 1)]) }
        let otherCounts = try await changes { try await store.setServerCounts([inbox: (5, 0)]) }
        XCTAssertTrue(firstCounts); XCTAssertFalse(sameCounts); XCTAssertTrue(otherCounts)
        let read = try await changes { try await store.updateFlags([(uid: 7, flags: ["\\Seen"])], in: inbox) }
        let readAgain = try await changes { try await store.updateFlags([(uid: 7, flags: ["\\Seen"])], in: inbox) }
        XCTAssertTrue(read); XCTAssertFalse(readAgain)
        let unread = try await store.mailbox(inbox)
        XCTAssertEqual(unread?.downloadedCount, 1)
        // A message on its way out stays hidden, and saying so again is no change.
        let found = try await store.rowID(uid: 7, in: inbox)
        let row = try XCTUnwrap(found)
        try await store.setHidden(row, true)
        let hidden = try await changes { try await store.updateFlags([(uid: 7, flags: ["\\Seen"])], in: inbox) }
        XCTAssertFalse(hidden)
    }

    // MARK: Bodies

    /// An engine that reads no body by itself, and the row of one message in its inbox.
    private func engine(maxSize: Int64 = 2_000_000) async throws -> (NativeMailEngine, Int64) {
        server.deliver(to: "INBOX", subject: "Question", body: "Are you free?")
        var offline = MailOfflinePolicy.default
        offline.recentMessageLimit = 0
        try await store.saveOfflinePolicy(offline, for: account.id)
        var policy = MailSyncPolicy()
        policy.prefetchInbox = 0; policy.prefetchMaxSize = maxSize
        let engine = NativeMailEngine(store: store, policy: policy, credential: { _ in .password("app-password") }, transport: server.factory)
        await engine.setAccounts([account])
        let store = self.store!
        // With a limit of no recent messages the inbox starts empty, so the message is added here.
        try await waitUntil("the mailbox list") { try await store.mailbox(account: self.account.id, name: "INBOX")?.uidValidity != nil }
        let inbox = try await store.mailbox(account: account.id, name: "INBOX")
        let box = try XCTUnwrap(inbox)
        var message = SyncedMessage(uid: 1, date: Date(timeIntervalSince1970: 1_790_000_000))
        message.subject = "Question"; message.size = 400
        try await store.upsert([message], into: box.rowID)
        let row = try await store.rowID(uid: 1, in: box.rowID)
        return (engine, try XCTUnwrap(row))
    }

    func testAMessageBesideTheOpenOneIsReadAheadOnlyWhenAllowed() async throws {
        let (engine, row) = try await engine()
        var offline = try await store.offlinePolicy(for: account.id)
        offline.paused = true
        try await store.saveOfflinePolicy(offline, for: account.id)
        let whilePaused = await engine.prefetchBody(row)
        XCTAssertFalse(whilePaused, "Paused downloads read nothing ahead")
        offline.paused = false; offline.downloadAttachments = false
        try await store.saveOfflinePolicy(offline, for: account.id)
        let withoutAttachments = await engine.prefetchBody(row)
        XCTAssertFalse(withoutAttachments, "An account that keeps no attachments keeps no whole message unasked")
        offline.downloadAttachments = true
        try await store.saveOfflinePolicy(offline, for: account.id)
        let allowed = await engine.prefetchBody(row)
        XCTAssertTrue(allowed)
        let stored = try await store.storedBody(row)
        XCTAssertEqual(stored.flatMap(MIMEMessage.parse)?.plainText?.trimmingCharacters(in: .whitespacesAndNewlines), "Are you free?")
        await engine.stopAll()
    }

    func testALargeMessageWaitsUntilItIsOpened() async throws {
        let (engine, row) = try await engine(maxSize: 100)
        let ahead = await engine.prefetchBody(row)
        XCTAssertFalse(ahead)
        let opened = try await engine.fetchBody(row)
        XCTAssertTrue(opened)
        await engine.stopAll()
    }

    func testMovingOnFromASmallMessageKeepsTheConnectionAndTheBody() async throws {
        let (engine, row) = try await engine()
        let store = self.store!
        // The action connection signs in and selects the inbox first.
        let inbox = try await store.mailbox(account: account.id, name: "INBOX")
        _ = try await engine.contents(of: try XCTUnwrap(inbox).rowID)
        let connections = server.connections, fetches = server.commands("UID FETCH")
        server.holdNextFetchResponse()
        let opening = Task { try await engine.fetchBody(row) }
        try await waitUntil("the download to start") { self.server.commands("UID FETCH") == fetches + 1 }
        // The next message is read ahead at the same time: it is the same download.
        let ahead = Task { await engine.prefetchBody(row) }
        opening.cancel()
        try await Task.sleep(nanoseconds: 50_000_000)
        server.releaseFetchResponses()
        _ = try? await opening.value
        let read = await ahead.value
        XCTAssertTrue(read)
        let kept = try await store.hasBody(row)
        XCTAssertTrue(kept, "The download finishes for when you come back")
        XCTAssertEqual(server.commands("UID FETCH"), fetches + 1, "One download serves both")
        XCTAssertEqual(server.connections, connections, "Moving on does not sign in again")
        await engine.stopAll()
    }
}
