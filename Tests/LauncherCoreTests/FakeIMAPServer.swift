import Foundation
@testable import LauncherCore

/// An in-memory IMAP server for tests. It answers the commands `IMAPClient` sends, keeps real
/// UIDs, flags, and mod-sequences, and pushes EXISTS to connections waiting in IDLE.
final class FakeIMAPServer: @unchecked Sendable {
    struct Message { var uid: UInt32; var flags: Set<String>; var raw: Data; var date: Date; var modSeq: UInt64 }
    final class Mailbox {
        var name: String; let attributes: [String]
        var uidValidity: UInt32; var nextUID: UInt32 = 1
        var messages: [Message] = []
        init(name: String, attributes: [String], uidValidity: UInt32) { self.name = name; self.attributes = attributes; self.uidValidity = uidValidity }
    }

    let lock = NSLock()
    var capabilities = ["IMAP4rev1", "LITERAL+", "UIDPLUS", "MOVE", "IDLE", "ESEARCH", "AUTH=PLAIN", "SASL-IR", "CONDSTORE", "ENABLE"]
    var mailboxes: [Mailbox] = []
    var password = "app-password"
    /// Answers every sign-in with this NO text, such as "[UNAVAILABLE] Try again later".
    var signInRefusal: String?
    /// Like Gmail: every message is in this conversation. Needs the X-GM-EXT-1 capability.
    var gmailThread: UInt64?
    var modSeq: UInt64 = 100
    /// Like Yahoo: without UIDONLY a mailbox shows only its newest this-many messages.
    var visibleLimit: Int?
    /// Like Yahoo's MESSAGELIMIT: a UID SEARCH that finds more is refused, a FETCH is cut short.
    var messageLimit: Int?
    /// Like Yahoo: SELECT reports HIGHESTMODSEQ without CONDSTORE, which CHANGEDSINCE still needs.
    var modSeqWithoutCondstore = false
    /// UID SEARCH criteria in order, and how many were refused for passing the limit.
    private(set) var searches: [String] = []
    private(set) var refusedSearches = 0
    /// Command names in order, such as "UID FETCH", for asserting what the client did.
    private(set) var log: [String] = []
    private(set) var connections = 0
    private var deferNextFetchResponse = false
    private var deferredFetchResponses: [(FakeIMAPTransport, String)] = []
    private var live: [WeakTransport] = []
    struct WeakTransport { weak var transport: FakeIMAPTransport? }

    init(mailboxes: [(String, [String])] = [("INBOX", []), ("Archive", ["\\Archive"]), ("Sent", ["\\Sent"]), ("Trash", ["\\Trash"])]) {
        self.mailboxes = mailboxes.enumerated().map { Mailbox(name: $0.element.0, attributes: $0.element.1, uidValidity: 1000 + UInt32($0.offset)) }
    }

    var factory: IMAPClient.TransportFactory { { [self] _, _, _ in self.connect() } }

    func connect() -> FakeIMAPTransport {
        let transport = FakeIMAPTransport(server: self)
        let refused = lock.withLock { connections += 1; live.append(WeakTransport(transport: transport)); return unreachable }
        if refused { transport.close() }
        return transport
    }

    func mailbox(_ name: String) -> Mailbox? { mailboxes.first { $0.name.caseInsensitiveCompare(name) == .orderedSame } }

    /// Adds a message as if it arrived, and tells IDLE connections.
    @discardableResult
    func deliver(to name: String, subject: String, from: String = "Sam <sam@example.com>", body: String = "Hello",
                 flags: Set<String> = [], date: Date = Date(timeIntervalSince1970: 1_790_000_000), messageID: String? = nil, inReplyTo: String? = nil) -> UInt32 {
        let raw = """
        From: \(from)\r
        To: me@example.com\r
        Subject: \(subject)\r
        Message-ID: \(messageID ?? "<\(UUID().uuidString)@example.com>")\r\(inReplyTo.map { "\nIn-Reply-To: " + $0 + "\r" } ?? "")
        Date: Tue, 29 Sep 2026 06:00:00 +0000\r
        Content-Type: text/plain; charset=utf-8\r
        \r
        \(body)\r

        """
        let (uid, idlers) = lock.withLock { () -> (UInt32, [FakeIMAPTransport]) in
            let box = mailbox(name)!
            modSeq += 1
            let uid = box.nextUID
            box.nextUID += 1
            box.messages.append(Message(uid: uid, flags: flags, raw: Data(raw.utf8), date: date, modSeq: modSeq))
            return (uid, live.compactMap(\.transport).filter { $0.isIdling(in: name) })
        }
        for transport in idlers { transport.push("* \(mailbox(name)!.messages.count) EXISTS\r\n") }
        return uid
    }

    /// Adds a message exactly as given, such as one with attachments.
    @discardableResult
    func deliverRaw(to name: String, _ raw: String, flags: Set<String> = []) -> UInt32 {
        lock.withLock {
            let box = mailbox(name)!
            modSeq += 1
            let uid = box.nextUID
            box.nextUID += 1
            box.messages.append(Message(uid: uid, flags: flags, raw: Data(raw.utf8), date: Date(timeIntervalSince1970: 1_790_000_000), modSeq: modSeq))
            return uid
        }
    }

    func setFlags(_ flags: Set<String>, uid: UInt32, in name: String) {
        lock.withLock {
            modSeq += 1
            let box = mailbox(name)!
            if let index = box.messages.firstIndex(where: { $0.uid == uid }) { box.messages[index].flags = flags; box.messages[index].modSeq = modSeq }
        }
    }

    func expungeExternally(uid: UInt32, in name: String) {
        lock.withLock { mailbox(name)!.messages.removeAll { $0.uid == uid } }
    }

    /// Leaves a gap in a mailbox's UIDs, as deleted and moved mail does on a real server.
    func skipUIDs(_ count: UInt32, in name: String) { lock.withLock { mailbox(name)!.nextUID += count } }

    /// Refuses new connections, as with no network.
    var unreachable = false
    /// Closes the connection when a move arrives, before any answer.
    var dropsMoves = false
    /// Closes every connection without a word, as a router does with an idle one.
    func dropConnections() { for transport in lock.withLock({ live.compactMap(\.transport) }) { transport.close() } }

    func record(_ name: String) { log.append(name) }
    func recordSearch(_ criteria: String, refused: Bool) { searches.append(criteria); if refused { refusedSearches += 1 } }
    func commands(_ name: String) -> Int { lock.withLock { log.filter { $0 == name }.count } }

    /// Holds one FETCH reply so a test can interleave a stale sync read with an action connection.
    func holdNextFetchResponse() { lock.withLock { deferNextFetchResponse = true } }

    /// Called by a transport while the server lock is held.
    func deferFetchResponse(_ response: String, from transport: FakeIMAPTransport) -> Bool {
        guard deferNextFetchResponse else { return false }
        deferNextFetchResponse = false
        deferredFetchResponses.append((transport, response))
        return true
    }

    func releaseFetchResponses() {
        let responses = lock.withLock { () -> [(FakeIMAPTransport, String)] in
            defer { deferredFetchResponses.removeAll() }
            return deferredFetchResponses
        }
        for (transport, response) in responses { transport.push(response) }
    }
}

/// One client connection to `FakeIMAPServer`.
final class FakeIMAPTransport: MailTransport, @unchecked Sendable {
    private let server: FakeIMAPServer
    private var input: [UInt8] = []
    private var output: [UInt8] = []
    private var readers: [CheckedContinuation<Data, Error>] = []
    private var closed = false
    private var selected: FakeIMAPServer.Mailbox?
    private var idleTag: String?
    private var sentGoAhead = false
    private var uidOnly = false
    private var lock: NSLock { server.lock }

    init(server: FakeIMAPServer) {
        self.server = server
        output = Array("* OK [CAPABILITY \(server.capabilities.joined(separator: " "))] Fake ready\r\n".utf8)
    }

    func isIdling(in name: String) -> Bool { idleTag != nil && selected?.name.caseInsensitiveCompare(name) == .orderedSame }

    func write(_ data: Data) async throws {
        let wake: [CheckedContinuation<Data, Error>] = try lock.withLock {
            guard !closed else { throw MailTransportError.closed }
            input += data
            process()
            return takeReaders()
        }
        deliver(wake)
    }

    func read(timeout: TimeInterval) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let ready: Data? = lock.withLock {
                if closed { return nil }
                if !output.isEmpty { defer { output = [] }; return Data(output) }
                readers.append(continuation)
                return Data()
            }
            if let ready, !ready.isEmpty { continuation.resume(returning: ready) }
            else if ready == nil { continuation.resume(throwing: MailTransportError.closed) }
        }
    }

    func startTLS() async throws {}

    func close() {
        let waiting: [CheckedContinuation<Data, Error>] = lock.withLock { closed = true; defer { readers = [] }; return readers }
        for reader in waiting { reader.resume(throwing: MailTransportError.closed) }
    }

    /// Server-initiated data, such as EXISTS during IDLE.
    func push(_ text: String) {
        let wake: [CheckedContinuation<Data, Error>] = lock.withLock { output += Array(text.utf8); return takeReaders() }
        deliver(wake)
    }

    private func takeReaders() -> [CheckedContinuation<Data, Error>] {
        guard !output.isEmpty, !readers.isEmpty else { return [] }
        defer { readers = [] }
        return readers
    }

    private func deliver(_ wake: [CheckedContinuation<Data, Error>]) {
        guard let first = wake.first else { return }
        let data: Data = lock.withLock { defer { output = [] }; return Data(output) }
        first.resume(returning: data)
    }

    private func send(_ text: String) { output += Array(text.utf8) }

    // MARK: Commands (called with the lock held)

    private func process() {
        while true {
            if let tag = idleTag {
                guard let lf = input.firstIndex(of: 0x0A) else { return }
                let line = String(decoding: input[0..<lf], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                input.removeSubrange(0...lf)
                if line.uppercased() == "DONE" { idleTag = nil; send("\(tag) OK IDLE done\r\n") }
                continue
            }
            var framer = IMAPFramer()
            framer.append(Data(input))
            guard let command = try? framer.next() else {
                // A synchronizing literal waits for the go-ahead.
                if !sentGoAhead, let text = String(bytes: input, encoding: .utf8), text.range(of: #"\{\d+\}\r\n$"#, options: .regularExpression) != nil {
                    sentGoAhead = true
                    send("+ Ready\r\n")
                }
                return
            }
            sentGoAhead = false
            input.removeFirst(command.count)
            handle(command)
        }
    }

    private func handle(_ bytes: [UInt8]) {
        var parser = IMAPParser(bytes: bytes)
        let tag = parser.word()
        var values: [IMAPValue] = []
        while let value = (try? parser.nextArgument()) ?? nil { values.append(value) }
        guard let first = values.first?.text?.uppercased() else { send("\(tag) BAD empty\r\n"); return }
        var name = first
        var args = Array(values.dropFirst())
        if name == "UID", let second = args.first?.text?.uppercased() { name = "UID " + second; args.removeFirst() }
        server.record(name)
        switch name {
        case "CAPABILITY": send("* CAPABILITY \(server.capabilities.joined(separator: " "))\r\n\(tag) OK done\r\n")
        case "ENABLE":
            let asked = args.compactMap(\.text).map { $0.uppercased() }.filter(server.capabilities.contains)
            if asked.contains("UIDONLY") { uidOnly = true }
            send("* ENABLED \(asked.joined(separator: " "))\r\n\(tag) OK enabled\r\n")
        case "NOOP": send("\(tag) OK noop\r\n")
        case "LOGOUT": send("* BYE bye\r\n\(tag) OK logout\r\n")
        case "AUTHENTICATE" where server.signInRefusal != nil, "LOGIN" where server.signInRefusal != nil: send("\(tag) NO \(server.signInRefusal ?? "")\r\n")
        case "AUTHENTICATE":
            let payload = args.count > 1 ? Data(base64Encoded: args[1].text ?? "") : nil
            let parts = payload.map { String(decoding: $0, as: UTF8.self).split(separator: "\u{0}", omittingEmptySubsequences: false) } ?? []
            if parts.count == 3, parts[2] == server.password { send("\(tag) OK [CAPABILITY \(server.capabilities.joined(separator: " "))] signed in\r\n") }
            else { send("\(tag) NO [AUTHENTICATIONFAILED] Invalid credentials\r\n") }
        case "LOGIN":
            if args.count == 2, args[1].text == server.password { send("\(tag) OK signed in\r\n") } else { send("\(tag) NO [AUTHENTICATIONFAILED] bad\r\n") }
        case "LIST":
            let withStatus = server.capabilities.contains("LIST-STATUS") && args.contains { $0.text?.uppercased() == "RETURN" }
            for box in server.mailboxes {
                send("* LIST (\\HasNoChildren\(box.attributes.map { " " + $0 }.joined())) \"/\" \"\(box.name)\"\r\n")
                if withStatus { send(status(box)) }
            }
            send("\(tag) OK list\r\n")
        case "STATUS":
            guard let name = args.first?.text, let box = server.mailbox(name) else { send("\(tag) NO no such mailbox\r\n"); return }
            send(status(box) + "\(tag) OK status\r\n")
        case "SELECT":
            guard let name = args.first?.text, let box = server.mailbox(name) else { send("\(tag) NO no such mailbox\r\n"); return }
            selected = box
            let highest = box.messages.map(\.modSeq).max() ?? server.modSeq
            send("* \(visible(box).count) EXISTS\r\n* OK [UIDVALIDITY \(box.uidValidity)] ok\r\n* OK [UIDNEXT \(box.nextUID)] ok\r\n")
            if server.capabilities.contains("CONDSTORE") || server.modSeqWithoutCondstore { send("* OK [HIGHESTMODSEQ \(highest)] ok\r\n") }
            send("\(tag) OK [READ-WRITE] selected\r\n")
        case "RENAME":
            guard args.count == 2, let name = args[0].text, let new = args[1].text, let box = server.mailbox(name) else { send("\(tag) NO rename\r\n"); return }
            box.name = new
            send("\(tag) OK renamed\r\n")
        case "DELETE":
            // Like a strict server: not the mailbox this connection has open.
            guard let name = args.first?.text, let box = server.mailbox(name), box !== selected else { send("\(tag) NO delete\r\n"); return }
            server.mailboxes.removeAll { $0 === box }
            send("\(tag) OK deleted\r\n")
        case "IDLE":
            idleTag = tag
            send("+ idling\r\n")
        case "UID SEARCH", "UID FETCH", "UID STORE", "UID MOVE", "UID COPY", "UID EXPUNGE", "FETCH", "EXPUNGE":
            guard let box = selected else { send("\(tag) BAD nothing selected\r\n"); return }
            mailboxCommand(name, tag: tag, args: args, box: box)
        case "APPEND":
            guard let name = args.first?.text, let box = server.mailbox(name), let data = args.last?.data else { send("\(tag) NO append\r\n"); return }
            let flags = Set(args.dropFirst().first?.list?.compactMap(\.text) ?? [])
            server.modSeq += 1
            let uid = box.nextUID
            box.nextUID += 1
            box.messages.append(.init(uid: uid, flags: flags, raw: data, date: Date(), modSeq: server.modSeq))
            send("\(tag) OK [APPENDUID \(box.uidValidity) \(uid)] appended\r\n")
        default: send("\(tag) BAD unknown \(name)\r\n")
        }
    }

    private func status(_ box: FakeIMAPServer.Mailbox) -> String {
        "* STATUS \"\(box.name)\" (MESSAGES \(box.messages.count) UNSEEN \(box.messages.filter { !$0.flags.contains("\\Seen") }.count))\r\n"
    }

    /// The messages this connection may see: all with UIDONLY or no limit, else the newest few.
    private func visible(_ box: FakeIMAPServer.Mailbox) -> [FakeIMAPServer.Message] {
        guard let limit = server.visibleLimit, !uidOnly else { return box.messages }
        return Array(box.messages.suffix(limit))
    }

    private func uids(_ text: String, in box: FakeIMAPServer.Mailbox) -> [UInt32] {
        let shown = visible(box)
        let highest = shown.map(\.uid).max() ?? 0
        var result: [UInt32] = []
        for part in text.split(separator: ",") {
            let ends = part.split(separator: ":").map { $0 == "*" ? highest : UInt32($0) ?? 0 }
            let low = min(ends[0], ends.last!), high = max(ends[0], ends.last!)
            result += shown.map(\.uid).filter { $0 >= low && $0 <= high }
        }
        return result
    }

    private func mailboxCommand(_ name: String, tag: String, args: [IMAPValue], box: FakeIMAPServer.Mailbox) {
        if uidOnly, name == "FETCH" || (args.first?.text?.contains("*") ?? false) {
            send("\(tag) BAD [UIDREQUIRED] Message numbers are not allowed once UIDONLY is enabled\r\n")
            return
        }
        switch name {
        case "UID SEARCH":
            var candidates = visible(box)
            if args.contains(where: { $0.text?.uppercased() == "UNSEEN" }) {
                candidates.removeAll { $0.flags.contains("\\Seen") }
            }
            if args.contains(where: { $0.text?.uppercased() == "FLAGGED" }) {
                candidates.removeAll { !$0.flags.contains("\\Flagged") }
            }
            if let textIndex = args.firstIndex(where: { $0.text?.uppercased() == "TEXT" }), textIndex + 1 < args.count,
               let text = args[textIndex + 1].text, !text.isEmpty {
                let needle = text.lowercased()
                candidates.removeAll { !String(decoding: $0.raw, as: UTF8.self).lowercased().contains(needle) }
            }
            let headers = args.indices.filter { args[$0].text?.uppercased() == "HEADER" && $0 + 2 < args.count }.compactMap { args[$0 + 2].text }
            if !headers.isEmpty {
                candidates.removeAll { message in
                    let header = String(decoding: MIMEMessage.splitHeaders(message.raw).0, as: UTF8.self)
                    return !headers.contains { header.contains($0) }
                }
            }
            var found = candidates.map(\.uid)
            if let index = args.firstIndex(where: { $0.text?.uppercased() == "UID" }), index + 1 < args.count, let set = args[index + 1].text {
                let requested = Set(uids(set, in: box))
                found.removeAll { !requested.contains($0) }
            }
            let refused = server.messageLimit.map { found.count > $0 } ?? false
            server.recordSearch(args.compactMap(\.text).joined(separator: " "), refused: refused)
            if refused { send("\(tag) NO UID SEARCH has partial results\r\n"); return }
            if args.first?.text?.uppercased() == "RETURN" {
                let set = IMAPSequenceSet(found)
                send("* ESEARCH (TAG \"\(tag)\") UID" + (set.isEmpty ? "" : " ALL \(set)") + "\r\n")
            } else {
                send("* SEARCH" + found.map { " \($0)" }.joined() + "\r\n")
            }
            send("\(tag) OK search\r\n")
        case "UID FETCH", "FETCH":
            guard let setText = args.first?.text, let items = args.dropFirst().first else { send("\(tag) BAD fetch\r\n"); return }
            let itemText = (items.list ?? [items]).compactMap(\.text).joined(separator: " ").uppercased()
            var changedSince: UInt64?
            if let last = args.last?.list, last.first?.text?.uppercased() == "CHANGEDSINCE" { changedSince = last.dropFirst().first?.number }
            if changedSince != nil, !server.capabilities.contains("CONDSTORE") { send("\(tag) BAD CHANGEDSINCE needs CONDSTORE\r\n"); return }
            var chosen: [UInt32]
            if name == "FETCH" {
                let ends = setText.split(separator: ":").compactMap { Int($0) }
                let shown = visible(box)
                chosen = (ends[0]...ends.last!).compactMap { $0 >= 1 && $0 <= shown.count ? shown[$0 - 1].uid : nil }
            } else {
                chosen = uids(setText, in: box)
            }
            if let limit = server.messageLimit { chosen = Array(chosen.prefix(limit)) }
            for (index, message) in box.messages.enumerated() where chosen.contains(message.uid) {
                if let changedSince, message.modSeq <= changedSince { continue }
                var parts = ["UID \(message.uid)", "FLAGS (\(message.flags.sorted().joined(separator: " ")))"]
                if itemText.contains("INTERNALDATE") { parts.append("INTERNALDATE \"\(IMAPDate.format(message.date))\"") }
                if itemText.contains("RFC822.SIZE") { parts.append("RFC822.SIZE \(message.raw.count)") }
                if itemText.contains("X-GM-THRID"), let thread = server.gmailThread { parts.append("X-GM-THRID \(thread)") }
                var literal: Data?
                if itemText.contains("HEADER.FIELDS") {
                    let header = MIMEMessage.splitHeaders(message.raw).0 + Data("\r\n\r\n".utf8)
                    parts.append("BODY[HEADER.FIELDS (DATE FROM)] {\(header.count)}")
                    literal = header
                } else if itemText.contains("BODY.PEEK[]") {
                    parts.append("BODY[] {\(message.raw.count)}")
                    literal = message.raw
                }
                send(uidOnly ? "* \(message.uid) UIDFETCH (" + parts.joined(separator: " ") : "* \(index + 1) FETCH (" + parts.joined(separator: " "))
                if let literal { send("\r\n"); output += Array(literal) }
                send(")\r\n")
            }
            send("\(tag) OK fetch\r\n")
            let response = String(decoding: output, as: UTF8.self)
            if server.deferFetchResponse(response, from: self) { output.removeAll() }
        case "UID STORE":
            guard args.count >= 3, let set = args[0].text, let mode = args[1].text, let flags = args[2].list?.compactMap(\.text) else { send("\(tag) BAD store\r\n"); return }
            let targets = uids(set, in: box)
            for index in box.messages.indices where targets.contains(box.messages[index].uid) {
                server.modSeq += 1
                if mode.hasPrefix("+") { box.messages[index].flags.formUnion(flags) } else { box.messages[index].flags.subtract(flags) }
                box.messages[index].modSeq = server.modSeq
            }
            send("\(tag) OK store\r\n")
        case "UID MOVE" where server.dropsMoves: closed = true
        case "UID MOVE", "UID COPY":
            guard args.count == 2, let set = args[0].text, let destinationName = args[1].text, let destination = server.mailbox(destinationName) else {
                send("\(tag) NO [TRYCREATE] no mailbox\r\n"); return
            }
            let targets = uids(set, in: box)
            var copies: [(old: UInt32, new: UInt32)] = []
            for message in box.messages where targets.contains(message.uid) {
                server.modSeq += 1
                copies.append((message.uid, destination.nextUID))
                destination.messages.append(.init(uid: destination.nextUID, flags: message.flags, raw: message.raw, date: message.date, modSeq: server.modSeq))
                destination.nextUID += 1
            }
            let code = !server.capabilities.contains("UIDPLUS") || copies.isEmpty ? ""
                : "[COPYUID \(destination.uidValidity) \(copies.map { String($0.old) }.joined(separator: ",")) \(IMAPSequenceSet(copies.map(\.new)))] "
            if name == "UID MOVE" {
                if !code.isEmpty { send("* OK \(code)moved\r\n") }
                for uid in targets {
                    if let index = box.messages.firstIndex(where: { $0.uid == uid }) {
                        box.messages.remove(at: index)
                        send(uidOnly ? "* VANISHED \(uid)\r\n" : "* \(index + 1) EXPUNGE\r\n")
                    }
                }
            }
            send("\(tag) OK \(name == "UID COPY" ? code : "")done\r\n")
        case "UID EXPUNGE", "EXPUNGE":
            let targets = name == "EXPUNGE" ? box.messages.map(\.uid) : uids(args.first?.text ?? "", in: box)
            while let index = box.messages.firstIndex(where: { targets.contains($0.uid) && $0.flags.contains("\\Deleted") }) {
                let uid = box.messages[index].uid
                box.messages.remove(at: index)
                send(uidOnly ? "* VANISHED \(uid)\r\n" : "* \(index + 1) EXPUNGE\r\n")
            }
            send("\(tag) OK expunged\r\n")
        default: send("\(tag) BAD\r\n")
        }
    }
}
