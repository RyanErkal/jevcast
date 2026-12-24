import Foundation

/// Jevcast's own mail: one store and one sync per account. Changes show in the store at once and
/// go to the server right after; a change the server refuses is undone here too.
public actor NativeMailEngine {
    public nonisolated let store: NativeMailStore
    private let policy: MailSyncPolicy
    private let credential: @Sendable (NativeMailAccount) async throws -> MailCredential
    private let transport: IMAPClient.TransportFactory
    let changed: @Sendable () -> Void
    private let report: @Sendable (String, MailAccountSync.State) -> Void
    private let notice: @Sendable (String, String) -> Void
    public private(set) var accounts: [NativeMailAccount] = []
    var syncs: [String: MailAccountSync] = [:]
    /// Bodies being downloaded, by message, so opening one that is being read ahead waits for that
    /// download instead of starting another.
    private var downloads: [Int64: Download] = [:]

    /// Set for a run without a network, where nothing is ever sent.
    let offline: Bool

    public init(store: NativeMailStore, policy: MailSyncPolicy = MailSyncPolicy(), offline: Bool = MailIOPolicy.isOffline,
                credential: @escaping @Sendable (NativeMailAccount) async throws -> MailCredential,
                transport: @escaping IMAPClient.TransportFactory = IMAPClient.networkTransport,
                changed: @escaping @Sendable () -> Void = {},
                report: @escaping @Sendable (String, MailAccountSync.State) -> Void = { _, _ in },
                notice: @escaping @Sendable (String, String) -> Void = { _, _ in }) {
        self.store = store; self.policy = policy; self.offline = offline; self.credential = credential; self.transport = transport
        self.changed = changed; self.report = report; self.notice = notice
    }

    // MARK: Accounts

    /// Starts sync for new accounts, stops it for removed ones, and starts it again for changed ones.
    public func setAccounts(_ list: [NativeMailAccount]) async {
        let old = syncs
        accounts = list
        var next: [String: MailAccountSync] = [:]
        for account in list {
            if let existing = old[account.id], existing.account == account { next[account.id] = existing; continue }
            if let existing = old[account.id] { await existing.stop() }
            let sync = makeSync(account)
            // You changed the account's details, so they are tried now.
            if old[account.id] != nil { sync.gate.open() }
            next[account.id] = sync
            await sync.start()
        }
        for (id, sync) in old where next[id] == nil { await sync.stop() }
        syncs = next
    }

    /// Starts an account's sync again, such as after a new password.
    public func restart(_ id: String) async {
        guard let account = accounts.first(where: { $0.id == id }) else { return }
        await syncs[id]?.stop()
        let sync = makeSync(account)
        sync.gate.open()
        syncs[id] = sync
        await sync.start()
    }

    public func stopAll() async {
        for sync in syncs.values { await sync.stop() }
        syncs = [:]
    }

    private func makeSync(_ account: NativeMailAccount) -> MailAccountSync {
        let credential = self.credential
        let waitFile = account.provider.limitsSignIns ? store.root.appendingPathComponent(account.id + "/sign-in-wait.json") : nil
        return MailAccountSync(account: account, store: store, policy: policy, credential: { try await credential(account) },
                               transport: transport, waitFile: waitFile, changed: changed, report: report, notice: notice)
    }

    /// Checks an account's servers and sign-in without adding it, for the Add Account sheet.
    public nonisolated func verify(_ account: NativeMailAccount, credential: MailCredential) async throws {
        let sync = MailAccountSync(account: account, store: store, credential: { credential }, transport: transport)
        defer { Task { await sync.stop() } }
        try await sync.verify()
    }

    /// Removes an account's mail from this Mac. The server keeps it.
    public func removeData(for id: String) async throws {
        await syncs[id]?.stop()
        syncs[id] = nil
        try await store.removeAccount(id)
        changed()
    }

    /// After sleep: every account connects again and checks at once.
    public func wake() async {
        for sync in syncs.values { await sync.wake() }
    }

    /// Asks every account to check now, such as when the inbox opens.
    public func sync(_ request: MailSyncRequest = .inboxOnly) async {
        for sync in syncs.values { await sync.request(request) }
    }

    /// Wakes the existing retry loop without replacing connections or other accounts.
    public func syncAccount(_ id: String) async {
        await syncs[id]?.request(.everything)
    }

    /// The user's Retry Sync: also ends the wait for a server that limits sign-ins.
    public func retryAccount(_ id: String) async {
        await syncs[id]?.retryNow()
    }

    /// Reads one older batch of a mailbox when its list reaches the end of what this Mac has.
    /// Returns whether the server holds older mail still.
    public func loadOlder(_ mailboxRowID: Int64) async throws -> Bool {
        for sync in syncs.values {
            if let more = try await sync.loadOlder(mailboxRowID) { return more }
        }
        return false
    }

    // MARK: Changes

    private func target(_ rowID: Int64) async throws -> (NativeMailStore.Location, MailAccountSync) {
        guard let location = try await store.location(of: rowID) else { throw MailError.notFound("This message is no longer on this Mac.") }
        guard let sync = syncs[location.mailbox.account] else { throw MailError.notFound("This message's account is not set up.") }
        return (location, sync)
    }

    public func setRead(_ rowID: Int64, _ read: Bool) async throws {
        if let error = await setRead([rowID], read)[rowID] { throw error }
    }

    public func setFlagged(_ rowID: Int64, _ flagged: Bool) async throws {
        if let error = await setFlagged([rowID], flagged)[rowID] { throw error }
    }

    /// Each change of several messages shows at once and goes to the server together: one command
    /// for each mailbox and batch, with the accounts side by side. Returns an error for every
    /// message whose change did not happen.
    public func setRead(_ rowIDs: [Int64], _ read: Bool) async -> [Int64: Error] {
        await setFlag("\\Seen", kind: .read, read, on: rowIDs)
    }

    public func setFlagged(_ rowIDs: [Int64], _ flagged: Bool) async -> [Int64: Error] {
        await setFlag("\\Flagged", kind: .flag, flagged, on: rowIDs)
    }

    private func setFlag(_ flag: String, kind: MailOfflineActionKind, _ value: Bool, on rowIDs: [Int64]) async -> [Int64: Error] {
        var (groups, failures) = await grouped(rowIDs)
        func setLocal(_ rows: [Int64], _ value: Bool) async throws {
            if kind == .read { try await store.setLocal(rows, read: value) } else { try await store.setLocal(rows, flagged: value) }
        }
        do { try await setLocal(groups.flatMap { $0.map(\.rowID) }, value) } catch {
            for location in groups.joined() { failures[location.rowID] = error }
            return failures
        }
        changed()
        let refused = await eachGroup(groups) { sync, part in
            do { try await sync.setFlag(flag, value, at: part); return [:] } catch {
                var refused: [NativeMailStore.Location] = []
                for location in part where await !self.queueOfflineAction(for: location, kind: kind, desiredValue: value, error: error) { refused.append(location) }
                for old in [true, false] {
                    try? await setLocal(refused.filter { (kind == .read ? $0.read : $0.flagged) == old }.map(\.rowID), old)
                }
                self.changed()
                return Dictionary(uniqueKeysWithValues: refused.map { ($0.rowID, error) })
            }
        }
        return failures.merging(refused) { first, _ in first }
    }

    /// Moves a message to another mailbox of its account, such as Archive.
    public func move(_ rowID: Int64, to mailboxRowID: Int64) async throws {
        if let error = await move([rowID], to: mailboxRowID)[rowID] { throw error }
    }

    public func move(_ rowIDs: [Int64], to mailboxRowID: Int64) async -> [Int64: Error] {
        await move(rowIDs) { source in
            guard let destination = try await self.store.mailbox(mailboxRowID), destination.account == source.account else {
                throw MailError.notFound("Messages move only within one account.")
            }
            return destination
        }
    }

    /// Delete moves a message to its account's one Trash. A message already in Trash is removed for
    /// good only with `permanently`, which the app passes after you confirm; without it, it is refused.
    public func delete(_ rowID: Int64, permanently: Bool = false) async throws {
        if permanently {
            let (location, sync) = try await target(rowID)
            if try await trash(of: location.mailbox.account).rowID == location.mailbox.rowID {
                return try await deleteForGood(location, sync)
            }
        }
        if let error = await delete([rowID])[rowID] { throw error }
    }

    /// Moves messages to Trash. It never deletes for good.
    public func delete(_ rowIDs: [Int64]) async -> [Int64: Error] {
        await move(rowIDs) { source in
            let trash = try await self.trash(of: source.account)
            guard trash.rowID != source.rowID else {
                throw MailError.notFound("This message is already in Trash. Delete it again to remove it permanently.")
            }
            return trash
        }
    }

    private func trash(of account: String) async throws -> NativeMailStore.Mailbox {
        let candidates = try await store.mailboxes(account: account).filter { $0.role == .trash }
        guard candidates.count == 1, let trash = candidates.first else {
            throw MailError.notFound("Select one Trash mailbox in Settings › Mail. Nothing was deleted.")
        }
        return trash
    }

    /// Hides the rows at once and drops them after the server's move; shows them again on failure.
    /// `destination` answers for each source mailbox.
    private func move(_ rowIDs: [Int64], to destination: (NativeMailStore.Mailbox) async throws -> NativeMailStore.Mailbox) async -> [Int64: Error] {
        let (groups, unknown) = await grouped(rowIDs)
        var failures = unknown, moving: [[NativeMailStore.Location]] = [], destinations: [Int64: NativeMailStore.Mailbox] = [:]
        for group in groups {
            guard let source = group.first?.mailbox else { continue }
            do {
                let target = try await destination(source)
                if target.rowID == source.rowID { continue }
                destinations[source.rowID] = target
                moving.append(group)
            } catch { for location in group { failures[location.rowID] = error } }
        }
        do { try await store.setHidden(moving.flatMap { $0.map(\.rowID) }, true) } catch {
            for location in moving.joined() { failures[location.rowID] = error }
            return failures
        }
        changed()
        let targets = destinations
        let refused = await eachGroup(moving) { sync, part in
            guard let source = part.first?.mailbox, let destination = targets[source.rowID] else { return [:] }
            do {
                let copied = try await sync.move(part, to: destination)
                // The moved messages count into their destination's server counts.
                try? await self.store.adjustServerCounts(destination.rowID, total: part.count, unread: part.filter { !$0.read }.count)
                try await self.store.finishMove(uids: part.map(\.uid), from: source.rowID, uidValidity: source.uidValidity,
                                                to: destination.rowID, copied: copied)
                self.changed()
                return [:]
            } catch {
                var refused: [Int64: Error] = [:]
                for location in part {
                    // A queued row stays hidden while its durable action waits. A reconnect either
                    // removes it after a confirmed move or leaves it in review for your choice.
                    if let action = await self.offlineAction(for: location, kind: .move, destination: destination),
                       await self.queueOfflineAction(action, error: error) { continue }
                    refused[location.rowID] = error
                }
                try? await self.store.setHidden(Array(refused.keys), false)
                self.changed()
                return refused
            }
        }
        return failures.merging(refused) { first, _ in first }
    }

    /// The messages by the mailbox that holds them, and an error for each one that is gone.
    private func grouped(_ rowIDs: [Int64]) async -> (groups: [[NativeMailStore.Location]], failures: [Int64: Error]) {
        var groups: [[NativeMailStore.Location]] = [], place: [Int64: Int] = [:], failures: [Int64: Error] = [:]
        var seen: Set<Int64> = []
        for rowID in rowIDs where seen.insert(rowID).inserted {
            do {
                let (location, _) = try await target(rowID)
                if let index = place[location.mailbox.rowID] { groups[index].append(location) }
                else { place[location.mailbox.rowID] = groups.count; groups.append([location]) }
            } catch { failures[rowID] = error }
        }
        return (groups, failures)
    }

    /// Runs `change` for each group in batches one command can name. Accounts run side by side; one
    /// account's mailboxes take turns on its connection.
    private func eachGroup(_ groups: [[NativeMailStore.Location]],
                           _ change: @escaping @Sendable (MailAccountSync, [NativeMailStore.Location]) async -> [Int64: Error]) async -> [Int64: Error] {
        let accounts = Dictionary(grouping: groups) { $0.first?.mailbox.account ?? "" }
        return await withTaskGroup(of: [Int64: Error].self) { tasks in
            for (account, groups) in accounts {
                guard let sync = syncs[account] else {
                    tasks.addTask { Dictionary(uniqueKeysWithValues: groups.joined().map { ($0.rowID, MailError.notFound("This message's account is not set up.")) }) }
                    continue
                }
                tasks.addTask {
                    var failures: [Int64: Error] = [:]
                    for group in groups {
                        for chunk in IMAPSequenceSet(group.map(\.uid)).chunked(maxCount: MailSyncPolicy.changeBatch) {
                            failures.merge(await change(sync, group.filter { chunk.contains($0.uid) })) { first, _ in first }
                        }
                    }
                    return failures
                }
            }
            var all: [Int64: Error] = [:]
            for await failures in tasks { all.merge(failures) { first, _ in first } }
            return all
        }
    }

    /// What Empty would remove from a Trash or Junk mailbox now, for the confirmation's count.
    public func contents(of mailboxRowID: Int64) async throws -> (uids: [UInt32], validity: UInt32) {
        let (box, sync) = try await emptiable(mailboxRowID)
        return try await sync.contents(of: box)
    }

    /// Removes exactly `uids`, the list you confirmed, from a Trash or Junk mailbox for good.
    public func empty(_ mailboxRowID: Int64, uids: [UInt32], validity: UInt32) async throws {
        let (box, sync) = try await emptiable(mailboxRowID)
        try await sync.empty(box, uids: uids, validity: validity)
        try await store.remove(uids: uids, from: box.rowID, removedHere: true,
                               protectFromStaleSync: true, uidValidity: validity)
        changed()
        await sync.request(MailSyncRequest(mailboxes: [box.rowID]))
    }

    // MARK: Undo

    /// The message's Message-ID as the server gave it, read before a move so the move can be undone.
    public func messageID(of rowID: Int64) async -> String? {
        (try? await store.location(of: rowID))?.messageID
    }

    /// Moves a message back after a move made here a moment ago. It is found by its exact Message-ID.
    public func moveBack(messageID: String, from currentRowID: Int64, to originalRowID: Int64) async throws {
        if let error = await moveBack([MoveBack(row: 0, messageID: messageID, from: currentRowID, to: originalRowID)])[0] { throw error }
    }

    public struct MoveBack: Sendable {
        let row: Int64, messageID: String, current: Int64, original: Int64
        /// `row` is the row the message had before it moved. It names the message in the result, since
        /// copies in two accounts share a Message-ID.
        public init(row: Int64, messageID: String, from current: Int64, to original: Int64) {
            self.row = row; self.messageID = messageID; self.current = current; self.original = original
        }
    }

    /// Moves several back together. Returns an error for each `row` whose message did not move.
    public func moveBack(_ moves: [MoveBack]) async -> [Int64: Error] {
        var failures: [Int64: Error] = [:]
        for group in Dictionary(grouping: moves, by: { [$0.current, $0.original] }).values {
            // What is left to do: a move taken off the queue is done, also when a later one fails.
            var left = group
            do {
                guard let current = try await store.mailbox(group[0].current), let original = try await store.mailbox(group[0].original),
                      current.account == original.account, let sync = syncs[current.account] else {
                    throw MailError.notFound("The mailbox is no longer in the account. Nothing was moved.")
                }
                for move in group {
                    // A move that still waits for the server is only taken off the queue.
                    if try await store.cancelPendingMove(messageID: move.messageID, account: current.account, from: original.name, to: current.name) {
                        left.removeAll { $0.row == move.row }
                    }
                }
                guard !left.isEmpty else { continue }
                let refused = try await sync.moveBack(messageIDs: left.map(\.messageID), from: current, to: original)
                for move in left { if let error = refused[move.messageID] { failures[move.row] = error } }
            } catch { for move in left { failures[move.row] = error } }
        }
        changed()
        return failures
    }

    // MARK: Folders

    private func folder(_ rowID: Int64) async throws -> (NativeMailStore.Mailbox, MailAccountSync) {
        guard let box = try await store.mailbox(rowID) else { throw MailError.notFound("This folder is no longer in the account.") }
        guard let sync = syncs[box.account] else { throw MailError.notFound("This mailbox's account is not set up.") }
        return (box, sync)
    }

    /// A new folder at the top of the account, or inside the folder with `parent`.
    public func createFolder(_ name: String, account: String, parent: Int64? = nil) async throws {
        if let parent {
            let (box, sync) = try await folder(parent)
            try await sync.createFolder(name, under: box)
        } else {
            guard let sync = syncs[account] else { throw MailError.notFound("This account is not set up.") }
            try await sync.createFolder(name, under: nil)
        }
    }

    public func renameFolder(_ rowID: Int64, to name: String) async throws {
        let (box, sync) = try await folder(rowID)
        try await sync.renameFolder(box, to: name)
    }

    /// Removes an empty folder of your own. A folder with messages or folders inside is refused.
    public func deleteEmptyFolder(_ rowID: Int64) async throws {
        let (box, sync) = try await folder(rowID)
        try await sync.deleteEmptyFolder(box)
    }

    private func emptiable(_ rowID: Int64) async throws -> (NativeMailStore.Mailbox, MailAccountSync) {
        guard let box = try await store.mailbox(rowID), box.role == .trash || box.role == .junk else {
            throw MailError.notFound("Only Trash and Junk can be emptied. Nothing was deleted.")
        }
        guard let sync = syncs[box.account] else { throw MailError.notFound("This mailbox's account is not set up.") }
        return (box, sync)
    }

    /// Removes a message in Trash from the server for good. The row hides at once and shows again on
    /// failure; a permanent delete never waits in the offline queue.
    private func deleteForGood(_ location: NativeMailStore.Location, _ sync: MailAccountSync) async throws {
        try await store.setHidden(location.rowID, true)
        changed()
        do {
            try await sync.deletePermanently(location)
            try await store.remove(uids: [location.uid], from: location.mailbox.rowID,
                                   protectFromStaleSync: true, uidValidity: location.mailbox.uidValidity)
            changed()
        } catch {
            try? await store.setHidden(location.rowID, false)
            changed()
            throw error
        }
    }

    /// Reads a body the store lacks. True when the message now has one on this Mac.
    @discardableResult
    public func fetchBody(_ rowID: Int64) async throws -> Bool {
        if try await store.hasBody(rowID) { return true }
        try await download(rowID)
        changed()
        return true
    }

    /// Reads the body of a message beside the one on screen, so it opens at once. Only a small one,
    /// and only where the account's offline settings keep whole messages. A failure stays quiet:
    /// opening the message tries again.
    @discardableResult
    public func prefetchBody(_ rowID: Int64) async -> Bool {
        guard let location = try? await store.location(of: rowID),
              let offline = try? await store.offlinePolicy(for: location.mailbox.account), !offline.paused, offline.downloadAttachments,
              let size = try? await store.size(of: rowID), isSmall(size) else { return false }
        if (try? await store.hasBody(rowID)) == true { return true }
        return (try? await download(rowID)) != nil
    }

    /// Zero is a size the server did not give.
    private func isSmall(_ size: Int64) -> Bool { size > 0 && size <= policy.prefetchMaxSize }

    /// One body on its way, shared by everyone who asked for it.
    private final class Download {
        let task: Task<Void, Error>
        var waiting: Set<UUID> = []
        init(_ task: Task<Void, Error>) { self.task = task }
    }

    /// Joins the message's running download or starts one. Once nobody waits for it any more, a
    /// download still queued behind others is dropped; one the server is already answering finishes.
    private func download(_ rowID: Int64) async throws {
        while true {
            let running: Download
            if let known = downloads[rowID] { running = known } else {
                let (location, sync) = try await target(rowID)
                if let known = downloads[rowID] { running = known } else {
                    let store = self.store
                    running = Download(Task { try await store.saveBody(rowID, raw: try await sync.body(location)) })
                    downloads[rowID] = running
                }
            }
            let ticket = UUID()
            running.waiting.insert(ticket)
            defer { if downloads[rowID] === running { downloads[rowID] = nil } }
            do {
                return try await withTaskCancellationHandler { try await running.task.value } onCancel: { Task { await self.leave(rowID, ticket) } }
            } catch is CancellationError where !Task.isCancelled && running.task.isCancelled {
                // Others gave it up while it was queued, and this one still wants it.
                continue
            }
        }
    }

    private func leave(_ rowID: Int64, _ ticket: UUID) {
        guard let running = downloads[rowID], running.waiting.remove(ticket) != nil, running.waiting.isEmpty else { return }
        running.task.cancel()
    }

    private func original(_ rowID: Int64) async throws -> (NativeMailStore.Location, MailAccountSync, Data, MIMEMessage) {
        let (location, sync) = try await target(rowID)
        var raw = try await store.storedBody(rowID)
        if raw == nil {
            let fetched = try await sync.body(location)
            try? await store.saveBody(rowID, raw: fetched)
            raw = fetched
        }
        guard let raw, let message = MIMEMessage.parse(raw) else { throw MailError.notFound("This message could not be read.") }
        return (location, sync, raw, message)
    }

    // MARK: Sending

    /// Who a message goes to, as the composer shows it, with display names.
    public struct Recipients: Sendable, Equatable {
        public var to: [MailContact], cc: [MailContact], bcc: [MailContact]
        public init(to: [MailContact], cc: [MailContact] = [], bcc: [MailContact] = []) { self.to = to; self.cc = cc; self.bcc = bcc }
    }

    /// A new message from the explicitly selected account. `recipients`, when given, replaces `to`
    /// and `cc` and adds Bcc.
    @discardableResult
    public func send(from accountID: String, to: [String], cc: [String], subject: String, body: String,
                     html: String? = nil, attachments: [OutgoingMessage.Attachment] = [], messageID: String? = nil,
                     recipients: Recipients? = nil, inReplyTo: String? = nil,
                     references: [String] = [], sender: NativeMailSender? = nil) async throws -> MailSendReceipt {
        let sync = try sendingSync(accountID)
        let account = sync.account
        let verifiedSender = try (sender ?? .canonical(for: account)).validated(for: account)
        let chosen = recipients ?? Recipients(to: to.map { MailContact(address: $0) }, cc: cc.map { MailContact(address: $0) })
        var message = OutgoingMessage(from: verifiedSender.contact, to: chosen.to, subject: subject, body: body)
        message.cc = chosen.cc; message.bcc = chosen.bcc
        message.html = html; message.attachments = attachments
        message.inReplyTo = inReplyTo; message.references = references
        if let messageID { message.messageID = messageID }
        return try await sync.send(message, verifiedSender: verifiedSender)
    }

    /// Answers a meeting invitation: a short message to the organizer that carries the iCalendar
    /// reply. Calendar servers read the reply and record the answer.
    @discardableResult
    public func sendInvitationReply(from accountID: String, to organizer: MailContact, subject: String, body: String,
                                    calendar: String, inReplyTo: String? = nil) async throws -> MailSendReceipt {
        let sync = try sendingSync(accountID)
        let sender = try NativeMailSender.canonical(for: sync.account).validated(for: sync.account)
        var message = OutgoingMessage(from: sender.contact, to: [organizer], subject: subject, body: body)
        message.calendarReply = calendar
        if let inReplyTo, !inReplyTo.isEmpty { message.inReplyTo = inReplyTo; message.references = [inReplyTo] }
        return try await sync.send(message, verifiedSender: sender)
    }

    /// A reply. The composer's `recipients` and `subject` win over the ones worked out from the
    /// original. Without `quote`, only your text goes. `saved` is the original as the draft kept it:
    /// it answers a message moved or deleted during the undo time.
    @discardableResult
    public func reply(to rowID: Int64, text: String, all: Bool, from accountID: String, html: String? = nil,
                      attachments: [OutgoingMessage.Attachment] = [], messageID: String? = nil, expectedMessageID: String? = nil,
                      recipients: Recipients? = nil, subject: String? = nil, quote: Bool = true,
                      saved: MIMEMessage? = nil, savedDate: Date? = nil,
                      sender: NativeMailSender? = nil) async throws -> MailSendReceipt {
        let sending = try sendingSync(accountID)
        let verifiedSender = try (sender ?? .canonical(for: sending.account)).validated(for: sending.account)
        let answered = try await answered(rowID, expectedMessageID: expectedMessageID, saved: saved, savedDate: savedDate, verb: "replying")
        let original = answered.message
        // Treat the explicitly verified alias as one of this account's own addresses for Reply
        // All. Do not reject it by comparing the selected address to the canonical account email.
        let own = Set(accounts.map(\.email) + [verifiedSender.address])
        let worked = MailReplies.recipients(of: original, all: all, own: own)
        let chosen = recipients ?? Recipients(to: worked.to, cc: worked.cc)
        guard !chosen.to.isEmpty else { throw MailError.notFound("This message has no address to reply to.") }
        let sender = original.header("From") ?? ""
        let threading = MailReplies.references(of: original)
        var message = OutgoingMessage(from: verifiedSender.contact, to: chosen.to, subject: subject ?? MailReplies.replySubject(original.header("Subject") ?? ""),
                                      body: MailReplies.replyBody(text, original: original, sender: sender, date: answered.date, quote: quote))
        message.cc = chosen.cc; message.bcc = chosen.bcc
        message.inReplyTo = threading.inReplyTo
        message.references = threading.references
        message.html = (html ?? MailHTML.plain(text))
            + (quote ? MailHTML.quoted(original, attribution: MailReplies.replyAttribution(date: answered.date, sender: sender)) : "")
        message.attachments = attachments + (quote ? Self.inlineAttachments(original) : [])
        if let messageID { message.messageID = messageID }
        let receipt = try await sending.send(message, verifiedSender: verifiedSender)
        if let location = answered.location, let sync = answered.sync { try? await sync.setFlag("\\Answered", true, at: location) }
        return receipt
    }

    /// A forward: your text, the original's headers and HTML, and its attachments one by one.
    @discardableResult
    public func forward(_ rowID: Int64, text: String, to: [String], from accountID: String, html: String? = nil,
                        attachments: [OutgoingMessage.Attachment] = [], messageID: String? = nil, expectedMessageID: String? = nil,
                        recipients: Recipients? = nil, subject: String? = nil, saved: MIMEMessage? = nil, savedDate: Date? = nil,
                        savedAttachments: [OutgoingMessage.Attachment]? = nil,
                        sender: NativeMailSender? = nil) async throws -> MailSendReceipt {
        let sending = try sendingSync(accountID)
        let verifiedSender = try (sender ?? .canonical(for: sending.account)).validated(for: sending.account)
        let answered = try await answered(rowID, expectedMessageID: expectedMessageID, saved: saved, savedDate: savedDate, verb: "forwarding")
        let original = answered.message
        let chosen = recipients ?? Recipients(to: to.map { MailContact(address: $0) })
        guard !chosen.to.isEmpty else { throw MailError.notFound("Add at least one recipient.") }
        let files = answered.raw.map(MIMEMessage.files)?.map { OutgoingMessage.Attachment(filename: $0.name, mimeType: $0.mimeType, data: $0.data) }
            ?? savedAttachments ?? []
        // A file the forward cannot carry must not vanish without a word.
        guard files.count >= original.attachments.count else {
            throw MailError.notFound("The original message moved before it could be forwarded with its attachments. Open it again and forward it.")
        }
        var message = OutgoingMessage(from: verifiedSender.contact, to: chosen.to, subject: subject ?? MailReplies.forwardSubject(original.header("Subject") ?? ""),
                                      body: MailReplies.forwardBody(text, original: original, date: answered.date))
        message.cc = chosen.cc; message.bcc = chosen.bcc
        message.html = (html ?? MailHTML.plain(text)) + MailHTML.forwarded(original, date: MailReplies.attribution(answered.date))
        message.attachments = attachments + Self.inlineAttachments(original)
            + files
        if let messageID { message.messageID = messageID }
        return try await sending.send(message, verifiedSender: verifiedSender)
    }

    /// The message being answered: from this Mac and its server, or, once it left this Mac, the copy
    /// the draft kept. A message that changed under its row is refused.
    private func answered(_ rowID: Int64, expectedMessageID: String?, saved: MIMEMessage?, savedDate: Date?, verb: String) async throws
        -> (message: MIMEMessage, raw: Data?, date: Date, location: NativeMailStore.Location?, sync: MailAccountSync?) {
        if let saved, try await store.location(of: rowID) == nil {
            return (saved, nil, savedDate ?? Date(), nil, nil)
        }
        let (location, sync, raw, message) = try await original(rowID)
        if let expectedMessageID, message.header("Message-ID") != expectedMessageID {
            throw MailError.notFound("The original message changed. Open it again before \(verb).")
        }
        return (message, raw, location.date, location, sync)
    }

    private func sendingSync(_ id: String) throws -> MailAccountSync {
        guard let sync = syncs[id], accounts.contains(where: { $0.id == id }) else {
            throw MailError.notFound("The selected sending account is not available. Nothing was sent.")
        }
        return sync
    }

    func accountSync(_ id: String) throws -> MailAccountSync { try sendingSync(id) }

    private static func inlineAttachments(_ message: MIMEMessage) -> [OutgoingMessage.Attachment] {
        message.inlineImages.sorted { $0.key < $1.key }.map { id, image in
            .init(filename: "inline-image", mimeType: image.mimeType, data: image.data, contentID: id)
        }
    }
}
