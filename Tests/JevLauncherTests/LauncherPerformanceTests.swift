import AppKit
import Combine
import LauncherCore
import XCTest
@testable import JevLauncher

@MainActor
final class LauncherPerformanceTests: XCTestCase {
    func testPermissionsShareOneTimerOnlyWhileVisibleAndSubscribed() {
        let ticks = PassthroughSubject<Void, Never>()
        var active = 0, events = 0
        let refresh = PermissionRefresh {
            ticks.handleEvents(receiveSubscription: { _ in active += 1 }, receiveCancel: { active -= 1 })
                .eraseToAnyPublisher()
        }
        let first = refresh.updates.sink { events += 1 }
        let second = refresh.updates.sink { events += 1 }
        XCTAssertEqual(active, 0)
        refresh.setVisible(true)
        XCTAssertEqual(active, 1)
        XCTAssertEqual(events, 2)
        ticks.send(())
        XCTAssertEqual(events, 4)
        refresh.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        XCTAssertEqual(active, 0)
        ticks.send(())
        XCTAssertEqual(events, 4)
        refresh.setVisible(true)
        XCTAssertEqual(events, 6)
        first.cancel()
        XCTAssertEqual(active, 1)
        second.cancel()
        XCTAssertEqual(active, 0)
        let reopened = refresh.updates.sink { events += 1 }
        XCTAssertEqual(active, 1)
        reopened.cancel()
    }

    func testEarlyWindowActionWaitsForOriginalLookupAndRejectsStaleActions() async {
        let suite = "JevLauncherTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = LauncherModel(preferences: Preferences(defaults: defaults), catalogue: AppCatalogue(loadCache: false))
        model.preferences.jevEnabled = false
        model.preferences.fileFolders = []
        for change in ["none", "query", "reopen"] {
            model.begin()
            defer { model.end() }
            model.updateQuery("left half", typed: true)
            let started = expectation(description: "Window lookup")
            let release = DispatchSemaphore(value: 0)
            model.windowCapture = WindowManager.captureTarget(appPID: 123) { pid in
                XCTAssertFalse(Thread.isMainThread)
                started.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
                let placeholder = AXUIElementCreateApplication(getpid())
                return .init(pid: pid, application: placeholder, window: placeholder)
            }
            await fulfillment(of: [started], timeout: 3)
            var targets: [pid_t] = []
            let action = model.withCapturedWindow { targets.append($0?.pid ?? -1) }
            XCTAssertTrue(targets.isEmpty)
            if change == "query" { model.updateQuery("right half", typed: true) }
            if change == "reopen" { model.end(); model.begin(); model.updateQuery("left half", typed: true) }
            release.signal()
            await action.value
            XCTAssertEqual(targets, change == "none" ? [123] : [])
        }
    }

    func testSelectionPreviewKeepsWholeGraphemesAndTheOriginalText() {
        let unit = "👩🏽‍💻"
        let first = String(repeating: unit, count: 60)
        let text = "\n\r\n" + first + "x\n" + String(repeating: "more\n", count: 20_000)
        let selection = FrontContext.Selection(text)
        XCTAssertEqual(selection.summary, "“" + first + "…”")
        XCTAssertEqual(selection.text, text)
        XCTAssertFalse(selection.fitsWritingLimit)
        let limit = String(repeating: "é", count: AIWritingRequest.maxText)
        XCTAssertTrue(FrontContext.Selection(limit).fitsWritingLimit)
        XCTAssertFalse(FrontContext.Selection(limit + "é").fitsWritingLimit)
        XCTAssertEqual(FrontContext.Selection(first + "\nsecond").summary, "“" + first + "”")
    }
}
