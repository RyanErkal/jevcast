import AppKit
import LauncherCore

/// The folders the selected message can move to, as a menu opened from the keyboard (⇧⌘M).
/// Typing a folder's first letters selects it, and Return moves the message.
@MainActor
enum MailMoveMenu {
    private final class Target: NSObject {
        var pick: ((Int64) -> Void)?
        @objc func choose(_ item: NSMenuItem) { if let id = item.representedObject as? Int64 { pick?(id) } }
    }
    private static let target = Target()

    static func show(_ model: MailModel) {
        guard !model.refuses(.move) else { return }
        let destinations = model.moveDestinations
        guard !destinations.isEmpty, let view = NSApp.keyWindow?.contentView else { return }
        let menu = NSMenu(title: "Move To")
        let header = NSMenuItem(title: "Move to", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        for box in destinations {
            let item = NSMenuItem(title: box.path, action: #selector(Target.choose(_:)), keyEquivalent: "")
            item.target = target; item.representedObject = box.rowID
            menu.addItem(item)
        }
        target.pick = { [weak model] id in
            guard let model, let box = model.moveDestinations.first(where: { $0.rowID == id }) else { return }
            model.move(to: box)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: view.bounds.midX - 110, y: view.bounds.midY + 80), in: view)
    }
}

/// Every action for the selected message, with its key, opened with ⌘K. The footer shows only the
/// most used keys; this lists the rest.
@MainActor
enum MailActionsMenu {
    private final class Target: NSObject {
        var actions: [() -> Void] = []
        @objc func run(_ item: NSMenuItem) { if actions.indices.contains(item.tag) { actions[item.tag]() } }
    }
    private static let target = Target()

    static func show(_ page: MailPage, _ model: MailModel) {
        guard let view = NSApp.keyWindow?.contentView else { return }
        let menu = NSMenu(title: "Actions")
        let commands = commands(page, model, includeTools: false)
        target.actions = commands.map(\.run)
        for (index, command) in commands.enumerated() {
            let item = NSMenuItem(title: command.title, action: #selector(Target.run(_:)), keyEquivalent: "")
            item.target = target; item.tag = index
            if !command.key.isEmpty {
                item.attributedTitle = NSAttributedString(string: command.title + "\t" + command.key, attributes: [.paragraphStyle: tabs])
            }
            menu.addItem(item)
        }
        if page.features != nil {
            let settings = NSMenu(title: "Mail Settings")
            for tool in MailTool.allCases {
                let item = NSMenuItem(title: tool.rawValue, action: #selector(Target.run(_:)), keyEquivalent: "")
                item.target = target; item.tag = target.actions.count
                target.actions.append { page.openTool(tool) }
                settings.addItem(item)
            }
            let parent = NSMenuItem(title: settings.title, action: nil, keyEquivalent: "")
            parent.submenu = settings
            menu.addItem(parent)
        }
        menu.autoenablesItems = false
        menu.popUp(positioning: nil, at: NSPoint(x: view.bounds.maxX - 300, y: 44), in: view)
    }

    static func commands(_ page: MailPage, _ model: MailModel, includeTools: Bool = true) -> [WorkspaceAction] {
        var items: [WorkspaceAction] = []
        func add(_ title: String, _ symbol: String, _ key: String, enabled: Bool = true, _ action: @escaping () -> Void) {
            if enabled { items.append(WorkspaceAction(title, symbol, key, run: action)) }
        }
        let selected = model.selected != nil && model.place != .outbox
        // Only what the message's mailbox allows, by the same rule as the row menu.
        func allows(_ action: MailRowAction) -> Bool { selected && model.refusal(action, multiple: action == .delete && model.selectedConversationRowIDs.count > 1) == nil }
        add("Reply", "arrowshape.turn.up.left", "⌘R", enabled: allows(.reply)) { model.reply(all: false) }
        add("Reply All", "arrowshape.turn.up.left.2", "⇧⌘R", enabled: allows(.replyAll)) { model.reply(all: true) }
        add("Forward", "arrowshape.turn.up.right", "⇧⌘F", enabled: allows(.forward)) { model.forward() }
        add("Archive", "archivebox", "⌘E", enabled: allows(.archive)) { model.archive() }
        add("Snooze…", "clock", "⌃⌘S", enabled: allows(.snooze)) { page.openSnooze() }
        add("Move to Folder…", "folder", "⇧⌘M", enabled: allows(.move) && !model.moveDestinations.isEmpty) { MailMoveMenu.show(model) }
        add("Delete", "trash", "⌫", enabled: allows(.delete)) { model.delete() }
        add(model.selectedIsJunk ? "Not Junk" : "Mark as Junk", "tray", "⇧⌘J", enabled: allows(.junkToggle)) { model.setJunk(!model.selectedIsJunk) }
        add(model.selected?.flagged == true ? "Unflag" : "Flag", "flag", "⇧⌘L", enabled: allows(.flagToggle)) { model.toggleFlag() }
        add(model.selected?.read == false ? "Mark as Read" : "Mark as Unread", "envelope", "⇧⌘U", enabled: allows(.readToggle)) { model.toggleRead() }
        add(page.expanded ? "Show the List" : "Expand the Message", "arrow.up.left.and.arrow.down.right", page.expanded ? "esc" : "↩", enabled: selected) {
            if !page.expanded { model.noteUserAction() }
            page.expanded.toggle()
        }
        // The ••• of a conversation is inside the page, where the keys do not reach.
        if selected, model.shownThread != nil {
            add(MailReaderToolbarItem.quotedTextTitle(shown: model.quotesShown), "text.quote", "") { model.toggleQuotedText() }
        }
        add("Larger Text", "plus.magnifyingglass", "⌘+") { MailReading.zoom = MailReading.zoom(MailReading.zoom, .larger) }
        add("Smaller Text", "minus.magnifyingglass", "⌘−") { MailReading.zoom = MailReading.zoom(MailReading.zoom, .smaller) }
        add("Actual Size", "1.magnifyingglass", "⌘0") { MailReading.zoom = 1 }
        add("New Message", "square.and.pencil", "⌘N") { model.newDraftKeepingCurrent() }
        add("Undo", "arrow.uturn.backward", "⌘Z", enabled: model.lastChange != nil || model.pendingSend != nil) {
            if model.pendingSend != nil { model.undoSend() } else { model.undoLastChange() }
        }
        if includeTools, page.features != nil {
            for tool in MailTool.allCases {
                add(tool.rawValue, "slider.horizontal.3", "") { page.openTool(tool) }
            }
        }
        return items
    }

    private static let tabs: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .right, location: 230)]
        return style
    }()
}
