import XCTest
@testable import LauncherCore

/// Moves: what happens on a dead connection, what stays on this Mac, and several at once.
final class NativeMailMoveTests: XCTestCase {
    private var root: URL!
    private var server: FakeIMAPServer!
    private var store: NativeMailStore!
    private var engine: NativeMailEngine!
    private let account = NativeMailAccount(id: "acct-1", provider: .yahoo, name: "Me", email: "me@yahoo.ie",
                                            imap: MailServer(host: "imap.example.com", port: 993, security: .tls),
                                            smtp: MailServer(host: "smtp.example.com", port: 465, security: .tls), savesSentCopy: true)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("jevmail-move-" + UUID().uuidString, isDirectory: true)
        server = FakeIMAPServer()
        store = try NativeMailStore(root: root)
    }

    override func tearDown() async throws {
        await engine?.stopAll()
        engine = nil; store = nil
        try? FileManager.default.removeItem(at: root)
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 5, _ condition: () async throws -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if try await condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Timed out waiting for \(what)")
    }

    private func box(_ name: String) async throws -> NativeMailStore.Mailbox {
        let found = try await store.mailbox(account: account.id, name: name)
        return try XCTUnwrap(found)
    }

    /// `count` messages in the inbox and an engine that has read them, with their bodies.
    private func start(_ count: Int, quietLimit: Duration = .seconds(20)) async throws -> [Int64] {
        for index in 1...count { server.deliver(to: "INBOX", subject: "Message \(index)", body: "Unicorn \(index)", messageID: "<m\(index)@example.com>") }
        var policy = MailSyncPolicy()
        policy.quietLimit = quietLimit
        // As with a network: the test runs' own offline switch queues every failure.
        engine = NativeMailEngine(store: store, policy: policy, offline: false, credential: { _ in .password("app-password") }, transport: server.factory)
        await engine.setAccounts([account])
        let store = self.store!
        try await waitUntil("the inbox") { try await store.mailbox(account: self.account.id, name: "INBOX")?.downloadedCount == count }
        let inbox = try await box("INBOX")
        var rows: [Int64] = []
        for uid in 1...count {
            let row = try await store.rowID(uid: UInt32(uid), in: inbox.rowID)
            rows.append(try XCTUnwrap(row))
        }
        for row in rows { try await waitUntil("a body") { try await store.hasBody(row) } }
        return rows
    }

    private func subjects(_ name: String) -> [String] {
        server.lock.withLock { server.mailbox(name)!.messages.map { MIMEMessage.parse($0.raw)?.header("Subject") ?? "" } }
    }

    // MARK: A dead connection

    func testAMoveOnAConnectionThatDiedIsSentOnANewOne() async throws {
        let rows = try await start(2, quietLimit: .zero)
        try await engine.setFlagged(rows[1], true)
        server.dropConnections()
        try await engine.move(rows[0], to: try await box("Archive").rowID)
        XCTAssertEqual(subjects("Archive"), ["Message 1"])
        XCTAssertEqual(server.commands("UID MOVE"), 1)
        let waiting = await engine.offlineActions()
        XCTAssertTrue(waiting.isEmpty, "Nothing is left for review")
    }

    func testAMoveThatCouldNotBeSentWaitsAndIsSentOnce() async throws {
        let rows = try await start(1, quietLimit: .zero)
        try await engine.setFlagged(rows[0], true)
        server.lock.withLock { server.unreachable = true }
        server.dropConnections()
        try await engine.move(rows[0], to: try await box("Archive").rowID)
        let waiting = await engine.offlineActions()
        XCTAssertEqual(waiting.map(\.state), [.pending], "It is known not to be sent, so it needs no review")
        XCTAssertEqual(subjects("Archive"), [])
        server.lock.withLock { server.unreachable = false }
        await engine.reconcileOfflineActions()
        XCTAssertEqual(subjects("Archive"), ["Message 1"])
        XCTAssertEqual(server.commands("UID MOVE"), 1)
        let left = await engine.offlineActions()
        XCTAssertTrue(left.isEmpty)
    }

    func testAMoveWhoseAnswerWasLostIsHeldForReview() async throws {
        let rows = try await start(1)
        try await engine.setFlagged(rows[0], true)
        server.lock.withLock { server.dropsMoves = true }
        try await engine.move(rows[0], to: try await box("Archive").rowID)
        let held = await engine.offlineActions()
        XCTAssertEqual(held.map(\.state), [.review], "The server may have moved it")
        await engine.reconcileOfflineActions()
        XCTAssertEqual(server.commands("UID MOVE"), 1, "It is never sent again by itself")
    }

    func testUndoTakesBackAMoveThatStillWaits() async throws {
        let rows = try await start(1, quietLimit: .zero)
        let inbox = try await box("INBOX").rowID, archive = try await box("Archive").rowID
        try await engine.setFlagged(rows[0], true)
        server.lock.withLock { server.unreachable = true }
        server.dropConnections()
        try await engine.move(rows[0], to: archive)
        try await engine.moveBack(messageID: "<m1@example.com>", from: archive, to: inbox)
        let left = await engine.offlineActions()
        XCTAssertTrue(left.isEmpty)
        let shown = try await box("INBOX").downloadedCount
        XCTAssertEqual(shown, 1, "The message shows again")
        server.lock.withLock { server.unreachable = false }
        await engine.reconcileOfflineActions()
        XCTAssertEqual(server.commands("UID MOVE"), 0)
        XCTAssertEqual(subjects("INBOX"), ["Message 1"])
    }

    // MARK: The copy on this Mac

    func testAMovedMessageKeepsItsBodyAndSearchText() async throws {
        let rows = try await start(2)
        let archive = try await box("Archive").rowID, inbox = try await box("INBOX").rowID
        let url = try await store.bodyURL(rows[0])
        let old = try XCTUnwrap(url)
        let fetches = server.commands("UID FETCH")
        try await engine.move(rows[0], to: archive)
        let moved = try await store.rowID(uid: 1, in: archive)
        let row = try XCTUnwrap(moved)
        let raw = try await store.storedBody(row)
        XCTAssertEqual(raw.flatMap(MIMEMessage.parse)?.plainText?.trimmingCharacters(in: .whitespacesAndNewlines), "Unicorn 1")
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path), "The old file is gone")
        let found = try await store.searchIndexed(mailboxIDs: [archive, inbox], text: "unicorn 1")
        XCTAssertEqual(found, [row])
        // The archive's own sync finds the message stored, and reads no body for it.
        try await waitUntil("the archive's sync") { try await self.box("Archive").uidNext != nil }
        let kept = try await store.hasBody(row)
        XCTAssertTrue(kept)
        let unread = try await store.missingReplyIDs(in: archive, below: nil, limit: 10)
        XCTAssertTrue(unread.isEmpty, "Its reply headers came along, so it stays in its conversation")
        let bodies = server.lock.withLock { server.log.filter { $0 == "UID FETCH" }.count } - fetches
        XCTAssertLessThanOrEqual(bodies, 3, "Headers and flags only")
        // Undo brings the body back too.
        try await engine.moveBack(messageID: "<m1@example.com>", from: archive, to: inbox)
        let back = try await store.rowID(uid: 3, in: inbox)
        let backRow = try XCTUnwrap(back)
        let returned = try await store.hasBody(backRow)
        XCTAssertTrue(returned)
    }

    func testAServerWithoutCOPYUIDStillMoves() async throws {
        server.capabilities.removeAll { $0 == "UIDPLUS" }
        let rows = try await start(1)
        try await engine.move(rows[0], to: try await box("Archive").rowID)
        XCTAssertEqual(subjects("Archive"), ["Message 1"])
        let gone = try await store.location(of: rows[0])
        XCTAssertNil(gone)
        let store = self.store!
        try await waitUntil("the archived copy") { try await store.mailbox(account: self.account.id, name: "Archive")?.downloadedCount == 1 }
    }

    func testCopiedUIDsPairInTheServersOrder() {
        func reply(_ values: [String]) -> IMAPClient.Reply {
            let code = IMAPResponseCode(name: "COPYUID", values: values.map { .atom($0) })
            return .init(untagged: [.status(.init(status: .ok, code: code, text: ""))], status: .init(status: .ok, code: nil, text: ""))
        }
        XCTAssertEqual(IMAPCopiedUIDs(reply(["7", "9,3:5", "20:23"])), IMAPCopiedUIDs(validity: 7, uids: [9: 20, 3: 21, 4: 22, 5: 23]))
        XCTAssertNil(IMAPCopiedUIDs(reply(["7", "1:4", "20:22"])), "Sets of different sizes pair nothing")
        XCTAssertNil(IMAPCopiedUIDs(reply(["7", "1:4000000000", "1:4000000000"])), "A range far past any command")
        XCTAssertNil(IMAPCopiedUIDs(reply(["7", "*", "1"])))
    }

    // MARK: Several at once

    func testSeveralMessagesMoveAndComeBackInOneCommandEach() async throws {
        let rows = try await start(30)
        let inbox = try await box("INBOX").rowID, archive = try await box("Archive").rowID
        let failures = await engine.move(rows, to: archive)
        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(server.commands("UID MOVE"), 1)
        XCTAssertEqual(subjects("Archive").count, 30)
        let back = await engine.moveBack((1...29).map { .init(row: Int64($0), messageID: "<m\($0)@example.com>", from: archive, to: inbox) }
                                         + [.init(row: 99, messageID: "<unknown@example.com>", from: archive, to: inbox)])
        XCTAssertEqual(Array(back.keys), [99], "Only what is found by its exact ID moves back")
        XCTAssertEqual(server.commands("UID MOVE"), 2)
        XCTAssertEqual(subjects("INBOX").count, 29)
        XCTAssertEqual(subjects("Archive"), ["Message 30"])
    }

    func testTwoMessagesWithOneIDDoNotMoveBack() async throws {
        let rows = try await start(2)
        let inbox = try await box("INBOX").rowID, archive = try await box("Archive").rowID
        server.deliver(to: "Archive", subject: "A copy", messageID: "<m1@example.com>")
        _ = await engine.move(rows, to: archive)
        let back = await engine.moveBack([.init(row: 1, messageID: "<m1@example.com>", from: archive, to: inbox), .init(row: 2, messageID: "<m2@example.com>", from: archive, to: inbox)])
        XCTAssertEqual(Array(back.keys), [1])
        XCTAssertEqual(subjects("INBOX"), ["Message 2"])
    }

    func testCopiesWithOneMessageIDReportTheirOwnResult() async throws {
        let rows = try await start(1)
        let inbox = try await box("INBOX").rowID, archive = try await box("Archive").rowID, trash = try await box("Trash").rowID
        _ = await engine.move(rows, to: archive)
        // The copy in Trash is gone; the one in Archive comes back.
        let back = await engine.moveBack([.init(row: 1, messageID: "<m1@example.com>", from: archive, to: inbox),
                                          .init(row: 2, messageID: "<m1@example.com>", from: trash, to: inbox)])
        XCTAssertEqual(Array(back.keys), [2])
        XCTAssertEqual(subjects("INBOX"), ["Message 1"])
    }

    func testDeletingSeveralGoesToTrashAndNeverRemovesForGood() async throws {
        let rows = try await start(3)
        let failures = await engine.delete(rows)
        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(subjects("Trash").count, 3)
        let trash = try await box("Trash").rowID
        let first = try await store.rowID(uid: 1, in: trash)
        let inTrash = try XCTUnwrap(first)
        let again = await engine.delete([inTrash])
        XCTAssertEqual(Array(again.keys), [inTrash])
        XCTAssertEqual(subjects("Trash").count, 3)
        XCTAssertEqual(server.commands("UID EXPUNGE"), 0)
    }

    func testFlagsOfSeveralMessagesGoTogetherAndARefusalPutsThemBack() async throws {
        let rows = try await start(5)
        let stores = server.commands("UID STORE")
        let failures = await engine.setRead(rows, true)
        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(server.commands("UID STORE"), stores + 1)
        XCTAssertTrue(server.lock.withLock { server.mailbox("INBOX")!.messages.allSatisfy { $0.flags.contains("\\Seen") } })
        server.lock.withLock { server.mailbox("INBOX")!.uidValidity = 5_555 }
        server.dropConnections()
        let refused = await engine.setRead(rows, false)
        XCTAssertEqual(Set(refused.keys), Set(rows))
        let location = try await store.location(of: rows[0])
        XCTAssertNotEqual(location?.read, false, "A change the server refused is undone here")
    }
}
