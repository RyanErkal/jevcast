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
            let field = NSSearchField()
            field.placeholderString = "Search " + page.id.title
            let view = PageWindowContent(page: page, field: field, switchPage: {})
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            let hosting = NSHostingView(rootView: view)
            hosting.sizingOptions = []
            window.contentView = hosting
            window.orderFrontRegardless()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                UISnapshots.write(hosting, name: name, to: directory)
                window.orderOut(nil)
                render(index + 1)
            }
        }
        render(0)
    }
}
