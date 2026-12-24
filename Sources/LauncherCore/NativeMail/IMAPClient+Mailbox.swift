import Foundation

extension IMAPClient {
    /// Every mailbox, with its special-use flags when the server sends them.
    public func listMailboxes() async throws -> [IMAPListEntry] {
        try await exclusive {
            let reply = try await execute(IMAPCommand("LIST").string("").string("*"))
            return reply.untagged.compactMap { if case .list(let entry) = $0 { return entry }; return nil }
        }
    }

    /// Selects `mailbox` and returns what SELECT reported.
    public func select(_ mailbox: String) async throws -> MailboxInfo {
        try await exclusive { try await ensureSelected(mailbox, validity: nil, fresh: true) }
    }

    /// Selects `mailbox` unless it already is. With `validity`, a mailbox the server renumbered
    /// throws, so old UIDs are never used against new messages.
    @discardableResult
    func ensureSelected(_ mailbox: String, validity: UInt32?, fresh: Bool = false) async throws -> MailboxInfo {
        if !fresh, let selected, selected.name == mailbox {
            // A selection made before sync saw the new numbering is checked again before it fails.
            if let validity, selected.uidValidity != validity { return try await ensureSelected(mailbox, validity: validity, fresh: true) }
            return selected
        }
        selected = nil
        var command = IMAPCommand("SELECT").mailbox(mailbox)
        if has("CONDSTORE") { command = command.raw("(CONDSTORE)") }
        let reply = try await execute(command)
        var info = MailboxInfo(name: mailbox, uidValidity: 0, uidNext: nil, exists: 0, highestModSeq: nil, readOnly: false)
        for data in reply.untagged {
            switch data {
            case .exists(let count): info.exists = count
            case .status(let status):
                guard let code = status.code else { continue }
                switch code.name {
                case "UIDVALIDITY": info.uidValidity = code.number.flatMap(UInt32.init(exactly:)) ?? 0
                case "UIDNEXT": info.uidNext = code.number.flatMap(UInt32.init(exactly:))
                case "HIGHESTMODSEQ": info.highestModSeq = code.number
                default: break
                }
            default: break
            }
        }
        info.readOnly = reply.status.code?.name == "READ-ONLY"
        selected = info
        if let validity, info.uidValidity != validity { throw MailError.uidValidityChanged(mailbox: mailbox) }
        return info
    }

    /// The selected mailbox's state, after the commands so far.
    public func current(_ mailbox: String) -> MailboxInfo? { selected?.name == mailbox ? selected : nil }

    /// UID FETCH in chunks. Only replies that name a UID in `set` are kept, since `n:*` also
    /// matches the highest UID when every UID is below n.
    public func fetch(uids set: IMAPSequenceSet, items: String, changedSince: UInt64? = nil,
                      in mailbox: String, validity: UInt32?) async throws -> [IMAPFetch] {
        guard !set.isEmpty else { return [] }
        var result: [IMAPFetch] = []
        for chunk in set.chunked() {
            let fetched = try await exclusive {
                try await ensureSelected(mailbox, validity: validity)
                var command = IMAPCommand("UID FETCH").raw(chunk.description).raw(items)
                if let changedSince { command = command.raw("(CHANGEDSINCE \(changedSince))") }
                return try await execute(command).untagged
            }
            for case .fetch(_, let data) in fetched { if let uid = data.uid, chunk.contains(uid) { result.append(data) } }
        }
        return result
    }

    /// UIDs from `first` up, for new mail: `first:*`, keeping only UIDs at or above `first`.
    /// With UIDONLY the top is the highest possible UID, since RFC 9586 leaves `*` unclear there.
    public func fetch(from first: UInt32, items: String, in mailbox: String, validity: UInt32?) async throws -> [IMAPFetch] {
        let fetched = try await exclusive {
            try await ensureSelected(mailbox, validity: validity)
            let top = uidOnly ? String(UInt32.max) : "*"
            return try await execute(IMAPCommand("UID FETCH").raw("\(first):\(top)").raw(items)).untagged
        }
        return fetched.compactMap { if case .fetch(_, let data) = $0, let uid = data.uid, uid >= first { return data }; return nil }
    }

    /// FETCH by message number, such as the newest 500: `exists-499:exists`. Items must include UID.
    public func fetch(sequence range: ClosedRange<UInt32>, items: String, in mailbox: String, validity: UInt32?) async throws -> [IMAPFetch] {
        let fetched = try await exclusive {
            try await ensureSelected(mailbox, validity: validity)
            guard !uidOnly else { throw MailError.unexpected("a message number with UIDONLY on") }
            return try await execute(IMAPCommand("FETCH").raw("\(range.lowerBound):\(range.upperBound)").raw(items)).untagged
        }
        return fetched.compactMap { if case .fetch(_, let data) = $0, data.uid != nil { return data }; return nil }
    }

    /// UID SEARCH with fixed criteria text from code, such as "UID 100:*" or "ALL".
    public func search(_ criteria: String, in mailbox: String, validity: UInt32?) async throws -> IMAPSequenceSet {
        try await exclusive {
            try await ensureSelected(mailbox, validity: validity)
            if has("ESEARCH") {
                let reply = try await execute(IMAPCommand("UID SEARCH").raw("RETURN (ALL)").raw(criteria))
                for case .esearch(let result) in reply.untagged { return result.all ?? IMAPSequenceSet([]) }
                return IMAPSequenceSet([])
            }
            let reply = try await execute(IMAPCommand("UID SEARCH").raw(criteria))
            // RFC 9586 does not say which reply a UIDONLY server sends, so take either.
            var numbers: [UInt32] = []
            for data in reply.untagged {
                switch data {
                case .search(let found, _): numbers += found
                case .esearch(let result): numbers += result.all?.numbers ?? []
                default: break
                }
            }
            return IMAPSequenceSet(numbers)
        }
    }

    /// Searches one bounded UID range with server-side text/flag criteria. The range is supplied
    /// by the caller so a MESSAGELIMIT server never receives an unbounded SEARCH. `text` is sent
    /// as an IMAP string/literal, not interpolated into command text.
    public func search(uids range: ClosedRange<UInt32>, text: String? = nil, unreadOnly: Bool = false,
                       flaggedOnly: Bool = false, in mailbox: String, validity: UInt32?) async throws -> IMAPSequenceSet {
        guard !range.isEmpty else { return IMAPSequenceSet([]) }
        return try await exclusive {
            try await ensureSelected(mailbox, validity: validity)
            var command = IMAPCommand("UID SEARCH")
            if has("ESEARCH") { command = command.raw("RETURN (ALL)") }
            command = command.raw("UID \(range.lowerBound):\(range.upperBound)")
            if let text, !text.isEmpty { command = command.raw("TEXT").string(text) }
            if unreadOnly { command = command.raw("UNSEEN") }
            if flaggedOnly { command = command.raw("FLAGGED") }
            let reply = try await execute(command)
            if has("ESEARCH") {
                for case .esearch(let result) in reply.untagged { return result.all ?? IMAPSequenceSet([]) }
                return IMAPSequenceSet([])
            }
            var numbers: [UInt32] = []
            for data in reply.untagged {
                switch data {
                case .search(let found, _): numbers += found
                case .esearch(let result): numbers += result.all?.numbers ?? []
                default: break
                }
            }
            return IMAPSequenceSet(numbers)
        }
    }

    /// Adds or removes flags, such as `\Seen`, without asking the server to echo them.
    public func store(uids set: IMAPSequenceSet, add: Bool, flags: [String], in mailbox: String, validity: UInt32?) async throws {
        for chunk in set.chunked() {
            try await exclusive {
                try await ensureSelected(mailbox, validity: validity)
                _ = try await execute(IMAPCommand("UID STORE").raw(chunk.description)
                    .raw((add ? "+" : "-") + "FLAGS.SILENT").raw("(" + flags.joined(separator: " ") + ")"))
            }
        }
    }

    /// Moves these messages and returns their new UIDs when the server gives them (COPYUID).
    /// Only selected UIDs may be removed. Refuse before copying when the server cannot do that.
    /// The move itself is never repeated.
    @discardableResult
    public func move(uids set: IMAPSequenceSet, to destination: String, in mailbox: String, validity: UInt32?) async throws -> IMAPCopiedUIDs? {
        guard !set.isEmpty else { return nil }
        return try await changing(mailbox, validity: validity) {
            guard selected?.readOnly != true else { throw MailError.notFound("This mailbox is read only.") }
            if has("MOVE") {
                return IMAPCopiedUIDs(try await execute(IMAPCommand("UID MOVE").raw(set.description).mailbox(destination)))
            }
            guard has("UIDPLUS") else {
                throw MailError.notFound("This server cannot safely move selected messages. It needs MOVE or UIDPLUS. Nothing was changed.")
            }
            let copied = IMAPCopiedUIDs(try await execute(IMAPCommand("UID COPY").raw(set.description).mailbox(destination)))
            _ = try await execute(IMAPCommand("UID STORE").raw(set.description).raw("+FLAGS.SILENT (\\Deleted)"))
            _ = try await execute(IMAPCommand("UID EXPUNGE").raw(set.description))
            return copied
        }
    }

    /// Removes exactly these messages for good: UID STORE \\Deleted, then UID EXPUNGE of the same
    /// UIDs, in batches inside the server's MESSAGELIMIT. Other messages marked \\Deleted stay.
    /// It needs UIDPLUS and is refused before any change without it. There is no mailbox-wide
    /// EXPUNGE or CLOSE. Not retried, so a lost reply never repeats it.
    public func deletePermanently(uids set: IMAPSequenceSet, in mailbox: String, validity: UInt32?) async throws {
        guard !set.isEmpty else { return }
        for chunk in set.chunked(maxCount: messageLimit ?? 1000) {
            try await changing(mailbox, validity: validity) {
                guard selected?.readOnly != true else { throw MailError.notFound("This mailbox is read only. Nothing was deleted.") }
                guard has("UIDPLUS") else {
                    throw MailError.notFound("This server cannot delete only selected messages. It needs UIDPLUS. Nothing was deleted.")
                }
                _ = try await execute(IMAPCommand("UID STORE").raw(chunk.description).raw("+FLAGS.SILENT (\\Deleted)"))
                _ = try await execute(IMAPCommand("UID EXPUNGE").raw(chunk.description))
            }
        }
    }

    /// Message and unread counts of every mailbox in one LIST, on a server with LIST-STATUS.
    public func listStatus() async throws -> [String: (messages: Int, unseen: Int)] {
        try await exclusive {
            let reply = try await execute(IMAPCommand("LIST").string("").string("*").raw("RETURN (STATUS (MESSAGES UNSEEN))"))
            var counts: [String: (messages: Int, unseen: Int)] = [:]
            for case .mailboxStatus(let name, let values) in reply.untagged {
                counts[name] = (Int(values["MESSAGES"] ?? 0), Int(values["UNSEEN"] ?? 0))
            }
            return counts
        }
    }

    /// One mailbox's message and unread counts, without selecting it.
    public func status(_ mailbox: String) async throws -> (messages: Int, unseen: Int) {
        try await exclusive {
            let reply = try await execute(IMAPCommand("STATUS").mailbox(mailbox).raw("(MESSAGES UNSEEN)"))
            for case .mailboxStatus(_, let values) in reply.untagged { return (Int(values["MESSAGES"] ?? 0), Int(values["UNSEEN"] ?? 0)) }
            return (0, 0)
        }
    }

    /// Adds a message to `mailbox`, such as a sent copy. Returns its UID when the server says.
    /// Not retried, so a lost reply cannot add the message twice.
    @discardableResult
    public func append(_ message: Data, to mailbox: String, flags: [String], date: Date? = nil) async throws -> UInt32? {
        try await exclusive(retry: false) {
            var command = IMAPCommand("APPEND").mailbox(mailbox).raw("(" + flags.joined(separator: " ") + ")")
            if let date { command = command.raw("\"" + IMAPDate.format(date) + "\"") }
            let reply = try await execute(command.literal(message))
            guard let code = reply.status.code, code.name == "APPENDUID", code.values.count == 2 else { return nil }
            return code.values[1].number.flatMap(UInt32.init(exactly:))
        }
    }

    /// Makes a new, empty mailbox. Not retried, so a lost reply cannot repeat it.
    public func createMailbox(_ name: String) async throws {
        try await exclusive(retry: false) { _ = try await execute(IMAPCommand("CREATE").mailbox(name)) }
    }

    /// Renames a mailbox. The server keeps its messages and renames the mailboxes inside it.
    public func renameMailbox(_ name: String, to newName: String) async throws {
        try await exclusive(retry: false) {
            _ = try await execute(IMAPCommand("RENAME").mailbox(name).mailbox(newName))
            // The server can keep the renamed mailbox open, so the next command starts afresh.
            if selected?.name == name { disconnect() }
        }
    }

    /// Removes a mailbox only when the server says it holds no messages. Otherwise nothing changes.
    public func deleteEmptyMailbox(_ name: String) async throws {
        try await exclusive(retry: false) {
            // A server can refuse to delete the mailbox this connection has open.
            if selected?.name == name { try await connect() }
            let reply = try await execute(IMAPCommand("STATUS").mailbox(name).raw("(MESSAGES)"))
            var count: UInt32?
            for case .mailboxStatus(_, let values) in reply.untagged { count = values["MESSAGES"].map { UInt32($0) } }
            guard count == 0 else {
                throw MailError.notFound("This folder still holds messages. Move or delete them first. Nothing was changed.")
            }
            _ = try await execute(IMAPCommand("DELETE").mailbox(name))
        }
    }

    public func noop() async throws {
        try await exclusive { _ = try await execute(IMAPCommand("NOOP")) }
    }
}
