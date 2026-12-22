import AppKit
import SwiftUI
import XCTest
import LauncherCore
@testable import JevLauncher

/// Mail's one top row: the panel's size, the room for its search, and that its controls get clicks.
@MainActor
final class WorkspaceBarTests: XCTestCase {
    func testThePanelsOpenLargeOnEveryScreen() {
        let laptop = PageWindow.defaultFrame(in: NSRect(x: 0, y: 0, width: 1800, height: 1130))
        XCTAssertEqual(laptop.size, NSSize(width: 1530, height: 994))
        XCTAssertEqual(PageWindow.defaultFrame(in: NSRect(x: 0, y: 0, width: 2560, height: 1410)).size, NSSize(width: 1800, height: 1200))
        for screen in [NSRect(x: 0, y: 0, width: 1280, height: 720), NSRect(x: -1440, y: 200, width: 1440, height: 875),
                       NSRect(x: 0, y: 0, width: 1024, height: 640)] {
            let frame = PageWindow.defaultFrame(in: screen)
            XCTAssertTrue(screen.contains(frame), "\(frame) in \(screen)")
            XCTAssertGreaterThanOrEqual(frame.width, 860)
        }
    }

    /// Fixed widths of the reader's bar: a full capsule, Expand, and their margins.
    func testTheReadersControlsAndTheSearchNeverOverlap() {
        let controls: CGFloat = 13 + 5 * 32 + 86 + 4 + WorkspaceBar.gap + 36
        for room in stride(from: CGFloat(MailColumnLayout.readerMinimum), through: 1400, by: 20) {
            let resting = WorkspaceBar.insets(room: room, searching: false)
            XCTAssertLessThanOrEqual(controls + resting.trailing, room, "At \(room)")
            let searching = WorkspaceBar.insets(room: room, searching: true)
            XCTAssertTrue(searching.covered || controls + searching.trailing <= room, "An open search at \(room)")
        }
    }

    /// The hidden controls must not push the message past the panel's edge.
    func testAnOpenSearchInANarrowPanelKeepsTheMessageInside() throws {
        let page = MailSnapshots.statusPage(MailSnapshots.workspace())
        let model = try XCTUnwrap(page.mail), message = try XCTUnwrap(model.selected)
        let bar = NSHostingView(rootView: MailReaderToolbar(model: model, message: message, expanded: .constant(false), features: page.features,
                                                            zoom: .constant(1), fitsWidth: .constant(true), prefersPlain: .constant(false))
            .environment(\.workspaceBarInsets, WorkspaceBar.insets(room: 420, searching: true)))
        XCTAssertLessThanOrEqual(bar.fittingSize.width, 420)
    }

    func testMailSharesOneRowAndItsControlsTakeClicks() throws {
        var search: NSTextField?
        let workspace = PageWindow(make: { field in search = field; return MailSnapshots.statusPage(MailSnapshots.workspace()) },
                                   settings: {}, switchPage: {})
        let window = workspace.prepareForDisplay()
        defer { workspace.dismiss() }
        XCTAssertNil(window.toolbar)
        let content = try XCTUnwrap(window.contentView)
        XCTAssertEqual(content.frame.height, window.frame.height, "The page starts at the panel's top edge")
        let field = try XCTUnwrap(search)
        XCTAssertTrue(field.window === window, "The search is in the panel before the first key")
        // The panel's own title bar lies over the row. A click there must still reach the page.
        let frame = try XCTUnwrap(content.superview)
        for x in [30, 60, window.frame.width - 30] {
            let hit = frame.hitTest(NSPoint(x: x, y: window.frame.height - 26))
            XCTAssertTrue(hit?.isDescendant(of: content) == true, "\(x) hits \(String(describing: hit))")
        }
    }

    func testSwipesOfferTheRowsOwnActions() {
        XCTAssertEqual(MailRowSwipe.trailing([.archive, .delete, .readToggle]), [.delete, .archive])
        XCTAssertTrue(MailRowSwipe.fullSwipe([.archive, .delete, .readToggle]))
        // Trash: a delete there is for good, so a long swipe never runs it.
        let trash = MailRowMenu.hoverActions(MailRowMenuContext(roles: [.trash]))
        XCTAssertEqual(MailRowSwipe.trailing(trash), [.delete])
        XCTAssertFalse(MailRowSwipe.fullSwipe(trash))
    }
}
