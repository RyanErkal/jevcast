import AppKit
import SwiftUI
import XCTest
@testable import JevLauncher

final class LauncherPagesTests: XCTestCase {
    @MainActor func testViewKeepsTypedSearchAndRestoresItOnBack() {
        let suite = "JevLauncherTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        preferences.voiceEnabled = false; preferences.jevEnabled = false; preferences.fileFolders = []
        let model = LauncherModel(preferences: preferences, catalogue: AppCatalogue(loadCache: false),
                                  keys: JevKeyCache(key: nil), clipboard: ClipboardHistory(pasteboard: FakePasteboard()))
        model.makePage = { [unowned model] id in LauncherPages.make(id, model: model, links: .init(), snapshot: true) }
        model.begin(); defer { model.end() }
        model.updateQuery("clip", typed: true)
        XCTAssertEqual(model.results.first?.id, "view:clipboard")

        model.showView(.clipboard)
        XCTAssertEqual(model.mode, .view(.clipboard))
        XCTAssertEqual(model.query, "")
        model.filterView("abc")
        XCTAssertEqual(model.query, "abc")

        model.closeView()
        XCTAssertEqual(model.mode, .search)
        XCTAssertEqual(model.query, "clip")
    }

    @MainActor func testMailStaysInThePanelWithoutAWindow() {
        let suite = "JevLauncherTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        preferences.voiceEnabled = false; preferences.jevEnabled = false; preferences.fileFolders = []
        let model = LauncherModel(preferences: preferences, catalogue: AppCatalogue(loadCache: false),
                                  keys: JevKeyCache(key: nil), clipboard: ClipboardHistory(pasteboard: FakePasteboard()))
        model.makePage = { [unowned model] id in LauncherPages.make(id, model: model, links: .init(), snapshot: true) }
        model.begin(); defer { model.end() }
        model.showView(.mail, fromHyper: true)
        let page = model.page as? MailPage
        XCTAssertNotNil(page)
        XCTAssertEqual(page?.canPopOut, false, "No Open Window hint and no ⌘O for Mail")
        let commandO = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
                                        characters: "o", charactersIgnoringModifiers: "o", isARepeat: false, keyCode: 31)!
        XCTAssertTrue(model.handleViewKey(commandO))
        XCTAssertEqual(model.mode, .view(.mail), "⌘O leaves Mail in the panel")
    }

    func testMailColumnsFitEveryPanelWidth() {
        for width: CGFloat in [860, 980, 1320] {
            for split in MailReading.Split.allCases {
                let sidebar = MailPanelLayout.sidebarWidth(width)
                let list = MailPanelLayout.listWidth(width, sidebar: sidebar, split: split)
                XCTAssertGreaterThanOrEqual(sidebar, 190)
                XCTAssertGreaterThanOrEqual(list, 240)
                XCTAssertGreaterThanOrEqual(width - sidebar - list - 2, 420, "The reader keeps room at \(width) (\(split))")
            }
        }
    }

    @MainActor private func makeModel(_ page: SpyPage) -> (LauncherModel, () -> Void) {
        let suite = "JevLauncherTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let preferences = Preferences(defaults: defaults)
        preferences.voiceEnabled = false; preferences.jevEnabled = false; preferences.fileFolders = []
        let model = LauncherModel(preferences: preferences, catalogue: AppCatalogue(loadCache: false),
                                  keys: JevKeyCache(key: nil), clipboard: ClipboardHistory(pasteboard: FakePasteboard()))
        model.makePage = { _ in page }
        model.begin()
        return (model, { model.end(); defaults.removePersistentDomain(forName: suite) })
    }

    private func key(_ code: UInt16, repeating: Bool = false) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                         characters: "", charactersIgnoringModifiers: "", isARepeat: repeating, keyCode: code)!
    }

    @MainActor func testWorkspaceOpensWithoutSearchAndSearchDeleteNeverReachesMail() throws {
        var search: NSTextField?
        let page = SpyPage()
        let workspace = PageWindow(make: { field in search = field; return page }, settings: {}, switchPage: {})
        let window = workspace.prepareForDisplay()
        let field = try XCTUnwrap(search)
        XCTAssertFalse(window.isVisible)
        XCTAssertTrue(window.firstResponder === window.contentView)
        XCTAssertNil(field.currentEditor())
        let find = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3))
        XCTAssertTrue(workspace.handle(find))
        XCTAssertNotNil(field.currentEditor())
        func press(_ code: UInt16) throws -> Bool {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
            return workspace.handle(event)
        }
        XCTAssertFalse(try press(51))
        XCTAssertTrue(page.keys.isEmpty)
        XCTAssertTrue(try press(53))
        XCTAssertNil(field.currentEditor())
        XCTAssertTrue(try press(51))
        XCTAssertEqual(page.keys, [.delete])
    }

    @MainActor func testDismissingWorkspaceEndsOneSessionAndReopensWithoutActions() {
        let page = SpyPage()
        let workspace = PageWindow(make: { _ in page }, settings: {}, switchPage: {})
        let panel = workspace.prepareForDisplay()
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(panel.canBecomeKey)
        workspace.toggleActions()
        workspace.dismiss()
        workspace.dismiss()
        XCTAssertFalse(workspace.opened)
        XCTAssertFalse(workspace.palette.visible)
        XCTAssertEqual(page.closes, 1)
        XCTAssertTrue(workspace.prepareForDisplay() === panel)
        XCTAssertEqual(page.opens, 2)
        XCTAssertTrue(panel.firstResponder === panel.contentView)
        workspace.dismiss()
    }

    @MainActor func testActionSearchKeepsDeleteAndReturnOutOfMail() throws {
        let page = SpyPage()
        var switches = 0
        let workspace = PageWindow(make: { _ in page }, settings: {}, switchPage: { switches += 1 })
        let window = workspace.prepareForDisplay()
        func press(_ code: UInt16, command: String = "") throws -> Bool {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: command.isEmpty ? [] : .command,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: command,
                charactersIgnoringModifiers: command, isARepeat: false, keyCode: code))
            return workspace.handle(event)
        }
        XCTAssertTrue(try press(40, command: "k"))
        XCTAssertTrue(workspace.palette.visible)
        XCTAssertFalse(try press(51))
        XCTAssertTrue(try press(125))
        workspace.palette.query = "missing"
        XCTAssertTrue(try press(36))
        XCTAssertTrue(workspace.palette.visible)
        workspace.palette.query = "cal sho"
        XCTAssertTrue(try press(36))
        XCTAssertEqual(switches, 1)
        XCTAssertFalse(workspace.palette.visible)
        XCTAssertTrue(try press(40, command: "k"))
        XCTAssertTrue(try press(53))
        XCTAssertFalse(workspace.palette.visible)
        XCTAssertTrue(page.keys.isEmpty)
    }

    @MainActor func testHeldReturnDoesNotOpenARowAgain() {
        let page = SpyPage()
        let (model, done) = makeModel(page); defer { done() }
        model.showView(.mail)
        XCTAssertTrue(model.handleViewKey(key(36)))
        XCTAssertEqual(page.keys, [.open(shift: false)])
        XCTAssertTrue(model.handleViewKey(key(36, repeating: true)))
        XCTAssertEqual(page.keys, [.open(shift: false)])
    }

    @MainActor func testHeldDeleteNeverDeletesButOnePressDoes() {
        let page = SpyPage()
        let (model, done) = makeModel(page); defer { done() }
        model.showView(.mail)
        XCTAssertTrue(model.handleViewKey(key(51, repeating: true)))
        XCTAssertEqual(page.keys, [])
        XCTAssertTrue(model.handleViewKey(key(51)))
        XCTAssertEqual(page.keys, [.delete])
        model.filterView("abc")
        XCTAssertFalse(model.handleViewKey(key(51)), "⌫ edits a filter with text.")
        XCTAssertEqual(page.keys, [.delete])
    }

    /// Only ⌫ (with an empty filter) and ⌘⌫ delete. A chord with ⇧, ⌥, or ⌃ never does.
    @MainActor func testOnlyDeleteAndCommandDeleteReachTheView() {
        let page = SpyPage()
        let (model, done) = makeModel(page); defer { done() }
        model.showView(.mail)
        func chord(_ flags: NSEvent.ModifierFlags) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                             characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: 51)!
        }
        let refused: [NSEvent.ModifierFlags] = [.shift, .option, .control, [.command, .shift], [.command, .option], [.command, .control]]
        for flags in refused {
            XCTAssertFalse(model.handleViewKey(chord(flags)), "\(flags.rawValue) is not Delete")
        }
        XCTAssertEqual(page.keys, [])
        XCTAssertTrue(model.handleViewKey(chord(.command)))
        XCTAssertEqual(page.keys, [.delete], "⌘⌫ deletes")
        model.filterView("abc")
        XCTAssertTrue(model.handleViewKey(chord(.command)), "⌘⌫ deletes also while the filter has text")
        XCTAssertEqual(page.keys, [.delete, .delete])
    }

    @MainActor func testClosingAllViewsReturnsToSearchWithoutReopening() {
        let page = SpyPage()
        let (model, done) = makeModel(page); defer { done() }
        model.updateQuery("hello", typed: true)
        model.showView(.mail)
        XCTAssertFalse(model.acceptsSpeech, "Opening a view stops voice.")
        XCTAssertTrue(model.handleViewKey(key(53)), "Escape at the list goes back.")
        XCTAssertEqual(model.mode, .search)
        XCTAssertEqual(model.query, "hello")
        model.showView(.mail)
        model.closeAllViews()
        XCTAssertEqual(model.mode, .search)
        XCTAssertEqual(model.query, "hello")
        XCTAssertEqual(page.opens, 2)
    }

    @MainActor func testHyperOpenedViewClosesTheLauncherOnEscapeAfterInnerLevels() {
        let page = SpyPage()
        let (model, done) = makeModel(page); defer { done() }
        var closes = 0
        model.onClose = { _ in closes += 1 }
        model.updateQuery("hello", typed: true)
        model.showView(.mail, fromHyper: true)
        XCTAssertTrue(model.escapeClosesLauncher)
        page.innerLevels = 1
        XCTAssertTrue(model.handleViewKey(key(53)), "Escape closes the open message first.")
        XCTAssertEqual(model.mode, .view(.mail))
        XCTAssertEqual(closes, 0)
        XCTAssertTrue(model.handleViewKey(key(53)))
        XCTAssertEqual(closes, 1, "The next Escape closes the launcher.")
        XCTAssertEqual(model.mode, .search)
        XCTAssertFalse(model.escapeClosesLauncher)
    }

    @MainActor func testTypedViewGoesBackToSearchOnEscape() {
        let page = SpyPage()
        let (model, done) = makeModel(page); defer { done() }
        var closes = 0
        model.onClose = { _ in closes += 1 }
        model.showView(.mail, fromHyper: true)
        model.closeView()
        XCTAssertFalse(model.escapeClosesLauncher, "Closing the view clears the Hyper flag.")
        model.updateQuery("hello", typed: true)
        model.showView(.mail)
        XCTAssertFalse(model.escapeClosesLauncher)
        XCTAssertTrue(model.handleViewKey(key(53)))
        XCTAssertEqual(closes, 0)
        XCTAssertEqual(model.mode, .search)
        XCTAssertEqual(model.query, "hello")
    }

    @MainActor func testSearchRowsIgnoreTheViewFilterAndComeBackAfter() {
        let page = SpyPage()
        let (model, done) = makeModel(page); defer { done() }
        model.updateQuery("clip", typed: true)
        let before = model.results.map(\.id)
        model.showView(.mail)
        model.filterView("zzqx")
        model.rebuild()
        XCTAssertEqual(model.results.map(\.id), before, "The view's filter never rebuilds the search rows.")
        model.closeView()
        XCTAssertEqual(model.query, "clip")
        XCTAssertEqual(model.results.map(\.id), before)
    }

    @MainActor func testRowsFromAnOldListCannotRunWhileItReloads() async throws {
        let page = SpyPage()
        let (model, done) = makeModel(page); defer { done() }
        let source = CountingSource()
        let view = SourcePage(.cleanup, source: source, model: model, hasDetail: false, emptyText: "")
        view.reload()
        try await waitFor { !view.rows.isEmpty }
        source.hold = true
        XCTAssertTrue(view.handle(.open(shift: false)))
        try await waitFor { source.runs == 1 }
        view.filter("")
        XCTAssertTrue(view.handle(.open(shift: false)))
        XCTAssertEqual(source.runs, 1, "A stale row does not run again after the filter changes.")
        source.hold = false
    }

    @MainActor private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition())
    }

    func testEveryViewSymbolExists() {
        for view in ViewID.allCases {
            XCTAssertNotNil(NSImage(systemSymbolName: view.symbol, accessibilityDescription: nil), "\(view) uses missing symbol \(view.symbol)")
        }
    }
    @MainActor func testCalendarStartsOnThreeDaysAndArrowsSwitchViews() {
        let page = SpyPage()
        let (model, done) = makeModel(page); defer { done() }
        let list = SourcePage(.calendar, source: nil, model: model, hasDetail: true, emptyText: "")
        let calendar = CalendarPage(list: list, readsEvents: false)
        calendar.opened(); defer { calendar.closed(handingOff: false) }
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let day = { (offset: Int) in cal.date(byAdding: .day, value: offset, to: today)! }
        XCTAssertEqual(calendar.mode, CalendarPage.Mode.threeDays)
        XCTAssertEqual(calendar.days, [today, day(1), day(2)], "3 Days starts today.")
        XCTAssertTrue(calendar.handle(.down))
        XCTAssertEqual(calendar.days.first, day(3), "↓ moves three days.")
        XCTAssertTrue(calendar.handle(.up))
        XCTAssertEqual(calendar.days.first, today, "↑ moves back three days.")
        calendar.setMode(.month)
        XCTAssertEqual(calendar.days.count % 7, 0, "The month shows whole weeks.")
        XCTAssertTrue(calendar.days.count >= 28)
        // Demo events: four today, and an all-day event tomorrow that ends at midnight and stays on its own day.
        if calendar.days.contains(day(1)) { XCTAssertEqual(calendar.events(on: day(1)).map(\.title), ["Holiday"]) }
        if calendar.days.contains(day(2)) { XCTAssertFalse(calendar.events(on: day(2)).contains { $0.title == "Holiday" }) }
        XCTAssertEqual(calendar.events(on: today).count, 4)
        calendar.filter("gym")
        XCTAssertEqual(calendar.events(on: today).map(\.title), ["Gym"])
        calendar.filter("")
        XCTAssertTrue(calendar.handle(.right)); XCTAssertEqual(calendar.mode, CalendarPage.Mode.list)
        XCTAssertTrue(calendar.handle(.right)); XCTAssertEqual(calendar.mode, CalendarPage.Mode.day)
        XCTAssertEqual(calendar.days.count, 1)
        XCTAssertTrue(calendar.handle(.right)); XCTAssertEqual(calendar.mode, CalendarPage.Mode.threeDays)
        XCTAssertEqual(calendar.days.count, 3)
        XCTAssertTrue(calendar.handle(.right)); XCTAssertEqual(calendar.mode, CalendarPage.Mode.week)
        XCTAssertEqual(calendar.days.count, 7)
        XCTAssertTrue(calendar.handle(.right)); XCTAssertEqual(calendar.mode, CalendarPage.Mode.month)
        XCTAssertTrue(calendar.handle(.left)); XCTAssertEqual(calendar.mode, CalendarPage.Mode.week)
        calendar.setMode(.month)
        let start = calendar.days[10]
        XCTAssertTrue(calendar.handle(.down))
        XCTAssertNotEqual(calendar.days[10], start, "↓ moves to the next month.")
    }
}

@MainActor private final class SpyPage: LauncherPage {
    let id = ViewID.mail
    var keys: [PageKey] = []
    var opens = 0
    var closes = 0
    /// Inner levels open, such as an open message. Each Escape closes one.
    var innerLevels = 0
    func handle(_ key: PageKey) -> Bool { keys.append(key); return true }
    func filter(_ text: String) {}
    func back() -> Bool {
        guard innerLevels > 0 else { return false }
        innerLevels -= 1; return true
    }
    func opened() { opens += 1 }
    func closed(handingOff: Bool) { closes += 1 }
    func content() -> AnyView { AnyView(EmptyView()) }
}

@MainActor private final class CountingSource: ThingSource {
    let section = "Test"
    var runs = 0
    /// Holds the reload after a verb, so the list stays stale.
    var hold = false
    func load(_ filter: String) async throws -> [LauncherResult] {
        while hold { try await Task.sleep(nanoseconds: 10_000_000) }
        let verb = Verb(title: "Do", after: .stay) { [weak self] in self?.runs += 1; return nil }
        return [LauncherResult(id: "row", title: "Row", detail: "", symbol: "circle", action: .thing(Thing(verbs: [verb])), score: 1)]
    }
}
