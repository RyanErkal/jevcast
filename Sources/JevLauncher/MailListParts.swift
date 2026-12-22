import AppKit
import SwiftUI
import LauncherCore

/// The message list in the panel. Rows keep their message IDs, and the next page loads when a
/// row near the end appears. Date labels sit between rows; they are rows of their own that cannot
/// be selected, so the keys, Select All, and paging step over them.
struct MailMessageList: View {
    @ObservedObject var model: MailModel
    /// The panel, for Snooze and its account checks. Nil in tests of the list alone.
    var page: MailPage?
    /// The panel scrolls to a message the keyboard selects.
    var scrollsToSelection = false
    /// A row the user clicked. The panel picks it through its page, so an open draft is kept.
    var pick: ((Int64) -> Void)?
    var onDoubleClick: ((Int64) -> Void)?
    /// The table under the list, once found: only a click or key in it changes the selection.
    @State private var table = MailListTable()
    @AppStorage("mailCompactRows") private var compact = false

    var body: some View {
        let groups = model.conversationGroups
        // Date labels, account names, VIP marks, and row buttons, worked out once per change of the rows.
        let meta = model.listMetadata
        let highlight = model.search.trimmingCharacters(in: .whitespaces)
        let selected = model.selectedConversationRowIDs
        let focused = model.selectedConversationRowID
        return ScrollViewReader { proxy in
            List(selection: selection) {
                ForEach(groups) { conversation in
                    let rowID = conversation.latest.summary.rowID
                    let wash: MailRowHighlight = rowID == focused ? .focused : selected.contains(rowID) ? .member : .none
                    if let section = meta.sections[conversation.id] {
                        MailDateSectionLabel(section: section).selectionDisabled().listRowSeparator(.hidden)
                    }
                    MailConversationSummaryRow(conversation: conversation, isVIP: meta.vip.contains(rowID),
                        accountTitle: meta.accountTitles[conversation.accountID], highlight: highlight,
                        selection: wash, compact: compact, hoverActions: meta.hoverActions(conversation.latest.summary),
                        act: { action in model.runRowAction(action, on: [rowID], page: page) }, day: meta.key.day)
                        .equatable()
                        // A plain click also shows a row that is already selected, such as while
                        // connection details or a draft cover the reader. ⇧ and ⌘ clicks only select.
                        // One wash per selected row, drawn here; the table's own is off.
                        .listRowBackground(MailListWash.background(wash))
                        .listRowSeparator(.hidden)
                        .modifier(MailRowSwipe(actions: meta.hoverActions(conversation.latest.summary), unread: !conversation.latest.summary.read) {
                            model.runRowAction($0, on: [rowID], page: page)
                        })
                        .tag(rowID).id(rowID)
                        // Not .onDrag: on a List row it takes the mouse click, so a click selects nothing.
                        .itemProvider { NSItemProvider(object: NSString(string: String(rowID))) }
                        .onAppear {
                            if conversation.messages.contains(where: { $0.summary.rowID == model.pageTriggerID }) { model.loadNextPage() }
                        }
                }
                if model.hasMore {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                        .task(id: model.bottom) { model.loadNextPage() }
                        .selectionDisabled()
                } else if model.olderOnServer, !model.messages.isEmpty {
                    // The end of what this Mac has: a Jevcast account reads the next older batch.
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                        .task(id: model.bottom) { await model.loadOlder() }
                        .selectionDisabled()
                }
                if model.olderOnServer, model.messages.isEmpty, !model.canSearchServer {
                    Button("Load older mail") { Task { await model.loadOlder() } }
                        .buttonStyle(.link).selectionDisabled()
                }
                if model.canSearchServer || model.serverSearch != .available { MailServerSearchFooter(model: model).selectionDisabled() }
                switch model.bodySearch {
                case .more:
                    Button("Search more message text") { model.searchBodies() }
                        .buttonStyle(.link).frame(maxWidth: .infinity).selectionDisabled()
                case .running where !model.hasMore:
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity).selectionDisabled()
                default:
                    EmptyView()
                }
            }
            // The menu acts on the whole selection when the clicked row is in it, otherwise on that row.
            .contextMenu(forSelectionType: Int64.self) { ids in
                MailRowMenuContent(model: model, page: page, ids: ids)
            } primaryAction: { ids in
                guard let id = ids.first, let onDoubleClick else { return }
                onDoubleClick(id)
            }
            .listStyle(.inset)
            .background(MailListPlainSelection(found: table))
            // A click on the row already selected, such as while connection details or a draft
            // cover the reader, shows it again. ⇧- and ⌘-clicks only select.
            .onAppear { table.clickedSelectedRow = { [weak model, weak page] in
                guard let model, model.selectedConversationRowIDs.count == 1, let id = model.selectedConversationRowIDs.first else { return }
                page?.activate(id)
            } }
            .overlay {
                if model.messages.isEmpty, model.awaitingFirstPage, model.search.isEmpty {
                    MailLoadingRows()
                } else if model.messages.isEmpty && model.bodySearch != .more && !model.olderOnServer && !model.canSearchServer {
                    MailEmptyState(symbol: emptySymbol, title: emptyText, detail: emptyDetail)
                }
            }
            .onChange(of: model.selectedConversationRowID) { _, id in if scrollsToSelection, let id { proxy.scrollTo(id) } }
            // The list comes back after a reply in the panel, scrolled to the message it left.
            .onAppear {
                guard scrollsToSelection, let id = model.selectedConversationRowID else { return }
                DispatchQueue.main.async { proxy.scrollTo(id) }
            }
        }
    }

    /// The date labels, by the conversation each one stands above. None in Outbox, and none when
    /// the list is short or not newest first.
    static func sections(_ groups: [MailConversation], place: MailModel.Place, now: Date = Date(),
                         calendar: Calendar = .current) -> [MailConversationID: MailDateSection] {
        guard place != .outbox else { return [:] }
        let starts = MailDateSections.starts(groups.map(\.latest.summary.date), now: now, calendar: calendar)
        return Dictionary(uniqueKeysWithValues: starts.map { (groups[$0.key].id, $0.value) })
    }

    private var selection: Binding<Set<Int64>> {
        Binding(get: { model.selectedConversationRowIDs }, set: { ids in
            // Only the user's own change counts. The model's selection stays the truth, and the
            // table shows it again.
            guard Self.isUserSelection(ids, current: model.selectedConversationRowIDs, event: NSApp.currentEvent, table: table.view) else { return }
            // AppKit can write the binding while SwiftUI is drawing. Publish after that update,
            // and discard a queued selection if another mailbox has replaced the list.
            let generation = model.generation
            RunLoop.main.perform(inModes: [.common, .default]) {
                MainActor.assumeIsolated {
                    guard generation == model.generation, ids != model.selectedConversationRowIDs,
                          ids.allSatisfy({ model.conversation(row: $0) != nil }) else { return }
                    model.selectConversationRows(ids)
                    if ids.count == 1, let id = ids.first { pick?(id) }
                }
            }
        })
    }

    /// True when a selection change from the table is the user's. The table also writes the
    /// selection back by itself, such as while it lays out or when connection details or a draft
    /// show beside it; that must not pick a row, which would close them.
    static func isUserSelection(_ ids: Set<Int64>, current: Set<Int64>, event: NSEvent?, table: NSTableView?) -> Bool {
        ids != current && isUserInput(event, in: table)
    }

    /// A click in the list's table, or a key while the table has the keys: the only events during
    /// which the user changes the list's selection. A click elsewhere in the app never counts.
    static func isUserInput(_ event: NSEvent?, in table: NSTableView?) -> Bool {
        guard let event, let table, let window = table.window, event.window === window else { return false }
        switch event.type {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .otherMouseDown:
            return table.visibleRect.contains(table.convert(event.locationInWindow, from: nil))
        case .keyDown:
            return window.firstResponder === table
        default:
            return false
        }
    }

    private var emptySymbol: String {
        if !model.search.isEmpty { return "magnifyingglass" }
        switch model.place {
        case .inbox, .unread: return "tray"
        case .flagged: return "flag"
        case .drafts: return "doc"
        case .sent, .outbox: return "paperplane"
        case .allMail, .mailbox: return "folder"
        }
    }
    private var emptyDetail: String? {
        if !model.search.isEmpty { return model.searchScope == .mailbox ? "Try All accounts above, or fewer words." : "Try fewer words." }
        switch model.place {
        case .inbox: return "New mail shows here as it arrives."
        case .unread: return "You have read everything."
        default: return nil
        }
    }

    private var emptyText: String {
        if !model.search.isEmpty { return model.bodySearch == .running ? "Searching…" : "No matches" }
        if model.place == .drafts, !model.savedDrafts.isEmpty { return "No other drafts" }
        return "\(model.placeTitle) is empty"
    }
}

private struct MailServerSearchFooter: View {
    @ObservedObject var model: MailModel
    var body: some View {
        VStack(spacing: 6) {
            switch model.serverSearch {
            case .available:
                Text("Showing mail downloaded to this Mac.").foregroundStyle(.secondary)
                Button(model.search.isEmpty ? "Find \(model.placeTitle.lowercased()) on server" : "Search server mail") { model.searchServer() }
                    .buttonStyle(.bordered).controlSize(.small)
            case .running: ProgressView("Searching server…").controlSize(.small)
            case .more:
                Button("Search more server mail") { model.searchServer() }.buttonStyle(.bordered).controlSize(.small)
            case .complete:
                Text("Server search complete").foregroundStyle(.secondary)
                Button("Search again") { model.resetServerSearch(); model.searchServer() }.buttonStyle(.link)
            case .limited(let reason): Text(reason).foregroundStyle(.secondary)
            case .failed(let reason):
                Text(reason).foregroundStyle(.orange)
                Button("Retry server search") { model.searchServer() }.buttonStyle(.link)
            }
        }.font(.caption).frame(maxWidth: .infinity).padding(.vertical, 8)
    }
}

/// Picks the list: Inbox (the default), All Mail, Unread, Flagged, or one mailbox of an account.
/// Each account has its own section, with Inbox, Drafts, Sent, Junk, Trash, and Archive first,
/// and each mailbox shows its unread count, or for Junk and Trash how many messages it holds.
struct MailPlacePicker: View {
    @ObservedObject var model: MailModel
    var body: some View {
        Menu {
            Button("Inbox") { model.place = .inbox }
            Button("All Mail") { model.place = .allMail }
            Button("Unread") { model.place = .unread }
            Button("Flagged") { model.place = .flagged }
            Button("Drafts") { model.place = .drafts }
            Button("Sent") { model.place = .sent }
            Button("Outbox") { model.place = .outbox }
            ForEach(model.accounts, id: \.self) { account in
                Divider()
                Section(model.accountTitle(account)) {
                    ForEach(Self.ordered(model.mailboxes.filter { $0.accountID == account })) { box in
                        Button(Self.label(box)) { model.place = .mailbox(box.rowID) }
                    }
                }
            }
        } label: {
            Text(model.placeTitle).lineLimit(1).truncationMode(.tail)
        }
        // A long name gives way to the controls beside it.
        .menuStyle(.borderlessButton).fixedSize(horizontal: false, vertical: true)
        .help("Choose a mailbox")
    }

    private static let roleOrder: [MailMailbox.Role] = [.inbox, .drafts, .sent, .junk, .trash, .archive, .other]

    static func ordered(_ boxes: [MailMailbox]) -> [MailMailbox] {
        boxes.sorted { a, b in
            let left = roleOrder.firstIndex(of: a.role) ?? roleOrder.count, right = roleOrder.firstIndex(of: b.role) ?? roleOrder.count
            return left != right ? left < right : a.path.localizedStandardCompare(b.path) == .orderedAscending
        }
    }

    /// "Inbox (12 unread)", "Bin (8)", or "Clients/Acme". Counts come from the server when it gave them.
    static func label(_ box: MailMailbox) -> String {
        let name = box.role == .inbox ? "Inbox" : box.path.hasPrefix("[Gmail]/") ? String(box.path.dropFirst("[Gmail]/".count)) : box.path
        if box.role == .trash || box.role == .junk {
            let total = box.serverTotal ?? box.total
            return total > 0 ? "\(name) (\(total))" : name
        }
        let unread = box.serverUnread ?? box.unread
        return unread > 0 ? "\(name) (\(unread) unread)" : name
    }
}

/// Empty Trash or Empty Junk, beside the picker while one of them is on screen. It counts what is
/// on the server first and asks; only the messages counted are removed, for good.
struct MailEmptyButton: View {
    @ObservedObject var model: MailModel
    var body: some View {
        if let box = model.emptiableMailbox {
            Button(model.preparingEmpty ? "Counting…" : "Empty \(MailPlacePicker.label(box).split(separator: " (").first.map(String.init) ?? box.name)") {
                model.prepareEmpty()
            }
            .buttonStyle(.borderless).font(.caption).disabled(model.preparingEmpty)
            .help("Deletes every message in \(box.name) permanently. You see the count and confirm first.")
            .alert(Text(alertTitle), isPresented: Binding(get: { model.emptyRequest != nil }, set: { if !$0 { model.emptyRequest = nil } })) {
                Button("Cancel", role: .cancel) { model.emptyRequest = nil }
                Button("Delete Permanently", role: .destructive) { model.confirmEmpty() }
            } message: {
                Text("They are removed from the server for good. This cannot be undone. Mail that arrives after this count stays.")
            }
        }
    }

    private var alertTitle: String {
        guard let request = model.emptyRequest else { return "" }
        return "Delete \(request.uids.count) message\(request.uids.count == 1 ? "" : "s") in \(request.mailbox.name) permanently?"
    }
}

/// A small note while Apple Mail is closed: its index only gets new mail while it runs.
struct MailClosedNote: View {
    @ObservedObject var model: MailModel
    var body: some View {
        if !model.mailRunning {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.circle").foregroundStyle(.secondary)
                Text("Apple Mail is closed, so new mail is not arriving.").foregroundStyle(.secondary)
                Button("Open Mail") { model.openMailInBackground() }.buttonStyle(.link)
            }
            .font(.caption)
        }
    }
}
