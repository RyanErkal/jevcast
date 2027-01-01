import SwiftUI
import LauncherCore

/// Everything the message list shows, read from the model once per change. Two equal states draw
/// the same list.
struct MailListState: Equatable {
    let groups: [MailConversation]
    let meta: MailListMetadata
    let selected: Set<Int64>
    let focused: Int64?
    let topRequest: Int
    let highlight: String
    let compact: Bool
    let place: MailModel.Place
    let placeTitle: String
    let searchScope: MailModel.SearchScope
    let isEmpty: Bool
    let awaitingFirstPage: Bool
    let hasMore: Bool
    let olderOnServer: Bool
    let bottom: MailStore.Cursor?
    let bodySearch: MailModel.BodySearch
    let canSearchServer: Bool
    let showsServerSearch: Bool
    let hasSavedDrafts: Bool

    @MainActor init(_ model: MailModel, compact: Bool) {
        groups = model.conversationGroups
        // Account names, VIP marks, and row buttons, worked out once per change of the rows.
        meta = model.listMetadata
        selected = model.selectedConversationRowIDs
        focused = model.selectedConversationRowID
        topRequest = model.topRequest
        highlight = model.search.trimmingCharacters(in: .whitespaces)
        self.compact = compact
        place = model.place; placeTitle = model.placeTitle; searchScope = model.searchScope
        isEmpty = model.messages.isEmpty
        awaitingFirstPage = model.awaitingFirstPage
        hasMore = model.hasMore; olderOnServer = model.olderOnServer; bottom = model.bottom
        bodySearch = model.bodySearch
        canSearchServer = model.canSearchServer
        showsServerSearch = model.canSearchServer || model.serverSearch != .available
        // Only an empty Drafts says so, so opening or closing a draft leaves other lists alone.
        hasSavedDrafts = model.place == .drafts && model.messages.isEmpty && !model.savedDrafts.isEmpty
    }

    /// `meta.key` holds the grouping's revision, so the conversations are not compared one by one.
    static func == (a: Self, b: Self) -> Bool {
        a.meta.key == b.meta.key && a.selected == b.selected && a.focused == b.focused && a.topRequest == b.topRequest && a.highlight == b.highlight && a.compact == b.compact
            && a.place == b.place && a.placeTitle == b.placeTitle && a.searchScope == b.searchScope && a.isEmpty == b.isEmpty
            && a.awaitingFirstPage == b.awaitingFirstPage && a.hasMore == b.hasMore && a.olderOnServer == b.olderOnServer
            && a.bottom == b.bottom && a.bodySearch == b.bodySearch && a.canSearchServer == b.canSearchServer
            && a.showsServerSearch == b.showsServerSearch && a.hasSavedDrafts == b.hasSavedDrafts
    }

    var emptySymbol: String {
        if !highlight.isEmpty { return "magnifyingglass" }
        switch place {
        case .inbox, .unread: return "tray"
        case .flagged: return "flag"
        case .drafts: return "doc"
        case .sent, .outbox: return "paperplane"
        case .allMail, .mailbox: return "folder"
        }
    }
    var emptyDetail: String? {
        if !highlight.isEmpty { return searchScope == .mailbox ? "Try All accounts above, or fewer words." : "Try fewer words." }
        switch place {
        case .inbox: return "New mail shows here as it arrives."
        case .unread: return "You have read everything."
        default: return nil
        }
    }
    var emptyText: String {
        if !highlight.isEmpty { return bodySearch == .running ? "Searching…" : "No matches" }
        if place == .drafts, hasSavedDrafts { return "No other drafts" }
        return "\(placeTitle) is empty"
    }
}

/// The list's table. It draws again only when `state` changes; the model is here for the actions
/// and is not observed.
struct MailListTableView: View, Equatable {
    let state: MailListState
    let model: MailModel
    let page: MailPage?
    let scrollsToSelection: Bool
    let table: MailListTable
    let selection: Binding<Set<Int64>>
    let onDoubleClick: ((Int64) -> Void)?

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.model === b.model && a.page === b.page && a.scrollsToSelection == b.scrollsToSelection && a.state == b.state
    }

    var body: some View {
        ScrollViewReader { proxy in
            List(selection: selection) {
                // Each conversation is exactly one view, so SwiftUI can count and compare the rows
                // without drawing them. A second view beside a row makes every change walk the mailbox.
                ForEach(state.groups, id: \.latest.summary.rowID) { conversation in
                    let latest = conversation.latest.summary, meta = state.meta
                    let act = { (action: MailRowAction) in model.runRowAction(action, on: [latest.rowID], page: page) }
                    MailConversationSummaryRow(conversation: conversation, isVIP: meta.vip.contains(latest.rowID),
                                               accountTitle: meta.accountTitles[conversation.accountID], highlight: state.highlight,
                                               selection: wash(latest.rowID), compact: state.compact, hoverActions: meta.hoverActions(latest),
                                               act: act, day: meta.key.day)
                        .equatable()
                        // One wash per selected row, drawn here; the table's own is off.
                        .listRowBackground(MailListWash.background(wash(latest.rowID)))
                        .listRowSeparator(.hidden)
                        .modifier(MailRowSwipe(actions: meta.hoverActions(latest), unread: !latest.read, act: act))
                        .tag(latest.rowID)
                        // Not .onDrag: on a List row it takes the mouse click, so a click selects nothing.
                        .itemProvider { NSItemProvider(object: NSString(string: String(latest.rowID))) }
                        .onAppear {
                            if conversation.messages.contains(where: { $0.summary.rowID == model.pageTriggerID }) { model.loadNextPage() }
                        }
                }
                footer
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
                if state.isEmpty, state.awaitingFirstPage, state.highlight.isEmpty {
                    MailLoadingRows()
                } else if state.isEmpty && state.bodySearch != .more && !state.olderOnServer && !state.canSearchServer {
                    MailEmptyState(symbol: state.emptySymbol, title: state.emptyText, detail: state.emptyDetail)
                }
            }
            .onChange(of: state.focused) { _, id in if scrollsToSelection, let id { proxy.scrollTo(id) } }
            // Mail opened: back to the first row, also when it was selected already.
            .onChange(of: state.topRequest) { _, _ in
                guard scrollsToSelection, let id = state.groups.first?.latest.summary.rowID else { return }
                proxy.scrollTo(id, anchor: .top)
            }
            // The list comes back after a reply in the panel, scrolled to the message it left.
            .onAppear {
                guard scrollsToSelection, let id = state.focused else { return }
                DispatchQueue.main.async { proxy.scrollTo(id) }
            }
        }
    }

    private func wash(_ rowID: Int64) -> MailRowHighlight {
        rowID == state.focused ? .focused : state.selected.contains(rowID) ? .member : .none
    }

    @ViewBuilder private var footer: some View {
        if state.hasMore {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                .task(id: state.bottom) { model.loadNextPage() }
                .selectionDisabled()
        } else if state.olderOnServer, !state.isEmpty {
            // The end of what this Mac has: a Jevcast account reads the next older batch.
            ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                .task(id: state.bottom) { await model.loadOlder() }
                .selectionDisabled()
        }
        if state.olderOnServer, state.isEmpty, !state.canSearchServer {
            Button("Load older mail") { Task { await model.loadOlder() } }
                .buttonStyle(.link).selectionDisabled()
        }
        if state.showsServerSearch { MailServerSearchFooter(model: model).selectionDisabled() }
        switch state.bodySearch {
        case .more:
            Button("Search more message text") { model.searchBodies() }
                .buttonStyle(.link).frame(maxWidth: .infinity).selectionDisabled()
        case .running where !state.hasMore:
            ProgressView().controlSize(.small).frame(maxWidth: .infinity).selectionDisabled()
        default:
            EmptyView()
        }
    }
}
