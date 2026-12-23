import AppKit
import XCTest
import LauncherCore
@testable import JevLauncher

/// The launcher's table changes only the rows that differ, and always shows what was asked for.
@MainActor
final class ResultListTests: XCTestCase {
    /// "#a" is a label, "plan.txt" a two-line row, and any other title a row of one line.
    private func rows(_ titles: [String]) -> [LauncherRow] {
        titles.enumerated().map { index, title in
            title.hasPrefix("#") ? .section(index == 0 ? .applications : .files)
                : .result(LauncherResult(id: title, title: title, detail: "", symbol: "app", action: title.hasSuffix(".txt") ? .copy(title) : .route(title), score: 1))
        }
    }

    func testRowsKeepTheirViewsAndShowTheNewText() throws {
        let defaults = UserDefaults(suiteName: "ResultListTests")!
        defer { defaults.removePersistentDomain(forName: "ResultListTests") }
        let preferences = Preferences(defaults: defaults); preferences.voiceEnabled = false; preferences.jevEnabled = false
        let model = LauncherModel(preferences: preferences, catalogue: AppCatalogue(loadCache: false, persistsCache: false), keys: JevKeyCache(key: nil),
                                  clipboard: ClipboardHistory(pasteboard: FakePasteboard()))
        let coordinator = ResultList.Coordinator(model: model, actions: {})
        let table = NSTableView(frame: NSRect(x: 0, y: 0, width: 400, height: 600))
        table.addTableColumn(NSTableColumn(identifier: .init("result")))
        table.headerView = nil
        table.delegate = coordinator; table.dataSource = coordinator
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0
        window.contentView = table
        defer { window.contentView = nil }

        func show(_ titles: [String]) { coordinator.show(rows(titles), signature: titles, in: table); table.layoutSubtreeIfNeeded() }
        func shown() -> [String] {
            (0..<table.numberOfRows).map { row in
                (table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue ?? "#"
            }
        }
        show(["#a", "Safari", "Settings", "Signal"])
        XCTAssertEqual(shown(), ["#", "Safari", "Settings", "Signal"])
        let first = table.view(atColumn: 0, row: 1, makeIfNecessary: false)
        show(["#a", "Safari", "Sketch", "Signal"])
        XCTAssertEqual(shown(), ["#", "Safari", "Sketch", "Signal"])
        XCTAssertTrue(table.view(atColumn: 0, row: 1, makeIfNecessary: false) === first, "A row that did not change keeps its view")
        // Fewer rows, more rows, and a label where a result was.
        show(["#a", "Sketch"])
        XCTAssertEqual(shown(), ["#", "Sketch"])
        show(["#a", "Sketch", "#b", "notes.txt", "plan.txt"])
        XCTAssertEqual(shown(), ["#", "Sketch", "#", "notes.txt", "plan.txt"])
        XCTAssertEqual(table.rect(ofRow: 2).height, LauncherMetrics.sectionHeight + table.intercellSpacing.height, accuracy: 0.5)
        XCTAssertEqual(table.rect(ofRow: 3).height, LauncherMetrics.tallCellHeight + table.intercellSpacing.height, accuracy: 0.5)
        show(["#a", "plan.txt", "Sketch"])
        XCTAssertEqual(shown(), ["#", "plan.txt", "Sketch"], "One-line and two-line rows change places")
        XCTAssertEqual(table.rect(ofRow: 1).height, LauncherMetrics.tallCellHeight + table.intercellSpacing.height, accuracy: 0.5)
        XCTAssertEqual(table.rect(ofRow: 2).height, LauncherMetrics.cellHeight + table.intercellSpacing.height, accuracy: 0.5)
        show([])
        XCTAssertEqual(table.numberOfRows, 0)
    }
}
