import Foundation

public struct MailNotificationMessage: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public let accountID: String
    public let sender: String
    public let subject: String
    public let receivedAt: Date
    public let isRead: Bool

    public init(id: String, accountID: String, sender: String, subject: String, receivedAt: Date, isRead: Bool) {
        self.id = id; self.accountID = accountID; self.sender = sender; self.subject = subject
        self.receivedAt = receivedAt; self.isRead = isRead
    }
}

public struct MailNotificationSettings: Codable, Equatable, Sendable {
    public var enabledAccounts: Set<String>
    public var privatePreviews: Bool
    public var unreadOnlyAccounts: Set<String>?
    public var quietStartMinute: Int?
    public var quietEndMinute: Int?

    public init(enabledAccounts: Set<String> = [], privatePreviews: Bool = true,
                quietStartMinute: Int? = nil, quietEndMinute: Int? = nil) {
        self.enabledAccounts = enabledAccounts
        self.privatePreviews = privatePreviews
        self.quietStartMinute = quietStartMinute
        self.quietEndMinute = quietEndMinute
    }

    public func validates() -> Bool {
        func valid(_ minute: Int?) -> Bool { minute == nil || (0..<24 * 60).contains(minute!) }
        return valid(quietStartMinute) && valid(quietEndMinute) && ((quietStartMinute == nil) == (quietEndMinute == nil))
    }

    public func decision(for message: MailNotificationMessage, now: Date, calendar: Calendar) -> MailNotificationDecision {
        guard enabledAccounts.contains(message.accountID) else { return .suppress(.disabledAccount) }
        if message.isRead, unreadOnlyAccounts?.contains(message.accountID) == true { return .suppress(.alreadyRead) }
        if quietHoursContain(now, calendar: calendar) { return .suppress(.quietHours) }
        return .deliver(MailNotificationNotice(source: message, privatePreview: privatePreviews))
    }

    public func quietHoursContain(_ date: Date, calendar: Calendar = .current) -> Bool {
        guard let start = quietStartMinute, let end = quietEndMinute else { return false }
        let comps = calendar.dateComponents([.hour, .minute], from: date)
        let minute = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
        if start == end { return true }
        if start < end { return (start..<end).contains(minute) }
        return minute >= start || minute < end
    }
}

public enum MailNotificationSuppression: Equatable, Sendable {
    case alreadyRead
    case disabledAccount
    case quietHours
    case initialHistory
    case duplicate
    case oldHistory
    case persistenceFailure
}

public enum MailNotificationStoreError: Error, LocalizedError, Equatable, Sendable {
    case unreadable(String)
    public var errorDescription: String? {
        if case .unreadable(let message) = self { return message }
        return nil
    }
}

public struct MailNotificationNotice: Equatable, Sendable, Identifiable {
    public let id: String
    public let accountID: String
    public let title: String
    public let message: String
    public let source: MailNotificationMessage

    public init(source: MailNotificationMessage, privatePreview: Bool) {
        id = source.id
        accountID = source.accountID
        self.source = source
        if privatePreview {
            title = "New mail"
            message = "A new message arrived"
        } else {
            title = source.sender.isEmpty ? "New mail" : source.sender
            message = source.subject.isEmpty ? "New message" : source.subject
        }
    }
}

public enum MailNotificationDecision: Equatable, Sendable {
    case deliver(MailNotificationNotice)
    case suppress(MailNotificationSuppression)
}

/// Persisted notification history. It records observations before delivery so a retry after a
/// crash cannot flood the user or repeat the same notice.
public final class MailNotificationLedger: @unchecked Sendable {
    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Jevcast/Mail/mail-notifications.json")
    }

    public struct AccountBaseline: Codable, Equatable, Sendable {
        public var establishedAt: Date
        public var messageIDs: Set<String>
        public init(establishedAt: Date, messageIDs: Set<String>) { self.establishedAt = establishedAt; self.messageIDs = messageIDs }
    }

    private struct State: Codable, Equatable, Sendable {
        var baselines: [String: AccountBaseline] = [:]
        var seen: [String: Set<String>] = [:]
    }

    public let url: URL
    public private(set) var loadError: String?
    public var persistenceError: String? { lock.withLock { lastError } }
    private var lastError: String?
    private var state: State
    private let lock = NSLock()
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    private let write: @Sendable (Data, URL) throws -> Void

    public convenience init(url: URL) {
        self.init(url: url, write: { try SecureFile.write($0, to: $1) })
    }

    init(url: URL, write: @escaping @Sendable (Data, URL) throws -> Void) {
        self.write = write
        self.url = url
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]; encoder.dateEncodingStrategy = .deferredToDate
        self.encoder = encoder
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .deferredToDate
        self.decoder = decoder
        self.loadError = nil
        if !FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path) {
            self.state = State()
        } else {
            do {
                guard let data = try SecureFile.read(url, maxBytes: SecureFile.maxJSON) else {
                    self.state = State()
                    return
                }
                try MailRulesSecureState.validateFile(url)
                let decoded = try decoder.decode(State.self, from: data)
                try Self.validate(decoded)
                self.state = decoded
            } catch {
                self.state = State()
                self.loadError = error.localizedDescription
            }
        }
    }

    /// The first observation for an account is always a baseline. Pass `initialLoad` for the first
    /// sync or for a history download, even when the store already has another account baseline.
    public func decide(_ message: MailNotificationMessage, settings: MailNotificationSettings,
                       now: Date = Date(), initialLoad: Bool = false, calendar: Calendar = .current) -> MailNotificationDecision {
        decideBatch([message], settings: settings, now: now, initialLoad: initialLoad, calendar: calendar)[0]
    }

    /// All new identities in one sync pass become durable together, before any delivery.
    public func decideBatch(_ messages: [MailNotificationMessage], settings: MailNotificationSettings,
                            now: Date = Date(), initialLoad: Bool = false, calendar: Calendar = .current) -> [MailNotificationDecision] {
        lock.lock(); defer { lock.unlock() }
        let original = state
        var changed = false
        let decisions = messages.map { message -> MailNotificationDecision in
            guard loadError == nil else { return .suppress(.persistenceFailure) }
            guard settings.enabledAccounts.contains(message.accountID) else { return .suppress(.disabledAccount) }
            guard !initialLoad, let baseline = state.baselines[message.accountID] else {
                establishBaselineLocked(accountID: message.accountID, messages: [message], at: now)
                changed = true
                return .suppress(.initialHistory)
            }
            guard !state.seen[message.accountID, default: []].contains(message.id) else { return .suppress(.duplicate) }
            state.seen[message.accountID, default: []].insert(message.id)
            changed = true
            if message.receivedAt < baseline.establishedAt { return .suppress(.oldHistory) }
            return settings.decision(for: message, now: now, calendar: calendar)
        }
        guard !changed || persistLocked() else {
            state = original
            return Array(repeating: .suppress(.persistenceFailure), count: messages.count)
        }
        return decisions
    }

    @discardableResult public func establishBaseline(accountID: String, messages: [MailNotificationMessage], at date: Date = Date()) -> Bool {
        establishBaselines([accountID: messages], at: date)
    }

    /// Include accounts with empty inboxes so their first arrival can be delivered.
    public func establishBaselines(_ batches: [String: [MailNotificationMessage]], at date: Date) -> Bool {
        guard !batches.isEmpty else { return true }
        lock.lock(); defer { lock.unlock() }
        let original = state
        for (accountID, messages) in batches {
            establishBaselineLocked(accountID: accountID, messages: messages, at: date)
        }
        guard persistLocked() else { state = original; return false }
        return true
    }

    public func reset(accountID: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        if let accountID {
            state.baselines[accountID] = nil
            state.seen[accountID] = nil
        } else { state = State() }
        _ = persistLocked()
    }

    private func establishBaselineLocked(accountID: String, messages: [MailNotificationMessage], at date: Date) {
        state.baselines[accountID] = AccountBaseline(establishedAt: date, messageIDs: Set(messages.map(\.id)))
        state.seen[accountID, default: []].formUnion(messages.map(\.id))
    }

    private func persistLocked() -> Bool {
        do {
            guard loadError == nil else { throw MailNotificationStoreError.unreadable(loadError ?? "The notification history could not be read.") }
            if FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path) {
                if let existing = try SecureFile.read(url, maxBytes: SecureFile.maxJSON) {
                    try MailRulesSecureState.validateFile(url)
                    try Self.validate(decoder.decode(State.self, from: existing))
                }
            }
            try SecureFile.ensureParents(of: url)
            try write(try encoder.encode(state), url)
            lastError = nil
            return true
        } catch {
            // A notice failure must not make mail sync fail. Crucially, callers do not emit a
            // notch alert until this write succeeds.
            lastError = error.localizedDescription
            return false
        }
    }

    private static func validate(_ state: State) throws {
        let validBaseline = state.baselines.allSatisfy { account, baseline in
            !account.isEmpty && baseline.messageIDs.allSatisfy { !$0.isEmpty }
        }
        let validSeen = state.seen.allSatisfy { account, IDs in
            !account.isEmpty && IDs.allSatisfy { !$0.isEmpty }
        }
        guard validBaseline && validSeen else {
            throw MailNotificationStoreError.unreadable("Saved notification history contains an invalid identity.")
        }
    }
}
