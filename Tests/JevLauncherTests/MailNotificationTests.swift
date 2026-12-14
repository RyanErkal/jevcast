import XCTest
@testable import LauncherCore
@testable import JevLauncher

@MainActor
final class MailNotificationTests: XCTestCase {
    func testBatchWaitsForOneOffMainWriteAndHonorsPrivacyChanges() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let writes = LockedBox(0)
        let saving = expectation(description: "Batch waiting for disk")
        let release = DispatchSemaphore(value: 0)
        let ledger = MailNotificationLedger(url: url) { data, url in
            XCTAssertFalse(Thread.isMainThread)
            writes.mutate { $0 += 1 }
            if writes.value == 2 {
                saving.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
            }
            try SecureFile.write(data, to: url)
        }
        var alerts: [NotchAlert] = []
        let center = MailNotificationCenter(ledgerURL: url, load: { _ in
            XCTAssertFalse(Thread.isMainThread)
            return ledger
        }, defaults: nil, showOnNotch: { alerts.append($0) })
        center.setAccount("a", enabled: true)
        center.setPrivatePreviews(false)
        let now = Date()
        await center.observe([], initialLoad: true, accounts: ["a", "b"], now: now)
        XCTAssertEqual(writes.value, 1)
        let arrivals = (1...10).map {
            MailNotificationMessage(id: String($0), accountID: "a", sender: "Sender", subject: "Subject", receivedAt: now, isRead: false)
        }
        let delivery = Task { await center.observe(arrivals, now: now) }
        await fulfillment(of: [saving], timeout: 3)
        XCTAssertTrue(alerts.isEmpty)
        center.setPrivatePreviews(true)
        release.signal()
        await delivery.value
        XCTAssertEqual(alerts.map(\.id), arrivals.map { MailNotificationCenter.alertPrefix + $0.id })
        XCTAssertTrue(alerts.allSatisfy { $0.title == "New mail" })
        await center.observe(arrivals, now: now)
        XCTAssertEqual(alerts.count, arrivals.count)
        XCTAssertEqual(writes.value, 2)
    }

    func testFailedBatchSuppressesEveryAlertAndCanRetry() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let fail = LockedBox(false)
        let ledger = MailNotificationLedger(url: url) { data, url in
            if fail.value { throw CocoaError(.fileWriteNoPermission) }
            try SecureFile.write(data, to: url)
        }
        var shown = 0
        let center = MailNotificationCenter(ledgerURL: url, load: { _ in
            XCTAssertFalse(Thread.isMainThread)
            return ledger
        }, defaults: nil, showOnNotch: { _ in shown += 1 })
        center.setAccount("a", enabled: true)
        let now = Date()
        await center.observe([], initialLoad: true, accounts: ["a"], now: now)
        let messages = ["1", "2"].map {
            MailNotificationMessage(id: $0, accountID: "a", sender: "", subject: "", receivedAt: now, isRead: false)
        }
        fail.mutate { $0 = true }
        await center.observe(messages, now: now)
        XCTAssertEqual(center.lastSuppression, .persistenceFailure)
        XCTAssertEqual(shown, 0)
        fail.mutate { $0 = false }
        await center.observe(messages, now: now)
        XCTAssertEqual(shown, 2)
    }

    func testEmptyInboxDeliversFirstArrivalAndRespectsPerAccountUnreadFilter() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var shown: [NotchAlert] = []
        let center = MailNotificationCenter(ledgerURL: url, defaults: nil, showOnNotch: { shown.append($0) })
        center.setAccount("a", enabled: true)
        center.setAccount("b", enabled: true)
        center.setUnreadOnly("a", enabled: true)
        let now = Date()
        await center.observe([], initialLoad: true, accounts: ["a", "b"], now: now)
        await center.observe([
            .init(id: "1", accountID: "a", sender: "one", subject: "First", receivedAt: now, isRead: false),
            .init(id: "2", accountID: "a", sender: "two", subject: "Read", receivedAt: now, isRead: true),
            .init(id: "3", accountID: "b", sender: "three", subject: "Read", receivedAt: now, isRead: true)
        ], now: now)
        XCTAssertEqual(shown.map(\.id), ["mail-notification:1", "mail-notification:3"])
        XCTAssertEqual(center.lastSuppression, .alreadyRead)
    }

    func testCenterUsesNotchClosureAndOpenBridge() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("center-" + UUID().uuidString)
        let defaults = UserDefaults(suiteName: "MailNotificationTests." + UUID().uuidString)!
        var shown: [NotchAlert] = []
        var opened: [String] = []
        let center = MailNotificationCenter(ledgerURL: url, defaults: defaults, showOnNotch: { shown.append($0) }, openMessage: { opened.append($0) })
        center.setAccount("acc", enabled: true)
        let baseline = Date(timeIntervalSince1970: 1_800_000_000)
        let old = MailNotificationMessage(id: "old", accountID: "acc", sender: "old@example.com", subject: "Old", receivedAt: baseline, isRead: false)
        await center.observe([old], initialLoad: true, now: baseline)
        let newMessage = MailNotificationMessage(id: "new", accountID: "acc", sender: "sender@example.com", subject: "Hello", receivedAt: baseline.addingTimeInterval(1), isRead: false)
        await center.observe([newMessage], now: baseline.addingTimeInterval(1))
        let alert = try! XCTUnwrap(shown.first)
        XCTAssertTrue(alert.id.hasPrefix(MailNotificationCenter.alertPrefix))
        XCTAssertTrue(center.handle(alert: alert, action: MailNotificationCenter.openActionPrefix + "new"))
        XCTAssertEqual(opened, ["new"])
        XCTAssertFalse(center.handle(alert: alert, action: "open"), "A generic action cannot target a mail notice")
        try? FileManager.default.removeItem(at: url)
    }

    func testDefaultSettingsDoNotShowNotice() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("center-off-" + UUID().uuidString)
        let defaults = UserDefaults(suiteName: "MailNotificationTests." + UUID().uuidString)!
        var shown = 0
        let center = MailNotificationCenter(ledgerURL: url, defaults: defaults, showOnNotch: { _ in shown += 1 })
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        await center.observe([MailNotificationMessage(id: "new", accountID: "acc", sender: "a@b.example", subject: "Hi", receivedAt: now, isRead: false)], now: now)
        XCTAssertEqual(shown, 0)
        XCTAssertEqual(center.lastSuppression, .disabledAccount)
        try? FileManager.default.removeItem(at: url)
    }

    func testCorruptLedgerNeverEmitsNotchAlert() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("center-corrupt-" + UUID().uuidString)
        try! Data("broken".utf8).write(to: url)
        let defaults = UserDefaults(suiteName: "MailNotificationTests." + UUID().uuidString)!
        var shown = 0
        let center = MailNotificationCenter(ledgerURL: url, defaults: defaults, showOnNotch: { _ in shown += 1 })
        center.setAccount("acc", enabled: true)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        await center.observe([MailNotificationMessage(id: "new", accountID: "acc", sender: "a@b.example", subject: "Hi", receivedAt: now, isRead: false)], now: now)
        XCTAssertEqual(shown, 0)
        XCTAssertEqual(center.lastSuppression, .persistenceFailure)
        try? FileManager.default.removeItem(at: url)
    }

    func testCorruptNotificationSettingsStayDisabledAndRefuseOverwrite() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("center-settings-" + UUID().uuidString)
        let defaults = UserDefaults(suiteName: "MailNotificationTests." + UUID().uuidString)!
        let original = Data("broken".utf8)
        defaults.set(original, forKey: "mailNotificationSettings")
        let center = MailNotificationCenter(ledgerURL: url, defaults: defaults, showOnNotch: { _ in })
        XCTAssertNotNil(center.settingsError)
        center.setAccount("acc", enabled: true)
        XCTAssertEqual(defaults.data(forKey: "mailNotificationSettings"), original)
        try? FileManager.default.removeItem(at: url)
    }
}
