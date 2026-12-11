import Foundation

extension NativeMailStore {
    /// Keep searchable header fields separate from snippets, so a message preview never turns
    /// into an address list. This record is deleted with the indexed body.
    func writeSearchDetails(_ row: Int64, _ message: MIMEMessage?) throws {
        let names = message?.attachments.map(\.name) ?? []
        let headers = ["To", "Cc", "Reply-To"].compactMap { message?.header($0) }
        let terms = String((headers + names).joined(separator: "\n").prefix(64_000))
        let invitation = message?.calendarText.flatMap(CalendarInvite.parse)
        try db.run("""
            INSERT OR REPLACE INTO message_search_details
                (message_rowid, terms, invitation_uid, invitation_start, organizer, sequence, method)
                VALUES (?, ?, ?, ?, ?, ?, ?)
            """, [.int(row), .text(terms), invitation.map { .text($0.uid) } ?? .null,
                  invitation.map { .double($0.start.timeIntervalSince1970) } ?? .null,
                  invitation?.organizer.map { .text($0.address.lowercased()) } ?? .null,
                  invitation.map { .int(Int64($0.sequence)) } ?? .null,
                  invitation.map { .text($0.method.rawValue) } ?? .null])
    }

    /// A small step per batch for pre-existing, already indexed messages. No network requests,
    /// attachment retention changes, or new indexing of bodies excluded by the user's policy.
    public func upgradeSearchDetails(after cursor: Int64, limit: Int = 8) throws -> Int64? {
        let rows = try db.rows("""
            SELECT m.ROWID FROM messages m JOIN message_body_text bt ON bt.message_rowid = m.ROWID
            LEFT JOIN message_search_details d ON d.message_rowid = m.ROWID
            WHERE m.ROWID > ? AND m.has_body = 1 AND d.message_rowid IS NULL
            ORDER BY m.ROWID LIMIT ?
            """, [.int(cursor), .int(Int64(max(1, min(limit, 32))))])
        let ids = rows.compactMap { $0.first?.int }
        for id in ids {
            try Task.checkCancellation()
            guard let raw = try storedBody(id) else { continue }
            let message = MIMEMessage.parse(raw)
            try db.transaction {
                try writeSearchDetails(id, message)
                try updateSearchIndex(id)
            }
        }
        return ids.last
    }

    /// Only a matching invitation is eligible. Never answer a cancelled or ambiguous meeting.
    /// Return a row for review, never send a reply here.
    public func invitationRow(_ reference: CalendarInvitationReference, accounts: Set<String>?) throws -> Int64? {
        guard !reference.uid.isEmpty else { return nil }
        let rows = try db.rows("""
            SELECT m.ROWID, b.account, d.organizer, d.method, d.sequence, b.role
            FROM message_search_details d JOIN messages m ON m.ROWID = d.message_rowid
            JOIN mailboxes b ON b.ROWID = m.mailbox
            WHERE d.invitation_uid = ? AND abs(d.invitation_start - ?) < 1 AND m.deleted = 0
              AND d.method IN ('REQUEST', 'CANCEL') AND b.role NOT IN ('trash','junk','sent','drafts')
            ORDER BY d.sequence DESC, d.method = 'CANCEL' DESC, b.role = 'inbox' DESC, m.date_received DESC, m.ROWID DESC
            """, [.text(reference.uid), .double(reference.start.timeIntervalSince1970)])
        let matching = rows.filter { row in
            guard let account = row[1].text, accounts?.contains(account) != false, let organizer = row[2].text else { return false }
            return reference.organizer.map { $0.lowercased() == organizer } ?? true
        }
        guard Set(matching.compactMap { $0[1].text }).count == 1,
              Set(matching.compactMap { $0[2].text }).count == 1,
              let winner = matching.first else { return nil }
        return winner[0].int
    }
}
