import AppKit
import LauncherCore

/// Changes to mail go through Apple Mail, so its accounts, rules, and sync stay in charge.
/// Mail starts hidden when it is not running. Values reach the fixed scripts only as arguments.
/// With Jevcast accounts as the mail source, each change goes to `NativeMailEngine` instead, and
/// Apple Mail is never started.
enum MailActions {
    static let bundleID = "com.apple.mail"
    /// Set when you open a message in Mail itself, so Jevcast does not quit Mail after.
    static var openedByUser = false

    /// The engine for Jevcast accounts, or nil when Apple Mail is the mail source.
    private static func native(_ mailbox: MailMailbox? = nil) throws -> NativeMailEngine? {
        if let mailbox, (mailbox.serverRole != nil) != NativeMailCenter.isActive {
            throw LauncherError("The mail source changed. Nothing was changed or sent.")
        }
        guard NativeMailCenter.isActive else { return nil }
        guard let engine = NativeMailCenter.activeEngine else { throw LauncherError("Add a mail account in Settings › Mail first.") }
        return engine
    }

    /// Starts Mail hidden, without taking focus, and waits until it answers. See `MailLaunch`.
    static func ensureRunning() async throws {
        try MailIOPolicy.requireOnline()
        if NativeMailCenter.isActive { return }
        try await launcher.ensureRunning()
    }

    static func run(_ script: String, _ arguments: [String]) async throws {
        try await ensureRunning()
        guard !NativeMailCenter.isActive else { throw LauncherError("The mail source changed. Nothing was changed.") }
        _ = try await AppleScript.run(script, arguments, app: bundleID, name: "Mail", timeout: 30)
    }

    /// Runs a script that sends mail. When Mail may have sent the message, the error is `MailMaybeSentError`.
    private static func runSending(_ script: String, _ arguments: [String]) async throws {
        try await ensureRunning()
        guard !NativeMailCenter.isActive else { throw LauncherError("The mail source changed. Nothing was sent.") }
        // Nothing has reached Mail yet, so a cancel here means nothing was sent.
        try Task.checkCancellation()
        do { _ = try await AppleScript.run(script, arguments, app: bundleID, name: "Mail", timeout: 30) }
        catch { throw sendFailure(error) }
    }

    /// What a failed send script means. 1005 is an error from Mail's `send` itself. A timeout (-1712),
    /// the osascript time limit, or a cancel stops the script at a point Jevcast cannot know. In each
    /// of these cases Mail may have sent the message. Every other error, such as 1002, 1003, or 1004
    /// (an error before `send`), means that Mail did not send it.
    static func sendFailure(_ error: Error) -> Error {
        if error is CancellationError { return MailMaybeSentError() }
        guard let failure = error as? CommandRunner.Failure else { return error }
        if let code = errorNumber(failure.text), code == 1005 || code == -1712 { return MailMaybeSentError() }
        // `CommandRunner` ends a script at its time limit with this text.
        if failure.text.hasSuffix("took too long and was stopped.") { return MailMaybeSentError() }
        return error
    }

    /// The number at the end of an osascript error line, such as 1005 in "0:12: execution error: … (1005)".
    static func errorNumber(_ text: String) -> Int? {
        guard text.hasSuffix(")"), let open = text.lastIndex(of: "(") else { return nil }
        return Int(text[text.index(after: open)..<text.index(before: text.endIndex)])
    }

    /// The number of messages in Mail's Outbox: 0 when Mail is not running, nil when Mail does not
    /// answer. It never starts Mail.
    static func outboxCount() async -> Int? {
        guard !MailIOPolicy.isOffline else { return nil }
        guard AppleScript.isRunning(bundleID) else { return 0 }
        guard let output = try? await AppleScript.run(MailScripts.outboxCount, app: bundleID, name: "Mail", timeout: 15),
              let count = Int(output.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return count >= 0 ? count : nil
    }

    static func target(_ message: MailSummary, _ mailbox: MailMailbox, expectedMessageID: String? = nil) async throws -> [String] {
        try MailIOPolicy.requireOnline()
        guard !NativeMailCenter.isActive, mailbox.serverRole == nil else { throw LauncherError("The mail source changed. Nothing was changed or sent.") }
        guard case .ready(let root) = MailStore.status() else { throw LauncherError("The original message could not be verified. Nothing was changed.") }
        let source = await Task.detached { MailStore.message(root: root, mailbox: mailbox, rowID: message.rowID) }.value
        guard let source, let id = source.header("Message-ID"), !id.isEmpty,
              (source.header("Subject") ?? "") == message.subject,
              MailAddress.list(source.header("From") ?? "").first?.address.lowercased() == message.senderAddress.lowercased(),
              expectedMessageID == nil || expectedMessageID == id else {
            throw LauncherError("The original message could not be verified. Open it again before changing it.")
        }
        return [mailbox.accountID, mailbox.path, String(message.rowID), id.trimmingCharacters(in: CharacterSet(charactersIn: "<> \r\n\t"))]
    }

    /// Mail can miss a change in its first seconds after it starts, so a failed change is tried once
    /// more, in `fallback` when given: the row's own mailbox, such as Gmail's All Mail for an Inbox row.
    /// Read status belongs to the message, so either mailbox changes it on the server.
    static func setRead(_ read: Bool, _ message: MailSummary, in mailbox: MailMailbox, fallback: MailMailbox? = nil) async throws {
        if let engine = try native(mailbox) { return try await engine.setRead(message.rowID, read) }
        let value = read ? "true" : "false"
        do { try await run(MailScripts.setRead, target(message, mailbox) + [value]) }
        catch let problem as SourceProblem { throw problem }
        catch {
            try await Task.sleep(nanoseconds: 1_500_000_000)
            try await run(MailScripts.setRead, target(message, fallback ?? mailbox) + [value])
        }
    }
    /// Asks Mail to send pending changes for these accounts to their servers. Does nothing when Mail is not running.
    static func synchronize(accounts: [String]) async throws {
        try MailIOPolicy.requireOnline()
        guard !accounts.isEmpty, !NativeMailCenter.isActive, AppleScript.isRunning(bundleID) else { return }
        _ = try await AppleScript.run(MailScripts.synchronize, accounts, app: bundleID, name: "Mail", timeout: 30)
    }
    static func setFlagged(_ flagged: Bool, _ message: MailSummary, in mailbox: MailMailbox) async throws {
        if let engine = try native(mailbox) { return try await engine.setFlagged(message.rowID, flagged) }
        try await run(MailScripts.setFlagged, target(message, mailbox) + [flagged ? "true" : "false"])
    }
    /// `permanently` removes a message that is already in Trash for good, after you confirmed.
    /// Only Jevcast's own accounts do that; Apple Mail's Trash is never purged from here.
    static func delete(_ message: MailSummary, in mailbox: MailMailbox, permanently: Bool = false) async throws {
        if let engine = try native(mailbox) { return try await engine.delete(message.rowID, permanently: permanently) }
        guard mailbox.role != .trash else { throw LauncherError("This message is already in Trash. Jevcast does not delete mail permanently.") }
        guard case .ready(let root) = MailStore.status() else { throw LauncherError("The Trash mailbox could not be read. Nothing was deleted.") }
        let boxes = try await Task.detached { try MailStore.mailboxes(root: root) }.value
        let candidates = boxes.filter { $0.accountID == mailbox.accountID && $0.role == .trash }
        guard candidates.count == 1, let trash = candidates.first else { throw LauncherError("This account has no unique Trash mailbox. Nothing was deleted.") }
        try await run(MailScripts.delete, target(message, mailbox) + [trash.path])
    }
    /// The message's Message-ID in a Jevcast account, read before a move so the move can be undone.
    /// Apple Mail keeps a moved message's row, so it needs none.
    static func messageID(_ message: MailSummary, in mailbox: MailMailbox) async -> String? {
        guard let engine = try? native(mailbox) else { return nil }
        return await engine.messageID(of: message.rowID)
    }
    /// Moves a message back after a move made here. A Jevcast account finds it in `current` by its
    /// exact Message-ID, because the server gave the moved copy a new number.
    static func moveBack(_ message: MailSummary, messageID: String?, from current: MailMailbox, to original: MailMailbox) async throws {
        guard current.accountID == original.accountID else { throw LauncherError("Messages move only within one account.") }
        if let engine = try native(current) {
            guard let messageID, !messageID.isEmpty else { throw LauncherError("This message has no Message-ID, so it cannot be found again. Move it back by hand.") }
            return try await engine.moveBack(messageID: messageID, from: current.rowID, to: original.rowID)
        }
        var moved = message
        moved.mailbox = current.rowID
        try await move(moved, from: current, to: original)
    }
    static func move(_ message: MailSummary, from mailbox: MailMailbox, to destination: MailMailbox) async throws {
        guard destination.accountID == mailbox.accountID else { throw LauncherError("Messages move only within one account.") }
        if let engine = try native(mailbox) { return try await engine.move(message.rowID, to: destination.rowID) }
        try await run(MailScripts.move, target(message, mailbox) + [destination.path])
    }
    // MARK: Several messages

    /// One message of a change to several, in the mailbox it is changed in.
    typealias Item = (message: MailSummary, box: MailMailbox)

    /// Jevcast accounts change the messages together, in as few server commands as possible; Apple
    /// Mail's scripts change one at a time. Returns an error for each message that did not change.
    private static func each(_ items: [Item], together: (NativeMailEngine, [Int64]) async -> [Int64: Error],
                             one: (Item) async throws -> Void) async -> [Int64: Error] {
        var failures: [Int64: Error] = [:], rows: [Int64] = [], engine: NativeMailEngine?
        for item in items {
            do {
                if let found = try native(item.box) { engine = found; rows.append(item.message.rowID) } else { try await one(item) }
            } catch { failures[item.message.rowID] = error }
        }
        if let engine { failures.merge(await together(engine, rows)) { first, _ in first } }
        return failures
    }

    static func setRead(_ read: Bool, _ items: [Item]) async -> [Int64: Error] {
        await each(items) { await $0.setRead($1, read) } one: { try await setRead(read, $0.message, in: $0.box) }
    }
    static func setFlagged(_ flagged: Bool, _ items: [Item]) async -> [Int64: Error] {
        await each(items) { await $0.setFlagged($1, flagged) } one: { try await setFlagged(flagged, $0.message, in: $0.box) }
    }
    /// Moves messages to Trash. It never deletes for good.
    static func delete(_ items: [Item]) async -> [Int64: Error] {
        await each(items) { await $0.delete($1) } one: { try await delete($0.message, in: $0.box) }
    }
    /// Moves messages to a mailbox of their own account.
    static func move(_ items: [Item], to destination: MailMailbox) async -> [Int64: Error] {
        await each(items) { await $0.move($1, to: destination.rowID) } one: { try await move($0.message, from: $0.box, to: destination) }
    }
    /// Moves messages back together after a move made here. See `moveBack` for one.
    static func moveBack(_ items: [(snapshot: MailBulkSnapshot, current: MailMailbox, original: MailMailbox)]) async -> [Int64: Error] {
        var failures: [Int64: Error] = [:], moves: [NativeMailEngine.MoveBack] = [], rows: [String: [Int64]] = [:], engine: NativeMailEngine?
        for item in items {
            let row = item.snapshot.message.rowID
            do {
                guard let found = try native(item.current), item.current.accountID == item.original.accountID,
                      let id = item.snapshot.expectedMessageID, !id.isEmpty else {
                    try await moveBack(item.snapshot.message, messageID: item.snapshot.expectedMessageID, from: item.current, to: item.original)
                    continue
                }
                engine = found
                moves.append(.init(messageID: id, from: item.current.rowID, to: item.original.rowID)); rows[id, default: []].append(row)
            } catch { failures[row] = error }
        }
        if let engine { for (id, error) in await engine.moveBack(moves) { for row in rows[id] ?? [] { failures[row] = error } } }
        return failures
    }

    /// Apple Mail gets the text without leading white space, so Mail's copy starts with `checkText`.
    static func reply(_ message: MailSummary, in mailbox: MailMailbox, text: String, all: Bool, accountID: String, address: String,
                      attachments: [OutgoingMessage.Attachment] = [], expectedMessageID: String? = nil) async throws {
        if let engine = try native(mailbox) { _ = try await engine.reply(to: message.rowID, text: text, all: all, from: accountID, attachments: attachments, expectedMessageID: expectedMessageID); return }
        let text = MailScripts.sendingText(text)
        let stage = try MailAttachmentStaging(attachments)
        try await runSending(MailScripts.reply, target(message, mailbox, expectedMessageID: expectedMessageID)
            + [text, all ? "true" : "false", MailScripts.checkText(text), accountID, address, stage.paths.joined(separator: "\n")])
        withExtendedLifetime(stage) {}
    }
    static func forward(_ message: MailSummary, in mailbox: MailMailbox, text: String, to recipients: [String], accountID: String, address: String,
                        attachments: [OutgoingMessage.Attachment] = [], expectedMessageID: String? = nil) async throws {
        if let engine = try native(mailbox) { _ = try await engine.forward(message.rowID, text: text, to: recipients, from: accountID, attachments: attachments, expectedMessageID: expectedMessageID); return }
        let text = MailScripts.sendingText(text)
        let stage = try MailAttachmentStaging(attachments)
        try await runSending(MailScripts.forward, target(message, mailbox, expectedMessageID: expectedMessageID)
            + [text, recipients.joined(separator: "\n"), MailScripts.checkText(text), accountID, address, stage.paths.joined(separator: "\n")])
        withExtendedLifetime(stage) {}
    }
    static func send(to: [String], cc: [String], subject: String, body: String, accountID: String, address: String,
                     attachments: [OutgoingMessage.Attachment] = []) async throws {
        guard !to.isEmpty else { throw LauncherError("Add at least one recipient.") }
        if let engine = try native() { _ = try await engine.send(from: accountID, to: to, cc: cc, subject: subject, body: body, attachments: attachments); return }
        let body = MailScripts.sendingText(body)
        let stage = try MailAttachmentStaging(attachments)
        try await runSending(MailScripts.send, [to.joined(separator: "\n"), cc.joined(separator: "\n"), subject, body, MailScripts.checkText(body), accountID, address, stage.paths.joined(separator: "\n")])
        withExtendedLifetime(stage) {}
    }
    static func checkForNewMail() async throws {
        if let engine = try native() { return await engine.sync(.inboxOnly) }
        try await run(MailScripts.checkForNewMail, [])
    }
    static func openInMail(_ message: MailSummary, in mailbox: MailMailbox) async throws {
        if NativeMailCenter.isActive { throw LauncherError("Messages from Jevcast accounts open here. Apple Mail does not have them.") }
        try await run(MailScripts.open, target(message, mailbox))
    }

    /// "a@b.c, Name <d@e.f>; g@h.i" as addresses. Rejects text that is not an address.
    /// The addresses with their names, such as "Sam Lee <sam@example.com>", checked as `addresses` checks them.
    static func contacts(_ text: String) throws -> [MailContact] {
        _ = try addresses(text)
        let parts = text.replacingOccurrences(of: ";", with: ",").replacingOccurrences(of: "\n", with: ",")
        return MailAddress.list(parts).filter { !$0.address.isEmpty }.map { MailContact(name: $0.name, address: $0.address) }
    }

    static func addresses(_ text: String) throws -> [String] {
        let parts = text.replacingOccurrences(of: ";", with: ",").replacingOccurrences(of: "\n", with: ",")
        let found = MailAddress.list(parts).map(\.address).filter { !$0.isEmpty }
        for address in found where !(address.contains("@") && !address.contains(" ") && address.split(separator: "@").count == 2) {
            throw LauncherError("“\(address)” is not an email address.")
        }
        return found
    }
}

/// A send that failed during or after Mail's `send`, or timed out there: Mail may have sent the
/// message. The composer keeps the draft but says to check Sent, so the user does not send twice.
struct MailMaybeSentError: LocalizedError {
    var errorDescription: String? { "Mail may have sent this message. Check Sent before you send it again." }
}
