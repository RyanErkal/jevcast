import SwiftUI
import LauncherCore

extension MailStore {
    /// An explicit lookup, separate from the list. Finding Sent and older replies must
    /// never add them to the scope of a pending delete, move or other bulk operation.
    static func related(root: String, origin: MailSummary, accountID: String) throws -> [MailSummary] {
        guard !accountID.isEmpty, origin.conversation != 0, origin.conversation != origin.rowID else { return [] }
        let folders = try mailboxes(root: root).filter {
            $0.accountID == accountID && $0.inAllMail && $0.role != .drafts
        }
        guard !folders.isEmpty else { return [] }
        let scope = Set(folders.map(\.rowID))
        return try withIndex(root) { db, cols in
            guard cols.contains("conversation_id") else { return [] }
            let sql = """
                SELECT \(listColumns(cols, preview: false)) FROM messages m
                LEFT JOIN subjects s ON s.ROWID = m.subject
                LEFT JOIN addresses a ON a.ROWID = m.sender
                WHERE m.conversation_id = ? AND \(Columns(cols).deleted) = 0
                AND m.mailbox IN (\(scope.map { _ in "?" }.joined(separator: ",")))
                ORDER BY m.date_received DESC, m.ROWID DESC LIMIT 500
                """
            let rows = try db.rows(sql, [.int(origin.conversation)] + scope.map { .int($0) })
            // The provider's thread can hold separate messages, so keep the conversation the list shows.
            let found = summaries(rows)
            let thread = MailConversationGrouping.group(found.contains { $0.rowID == origin.rowID } ? found : found + [origin], accountID: { _ in accountID })
                .first { $0.messages.contains { $0.summary.rowID == origin.rowID } }
            let members = Set(thread?.messages.map(\.summary.rowID) ?? [])
            var seen: Set<String> = []
            return found.filter { members.contains($0.rowID) && seen.insert($0.messageKey).inserted }
        }
    }
}

struct MailRelatedMessages: View {
    @ObservedObject var model: MailModel
    let origin: MailSummary
    @Environment(\.dismiss) private var dismiss
    @State private var result: [MailSummary]?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Conversation across folders").font(.headline)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("Latest 500 cached messages in this account, excluding Drafts, Junk and Trash.")
                .font(.caption).foregroundStyle(.secondary)
            if let error { Text(error) }
            else if let result {
                if result.isEmpty { Text("No messages found.") }
                List(result) { row in
                    Button {
                        if model.open(row.rowID, expected: row) { dismiss() }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(row.sender).fontWeight(row.read ? .regular : .bold)
                                Spacer()
                                Text(MailDates.full(row.date)).foregroundStyle(.secondary)
                            }
                            Text(row.subject).lineLimit(1)
                            Text(model.mailbox(row.mailbox)?.path ?? "").font(.caption).foregroundStyle(.secondary)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            } else { ProgressView() }
            Spacer(minLength: 0)
        }
        .padding().frame(width: 540, height: 420)
        .task {
            guard let root = model.root, let account = model.mailbox(origin.mailbox)?.accountID else {
                error = "Mail is not available."; return
            }
            do {
                let rows = try await Task.detached(priority: .userInitiated) { [origin] in
                    try MailStore.related(root: root, origin: origin, accountID: account)
                }.value
                guard !Task.isCancelled else { return }
                result = rows
            } catch { self.error = error.localizedDescription }
        }
    }
}
