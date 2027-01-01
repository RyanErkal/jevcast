import AppKit
import SwiftUI
import XCTest
import LauncherCore
@testable import JevLauncher

/// What makes the message list draw again, and the real table in a hidden window of the test's own.
@MainActor
final class MailListDrawingTests: XCTestCase {
    private var windows: [NSWindow] = []

    override func tearDown() async throws {
        windows.forEach { $0.orderOut(nil); $0.contentView = nil }
        windows = []
    }

    private func demo(_ count: Int) -> MailModel {
        let model = MailModel(aiWriting: { _ in throw CancellationError() }, aiWritingAllowed: { false },
                              setRead: { _, _, _, _ in }, deleteMessage: { _, _, _ in }, draftStore: nil, mailDefaults: nil)
        let messages = (1...count).map { index in
            MailSummary(rowID: Int64(index), mailbox: 1, subject: "Subject \(index)", senderName: "Ada", senderAddress: "ada@example.com", snippet: "",
                        date: Date().addingTimeInterval(-36_000 * Double(index)), read: true, flagged: false, conversation: Int64(index))
        }
        model.installDemo(mailboxes: [MailMailbox(rowID: 1, url: "imap://demo/INBOX", unread: 1, total: 2, serverRole: .inbox)], messages: messages)
        model.serverDrafts = MailServerDraftCoordinator(model: model, save: nil, remove: nil, cleanupStore: nil)
        model.select(1, byUser: false)
        return model
    }

    private func state(_ model: MailModel) -> MailListState { MailListState(model, compact: false) }

    func testOnlyWhatTheListShowsDrawsItAgain() {
        let model = demo(40)
        let before = state(model)
        // A draft, a note, and new unread counts are not in the list.
        model.compose()
        model.draft?.body = "Typing"
        model.banner = "Checking for new mail…"
        model.mailboxes = [MailMailbox(rowID: 1, url: "imap://demo/INBOX", unread: 9, total: 40, serverRole: .inbox, serverUnread: 9)]
        XCTAssertEqual(state(model), before)
        // The selection, a row's flag, and a mailbox that changed its role are.
        model.select(2, byUser: true)
        let selected = state(model)
        XCTAssertNotEqual(selected, before)
        model.messages[5].flagged = true
        let flagged = state(model)
        XCTAssertNotEqual(flagged, selected)
        model.mailboxes = [MailMailbox(rowID: 1, url: "imap://demo/INBOX", unread: 9, total: 40, serverRole: .trash)]
        XCTAssertNotEqual(state(model), flagged)
    }

    func testARefreshThatFoundNothingChangesNothing() {
        let model = demo(40)
        model.select(3, byUser: true)
        var changes = 0
        let watch = model.objectWillChange.sink { changes += 1 }
        model.install(model.messages)
        XCTAssertEqual(changes, 0)
        watch.cancel()
    }

    func testOnlyWhatTheSidebarShowsDrawsItAgain() {
        let model = demo(40), center = NativeMailCenter(backend: .jevcast, defaults: nil)
        model.compose()
        func state() -> MailSidebarState { MailSidebarState(model, center) }
        let before = state()
        XCTAssertEqual(before.accounts.map(\.id), ["demo"])
        // A letter in a draft, a selected row, and a note are not in the sidebar.
        model.draft?.body = "Typing"
        model.select(4, byUser: true)
        model.banner = "Checking for new mail…"
        XCTAssertEqual(state(), before)
        // A sync that ends as it began, minutes later, is not either.
        center.showDemoState("demo", .ready(Date()))
        let ready = state()
        XCTAssertNotEqual(ready, before)
        center.showDemoState("demo", .ready(Date().addingTimeInterval(60)))
        XCTAssertEqual(state(), ready)
        // A failure, an unread count, and a closed account are.
        center.showDemoState("demo", .failed("No answer", signIn: false))
        let failed = state()
        XCTAssertEqual(failed.accounts.first?.mark, .attention)
        model.mailboxes = [MailMailbox(rowID: 1, url: "imap://demo/INBOX", unread: 9, total: 40, serverRole: .inbox, serverUnread: 9)]
        let counted = state()
        XCTAssertNotEqual(counted, failed)
        model.setMailboxExpanded("account:demo", false)
        XCTAssertNotEqual(state(), counted)
    }

    func testTheKeyboardScrollsToARowFarDown() throws {
        let model = demo(300)
        let host = NSHostingView(rootView: MailMessageList(model: model, scrollsToSelection: true).frame(width: 320, height: 400))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.ignoresMouseEvents = true
        window.contentView = host
        window.orderFrontRegardless()
        windows.append(window)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        func table(in view: NSView) -> NSTableView? { (view as? NSTableView) ?? view.subviews.lazy.compactMap(table).first }
        let list = try XCTUnwrap(table(in: host))
        let groups = model.conversationGroups
        XCTAssertGreaterThanOrEqual(list.numberOfRows, groups.count)
        let place = try XCTUnwrap(groups.firstIndex { $0.latest.summary.rowID == 200 })
        XCTAssertFalse(list.rows(in: list.visibleRect).contains(place))
        model.select(200, byUser: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        XCTAssertTrue(list.rows(in: list.visibleRect).contains(place), "The selected row scrolls into view")
        XCTAssertEqual(list.selectedRowIndexes, IndexSet(integer: place), "The table selects that row")
        // Mail opens again: the top, from a message far down and from a list only scrolled away.
        func showsFirstRow() -> Bool { list.rows(in: list.visibleRect).contains(0) }
        func wait(_ done: () -> Bool) {
            let limit = Date().addingTimeInterval(5)
            while !done(), Date() < limit { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        }
        XCTAssertFalse(showsFirstRow())
        MailPage(mail: model).resume()
        wait(showsFirstRow)
        XCTAssertTrue(showsFirstRow(), "Opening Mail shows the first row")
        XCTAssertEqual(model.selectedConversationRowID, groups.first?.latest.summary.rowID)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        list.scrollRowToVisible(place)
        wait { !showsFirstRow() }
        XCTAssertFalse(showsFirstRow())
        MailPage(mail: model).resume()
        wait(showsFirstRow)
        XCTAssertTrue(showsFirstRow(), "Also when the first row was selected already")
    }
}
