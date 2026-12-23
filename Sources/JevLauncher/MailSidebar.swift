import SwiftUI
import LauncherCore

/// Everything the sidebar shows, read from the model and the accounts once per change. Two equal
/// states draw the same sidebar, so a letter in a draft or a sync that found nothing draws nothing.
struct MailSidebarState: Equatable {
    struct Account: Equatable, Identifiable {
        enum Mark: Equatable { case attention, waiting, ready, syncing, unknown }
        let id: String
        /// The address, and the short name in the heading.
        let title: String, label: String
        let mark: Mark
        let status: String
        /// Whether its connection details can be opened.
        let opens: Bool
    }

    let place: MailModel.Place
    let mailboxes: [MailMailbox]
    let favourites: [MailMailbox]
    let collapsed: Set<String>
    let groups: Set<String>
    let accounts: [Account]
    let unread: Int, drafts: Int, outbox: Int
    let draftsNeedAttention: Bool

    @MainActor init(_ model: MailModel, _ center: NativeMailCenter) {
        place = model.place; mailboxes = model.mailboxes
        favourites = model.favoriteMailboxKeys.isEmpty ? [] : model.favoriteMailboxes
        collapsed = model.collapsedMailboxKeys; groups = model.expandedSidebarGroupKeys
        unread = model.unreadInInbox; drafts = model.savedDrafts.count; outbox = model.pendingDeliveryCount
        draftsNeedAttention = model.persistenceProblem != nil

        let own = center.backend == .jevcast
        let addresses = Dictionary(center.accounts.map { ($0.id, $0.email) }, uniquingKeysWith: { first, _ in first })
        let titled = MailSidebarAccounts.ids(mailboxAccounts: model.accounts, configured: own ? center.accounts : [])
            .map { (id: $0, address: addresses[$0] ?? model.accountTitle($0)) }
            .sorted { $0.address.localizedStandardCompare($1.address) == .orderedAscending }
        let labels = MailSidebarAccounts.labels(titled)
        accounts = titled.map { id, title in
            let state = own ? center.states[id] : nil, queue = center.offlineQueueStatus[id]
            let review = (queue?.failed ?? 0) + (queue?.review ?? 0) > 0, waiting = (queue?.pending ?? 0) > 0
            var mark = Account.Mark.unknown
            switch state {
            case .ready: mark = .ready
            case .syncing: mark = .syncing
            case .failed: mark = .attention
            default: break
            }
            if review { mark = .attention } else if waiting, mark != .attention { mark = .waiting }
            return Account(id: id, title: title, label: labels[id] ?? id, mark: mark,
                           status: review ? "Mail changes need review" : waiting ? "Mail changes waiting to sync" : MailAccountConnectionStatus(state: state).title,
                           opens: own && addresses[id] != nil)
        }
    }

    func isExpanded(_ key: String) -> Bool { !collapsed.contains(key) }
    func isFavourite(_ box: MailMailbox) -> Bool { favourites.contains { $0.rowID == box.rowID } }
}

/// Unified views, favourites, and account folders, all inside the launcher panel.
struct MailSidebar: View {
    @ObservedObject var model: MailModel
    @ObservedObject var center: NativeMailCenter
    let showAccount: (String) -> Void

    var body: some View {
        MailSidebarList(state: MailSidebarState(model, center), model: model, showAccount: showAccount).equatable()
    }
}

/// The sidebar's rows. They draw again only when `state` changes; the model is here for the actions
/// and is not observed.
struct MailSidebarList: View, Equatable {
    let state: MailSidebarState
    let model: MailModel
    let showAccount: (String) -> Void

    nonisolated static func == (a: Self, b: Self) -> Bool { a.model === b.model && a.state == b.state }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    VStack(spacing: 0) {
                        MailSidebarHeading(title: "Mailboxes")
                        row("Inbox", "tray", .inbox, count: state.unread)
                        row("All Mail", "tray.full", .allMail)
                        row("Unread", "envelope.badge", .unread)
                        row("Flagged", "flag", .flagged)
                        row("Drafts", "doc", .drafts, count: state.drafts)
                        row("Sent", "paperplane", .sent)
                        row("Outbox", "tray.and.arrow.up", .outbox, count: state.outbox)
                    }
                    if !state.favourites.isEmpty {
                        VStack(spacing: 0) {
                            MailSidebarHeading(title: "Favourites")
                            ForEach(state.favourites) { box in
                                MailSidebarMailbox(box: box, title: box.name, state: state, model: model)
                            }
                        }
                    }
                    let folders = Dictionary(grouping: state.mailboxes, by: \.accountID)
                    ForEach(state.accounts) { account in
                        accountSection(account, MailSidebarFolders(folders[account.id] ?? []))
                    }
                }
                .padding(.horizontal, 7).padding(.top, 2).padding(.bottom, 12)
            }
            if state.draftsNeedAttention {
                Label("Drafts need attention", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange).padding(12)
            }
        }
    }

    private func accountSection(_ account: MailSidebarState.Account, _ folders: MailSidebarFolders) -> some View {
        let isExpanded = state.isExpanded("account:" + account.id)
        return VStack(alignment: .leading, spacing: 0) {
            accountHeader(account, isExpanded: isExpanded)
            if isExpanded { accountFolders(folders) }
        }
    }

    private func accountHeader(_ account: MailSidebarState.Account, isExpanded: Bool) -> some View {
        HStack(spacing: 0) {
            // The account's connection details. A warning sign takes the dot's place when the
            // account failed or its changes need review, so it shows from across the panel.
            Button { showAccount(account.id) } label: { MailAccountStatusMark(mark: account.mark) }
            .buttonStyle(MailIconButtonStyle())
            .help(account.title + " · " + account.status + (account.opens ? "\nClick for connection details" : ""))
            .disabled(!account.opens)
            .accessibilityLabel("Connection for " + account.title)
            .accessibilityValue(account.status)
            Button { model.setMailboxExpanded("account:" + account.id, !isExpanded) } label: {
                HStack(spacing: 6) {
                    Text(account.label).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                }
                .foregroundStyle(.secondary).frame(height: 24).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(account.title)
            .accessibilityLabel(account.label + ", " + account.title)
            .accessibilityValue(account.status + ", " + (isExpanded ? "Expanded" : "Collapsed"))
        }.padding(.trailing, 8)
        .contextMenu {
            if account.opens {
                Button("Connection Details…") { showAccount(account.id) }
                Button("New Folder…") { model.folderRequest = .init(kind: .create, accountID: account.id, box: nil) }
            }
        }
    }

    @ViewBuilder private func accountFolders(_ folders: MailSidebarFolders) -> some View {
        ForEach(folders.primary) { node in
            MailFolderNode(node: node, title: folders.title(node), state: state, model: model)
        }
        ForEach(folders.providerFolders) { node in
            MailProviderFolders(node: node, state: state, model: model)
        }
        ForEach(folders.folders) { node in
            MailFolderNode(node: node, title: node.title, state: state, model: model)
        }
    }

    private func row(_ title: String, _ symbol: String, _ place: MailModel.Place, count: Int = 0) -> some View {
        MailSidebarRow(title: title, symbol: symbol, count: count, selected: state.place == place) { model.place = place }
    }
}

private struct MailFolderNode: View {
    let node: MailboxTree
    let title: String
    let state: MailSidebarState
    let model: MailModel

    private var expanded: Binding<Bool> {
        Binding(get: { state.isExpanded(node.id) }, set: { model.setMailboxExpanded(node.id, $0) })
    }

    var body: some View {
        VStack(spacing: 0) {
            if let box = node.mailbox {
                MailSidebarMailbox(box: box, title: title, state: state, model: model, expanded: node.children.isEmpty ? nil : expanded)
            } else if !node.children.isEmpty {
                MailSidebarRow(title: title, symbol: "folder", expanded: expanded) { expanded.wrappedValue.toggle() }
            }
            if !node.children.isEmpty && expanded.wrappedValue {
                VStack(spacing: 0) {
                    ForEach(node.children) { child in MailFolderNode(node: child, title: child.title, state: state, model: model) }
                }.padding(.leading, 12)
            }
        }
    }
}

private struct MailProviderFolders: View {
    let node: MailboxTree
    let state: MailSidebarState
    let model: MailModel

    private var expanded: Binding<Bool> {
        Binding(get: { state.groups.contains(node.id) }, set: { model.setSidebarGroupExpanded(node.id, $0) })
    }

    var body: some View {
        VStack(spacing: 0) {
            if let box = node.mailbox {
                MailSidebarMailbox(box: box, title: node.title, state: state, model: model, expanded: node.children.isEmpty ? nil : expanded)
            } else {
                Button { expanded.wrappedValue.toggle() } label: {
                    HStack(spacing: 5) {
                        Text("Gmail folders")
                        Image(systemName: expanded.wrappedValue ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                        Spacer(minLength: 0)
                    }
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .padding(.leading, 31).padding(.trailing, 8).frame(height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded.wrappedValue ? "Expanded" : "Collapsed")
            }
            if expanded.wrappedValue {
                ForEach(node.children) { child in MailFolderNode(node: child, title: child.title, state: state, model: model) }
            }
        }
    }
}

/// An account's state beside its name: a small dot, or a warning sign when it needs you.
private struct MailAccountStatusMark: View {
    let mark: MailSidebarState.Account.Mark
    var body: some View {
        Group {
            if mark == .attention {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 9, weight: .semibold)).foregroundStyle(.orange)
            } else {
                Circle().fill(color).frame(width: 7, height: 7)
            }
        }
        .frame(width: 14, height: 16).contentShape(Rectangle())
    }
    private var color: Color {
        switch mark {
        case .ready: return .green
        case .syncing, .waiting: return .accentColor
        case .attention: return .orange
        case .unknown: return .secondary
        }
    }
}
