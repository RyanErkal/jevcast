import XCTest
@testable import LauncherCore

/// The list's pure rules: what a row's menu offers, and the one-click filters.
final class MailListRulesTests: XCTestCase {
    // MARK: Row menu

    func testAnInboxRowOffersEveryAction() {
        let context = MailRowMenuContext(roles: [.inbox], canSnooze: true)
        XCTAssertEqual(MailRowMenu.groups(context), [[.reply, .replyAll, .forward], [.archive, .readToggle, .flagToggle, .snooze, .move],
                                                    [.junkToggle, .delete, .deleteAllFromSender]])
        XCTAssertFalse(MailRowMenu.actions(MailRowMenuContext(roles: [.inbox])).contains(.snooze), "Snooze only for Jevcast accounts")
        XCTAssertFalse(MailRowMenu.actions(MailRowMenuContext(roles: [.inbox], canMove: false)).contains(.move))
    }

    func testSeveralRowsDropWhatActsOnOneMessage() {
        let context = MailRowMenuContext(roles: [.inbox], multiple: true, canSnooze: true)
        XCTAssertEqual(MailRowMenu.groups(context), [[.archive, .readToggle, .flagToggle, .move], [.delete]])
    }

    func testEachMailboxOffersOnlyWhatItSupports() {
        XCTAssertEqual(MailRowMenu.groups(.init(roles: [.drafts], native: true)), [[.editDraft], [.flagToggle, .move], [.delete]])
        XCTAssertEqual(MailRowMenu.groups(.init(roles: [.drafts])), [[.flagToggle, .move], [.delete]])
        XCTAssertEqual(MailRowMenu.groups(.init(roles: [.sent], canSnooze: true)),
                       [[.reply, .replyAll, .forward], [.archive, .readToggle, .flagToggle, .move], [.delete]])
        XCTAssertEqual(MailRowMenu.groups(.init(roles: [.trash], canSnooze: true)),
                       [[.reply, .replyAll, .forward], [.readToggle, .flagToggle, .move], [.delete]])
        XCTAssertEqual(MailRowMenu.groups(.init(roles: [.junk], canSnooze: true)),
                       [[.readToggle, .flagToggle, .move], [.junkToggle, .delete, .deleteAllFromSender]])
        XCTAssertEqual(MailRowMenu.groups(.init(roles: [.archive])),
                       [[.reply, .replyAll, .forward], [.readToggle, .flagToggle, .move], [.junkToggle, .delete, .deleteAllFromSender]])
    }

    func testSeveralRowsInTrashCannotBeDeletedTogether() {
        // In Trash a delete is permanent and goes one message at a time.
        XCTAssertFalse(MailRowMenu.actions(.init(roles: [.trash], multiple: true)).contains(.delete))
        XCTAssertFalse(MailRowMenu.actions(.init(roles: [.inbox, .trash], multiple: true)).contains(.delete))
        XCTAssertFalse(MailRowMenu.actions(.init(roles: [.inbox, .junk], multiple: true)).contains(.archive), "Every row must allow it")
    }

    func testRowsOfNoKnownMailboxOfferNothing() {
        XCTAssertEqual(MailRowMenu.groups(.init(roles: [])), [])
    }

    func testHoverAndBulkActionsFollowTheMenusRules() {
        XCTAssertEqual(MailRowMenu.hoverActions(.init(roles: [.inbox])), [.archive, .delete, .readToggle])
        XCTAssertEqual(MailRowMenu.hoverActions(.init(roles: [.drafts])), [.delete])
        XCTAssertEqual(MailRowMenu.hoverActions(.init(roles: [.trash])), [.delete, .readToggle])
        XCTAssertEqual(MailRowMenu.bulkActions(.init(roles: [.inbox])), [.archive, .delete, .readToggle, .flagToggle, .move])
        XCTAssertEqual(MailRowMenu.bulkActions(.init(roles: [.trash], canMove: false)), [.readToggle, .flagToggle])
    }

    func testMenuItemsShowTheReadersKeys() {
        XCTAssertEqual(MailRowAction.archive.key, "⌘E")
        XCTAssertEqual(MailRowAction.delete.key, "⌫")
        XCTAssertEqual(MailRowAction.snooze.key, "⌃⌘S")
        XCTAssertNil(MailRowAction.deleteAllFromSender.key)
    }

    // MARK: Filter chips

    func testChipsSetTheFormsFieldsAndKeepTheRest() {
        let form = MailFilter(from: "sam", flaggedOnly: true)
        let unread = MailFilterChip.unread.toggled(form)
        XCTAssertTrue(unread.unreadOnly)
        XCTAssertEqual(unread.from, "sam")
        XCTAssertTrue(MailFilterChip.flagged.isOn(unread))
        XCTAssertFalse(MailFilterChip.flagged.isOn(MailFilterChip.flagged.toggled(unread)))
        XCTAssertTrue(MailFilterChip.attachments.toggled(MailFilter()).attachmentsOnly)
        XCTAssertEqual(MailFilterChip.unread.toggled(unread), form, "A second click turns the chip off again")
    }

    func testTheOtherCountLeavesOutTheChips() {
        XCTAssertEqual(MailFilterChip.otherCount(MailFilter()), 0)
        XCTAssertEqual(MailFilterChip.otherCount(MailFilter(unreadOnly: true, flaggedOnly: true)), 0)
        XCTAssertEqual(MailFilterChip.otherCount(MailFilter(from: "sam", dateFrom: Date(), unreadOnly: true)), 2)
    }
}
