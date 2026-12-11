import AppKit
import SwiftUI

@MainActor
struct WorkspaceAction {
    let title: String
    let symbol: String
    let key: String
    let run: () -> Void

    init(_ title: String, _ symbol: String, _ key: String = "", run: @escaping () -> Void) {
        self.title = title; self.symbol = symbol; self.key = key; self.run = run
    }

    static func items(for page: LauncherPage) -> [Self] {
        guard !page.isTyping else { return [] }
        if let mail = page as? MailPage, let model = mail.mail {
            return MailActionsMenu.commands(mail, model) + [
                Self("Check for New Mail", "arrow.clockwise") { model.checkMail(announce: true) },
                Self(mail.showsSidebar ? "Hide Mailboxes" : "Show Mailboxes", "sidebar.left") { mail.showsSidebar.toggle() }
            ]
        }
        guard let calendar = page as? CalendarPage, !calendar.hasUnsavedChanges, calendar.deleting == nil else { return [] }
        var items = [Self]()
        if calendar.mode != .list || calendar.source != .mac {
            if calendar.writer != nil {
                items.append(Self("New Event", "plus", "⌘N") { calendar.beginCreate() })
            }
            items.append(Self("Go to Today", "calendar", "⌘T") { calendar.today() })
            if let event = calendar.selectedEvent {
                if let url = event.meetingURL {
                    items.append(Self("Join Call", "video", "↩") { calendar.open(url) })
                }
                if event.editable {
                    items.append(Self("Edit Event", "pencil", "⌘E") { calendar.beginEdit(event) })
                    items.append(Self("Delete Event…", "trash", "⌫") { calendar.deleting = event })
                }
            }
        }
        for mode in CalendarPage.Mode.allCases where mode != calendar.mode {
            items.append(Self("Show " + mode.rawValue, "calendar.day.timeline.left") { calendar.setMode(mode) })
        }
        items.append(Self("Refresh Calendar", "arrow.clockwise") { calendar.refresh() })
        return items
    }
}

/// Owns only the current menu. Revalidate the target before running an action: sync can
/// replace the selected message or event while the user is filtering the list.
@MainActor
final class WorkspaceActions: ObservableObject {
    @Published private(set) var visible = false
    @Published var query = "" { didSet { selected = 0 } }
    @Published var selected = 0
    private var items: [WorkspaceAction] = []
    private var dismiss: (() -> Void)?
    private var valid: () -> Bool = { true }

    var matches: [WorkspaceAction] {
        let words = query.split(whereSeparator: \.isWhitespace)
        return items.filter { item in words.allSatisfy { item.title.localizedStandardContains(String($0)) } }
    }

    func open(_ actions: [WorkspaceAction], valid: @escaping () -> Bool = { true }, dismiss: @escaping () -> Void) {
        items = actions
        self.valid = valid
        self.dismiss = dismiss
        query = ""
        visible = true
    }

    func close(restoreFocus: Bool = true) {
        guard visible else { return }
        visible = false
        items.removeAll()
        valid = { true }
        if restoreFocus { dismiss?() }
        dismiss = nil
    }

    func choose(_ index: Int) {
        let filtered = matches
        guard filtered.indices.contains(index) else { return }
        let current = valid()
        close()
        if current { filtered[index].run() }
    }

    func handle(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 53: close()
        case 36, 76: if !event.isARepeat { choose(selected) }
        case 125, 126:
            let count = matches.count
            if count > 0 { selected = (selected + (event.keyCode == 125 ? 1 : -1) + count) % count }
        default: return false
        }
        return true
    }
}
