import XCTest
@testable import LauncherCore

/// A provider that limits sign-ins, such as Yahoo: one connection for everything, no IDLE, and a
/// wait that lasts through a restart.
final class NativeMailSignInLimitTests: XCTestCase {
    private var root: URL!
    private var server: FakeIMAPServer!
    private var store: NativeMailStore!
    private let account = NativeMailAccount(id: "acct-1", provider: .yahoo, name: "Me", email: "me@example.com",
                                            imap: MailServer(host: "imap.example.com", port: 993, security: .tls),
                                            smtp: MailServer(host: "smtp.example.com", port: 465, security: .tls))

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("jevmail-limit-" + UUID().uuidString, isDirectory: true)
        server = FakeIMAPServer()
        store = try NativeMailStore(root: root)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private var waitFile: URL { root.appendingPathComponent("acct-1/sign-in-wait.json") }
    private var signIns: Int { server.commands("AUTHENTICATE") + server.commands("LOGIN") }

    private func makeSync(_ policy: MailSyncPolicy = MailSyncPolicy()) -> MailAccountSync {
        MailAccountSync(account: account, store: store, policy: policy, credential: { .password("app-password") },
                        transport: server.factory, waitFile: waitFile)
    }
    private func makeEngine() -> NativeMailEngine {
        NativeMailEngine(store: store, offline: false, credential: { _ in .password("app-password") }, transport: server.factory)
    }
    private func waitUntil(_ what: String, _ condition: () async throws -> Bool) async throws {
        let end = Date().addingTimeInterval(5)
        while Date() < end {
            if try await condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Timed out waiting for \(what)")
    }

    func testOnlyYahooLimitsSignIns() {
        XCTAssertEqual(MailProvider.allCases.filter(\.limitsSignIns), [.yahoo])
    }

    func testSyncChangesAndNewMailShareOneConnectionWithoutIdle() async throws {
        server.deliver(to: "INBOX", subject: "One")
        var policy = MailSyncPolicy(); policy.periodic = 0.1; policy.inboxFullCheck = 0
        let sync = makeSync(policy)
        await sync.start()
        try await waitUntil("the first sync") { if case .ready = await sync.state { return true }; return false }
        let uid = server.deliver(to: "INBOX", subject: "Found by the periodic check")
        try await waitUntil("new mail") { await sync.mailboxes.first { $0.name == "INBOX" }?.uidNext == uid + 1 }
        // A move while the periodic checks keep running.
        let validity = try XCTUnwrap(server.mailbox("INBOX")).uidValidity
        _ = try await sync.actionClient.move(uids: IMAPSequenceSet([1]), to: "Trash", in: "INBOX", validity: validity)
        XCTAssertEqual(server.mailbox("Trash")?.messages.count, 1)
        XCTAssertEqual(server.mailbox("INBOX")?.messages.map(\.uid), [uid])
        XCTAssertEqual(server.connections, 1)
        XCTAssertEqual(signIns, 1)
        XCTAssertEqual(server.commands("IDLE"), 0)
        // After sleep or a network change: one sign-in, not three.
        let checks = server.commands("LIST")
        await sync.wake()
        try await waitUntil("the reconnect") { server.connections == 2 }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertGreaterThanOrEqual(server.commands("LIST"), checks)
        XCTAssertEqual(server.connections, 2)
        XCTAssertEqual(signIns, 2)
        await sync.stop()
    }

    func testAFolderOpenOnTheSharedConnectionCanBeRenamedAndRemoved() async throws {
        let sync = makeSync()
        guard case .done = await sync.pass(.everything) else { return XCTFail("The pass failed") }
        _ = try await sync.syncClient.select("Archive")
        try await sync.actionClient.renameMailbox("Archive", to: "Kept")
        // At once, with no SELECT between: the server still had the renamed folder open.
        try await sync.actionClient.deleteEmptyMailbox("Kept")
        XCTAssertNil(server.mailbox("Kept"))
        _ = try await sync.syncClient.select("Sent")
        try await sync.actionClient.deleteEmptyMailbox("Sent")
        XCTAssertNil(server.mailbox("Sent"))
        await sync.stop()
    }

    func testTheWaitLastsThroughARestartAndSaysWhenItEnds() async throws {
        server.signInRefusal = "[UNAVAILABLE] AUTHENTICATE Server error - Please try again later"
        let first = makeSync()
        guard case .failed = await first.pass(.everything) else { return XCTFail("The server refuses for now") }
        guard case .failed(let text, signIn: false) = await first.state else { return XCTFail("The password was not refused") }
        let next = try XCTUnwrap(first.gate.nextTry)
        XCTAssertTrue(text.hasSuffix("Please try again later. Next try at \(next.formatted(date: .omitted, time: .shortened))."), text)
        let mode = try FileManager.default.attributesOfItem(atPath: waitFile.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        await first.stop()

        // Jevcast starts again while the wait runs: nothing asks the server.
        let before = signIns
        let engine = makeEngine()
        await engine.setAccounts([account])
        try await waitUntil("the waiting state") {
            if case .failed(_, signIn: false)? = await engine.syncs["acct-1"]?.state { return true }; return false
        }
        XCTAssertEqual(signIns, before)
        let resumed = try await XCTUnwrapAsync(await engine.syncs["acct-1"])
        XCTAssertGreaterThan(resumed.gate.remaining, 280)

        // Retry Sync asks at once. A sign-in that works clears the saved wait.
        server.signInRefusal = nil
        await engine.retryAccount("acct-1")
        try await waitUntil("the recovery") { if case .ready = await resumed.state { return true }; return false }
        XCTAssertFalse(FileManager.default.fileExists(atPath: waitFile.path))
        await engine.stopAll()
    }

    func testOnlyANewPasswordEndsTheWait() async throws {
        MailSignInGate(file: waitFile).refused("busy")
        let engine = makeEngine()
        await engine.setAccounts([account])
        try await waitUntil("the waiting state") {
            if case .failed? = await engine.syncs["acct-1"]?.state { return true }; return false
        }
        // Other settings start sync again, but the wait stays.
        var edited = account
        edited.mailboxRoles = ["Archive": .archive]
        edited.signature = "Me"
        await engine.setAccounts([edited])
        try await waitUntil("the waiting state after an edit") {
            if case .failed? = await engine.syncs["acct-1"]?.state { return true }; return false
        }
        XCTAssertEqual(signIns, 0)
        XCTAssertGreaterThan(MailSignInGate(file: waitFile).remaining, 280)
        await engine.restart("acct-1")
        try await waitUntil("the sync") { if case .ready? = await engine.syncs["acct-1"]?.state { return true }; return false }
        await engine.stopAll()
    }

    func testASavedWaitKeepsGrowingButNeverPassesAnHour() throws {
        MailSignInGate(file: waitFile).refused("busy")
        let second = MailSignInGate(file: waitFile)
        second.open()
        second.refused("busy")
        XCTAssertGreaterThan(MailSignInGate(file: waitFile).remaining, 580)
        // The clock was a day ahead when the wait was saved.
        try Data(#"{"refusals":1,"until":\#(Date().addingTimeInterval(86_400).timeIntervalSinceReferenceDate),"reason":"busy"}"#.utf8).write(to: waitFile)
        let capped = MailSignInGate(file: waitFile)
        XCTAssertGreaterThan(capped.remaining, 3500)
        XCTAssertLessThanOrEqual(capped.remaining, 3600)
    }

    private func XCTUnwrapAsync<T>(_ value: T?) async throws -> T { try XCTUnwrap(value) }
}
