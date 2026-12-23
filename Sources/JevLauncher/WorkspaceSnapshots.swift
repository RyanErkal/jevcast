import AppKit
import SwiftUI

/// Render the same content and minimum sizes as the persistent windows, with invented data.
@MainActor
enum WorkspaceSnapshots {
    static func write(to directory: String) {
        let rig = LauncherSnapshotRig(catalogue: AppCatalogue(loadCache: false, roots: DemoData.appRoots, persistsCache: false), demo: true)
        let list = SourcePage(.calendar, source: nil, model: rig.model, hasDetail: true, emptyText: "")
        let calendar = CalendarPage(list: list, readsEvents: false, writer: DemoCalendarWriter())
        calendar.opened()
        let fixtures: [(String, LauncherPage, NSSize)] = [
            ("window-mail", MailSnapshots.statusPage(MailSnapshots.workspace()), .init(width: 1250, height: 780)),
            ("window-mail-compact", MailSnapshots.statusPage(MailSnapshots.workspace()), .init(width: 860, height: 580)),
            ("window-mail-light", MailSnapshots.statusPage(MailSnapshots.workspace()), .init(width: 1100, height: 710)),
            ("window-mail-large", MailSnapshots.statusPage(MailSnapshots.workspace()), .init(width: 1530, height: 950)),
            ("window-mail-actions", MailSnapshots.statusPage(MailSnapshots.workspace()), .init(width: 980, height: 650)),
            ("window-calendar", calendar, .init(width: 1250, height: 780)),
            ("window-calendar-compact", calendar, .init(width: 860, height: 580))
        ]
        func render(_ index: Int) {
            guard index < fixtures.count else {
                calendar.closed(handingOff: false)
                rig.removePreferences()
                NSApp.terminate(nil)
                return
            }
            let (name, page, size) = fixtures[index]
            if name == "window-calendar-compact" { calendar.beginCreate() }
            let workspace = PageWindow(make: { _ in page }, settings: {}, switchPage: {})
            if name.hasSuffix("-actions") { workspace.toggleActions() }
            workspace.renderDemo(size: size, name: name, directory: directory) { render(index + 1) }
        }
        render(0)
    }
}
