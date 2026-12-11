import XCTest
import LauncherCore
@testable import JevLauncher

@MainActor
final class MailReliabilityTests: XCTestCase {
    func testImageHeavyMailEvictsLeastRecentlyReadAndSkipsLargePrefetch() throws {
        var message = try XCTUnwrap(MIMEMessage.parse(Data("Subject: Image\r\n\r\nHello".utf8)))
        message.inlineImages["photo"] = .init(mimeType: "image/png", data: Data(count: 400))
        let body = MailModel.Body(message: message, html: String(repeating: "x", count: 500))
        var cache = MailBodyCache(limit: 2000)
        cache.insert(body, for: 1)
        cache.insert(body, for: 2)
        XCTAssertNotNil(cache.read(1))
        cache.insert(body, for: 3, prefetched: true)
        XCTAssertNil(cache[3])
        XCTAssertNotNil(cache[2])
        cache.insert(body, for: 3)
        XCTAssertNil(cache[2])
        XCTAssertNotNil(cache[1])
        cache.insert(.init(message: message, html: String(repeating: "x", count: 2100)), for: 4)
        XCTAssertNil(cache[4])
        XCTAssertNotNil(cache[3])
    }

    func testConversationWritingLimitsMessagesAndSendsOnlyMailContext() {
        let messages = (1...13).map { "Message number \($0)." + String(repeating: "x", count: 8_000) }
        let request = AIWritingRequest.summariseConversation(messages, followUps: true)
        XCTAssertEqual(request.sent, [.mailMessage])
        XCTAssertLessThanOrEqual(request.user.count, AIWritingRequest.maxText + 24)
        XCTAssertTrue(request.user.contains("Message number 12."))
        XCTAssertFalse(request.user.contains("Message number 13."))
    }

    private func make(_ directory: URL? = nil) -> MailModel {
        MailModel(aiWriting: { _ in throw CancellationError() }, aiWritingAllowed: { false },
                  statusProvider: { .noMail }, draftStore: directory.map { MailDraftStore(directory: $0) }, mailDefaults: nil)
    }

    func testQuitImmediatelyAfterTypingAndSwitchingKeepsBothDrafts() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let mail = make(directory)
        mail.compose()
        mail.draft?.body = "First draft"
        let first = try XCTUnwrap(mail.draft?.id)
        mail.newDraftKeepingCurrent()
        mail.draft?.body = "Second draft"
        let second = try XCTUnwrap(mail.draft?.id)
        mail.switchDraft(to: first)
        mail.draft?.body = "Last edit before quit"
        XCTAssertTrue(mail.needsQuitCheckpoint)
        let saved = await mail.prepareMailForQuit()
        XCTAssertTrue(saved)
        XCTAssertFalse(mail.needsQuitCheckpoint)
        let restored = make(directory)
        XCTAssertEqual(restored.draft?.body, "Last edit before quit")
        XCTAssertEqual(restored.latestLocalDraft(second)?.body, "Second draft")
        XCTAssertEqual(restored.savedDrafts.count, 2)
        XCTAssertTrue(restored.notSent.isEmpty)
    }

    func testFailedWriteBlocksQuitUntilSuccessfulRetry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let mail = make(directory)
        mail.compose()
        mail.draft?.body = "Never lose this"
        try Data("blocked".utf8).write(to: directory)
        let blocked = await mail.prepareMailForQuit()
        XCTAssertFalse(blocked)
        XCTAssertTrue(mail.needsQuitCheckpoint)
        XCTAssertNotNil(mail.draftWriteError)
        try FileManager.default.removeItem(at: directory)
        let recovered = await mail.prepareMailForQuit()
        XCTAssertTrue(recovered)
        XCTAssertNil(mail.draftWriteError)
        XCTAssertEqual(make(directory).draft?.body, "Never lose this")
    }

    func testLateResendConfirmationCannotReopenAnAcceptedMessage() throws {
        let mail = make()
        let draft = MailModel.Draft(to: "a@example.test", body: "send only once")
        mail.recordDelivery(draft, state: .uncertain)
        let held = try XCTUnwrap(mail.deliveries.first)
        mail.recordSubmission(draft, .serverAccepted(nil))
        mail.restoreDelivery(held, allowResend: true)
        XCTAssertNil(mail.draft)
        mail.draft = draft
        XCTAssertNotNil(mail.send())
        XCTAssertEqual(mail.deliveries.first?.state, .sent)
        XCTAssertFalse(mail.sending)
    }

    func testReadingPositionRejectsReusedRowAndWrongAccount() throws {
        let inbox = MailMailbox(rowID: 7, url: "imap://alpha/INBOX", unread: 0, total: 1)
        let other = MailMailbox(rowID: 7, url: "imap://beta/INBOX", unread: 0, total: 1)
        let date = Date()
        func row(_ key: String) -> MailSummary {
            .init(rowID: 31, mailbox: 7, subject: "Confidential", senderName: "", senderAddress: "sam@example.test",
                  snippet: "", date: date, read: true, flagged: false, conversation: 0, messageKey: key)
        }
        let position = try XCTUnwrap(MailReadingPosition(place: .mailbox(7), selected: row("a"), boxes: [7: inbox]))
        XCTAssertEqual(position.place(in: [inbox]), .mailbox(7))
        XCTAssertNil(position.place(in: [other]))
        XCTAssertTrue(position.matches(row("a"), in: [inbox], place: .mailbox(7)))
        XCTAssertFalse(position.matches(row("b"), in: [inbox], place: .mailbox(7)))
        XCTAssertFalse(position.matches(row("a"), in: [other], place: .mailbox(7)))
        let encoded = String(decoding: try JSONEncoder().encode(position), as: UTF8.self)
        XCTAssertFalse(encoded.contains("Confidential"))
        XCTAssertFalse(encoded.contains("sam@example.test"))
    }

    func testAnswerScopeSeparatesVersionsAccountsAndOccurrences() throws {
        func invite(_ version: Int, _ date: String) throws -> CalendarInvite {
            try XCTUnwrap(CalendarInvite.parse("BEGIN:VEVENT\nUID:meeting\nSEQUENCE:\(version)\nDTSTART:20260103T100000Z\nRECURRENCE-ID:\(date)T100000Z\nEND:VEVENT"))
        }
        let event = try invite(1, "20260101")
        let key = MailModel.answerKey(event, account: "a")
        XCTAssertNotEqual(key, MailModel.answerKey(event, account: "b"))
        XCTAssertNotEqual(key, MailModel.answerKey(try invite(2, "20260101"), account: "a"))
        XCTAssertNotEqual(key, MailModel.answerKey(try invite(1, "20260102"), account: "a"))
    }
}
