import SwiftUI
import AppKit
import Combine
import LauncherCore

/// Mail's state in the panel. Lists come from Mail's index; changes go through Apple Mail;
/// the list updates when Mail's index changes.
@MainActor
final class MailModel: ObservableObject {
    enum Place: Hashable {
        case inbox, allMail, unread, flagged, sent, drafts, outbox
        case mailbox(Int64)
    }
    enum SearchScope: String, CaseIterable { case mailbox = "This mailbox", allAccounts = "All accounts" }
    @Published var searchScope = SearchScope.mailbox { didSet { if oldValue != searchScope { reload() } } }
    @Published var favoriteMailboxKeys: Set<String> = []
    @Published var collapsedMailboxKeys: Set<String> = []
    @Published var expandedSidebarGroupKeys: Set<String> = []
    /// Account-scoped message keys that rules have snoozed. Root applies this set to Inbox and
    /// Unread pagination; the messages remain available in their own mailbox and All Mail.
    @Published var snoozedMessageKeys: Set<String> = [] {
        didSet { if oldValue != snoozedMessageKeys, place == .inbox || place == .unread { reload(keepSelection: true) } }
    }
    /// Sender addresses marked VIP. Values are normalized lowercase addresses.
    @Published var vipAddresses: Set<String> = []
    let mailDefaults: UserDefaults?
    @Published private(set) var status: MailStore.Status = .noMail
    @Published var mailboxes: [MailMailbox] = [] {
        didSet {
            mailboxIndex = Dictionary(mailboxes.map { ($0.rowID, $0) }, uniquingKeysWith: { first, _ in first })
            accountCount = Set(mailboxes.map(\.accountID)).count
            // The grouping and the row buttons read each mailbox's account and role, not its counts.
            if !Self.sameFolders(oldValue, mailboxes) { conversationCache = nil }
        }
    }
    private(set) var accountCount = 0
    private static func sameFolders(_ a: [MailMailbox], _ b: [MailMailbox]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { $0.rowID == $1.rowID && $0.url == $1.url && $0.role == $1.role }
    }
    /// Mailboxes by row ID. Rows ask for their mailbox on every redraw, so this is a lookup, not a search.
    private(set) var mailboxIndex: [Int64: MailMailbox] = [:]
    /// The list grouped into conversations. Grouping reads every loaded row, so it runs once per
    /// change of the rows, mailboxes, or learned headers, and not on every redraw.
    var conversationCache: [MailConversation]?
    /// Each list row's and each message's place in `conversationCache`, built with it.
    var conversationIndex = MailConversationIndex()
    /// Counts the groupings made, so what the list works out from them is kept until the next.
    var conversationRevision = 0
    /// The list's account names and row buttons for one grouping. See `listMetadata`.
    var listMetadataCache: MailListMetadata?
    /// How many times the list's metadata was worked out. Tests read it to see the cache is used.
    var listMetadataBuilds = 0
    @Published var place: Place = .inbox {
        didSet {
            guard oldValue != place else { return }
            selectedID = nil
            rememberPosition()
            reload()
            syncPlace()
        }
    }
    @Published var search = "" { didSet { if oldValue != search { reloadSoon() } } }
    /// Structured filters are applied to the complete source range before the visible page.
    @Published var filter = MailFilter() { didSet { if oldValue != filter { reloadSoon() } } }
    /// Web images in HTML mail. On by default; the ⋯ menu turns them off.
    @Published var loadsImages = UserDefaults.standard.object(forKey: "mailLoadsImages") as? Bool ?? true {
        didSet { UserDefaults.standard.set(loadsImages, forKey: "mailLoadsImages") }
    }
    /// True while Mail is on screen in the panel, so a message counts as read only when seen.
    /// Coming back to Mail counts the message on screen only when you chose it.
    var windowIsKey = false { didSet { if windowIsKey != oldValue { armRead() } } }
    private var readTimer: Task<Void, Never>?
    @Published var messages: [MailSummary] = [] {
        didSet {
            pageTriggerID = messages.count > 30 ? messages[messages.count - 30].rowID : messages.last?.rowID
            conversationCache = nil
        }
    }
    /// The row that asks for the next page when it appears: 30 rows before the end.
    private(set) var pageTriggerID: Int64?
    /// True while an older page may exist below the list.
    @Published var hasMore = false
    /// Empty Trash or Junk: the mailbox and exactly the messages counted, waiting for your yes.
    struct EmptyRequest: Identifiable {
        let mailbox: MailMailbox
        let uids: [UInt32]
        let validity: UInt32
        var id: Int64 { mailbox.rowID }
    }
    @Published var emptyRequest: EmptyRequest?
    @Published private(set) var preparingEmpty = false
    /// Delete All from a sender: exactly the messages counted, waiting for your yes.
    @Published var senderDeleteRequest: MailSenderDeleteRequest?
    /// The Undo note's time. It stops while the pointer is on the note.
    var undoCountdown: MailUndoCountdown?
    /// Seconds the Undo note stays. Tests make it shorter.
    var undoSeconds = MailUndoCountdown.seconds
    /// A note that the draft you closed is saved, with a button that opens it again.
    @Published var draftNote: String?
    /// The write of a draft you closed, while it runs. Quitting waits for it.
    var draftCheckpoint: Task<Void, Never>?
    var draftCheckpointTicket: UUID?
    /// The open draft is closed but kept, such as after Escape or a click on another message.
    /// It lives here so Mail opens again as you left it.
    @Published var draftSetAside = false {
        didSet {
            if !draftSetAside, draftNote != nil { draftNote = nil }
            // Kept with the draft, so after a restart a closed draft still blocks nothing.
            if oldValue != draftSetAside { persistComposition() }
        }
    }
    /// Opens the Snooze editor of the message on screen, such as with its key.
    @Published var snoozeEditorOpen = false
    /// The conversation whose quoted text shows in full, from Show Quoted Text in the ⋯ menu or
    /// ⌘K. Any other conversation starts with its quotes closed again.
    @Published var quotesShownIn: MailConversationID?
    /// The open message's scroll view, for Space and ⇧Space.
    let readerScroll = MailReaderScroll()

    /// True while a Jevcast account's server may hold older mail than this Mac has for the list.
    @Published var olderOnServer = false
    private var loadingOlder = false
    /// False when Apple Mail is not running, so new mail is not reaching its index.
    @Published private(set) var mailRunning = true
    /// True while a check for new mail you asked for runs. The sidebar's status line says "Checking…".
    @Published var checkingMail = false
    /// When Jevcast last asked Apple Mail for new mail without an error. Checks of Jevcast's own
    /// accounts never set it; their sync times are their own.
    @Published var lastAppleMailCheck: Date?

    /// A check for new mail finished at `date`. Only a check that went to Apple Mail counts.
    func recordMailCheck(at date: Date, native: Bool) {
        if !native { lastAppleMailCheck = date }
    }
    /// The message on screen. It counts as read only when you chose it: a click, the arrow keys,
    /// Return, or another action on it. The model's own selection, such as when Mail opens, after a
    /// reload, a search, or a delete, shows the message and leaves it unread.
    @Published var selectedID: Int64? {
        didSet {
            guard oldValue != selectedID else { return }
            keptUnread = nil
            loadSelected()
            armRead()
        }
    }
    /// True when you chose the message on screen or acted on it, so its read timer may run.
    private(set) var selectionIsUsers = false
    /// Multi-selection is separate from the reader's one-message selection. The set is always
    /// limited to rows currently loaded in the launcher, making Select All an explicit scope.
    @Published var selectedMessageIDs: Set<Int64> = []
    var selectionAnchorID: Int64?
    @Published var bulkResult: MailBulkResult?
    @Published var bulkBusy = false
    /// The running bulk action or bulk undo, so an Undo pressed meanwhile can wait for it.
    var bulkWork: Task<Void, Never>?
    /// Moves one message back for Undo. Tests put a fake here; nothing then reaches Mail.
    var moveBackAction: ((MailBulkSnapshot, MailMailbox, MailMailbox) async throws -> Void)?
    /// Reads rows again from Mail's index by row ID, for a check at the moment a change runs.
    /// Nil when the index cannot be read. Tests put a fake here.
    lazy var readRows: ([Int64]) async -> [MailSummary]? = { [weak self] ids in
        guard let root = self?.root else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> [MailSummary]? in
            var rows: [MailSummary] = []
            for start in stride(from: 0, to: ids.count, by: 500) {
                let chunk = Array(ids[start..<min(start + 500, ids.count)])
                guard let found = try? MailStore.messages(root: root, .init(mailboxes: [], rowIDs: chunk, limit: chunk.count)) else { return nil }
                rows += found
            }
            return rows
        }.value
    }
    @Published var bulkUndoAvailable = false
    /// Scheduling owns the persisted duplicate check. The default keeps existing callers safe
    /// until the schedule center installs its lookup.
    var scheduledDraftIsProtected: (UUID) -> Bool = { _ in false }
    /// The message you marked unread while it is on screen. It stays unread until you move away.
    private var keptUnread: Int64?
    /// Read changes made here, until Mail's index shows them. Mail writes the index a moment after
    /// the change, so a refresh in between must not mark the row unread again.
    private var readChanges: [Int64: (read: Bool, at: Date)] = [:]
    /// Accounts changed while the window is open, so closing asks Mail to send the changes to the server.
    private var changedAccounts: Set<String> = []
    private let setReadAction: (Bool, MailSummary, MailMailbox, MailMailbox?) async throws -> Void
    /// A message to select once the list that holds it loads, such as one picked in the launcher.
    var pending: MailSummary?
    private var pendingOpen: Int64?
    private var triedRestoration = false
    /// Counts the times Mail opened at the top. At each change the list scrolls to its first row,
    /// and the reader starts over.
    @Published private(set) var topRequest = 0
    /// Mail just opened: the first list that loads moves on to a newer message, if there is one.
    private var opensAtTop = false
    var invitationWork: Task<Void, Never>?
    private var openWork: Task<Void, Never>?
    @Published private(set) var detail: MIMEMessage? {
        didSet {
            // Read once per message, not on every redraw of the reader.
            invite = detail?.calendarText.flatMap(CalendarInvite.parse)
            unsubscribe = MailUnsubscribe(header: detail?.header("List-Unsubscribe"))
        }
    }
    /// The meeting invitation in the message on screen, when it carries one.
    private(set) var invite: CalendarInvite?
    /// How the mailing list of the message on screen can be left, when it says how.
    private(set) var unsubscribe: MailUnsubscribe?
    /// The last archive, delete, or move, while ⌘Z can still put it back. It shows as a note with Undo.
    @Published var lastChange: MailUndoableChange?
    /// What each undoable change moved, by change. It is kept apart from the Undo note, so Undo pressed
    /// while the change still runs learns which messages moved.
    var changeProgress: [UUID: [MailBulkSnapshot]] = [:]
    /// A folder to make, rename, or remove, waiting for its name or for a yes.
    @Published var folderRequest: MailFolderRequest?
    /// True while an answer to an invitation or an unsubscribe email is being sent.
    @Published var inviteBusy = false
    /// Answers sent from this Mac, by invitation: the card shows the answer after a restart too.
    @Published var inviteAnswers: [String: String] = [:]
    @Published private(set) var detailMissing = false
    @Published var banner: String?
    @Published private(set) var summary: String?

    // MARK: Compose state. MailModel+Compose.swift changes these; views only read them.

    @Published var composeWindow: MailComposeWindow?
    @Published var attachmentsLoading: [UUID: Int] = [:]
    /// The open reply, forward, or new message. Changing what it says clears the footer note and
    /// the first press of a discard.
    @Published var draft: Draft? {
        didSet {
            // A changed signature is yours from now on. Setting the draft here does not run didSet again.
            if var changed = draft, changed.releaseChangedSignature() { draft = changed }
            persistComposition()
            serverDrafts.changed(draft)
            // A new draft, or none, never starts set aside.
            if oldValue?.id != draft?.id { draftSetAside = false; draftNote = nil }
            guard oldValue?.id != draft?.id || oldValue?.fields != draft?.fields else { return }
            discardArmed = false
            if composeNote != nil { composeNote = nil }
        }
    }
    /// A note in the composer's footer, such as why Send did nothing or that Discard again discards.
    @Published var composeNote: String?
    /// Set by the first Discard or ⇧⌘⌫ on a draft with text. The second discards it.
    var discardArmed = false
    /// Counts refused new drafts and picks of the open one, so a view that hid it shows it again.
    @Published var draftNudge = 0
    /// A sent draft during its undo time. Undo brings it back; after the time it goes to Mail.
    @Published var pendingSend: Draft?
    /// Names the waiting send. A draft sent again after Undo gets a new one.
    var pendingTicket: UUID?
    /// When the waiting draft goes to Mail, for the banner's countdown.
    @Published var sendsAt: Date?
    /// Sends not finished yet: waiting for Undo or on their way to Mail.
    @Published var sendsInFlight = 0
    /// Drafts that did not go, oldest first. The banner offers Show.
    @Published var unsent: [Unsent] = [] { didSet { persistComposition() } }
    @Published var deliveries: [MailDelivery] = [] { didSet { persistComposition() } }
    @Published var repairingSentCopies: Set<UUID> = []
    @Published var senders: [MailSendingIdentity] = []
    let draftStore: MailDraftStore?
    lazy var serverDrafts = MailServerDraftCoordinator(model: self)
    @Published var persistenceProblem: String?
    /// A transient write failure can be retried. A failed initial read must never be overwritten.
    @Published var draftWriteError: String?
    var compositionRevision: UInt64 = 0
    var savedCompositionRevision: UInt64 = 0
    var autosaveDeadline: ContinuousClock.Instant?
    var persistenceWork: Task<Void, Never>?
    /// Tickets of waiting sends that Undo took back.
    var undoneSends: Set<UUID> = []
    /// The latest send. Each send waits for the one before, so waiting for this waits for all.
    var sendTask: Task<Void, Never>?
    /// The undo time of the waiting send. Cancelling it sends at once.
    var undoTimer: Task<Void, Never>?
    let sendDraft: (Draft, MailMailbox?) async throws -> Void
    let submitDraft: (Draft, MailMailbox?) async throws -> MailSubmission
    /// Seconds a sent message waits, so Undo can stop it.
    let undoDelay: TimeInterval
    /// Called when a send fails, with a note for the user. The app shows it when no mail view is on screen.
    var onSendFailure: ((String) -> Void)?
    @Published var aiWritingBusy = false

    let aiWriting: (AIWritingRequest) async throws -> AIWritingReply
    private let aiWritingAllowed: () -> Bool
    var root: String? { if case .ready(let root) = status { return root }; return nil }
    enum ServerSearch: Equatable { case available, running, more, complete, limited(String), failed(String) }
    @Published var serverSearch = ServerSearch.available
    var serverSearchWork: Task<Void, Never>?
    var serverSearchCursors: [Int64: UInt32] = [:]
    var serverSearchValidities: [Int64: UInt32] = [:]
    var serverSearchRows: [MailSummary] = []
    var fingerprint = ""
    private var poll: Task<Void, Never>?
    private(set) var isDemo = false
    private var searchWork: Task<Void, Never>?
    var loadWork: Task<Void, Never>?
    /// The newest and oldest cursors for the current list.
    var top: MailStore.Cursor?
    @Published var bottom: MailStore.Cursor?
    var loadingMore = false
    var isLoading: Bool { reloading || loadingMore || refreshing || bodySearch == .running || serverSearch == .running }
    /// The body phase of a search: off without a search, `more` when rows remain unread.
    enum BodySearch: Equatable { case off, running, more, done }
    @Published var bodySearch = BodySearch.off
    /// Where the body phase goes on: the oldest row it read.
    var bodyCursor: MailStore.Cursor?
    var reloading = false
    var refreshing = false
    /// True from the moment a new list is asked for until its first page is in. Reading the same
    /// list again leaves it off, so an empty list does not flash the loading rows at each change.
    var awaitingFirstPage = false
    private let statusProvider: @Sendable () -> MailStore.Status
    private var statusWork: Task<Void, Never>?
    private var indexIdentity: MailStore.FileIdentity?
    var mailIndexIdentity: MailStore.FileIdentity? { indexIdentity }
    /// Changes with every full reload, so late results for an older list are dropped.
    var generation = 0
    /// Stops the SQL of a list that a newer reload replaced.
    var listStop = StopFlag()
    /// The selected HTML body with its inline images already in place, prepared off the main thread.
    @Published private(set) var detailHTML: String?
    /// Parsed and prepared bodies of recent messages, most recently used last, so moving back
    /// and forth shows them at once.
    struct Body: Sendable { let message: MIMEMessage; let html: String? }
    private var bodies = MailBodyCache()
    private var selectedWork: Task<Void, Never>?
    private var neighbourWork: Task<Void, Never>?
    /// Messages removed here whose change Mail has not written to its index yet. A refresh in the
    /// meantime must not bring them back. Each stays out while its change waits behind earlier
    /// ones, such as a run of deletes, and for two minutes after it is done.
    private var removing: [Int64: Date] = [:]
    /// Mail actions run one after another, so quick deletes never race each other.
    private var actionChain: Task<Void, Never>?
    /// A test's own delete, one message at a time. Nil sends deletes to `MailActions`.
    private let deleteAction: ((MailSummary, MailMailbox, Bool) async throws -> Void)?
    /// Header metadata learned while reading a message. It is enough to refine a fallback
    /// conversation without making a network or account request.
    var conversationHeaders: [Int64: MailConversationHeader] = [:] { didSet { conversationCache = nil } }
    var conversationAttachments: Set<Int64> = [] { didSet { conversationCache = nil } }
    /// Full filtered results are cached only while a structured filter is active. Pagination
    /// slices this cache, so older matches are not lost behind the first index page.
    var activeFilterRows: [MailSummary]?
    var activeFilterMetadata: [Int64: MailFilterMessageMetadata] = [:]
    var activeFilterMetadataUnknownRows: Set<Int64> = []
    var activeFilterRecipientMetadataUnknownRows: Set<Int64> = []
    var activeFilterAttachmentMetadataUnknownRows: Set<Int64> = []
    var activeFilterOffset = 0

    init(aiWriting: @escaping (AIWritingRequest) async throws -> AIWritingReply, aiWritingAllowed: @escaping () -> Bool, statusProvider: @escaping @Sendable () -> MailStore.Status = { MailStore.status() },
         setRead: @escaping (Bool, MailSummary, MailMailbox, MailMailbox?) async throws -> Void = { try await MailActions.setRead($0, $1, in: $2, fallback: $3) },
         deleteMessage: ((MailSummary, MailMailbox, Bool) async throws -> Void)? = nil,
         sendDraft: ((Draft, MailMailbox?) async throws -> Void)? = nil,
         submitDraft: ((Draft, MailMailbox?) async throws -> MailSubmission)? = nil, undoDelay: TimeInterval = 5,
         draftStore: MailDraftStore? = MailDraftStore.standard,
         mailDefaults: UserDefaults? = MailIOPolicy.isOffline ? nil : .standard) {
        self.mailDefaults = mailDefaults
        favoriteMailboxKeys = Set(mailDefaults?.stringArray(forKey: "mailFavoriteMailboxes") ?? [])
        inviteAnswers = mailDefaults?.dictionary(forKey: "mailInviteAnswers") as? [String: String] ?? [:]
        collapsedMailboxKeys = Set(mailDefaults?.stringArray(forKey: "mailCollapsedMailboxes") ?? [])
        expandedSidebarGroupKeys = Set(mailDefaults?.stringArray(forKey: "mailExpandedSidebarGroups") ?? [])
        self.draftStore = draftStore
        self.statusProvider = statusProvider
        self.setReadAction = setRead
        self.deleteAction = deleteMessage
        self.sendDraft = sendDraft ?? { _ = try await MailModel.deliver($0, $1) }
        if let submitDraft { self.submitDraft = submitDraft }
        else if let sendDraft {
            self.submitDraft = { draft, box in try await sendDraft(draft, box); return .serverAccepted(nil) }
        } else { self.submitDraft = MailModel.deliver }
        self.undoDelay = undoDelay
        self.aiWriting = aiWriting; self.aiWritingAllowed = aiWritingAllowed
        if let draftStore {
            do {
                let stored = try draftStore.load()
                // A restored draft always counts as changed: what Jevcast filled in is not kept.
                var active = stored.active
                active?.generated = nil
                draft = active; unsent = stored.unsent; deliveries = stored.deliveries
                draftSetAside = active != nil && stored.activeSetAside == true
                // Loading already marks interrupted sends for review. Never encode and rewrite
                // an entire (possibly 100 MB) journal on the launch thread.
            } catch {
                persistenceProblem = "Saved drafts could not be read: " + error.localizedDescription
                banner = persistenceProblem
            }
        }
        // Settings › Mail writes the same default; follow it while this window exists.
        defaultsObserver = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                let stored = UserDefaults.standard.object(forKey: "mailLoadsImages") as? Bool ?? true
                if let self, self.loadsImages != stored { self.loadsImages = stored }
            }
        // Jevcast's own store says when it changes, so new mail and changes show without waiting for a poll.
        nativeObserver = NotificationCenter.default.publisher(for: NativeMailCenter.changed)
            // A long sync posts many changes. The list follows at most a few times a second, and
            // still follows while the changes keep coming.
            .throttle(for: .milliseconds(300), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] _ in
                guard let self, self.poll != nil else { return }
                self.loadSenders()
                // A change of mail source, or a first account, needs the store found again.
                if NativeMailCenter.isActive, let root = self.root, NativeMailCenter.isNativeRoot(root) {
                    // A refresh that could not start now is tried again at the next check.
                    if !self.refresh() { self.fingerprint = "" }
                } else { self.refreshStatus() }
            }
    }
    private var defaultsObserver: AnyCancellable?
    private var nativeObserver: AnyCancellable?

    var selected: MailSummary? { messages.first { $0.rowID == selectedID } }
    func mailbox(_ id: Int64) -> MailMailbox? { mailboxIndex[id] }
    /// The list's title, such as "Inbox" or a mailbox's name.
    var placeTitle: String {
        switch place {
        case .inbox: return "Inbox"
        case .allMail: return "All Mail"
        case .unread: return "Unread"
        case .flagged: return "Flagged"
        case .sent: return "Sent"
        case .drafts: return "Drafts"
        case .outbox: return "Outbox"
        case .mailbox(let id): return mailbox(id)?.name ?? "Mailbox"
        }
    }
    var inboxes: [MailMailbox] { mailboxes.filter { $0.role == .inbox } }
    var accounts: [String] { Array(Set(mailboxes.map(\.accountID))).sorted { accountTitle($0).localizedStandardCompare(accountTitle($1)) == .orderedAscending } }

    /// The account's address for headings, such as in the mailbox picker; its ID when unknown.
    func accountTitle(_ account: String) -> String {
        senders.first { $0.accountID == account }?.address ?? account
    }

    static func normalizedVIPAddress(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func isVIP(_ message: MailSummary) -> Bool {
        vipAddresses.contains(Self.normalizedVIPAddress(message.senderAddress))
    }

    /// A stable account-scoped key for snooze storage. An unresolved mailbox is deliberately
    /// kept in its own empty account scope until the index supplies the account ID.
    func snoozeKey(for message: MailSummary) -> String {
        let account = mailbox(message.mailbox)?.accountID
            ?? message.labels.lazy.compactMap { self.mailbox($0)?.accountID }.first
            ?? ""
        return account + ":" + message.messageKey
    }

    func isSnoozed(_ message: MailSummary) -> Bool {
        snoozedMessageKeys.contains(snoozeKey(for: message))
    }
    var unreadInInbox: Int { inboxes.map { $0.serverUnread ?? $0.unread }.reduce(0, +) }
    var canUseAIWriting: Bool { aiWritingAllowed() }

    // MARK: Loading

    /// Checks access, loads mailboxes, and starts watching Mail's index while the window is open.
    func start() {
        loadSenders()
        refreshStatus()
        poll?.cancel()
        poll = Task { @MainActor [weak self] in
            var ticks = 0
            while !Task.isCancelled {
                // Quick index checks at first, while Mail starts and fetches, then every 2 seconds.
                try? await Task.sleep(nanoseconds: ticks < 10 ? 1_000_000_000 : 2_000_000_000)
                guard !Task.isCancelled else { return }
                ticks += 1
                guard let self, let root = self.root else { continue }
                self.updateMailRunning()
                // Jevcast's own store announces each change, so its file is checked only as a
                // slow safety net. Apple Mail's index has no notice and is checked every time.
                let native = NativeMailCenter.isActive && NativeMailCenter.isNativeRoot(root)
                if !native || ticks % 5 == 0 || self.fingerprint.isEmpty {
                    let current = await Task.detached { MailStore.fingerprint(root: root) }.value
                    if current != self.fingerprint, self.refresh() { self.fingerprint = current }
                }
                // Mail fetches on its own timer, which can be minutes. Ask again soon after it
                // starts, then every 30 seconds while the inbox is open.
                if ticks == 5 || ticks % 15 == 0 { self.checkForNewMail() }
            }
        }
    }

    /// Closing never quits Apple Mail. Its own quit settings can permanently purge Trash.
    func stop() {
        selectedWork?.cancel(); neighbourWork?.cancel(); loadingID = nil
        invitationWork?.cancel(); invitationWork = nil
        poll?.cancel(); poll = nil; readTimer?.cancel()
        statusWork?.cancel(); statusWork = nil
        openWork?.cancel(); openWork = nil; pendingOpen = nil
        // What one visit asked for never acts on the next.
        pending = nil; opensAtTop = false
        let accounts = Array(changedAccounts)
        changedAccounts = []
        let pending = actionChain
        Task {
            await pending?.value
            if !accounts.isEmpty { try? await MailActions.synchronize(accounts: accounts) }
        }
        Task { do { try await saveCompositionAsync() } catch { banner = error.localizedDescription } }
    }

    /// Starts Apple Mail hidden, if needed, and asks it to fetch new mail. New mail reaches the
    /// index only while Mail runs.
    private func fetchNewMail() {
        // Jevcast's own accounts sync by themselves; Apple Mail is never started for them.
        if NativeMailCenter.isActive { checkForNewMail(); return }
        let wasRunning = AppleScript.isRunning(MailActions.bundleID)
        if !wasRunning { MailActions.openedByUser = false }
        checkForNewMail()
    }
    /// One "check for new mail" at a time. A failure shows once, not on every repeat.
    private var checking = false
    private var reportedCheckFailure = false
    private func checkForNewMail() {
        guard !checking else { return }
        checking = true
        Task { @MainActor [weak self] in
            let native = NativeMailCenter.isActive
            do {
                try await MailActions.checkForNewMail()
                self?.reportedCheckFailure = false
                self?.recordMailCheck(at: Date(), native: native)
            } catch {
                if self?.reportedCheckFailure == false { self?.banner = "Could not check for new mail: " + error.localizedDescription }
                self?.reportedCheckFailure = true
            }
            self?.checking = false
        }
    }

    private func updateMailRunning() {
        let running = NativeMailCenter.isActive || AppleScript.isRunning(MailActions.bundleID)
        if mailRunning != running { mailRunning = running }
    }

    /// Starts Apple Mail in the background, without taking focus, so new mail arrives.
    func openMailInBackground() {
        MailActions.openedByUser = true
        Task { @MainActor [weak self] in
            do { try await MailActions.ensureRunning(); self?.updateMailRunning(); self?.checkForNewMail() }
            catch { self?.banner = error.localizedDescription }
        }
    }

    func refreshStatus() {
        statusWork?.cancel()
        let provider = statusProvider
        let position = triedRestoration ? nil : mailDefaults?.data(forKey: MailReadingPosition.key(MailBackend.current))
            .flatMap { try? JSONDecoder().decode(MailReadingPosition.self, from: $0) }
        statusWork = Task { @MainActor [weak self] in
            let (status, restored) = await Task.detached(priority: .userInitiated) {
                let status = provider()
                if case .ready(let root) = status { return (status, position?.readPlace(root: root)) }
                return (status, nil)
            }.value
            guard !Task.isCancelled, let self else { return }
            self.statusWork = nil
            if self.status != status {
                self.listStop.stop(); self.generation += 1
                self.bodies.removeAll()
                self.conversationHeaders.removeAll(); self.conversationAttachments.removeAll()
                self.select(nil, byUser: false)
            }
            if case .ready = status, !self.triedRestoration {
                self.triedRestoration = true
                if self.root == nil, self.place == .inbox, self.search.isEmpty, self.filter.isEmpty,
                   self.pendingOpen == nil, self.invitationWork == nil, let restored {
                    self.place = restored
                }
            }
            self.status = status
            guard let root = self.root else {
                self.mailboxes = []; self.messages = []; self.hasMore = false
                self.activeFilterRows = nil; self.activeFilterMetadata.removeAll(); self.activeFilterMetadataUnknownRows.removeAll()
                self.activeFilterRecipientMetadataUnknownRows.removeAll(); self.activeFilterAttachmentMetadataUnknownRows.removeAll()
                self.activeFilterOffset = 0
                self.pendingOpen = nil
                self.loadingMore = false; self.refreshing = false; self.reloading = false; self.awaitingFirstPage = false
                return
            }
            self.fingerprint = MailStore.fingerprint(root: root)
            // An open draft's message, or one you chose while Mail opened, stays when it is on a later page.
            let draftShows = self.draft != nil && !self.draftSetAside
            self.reload(keepSelection: self.selectedID != nil && (draftShows || (self.opensAtTop && self.selectionIsUsers)))
            if let rowID = self.pendingOpen { self.pendingOpen = nil; self.open(rowID) }
            if self.poll != nil { self.fetchNewMail() }
        }
    }

    private func reloadSoon() {
        guard !isDemo else { return }
        searchWork?.cancel()
        resetServerSearch()
        activeFilterRows = nil
        activeFilterMetadata.removeAll()
        activeFilterMetadataUnknownRows.removeAll()
        activeFilterRecipientMetadataUnknownRows.removeAll()
        activeFilterAttachmentMetadataUnknownRows.removeAll()
        activeFilterOffset = 0
        // A newer search stops the older one's query at once, then waits for typing to pause.
        listStop.stop()
        generation += 1
        loadingMore = false; refreshing = false; reloading = false
        bodySearch = .off; bodyCursor = nil
        searchWork = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            self?.reload()
        }
    }

    /// Reads the first page of the list again. The selection stays when its message is still listed.
    func reload(keepSelection: Bool = false) {
        guard !isDemo else { return }
        guard let root else { return }
        if !filter.isEmpty {
            reloadFiltered(keepSelection: keepSelection, root: root)
            return
        }
        activeFilterRows = nil
        activeFilterMetadata.removeAll()
        activeFilterMetadataUnknownRows.removeAll()
        activeFilterRecipientMetadataUnknownRows.removeAll()
        activeFilterAttachmentMetadataUnknownRows.removeAll()
        activeFilterOffset = 0
        if !keepSelection { resetServerSearch() }
        let place = self.queryPlace, search = self.search
        let keptIDs = keepSelection ? messages.map(\.rowID) : []
        loadWork?.cancel()
        listStop.stop()
        let stop = StopFlag()
        listStop = stop
        generation += 1
        loadingMore = false; refreshing = false; reloading = true
        if !keepSelection { awaitingFirstPage = true }
        bodySearch = .off; bodyCursor = nil
        // A new list may hold older server mail until its first page says. The same list read
        // again keeps its answer, so an empty mailbox does not flicker at every store change.
        if !keepSelection { olderOnServer = search.isEmpty && NativeMailCenter.activeEngine != nil }
        let generation = self.generation
        updateMailRunning()
        loadWork = Task { @MainActor [weak self] in
            let trace = PerformanceTrace.start("MailList")
            defer { PerformanceTrace.end("MailList", trace) }
            let result = await Task.detached(priority: .userInitiated) { () -> (MailStore.Page, [MailMailbox], MailStore.FileIdentity?, [Int64: MailStore.RowState])? in
                let identity = MailStore.FileIdentity(path: MailStore.indexPath(root))
                guard let boxes = try? MailStore.mailboxes(root: root) else { return nil }
                guard let page = try? MailStore.page(root: root, Self.query(place, search, boxes), stop: stop.check) else { return nil }
                guard let states = try? MailStore.states(root: root, rowIDs: keptIDs, stop: stop.check) else { return nil }
                return (page, boxes, identity, states)
            }.value
            guard !Task.isCancelled, !stop.isStopped, let self, self.generation == generation else { return }
            self.reloading = false; self.awaitingFirstPage = false
            let previous = self.selectedID
            guard let (page, boxes, identity, states) = result else {
                self.fingerprint = ""
                self.banner = "Mail's index could not be read. Try again in a moment."; return
            }
            if self.indexIdentity != identity {
                self.bodies.removeAll()
                self.conversationHeaders.removeAll(); self.conversationAttachments.removeAll()
                self.detail = nil; self.detailHTML = nil; self.detailMissing = false; self.loadingID = nil
            }
            self.indexIdentity = identity
            // Removals older than two minutes are Mail's business again.
            self.removing = self.removing.filter { Date().timeIntervalSince($0.value) < 120 }
            let scopeChanged = Self.query(place, search, self.mailboxes).mailboxes != Self.query(place, search, boxes).mailboxes
            // A message opened before the mailboxes loaded could not save its mailbox yet.
            if self.mailboxes != boxes { self.mailboxes = boxes; self.rememberPosition() }
            if scopeChanged { self.syncPlace() }
            self.confirmReads(page.messages.map { ($0.rowID, $0.read) } + states.map { ($0.key, $0.value.read) })
            let messages = page.messages.filter { self.removing[$0.rowID] == nil }
            self.top = page.first; self.bottom = page.last; self.hasMore = page.hasMore
            // A selected message on a later page stays listed, in date order, so the selection holds.
            var merged = messages
            if keepSelection, let previous, !merged.contains(where: { $0.rowID == previous }),
               let kept = Self.refreshed(self.messages, states: states, requested: Set(keptIDs), query: Self.query(place, search, boxes), selectedID: previous)
                    .first(where: { $0.rowID == previous }), let last = page.last,
               Self.isNewer(kept, than: last) == false, page.hasMore {
                merged.append(kept)
            }
            self.install(Self.merge(merged, self.serverSearchRows, query: Self.query(place, search, boxes)))
            self.finishOpeningAtTop()
            self.updateServerHistory()
            // Native FTS includes bodies in the page. Apple Mail's body matches follow separately.
            if !search.isEmpty { self.searchBodies(budget: 0.15) }
            if let pending = self.pending {
                self.pending = nil
                if !self.messages.contains(where: { $0.rowID == pending.rowID }) {
                    self.messages = Self.merge(self.messages, [pending], query: Self.query(place, search, boxes))
                }
                self.select(pending.rowID, byUser: true)
                return
            }
            if keepSelection, let previous, self.messages.contains(where: { $0.rowID == previous }) { return }
            // A message that left the list is not replaced by one that would be marked read.
            if self.selectedID == nil || !self.messages.contains(where: { $0.rowID == self.selectedID }) { self.select(self.messages.first?.rowID, byUser: false) }
        }
    }

    /// True when `message` sorts above `cursor` in the newest-first order.
    nonisolated static func isNewer(_ message: MailSummary, than cursor: MailStore.Cursor) -> Bool {
        let date = message.date.timeIntervalSince1970
        return date > cursor.date || (date == cursor.date && message.rowID > cursor.rowID)
    }

    /// Reads the next older page and adds it below the list. Called as the list nears its end.
    func loadNextPage() {
        if !filter.isEmpty {
            loadNextFilteredPage()
            return
        }
        guard let root, hasMore, !loadingMore, !reloading, !listStop.isStopped, let bottom else { return }
        loadingMore = true
        var query = Self.query(queryPlace, search, mailboxes)
        query.before = bottom
        let stop = listStop, generation = self.generation
        Task { @MainActor [weak self] in
            let page = await Task.detached(priority: .userInitiated) { try? MailStore.page(root: root, query, stop: stop.check) }.value
            guard let self, !stop.isStopped, self.generation == generation else { return }
            self.loadingMore = false
            guard let page else { return }
            self.bottom = page.last ?? self.bottom
            self.hasMore = page.hasMore
            let oldIDs = Set(self.messages.map(\.rowID))
            let added = page.messages.filter { self.removing[$0.rowID] == nil }
            self.install(Self.merge(self.messages, added, query: query))
            // A page can contain only rows already pinned by a launcher selection or reload.
            if Set(self.messages.map(\.rowID)) == oldIDs, page.hasMore {
                self.loadNextPage()
            }
        }
    }

    /// A Jevcast account reads a folder when it opens; until then the folder costs nothing.
    private func syncPlace() {
        guard !isDemo else { return }
        guard let engine = NativeMailCenter.activeEngine else { return }
        let ids = Self.query(queryPlace, search, mailboxes).mailboxes
        guard !ids.isEmpty else { return }
        Task { await engine.sync(MailSyncRequest(mailboxes: Set(ids))) }
    }

    /// Reads older mail from a Jevcast account's server once the list shows all this Mac has.
    func loadOlder() async {
        guard olderOnServer, !loadingOlder, !hasMore, search.isEmpty, let engine = NativeMailCenter.activeEngine else { return }
        loadingOlder = true
        defer { loadingOlder = false }
        let ids = Self.query(queryPlace, search, mailboxes).mailboxes, generation = self.generation
        var more = false
        do {
            for id in ids { more = try await engine.loadOlder(id) || more }
        } catch {
            guard self.generation == generation else { return }
            olderOnServer = false
            banner = "Older mail could not be read: " + error.localizedDescription
            return
        }
        guard self.generation == generation else { return }
        olderOnServer = more
        refresh()
    }

    /// Reads older rows for body matches, for about `budget` seconds or 200 matches.
    func searchBodies(budget: TimeInterval = 2) {
        guard let root, !search.isEmpty, !refreshing, bodySearch != .running, bodySearch != .done, !listStop.isStopped else { return }
        let query = Self.query(queryPlace, search, mailboxes), cursor = bodyCursor, stop = listStop, generation = self.generation
        bodySearch = .running
        Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> MailStore.BodyResult? in
                do {
                    if try MailStore.supportsIndexedSearch(root: root) {
                        return .init(messages: [], cursor: cursor, done: true)
                    }
                    return try MailStore.searchBodies(root: root, query, from: cursor, budget: budget, stop: stop.check)
                } catch { return nil }
            }.value
            guard let self, !stop.isStopped, self.generation == generation else { return }
            guard let result else { self.bodySearch = .more; return }
            self.bodyCursor = result.cursor
            self.bodySearch = result.done ? .done : .more
            let added = result.messages.filter { self.removing[$0.rowID] == nil }
            if !added.isEmpty { self.install(Self.merge(self.messages, added, query: query)) }
        }
    }

    /// Rechecks the loaded date range, including older rows that gained a mailbox label.
    @discardableResult
    func refresh() -> Bool {
        guard !reloading, !refreshing, bodySearch != .running, serverSearch != .running, !listStop.isStopped else { return false }
        if !filter.isEmpty { reload(keepSelection: true); return true }
        guard let root, let top, !messages.isEmpty else { reload(keepSelection: true); return true }
        refreshing = true
        let place = self.queryPlace, search = self.search, generation = self.generation
        let ids = messages.map(\.rowID), stop = listStop
        let identity = indexIdentity
        // Labels can change without changing date_received. Include the bottom date's ties;
        // once the list is exhausted, also check older rows that newly entered this mailbox.
        let floor = hasMore ? bottom.map { MailStore.Cursor(date: $0.date, rowID: .min) } ?? top : nil
        Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> ([MailSummary], MailStore.Cursor?, [Int64: MailStore.RowState], [MailMailbox])? in
                do {
                    guard MailStore.FileIdentity(path: MailStore.indexPath(root)) == identity else { return nil }
                    let boxes = try MailStore.mailboxes(root: root)
                    var query = Self.query(place, search, boxes)
                    query.after = floor
                    var newer: [MailSummary] = []
                    var first: MailStore.Cursor?
                    while true {
                        let page = try MailStore.page(root: root, query, stop: stop.check)
                        if first == nil { first = page.first }
                        newer += page.messages
                        guard page.hasMore, let last = page.last else { break }
                        query.before = last
                    }
                    let states = try MailStore.states(root: root, rowIDs: ids, stop: stop.check)
                    return (newer, first, states, boxes)
                } catch { return nil }
            }.value
            guard let self, !stop.isStopped, self.generation == generation else { return }
            self.refreshing = false
            guard let (newer, first, states, boxes) = result else {
                if MailStore.FileIdentity(path: MailStore.indexPath(root)) != identity { self.reload(); return }
                self.fingerprint = "" // Retry at the next poll after a transient read failure.
                return
            }
            if self.mailboxes != boxes { self.mailboxes = boxes }
            self.removing = self.removing.filter { Date().timeIntervalSince($0.value) < 120 }
            self.confirmReads(states.map { ($0.key, $0.value.read) } + newer.map { ($0.rowID, $0.read) })
            let query = Self.query(place, search, boxes)
            let kept = Self.refreshed(self.messages, states: states, requested: Set(ids), query: query, selectedID: self.selectedID)
            let added = newer.filter { self.removing[$0.rowID] == nil }
            if let first { self.top = first }
            self.install(Self.merge(kept, added, query: query))
            if !search.isEmpty {
                // A newly labelled row can match only its body, including behind the old body cursor.
                self.bodyCursor = nil; self.bodySearch = .off
                self.searchBodies(budget: 0.15)
            }
        }
        return true
    }

    nonisolated static func refreshed(_ messages: [MailSummary], states: [Int64: MailStore.RowState], requested: Set<Int64>,
                                      query: MailStore.Query, selectedID: Int64?) -> [MailSummary] {
        let allowed = Set(query.mailboxes)
        return messages.compactMap { original in
            // A page loaded during this refresh was not part of the state query.
            guard requested.contains(original.rowID) else { return original }
            guard let state = states[original.rowID] else { return nil }
            var message = original
            message.mailbox = state.mailbox; message.read = state.read; message.flagged = state.flagged; message.labels = state.labels
            let fits = !allowed.isDisjoint(with: message.mailboxes) && (!query.unreadOnly || !state.read) && (!query.flaggedOnly || state.flagged)
            return fits || message.rowID == selectedID ? message : nil
        }
    }

    nonisolated static func merge(_ existing: [MailSummary], _ incoming: [MailSummary], query: MailStore.Query) -> [MailSummary] {
        var rows: [Int64: MailSummary] = [:]
        for message in existing + incoming { rows[message.rowID] = message }
        var sorted = rows.values.sorted { isNewer($0, than: .init($1)) }
        if query.dedupe {
            var chosen: [String: MailSummary] = [:]
            for message in sorted {
                if let old = chosen[message.messageKey] {
                    if !query.preferred.isDisjoint(with: message.mailboxes), query.preferred.isDisjoint(with: old.mailboxes) { chosen[message.messageKey] = message }
                } else { chosen[message.messageKey] = message }
            }
            sorted = chosen.values.sorted { isNewer($0, than: .init($1)) }
        }
        return sorted
    }

    func install(_ fresh: [MailSummary]) {
        let old = selected
        removing = removing.filter { Date().timeIntervalSince($0.value) < 120 }
        let rows = withReadChanges(fresh).filter {
            removing[$0.rowID] == nil && (!(place == .inbox || place == .unread) || !isSnoozed($0))
        }
        if messages != rows { messages = rows }
        let hadSelection = !selectedMessageIDs.isEmpty
        let stillListed = selectedMessageIDs.intersection(rows.map(\.rowID))
        // Assigning redraws Mail, so a refresh that found nothing new assigns nothing.
        if stillListed != selectedMessageIDs { selectedMessageIDs = stillListed }
        if selectionAnchorID.map(selectedMessageIDs.contains) != true { selectionAnchorID = selectedMessageIDs.first }
        if let selectedID, let current = rows.first(where: { $0.rowID == selectedID }) {
            // The message on screen is always one of the selected rows, so ⌫ never acts on a row
            // outside what you selected.
            if !selectionHoldsFocus, let inside = rows.first(where: { selectedMessageIDs.contains($0.rowID) }) {
                select(inside.rowID, byUser: false)
                return
            }
            if old?.mailbox != current.mailbox || (detail == nil && !detailMissing && loadingID != selectedID) { loadSelected() }
            return
        }
        let replacement = old.flatMap { old in rows.first { $0.messageKey == old.messageKey } }
        if !selectedMessageIDs.isEmpty {
            // The message on screen left the list: the focus moves to a row that is still selected.
            let inside = replacement.flatMap { selectedMessageIDs.contains($0.rowID) ? $0.rowID : nil }
                ?? rows.first { selectedMessageIDs.contains($0.rowID) }?.rowID
            select(inside, byUser: false)
            return
        }
        let next = replacement?.rowID ?? rows.first?.rowID
        select(next, byUser: false)
        // Nothing selected is left: the selection is the one row on screen.
        if hadSelection, let next, let row = conversation(containing: next)?.latest.summary.rowID { selectConversationRows([row]) }
    }

    /// True when the message on screen is in the selection, or nothing is selected.
    var selectionHoldsFocus: Bool {
        guard !selectedMessageIDs.isEmpty else { return true }
        guard let selectedID, let row = conversation(containing: selectedID)?.latest.summary.rowID else { return false }
        return selectedConversationRowIDs.contains(row)
    }

    /// True when a delete for good may act on `message`: it is the message on screen, and no other
    /// row is selected. Every caller passes here, so one press never removes a row you did not choose.
    func mayDeleteForGood(_ message: MailSummary) -> Bool {
        guard message.rowID == selectedID else { return false }
        let rows = selectedConversationRowIDs
        guard !rows.isEmpty else { return true }
        return rows.count == 1 && rows.first == conversation(containing: message.rowID)?.latest.summary.rowID
    }

    /// Rows with a read change Mail's index does not show yet keep that change, for up to a minute.
    private func withReadChanges(_ rows: [MailSummary]) -> [MailSummary] {
        readChanges = readChanges.filter { Date().timeIntervalSince($0.value.at) < 60 }
        guard !readChanges.isEmpty else { return rows }
        return rows.map { row in
            guard let change = readChanges[row.rowID], change.read != row.read else { return row }
            var row = row
            row.read = change.read
            return row
        }
    }

    /// Drops read changes that rows fresh from Mail's index now show. After that the index decides,
    /// so a change made on another device shows here too.
    private func confirmReads(_ fresh: [(Int64, Bool)]) {
        guard !readChanges.isEmpty else { return }
        for (id, read) in fresh where readChanges[id]?.read == read { readChanges[id] = nil }
    }

    nonisolated static func query(_ place: Place, _ search: String, _ boxes: [MailMailbox]) -> MailStore.Query {
        let inboxes = boxes.filter { $0.role == .inbox }.map(\.rowID)
        let all = boxes.filter(\.inAllMail).map(\.rowID)
        switch place {
        case .inbox: return .init(mailboxes: inboxes, text: search)
        case .allMail: return .init(mailboxes: all, text: search, dedupe: true, preferred: Set(inboxes))
        case .unread: return .init(mailboxes: all, text: search, unreadOnly: true, dedupe: true, preferred: Set(inboxes))
        case .flagged: return .init(mailboxes: all, text: search, flaggedOnly: true, dedupe: true, preferred: Set(inboxes))
        case .sent: return .init(mailboxes: boxes.filter { $0.role == .sent }.map(\.rowID), text: search, dedupe: true)
        case .drafts: return .init(mailboxes: boxes.filter { $0.role == .drafts }.map(\.rowID), text: search, dedupe: true)
        case .outbox: return .init(mailboxes: [], rowIDs: [-1])
        case .mailbox(let id): return .init(mailboxes: [id], text: search)
        }
    }

    /// `byUser` is true for a selection you made. Only such a selection starts the read timer.
    func select(_ rowID: Int64?, byUser: Bool) {
        let unchanged = rowID == selectedID
        if byUser { selectedMessageIDs = rowID.map { [$0] } ?? [] }
        if !unchanged { selectionIsUsers = byUser }
        selectedID = rowID
        guard unchanged else { return }
        // The same row again, such as a message the list just inserted, still needs its body.
        if detail == nil, !detailMissing, loadingID != rowID { loadSelected() }
        // Picking the message on screen again, such as in the launcher, opens it.
        if byUser { keptUnread = nil; selectionIsUsers = true; armRead() }
    }

    /// You acted on the message on screen, such as scrolling it or replying: it may count as read now.
    func noteUserAction() {
        guard !selectionIsUsers, selectedID != nil else { return }
        selectionIsUsers = true
        armRead()
    }

    /// Mail opens at the top: the newest message, with the list and the message scrolled to their
    /// start. The list on hand shows at once; the one that loads next may hold newer mail.
    func openAtTop() {
        opensAtTop = true
        selectTop()
    }

    /// The first list after opening is in. A message you chose meanwhile, or asked to open, stays.
    /// A list the last visit asked for does not count: it ends while this visit's check still runs.
    func finishOpeningAtTop() {
        guard opensAtTop, statusWork == nil else { return }
        opensAtTop = false
        guard !selectionIsUsers, selectedMessageIDs.isEmpty, pending == nil, selectedID != conversationGroups.first?.latest.summary.rowID else { return }
        selectTop()
    }

    private func selectTop() {
        guard let first = conversationGroups.first?.latest.summary.rowID else { return }
        select(first, byUser: false)
        topRequest += 1
    }

    /// The message on screen stays as it is, but counts as the model's own choice again, such as
    /// when Mail opens. It stays unread until you act on it.
    func treatSelectionAsAutomatic() {
        selectionIsUsers = false
        readTimer?.cancel(); readTimer = nil
    }

    /// Queues a launcher selection. The lookup runs off the main thread, including when access
    /// is still being checked on the first opening of Mail. The next list that loads selects it,
    /// or, filtered, drops the request, so a later reload never acts on it.
    @discardableResult
    func open(_ rowID: Int64, expected: MailSummary? = nil) -> Bool {
        if statusWork != nil {
            guard expected == nil else { banner = "Wait for Mail to refresh, then try again."; return false }
            pendingOpen = rowID; return true
        }
        guard let root else { return false }
        openWork?.cancel()
        openWork = Task { @MainActor [weak self] in
            let found = await Task.detached(priority: .userInitiated) {
                try? MailStore.messages(root: root, .init(mailboxes: [], rowIDs: [rowID])).first
            }.value
            guard !Task.isCancelled, let self, self.root == root else { return }
            guard let found, expected == nil || (expected?.messageKey == found.messageKey &&
                expected?.mailbox == found.mailbox && expected?.date == found.date && expected?.conversation == found.conversation)
            else { self.banner = "This message is no longer in Mail's index."; return }
            self.pending = found
            // You asked for this message: filters that could hide it go, and the note says so.
            if !self.filter.isEmpty {
                self.filter = MailFilter()
                self.banner = "Filters cleared to show this message."
            }
            // The reload just below replaces the one a filter or search change would start later.
            self.searchWork?.cancel()
            // A Gmail row lives in All Mail; it opens in its Inbox when it has that label.
            let inbox = found.labels.first { id in self.mailboxes.contains { $0.rowID == id && $0.role == .inbox } }
            let target = Place.mailbox(inbox ?? found.mailbox)
            if self.place == target { self.reload() } else { self.place = target }
        }
        return true
    }

    private var loadingID: Int64?

    /// Shows the selected message's body. Loading it again, such as after a refresh, leaves its
    /// read timer alone.
    private func loadSelected() {
        selectedWork?.cancel(); neighbourWork?.cancel()
        summary = nil
        guard let root, let message = selected, let box = mailbox(message.mailbox) else {
            loadingID = nil
            detail = nil; detailHTML = nil; detailMissing = false; return
        }
        let rowID = message.rowID
        let identity = indexIdentity
        loadingID = rowID
        if let cached = bodies.read(rowID) {
            rememberConversationMetadata(message, detail: cached.message)
            detail = cached.message; detailHTML = cached.html; detailMissing = false
            captureSource(rowID)
            prefetchNeighbours(of: rowID, root: root)
            return
        }
        detail = nil; detailHTML = nil; detailMissing = false
        // A demo render of the reader while a body loads.
        if isDemo && demoHoldsBodies { return }
        selectedWork = Task { @MainActor [weak self] in
            let trace = PerformanceTrace.start("MailMessage")
            defer { PerformanceTrace.end("MailMessage", trace) }
            guard !Task.isCancelled else { return }
            var loaded = await Task.detached(priority: .userInitiated) { Self.loadBody(root: root, box: box, rowID: rowID) }.value
            // A Jevcast account downloads a body the first time it is shown.
            if loaded == nil, NativeMailCenter.isNativeRoot(root), let engine = NativeMailCenter.activeEngine {
                // Do not queue a download for every row skipped while holding an arrow key.
                try? await Task.sleep(for: .milliseconds(65))
                guard !Task.isCancelled, self?.selectedID == rowID, self?.indexIdentity == identity else { return }
                if (try? await engine.fetchBody(rowID)) == true, !Task.isCancelled {
                    loaded = await Task.detached(priority: .userInitiated) { Self.loadBody(root: root, box: box, rowID: rowID) }.value
                }
            }
            guard !Task.isCancelled, let self, self.root == root, self.indexIdentity == identity else { return }
            if let loaded {
                self.remember(loaded, for: rowID)
                self.rememberConversationMetadata(message, detail: loaded.message)
            }
            guard self.selectedID == rowID, self.loadingID == rowID else { return }
            self.detail = loaded?.message
            self.detailHTML = loaded?.html
            self.detailMissing = loaded == nil
            self.captureSource(rowID)
            self.prefetchNeighbours(of: rowID, root: root)
        }
    }

    func retrySelectedBody() {
        if let selectedID { bodies.remove(selectedID) }
        detailMissing = false
        loadSelected()
    }

    /// The message you chose, in the window you are using, counts as read after the time set in
    /// Settings › Mail. With a delay, moving past it quickly with ↓ leaves it unread. A message the
    /// model selected by itself waits until you act on it.
    private func armRead() {
        readTimer?.cancel(); readTimer = nil
        let delay = MailReading.markRead.rawValue
        guard delay >= 0, windowIsKey, selectionIsUsers, let message = selected, !message.read, message.rowID != keptUnread else { return }
        readTimer = Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard !Task.isCancelled, let self, self.windowIsKey, self.selectionIsUsers, let current = self.selected, current.rowID == message.rowID,
                  !current.read, current.rowID != self.keptUnread else { return }
            self.setRead(true, current)
        }
    }

    /// Changes read status through Mail. The row keeps the change until Mail's index shows it.
    private func setRead(_ read: Bool, _ message: MailSummary) {
        guard let box = actionBox(message) else { return }
        let own = mailbox(message.mailbox).flatMap { $0.rowID == box.rowID ? nil : $0 }
        readChanges[message.rowID] = (read, Date())
        let action = setReadAction
        perform(read ? "mark read" : "mark unread") { try await action(read, message, box, own) } update: { $0.read = read }
    }

    /// Parses the message and puts its inline images into the HTML, off the main thread.
    nonisolated private static func loadBody(root: String, box: MailMailbox, rowID: Int64) -> Body? {
        guard let message = MailStore.message(root: root, mailbox: box, rowID: rowID) else { return nil }
        return Body(message: message, html: message.html.map { MailHTMLView.inlining($0, images: message.inlineImages) })
    }


    /// Loads a visible thread member without changing the reader selection or marking it read.
    func conversationBody(_ message: MailSummary) async -> Body? {
        if let cached = bodies.read(message.rowID) { return cached }
        guard !isDemo, let root, let box = mailbox(message.mailbox) else { return nil }
        let identity = indexIdentity
        var loaded = await Task.detached(priority: .userInitiated) {
            Self.loadBody(root: root, box: box, rowID: message.rowID)
        }.value
        guard !Task.isCancelled else { return nil }
        if loaded == nil, let engine = NativeMailCenter.activeEngine,
           NativeMailCenter.isNativeRoot(root), (try? await engine.fetchBody(message.rowID)) == true {
            loaded = await Task.detached(priority: .userInitiated) {
                Self.loadBody(root: root, box: box, rowID: message.rowID)
            }.value
        }
        guard !Task.isCancelled, self.root == root, indexIdentity == identity else { return nil }
        if let loaded { remember(loaded, for: message.rowID) }
        return loaded
    }

    /// Demo only: a body that is not cached stays loading, for the reader's loading snapshot.
    var demoHoldsBodies = false

    func installDemoBody(_ detail: MIMEMessage, rowID: Int64) {
        guard isDemo else { return }
        remember(Body(message: detail, html: detail.html), for: rowID)
    }

    /// Invented data for offline --snapshot-ui --demo renders. This does not start a mail source.
    func installDemo(mailboxes: [MailMailbox], messages: [MailSummary], detail: MIMEMessage? = nil) {
        isDemo = true
        status = .ready(root: "/tmp/jevcast-demo-mail")
        self.mailboxes = mailboxes; self.messages = messages
        if let first = messages.first, let detail {
            remember(Body(message: detail, html: detail.html), for: first.rowID)
            rememberConversationMetadata(first, detail: detail)
            selectedMessageIDs = [first.rowID]
            selectedID = first.rowID
        }
    }

    private func remember(_ body: Body, for rowID: Int64) {
        bodies.insert(body, for: rowID)
    }

    /// Reads the messages above and below in the background, so the next one opens at once. A
    /// Jevcast account downloads the small ones this Mac does not have yet.
    private func prefetchNeighbours(of rowID: Int64, root: String) {
        guard !isDemo else { return }
        guard let index = messages.firstIndex(where: { $0.rowID == rowID }) else { return }
        let wanted = [index + 1, index + 2, index - 1].filter(messages.indices.contains).map { messages[$0] }
            .filter { bodies[$0.rowID] == nil }
            .compactMap { message in mailbox(message.mailbox).map { (message.rowID, $0) } }
        guard !wanted.isEmpty else { return }
        let identity = indexIdentity
        neighbourWork = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(85))
            for (id, box) in wanted {
                guard !Task.isCancelled, self?.selectedID == rowID else { return }
                var loaded = await Task.detached(priority: .utility, operation: { Self.loadBody(root: root, box: box, rowID: id) }).value
                if loaded == nil, NativeMailCenter.isNativeRoot(root), let engine = NativeMailCenter.activeEngine {
                    guard !Task.isCancelled, await engine.prefetchBody(id), !Task.isCancelled else { continue }
                    loaded = await Task.detached(priority: .utility, operation: { Self.loadBody(root: root, box: box, rowID: id) }).value
                }
                if let loaded {
                    guard !Task.isCancelled, let self, self.root == root, self.indexIdentity == identity else { return }
                    self.bodies.insert(loaded, for: id, prefetched: true)
                }
            }
        }
    }

    // MARK: Actions

    /// Runs a Mail action. `update` changes the row at once; the index confirms it later.
    func perform(_ name: String, message target: MailSummary? = nil, removes: Bool = false,
                 _ action: @escaping () async throws -> Void, update: ((inout MailSummary) -> Void)? = nil) {
        guard let message = target ?? selected else { return }
        perform(name, on: [message], removes: removes, {
            do { try await action(); return [:] } catch { return [message.rowID: error] }
        }, update: update)
    }

    /// Runs one action on several messages. `action` returns an error for each message it did not
    /// change; those rows come back as the index has them.
    func perform(_ name: String, on targets: [MailSummary], removes: Bool = false,
                 _ action: @escaping () async -> [Int64: Error], update: ((inout MailSummary) -> Void)? = nil) {
        let ids = Set(targets.map(\.rowID))
        for account in Set(targets.compactMap { mailbox($0.mailbox)?.accountID }) { changedAccounts.insert(account) }
        if removes, messages.contains(where: { ids.contains($0.rowID) }) {
            for id in ids { removing[id] = .distantFuture }
            // When the message on screen leaves, the next one that stays shows. It stays unread until you act on it.
            var next: Int64?
            let leaving = selectedID.map(ids.contains) == true
            if leaving {
                let index = messages.firstIndex { $0.rowID == selectedID } ?? 0
                next = (messages.dropFirst(index).first { !ids.contains($0.rowID) } ?? messages.prefix(index).last { !ids.contains($0.rowID) })?.rowID
            }
            // The rows slide away together, so the eye sees what left the list.
            withAnimation(MailStyle.motion) { messages.removeAll { ids.contains($0.rowID) } }
            if !selectedMessageIDs.isDisjoint(with: ids) { selectedMessageIDs.subtract(ids) }
            if leaving { select(next, byUser: false) }
        } else if let update {
            for index in messages.indices where ids.contains(messages[index].rowID) { update(&messages[index]) }
        }
        let backend = MailBackend.current
        let previous = actionChain
        actionChain = Task { @MainActor [weak self] in
            await previous?.value
            let failures: [Int64: Error]
            if backend == MailBackend.current { failures = await action() } else {
                let error = LauncherError("The mail source changed. Nothing was changed.")
                failures = Dictionary(uniqueKeysWithValues: ids.map { ($0, error) })
            }
            guard let self else { return }
            if removes { for id in ids where failures[id] == nil { self.removing[id] = Date() } }
            guard let first = targets.lazy.compactMap({ failures[$0.rowID] }).first else { return }
            // After a failed change the index decides the row again.
            for id in failures.keys { self.removing.removeValue(forKey: id); self.readChanges.removeValue(forKey: id) }
            self.banner = (targets.count > 1 ? "Could not \(name) \(failures.count) of \(targets.count) messages: " : "Could not \(name): ") + first.localizedDescription
            self.reload(keepSelection: true)
        }
    }

    /// Lets rows that were put back show again. A message can keep its row, such as when its move had
    /// not been sent yet.
    func stopHiding(_ rows: [Int64]) { for row in rows { removing[row] = nil } }

    /// The mailbox Mail's scripts address for `message`. Bodies still load from the row's own mailbox.
    func actionBox(_ message: MailSummary) -> MailMailbox? {
        var viewing: Int64?
        if case .mailbox(let id) = place { viewing = id }
        return MailMailbox.actionTarget(for: message, viewing: viewing, in: mailboxes)
    }

    func archive() {
        guard let message = selected, let box = actionBox(message), !refuses(.archive) else { return }
        guard let archive = MailMailbox.archive(for: box.accountID, in: mailboxes), archive.rowID != box.rowID else {
            banner = "This account has no Archive mailbox."; return
        }
        undoably(.archive, title: "Archived", [(message, box)]) { await MailActions.move($0, to: archive) }
    }
    /// A list row represents its loaded conversation, so Delete moves every displayed reply.
    func delete(_ rowID: Int64) {
        guard let message = messages.first(where: { $0.rowID == rowID }) else { return }
        deleteMessages(deletionTargets(for: message))
    }

    /// ⌫, the reader's Delete, ⌘K, and Delete in the menus. With several rows selected it acts on
    /// all of them, except in Trash: there a delete is permanent and goes one message at a time.
    func delete() {
        let several = selectedConversationRowIDs.count > 1
        guard let message = selected else { return }
        // Several rows: every one of their mailboxes must allow it, so none is deleted for good.
        if let refusal = several ? bulkRefusal(.trash) : refusal(.delete) { banner = refusal; return }
        let targets = actionBox(message)?.role != .trash && several
            ? conversationGroups.filter { selectedConversationRowIDs.contains($0.latest.summary.rowID) }.flatMap { $0.messages.map(\.summary) }
            : deletionTargets(for: message)
        deleteMessages(targets)
    }

    private func deletionTargets(for message: MailSummary) -> [MailSummary] {
        // Permanent deletion stays limited to the selected message, never a hidden thread.
        guard actionBox(message)?.role != .trash else { return [message] }
        return conversationGroups.first { $0.messages.contains { $0.summary.rowID == message.rowID } }?.messages.map(\.summary) ?? [message]
    }

    /// Deletes `targets`: to Trash with Undo, or for good when they are in a Jevcast account's Trash.
    func deleteMessages(_ targets: [MailSummary]) {
        let reviewed = targets.compactMap { message in actionBox(message).map { (message, $0) } }
        guard reviewed.count == targets.count else {
            banner = "A mailbox is no longer available. Refresh Mail before deleting these messages."
            return
        }
        // A delete in Trash removes the message for good, so it has no undo.
        let permanent = reviewed.filter { $0.1.role == .trash && NativeMailCenter.isActive }
        let toTrash = reviewed.filter { !($0.1.role == .trash && NativeMailCenter.isActive) }
        // For good only one message at a time: the one on screen, with no other row selected.
        if !permanent.isEmpty, reviewed.count != 1 || !mayDeleteForGood(permanent[0].0) {
            banner = "Select one message to delete it for good."
            return
        }
        for (message, box) in permanent {
            let action = deleteAction ?? { try await MailActions.delete($0, in: $1, permanently: $2) }
            perform("delete permanently", message: message, removes: true) { try await action(message, box, true) }
        }
        if !toTrash.isEmpty {
            moveToTrash(toTrash, title: toTrash.count == 1 ? "Moved to Trash" : "Moved \(toTrash.count) messages to Trash")
        }
    }

    /// Moves messages to Trash with Undo. It never deletes for good, also for a message that is
    /// in Trash. `title` names the change in the Undo note, such as "Moved 12 messages from Ada to Trash".
    func moveToTrash(_ items: [(MailSummary, MailMailbox)], title: String) {
        let action = deleteAction
        undoably(.trash, title: title, items, name: "delete") { items in
            guard let action else { return await MailActions.delete(items) }
            var failures: [Int64: Error] = [:]
            for (message, box) in items { do { try await action(message, box, false) } catch { failures[message.rowID] = error } }
            return failures
        }
    }

    /// Waits for submitted mail changes, including their failure handling.
    func waitForActions() async { await actionChain?.value }

    var selectedSender: String? { selected?.senderAddress }

    /// True when the selected message is in its account's Junk mailbox.
    var selectedIsJunk: Bool { selected.flatMap(actionBox)?.role == .junk }

    /// Moves the selected message into its account's one Junk mailbox, or from Junk to its Inbox.
    func setJunk(_ junk: Bool) {
        guard let message = selected, let box = actionBox(message), !refuses(.junkToggle) else { return }
        let targets = mailboxes.filter { $0.accountID == box.accountID && $0.role == (junk ? .junk : .inbox) }
        guard targets.count == 1, let target = targets.first, target.rowID != box.rowID else {
            banner = junk ? "This account has no single Junk mailbox." : "This account has no single Inbox."; return
        }
        perform(junk ? "mark as junk" : "move to Inbox", removes: true) { try await MailActions.move(message, from: box, to: target) }
    }

    /// The Trash or Junk mailbox on screen, when Empty can clear it: Jevcast accounts only.
    var emptiableMailbox: MailMailbox? {
        guard NativeMailCenter.isActive, case .mailbox(let id) = place, let box = mailbox(id), box.role == .trash || box.role == .junk else { return nil }
        return box
    }

    /// Counts what Empty would remove, on the server, then asks. Only that list is removed.
    func prepareEmpty() {
        guard let box = emptiableMailbox, let engine = NativeMailCenter.activeEngine, !preparingEmpty else { return }
        preparingEmpty = true
        Task { @MainActor [weak self] in
            defer { self?.preparingEmpty = false }
            do {
                let found = try await engine.contents(of: box.rowID)
                guard let self else { return }
                if found.uids.isEmpty { self.banner = "\(box.name) is already empty."; return }
                self.emptyRequest = EmptyRequest(mailbox: box, uids: found.uids, validity: found.validity)
            } catch { self?.banner = "\(box.name) could not be read: " + error.localizedDescription }
        }
    }

    func confirmEmpty() {
        guard let request = emptyRequest, let engine = NativeMailCenter.activeEngine else { return }
        emptyRequest = nil
        let name = request.mailbox.name, count = request.uids.count
        banner = "Emptying \(name)…"
        Task { @MainActor [weak self] in
            do {
                try await engine.empty(request.mailbox.rowID, uids: request.uids, validity: request.validity)
                self?.banner = "Deleted \(count) message\(count == 1 ? "" : "s") from \(name) permanently."
                self?.reload()
            } catch { self?.banner = "\(name) was not emptied: " + error.localizedDescription }
        }
    }
    func toggleFlag() {
        guard let message = selected, let box = actionBox(message), !refuses(.flagToggle) else { return }
        let flagged = !message.flagged
        perform(flagged ? "flag" : "unflag") { try await MailActions.setFlagged(flagged, message, in: box) } update: { $0.flagged = flagged }
    }
    func toggleRead() {
        guard let message = selected, actionBox(message) != nil, !refuses(.readToggle) else { return }
        readTimer?.cancel()
        // Marked unread, the message stays unread while it stays on screen, also when you come back to the window.
        keptUnread = message.read ? message.rowID : nil
        setRead(!message.read, message)
    }
    /// Where the selected message can move: the other mailboxes of its account.
    var moveDestinations: [MailMailbox] {
        guard let message = selected, let box = actionBox(message) else { return [] }
        return mailboxes.filter { $0.accountID == box.accountID && $0.rowID != box.rowID }.sorted { $0.path < $1.path }
    }
    func move(to destination: MailMailbox) {
        guard let message = selected, let box = actionBox(message), !refuses(.move) else { return }
        undoably(.move(mailboxID: destination.rowID), title: "Moved to " + destination.name, [(message, box)]) {
            await MailActions.move($0, to: destination)
        }
    }
    func openInMail() {
        guard let message = selected, let box = actionBox(message) else { return }
        // You now use Mail itself, so closing the inbox leaves it running.
        MailActions.openedByUser = true
        Task { @MainActor [weak self] in
            do { try await MailActions.openInMail(message, in: box) } catch { self?.banner = error.localizedDescription }
        }
    }
    /// The list's Check button. The sidebar's status line shows "Checking…"; with the sidebar
    /// hidden, `announce` shows the note instead. Errors always show.
    func checkMail(announce: Bool = true) {
        checkingMail = true
        let native = NativeMailCenter.isActive
        Task { @MainActor [weak self] in
            do {
                try await MailActions.checkForNewMail()
                self?.recordMailCheck(at: Date(), native: native)
                if announce { self?.banner = "Checking for new mail…" }
            } catch { self?.banner = error.localizedDescription }
            self?.checkingMail = false
        }
    }

    func moveSelection(_ delta: Int) {
        let groups = conversationGroups
        guard !groups.isEmpty else { return }
        let index = groups.firstIndex { $0.messages.contains { $0.summary.rowID == selectedID } }
        let next = min(max((index ?? (delta > 0 ? -1 : groups.count)) + delta, 0), groups.count - 1)
        select(groups[next].latest.summary.rowID, byUser: true)
        selectionAnchorID = selectedID
        if next >= groups.count - 10 { loadNextPage() }
    }

    // MARK: AI writing

    private func messageText(_ message: MailSummary, _ detail: MIMEMessage) -> String {
        return "From: \(message.sender) <\(message.senderAddress)>\nSubject: \(message.subject)\nDate: \(message.date.formatted())\n\n" + String(detail.readableText.prefix(30_000))
    }

    func summarise(conversation: Bool = false, followUps: Bool = false) {
        guard canUseAIWriting, let message = selected, let detail, !aiWritingBusy else { return }
        let request: AIWritingRequest
        let prefix: String
        if conversation || followUps {
            let rows = conversation ? shownThread?.messages.map(\.summary) ?? [message] : [message]
            let texts = rows.prefix(12).compactMap { row -> String? in
                guard let body = row.rowID == message.rowID ? detail : bodies[row.rowID]?.message else { return nil }
                return messageText(row, body)
            }
            guard !texts.isEmpty else { banner = "Wait for the conversation to load."; return }
            request = .summariseConversation(texts, followUps: followUps)
            prefix = rows.count > 1 ? "Based on \(texts.count) of \(rows.count) messages.\n" : ""
        } else {
            request = .summarise(message: messageText(message, detail))
            prefix = ""
        }
        aiWritingBusy = true
        let identity = indexIdentity
        Task { @MainActor [weak self] in
            guard let self else { return }
            @MainActor func current() -> Bool {
                self.canUseAIWriting && self.indexIdentity == identity && self.selectedID == message.rowID
                    && self.selected?.messageKey == message.messageKey && self.selected?.mailbox == message.mailbox
            }
            defer { self.aiWritingBusy = false }
            do {
                guard current() else { return }
                let reply = try await self.aiWriting(request)
                guard current() else { return }
                self.summary = prefix + reply.text
            } catch { if current() { self.banner = error.localizedDescription } }
        }
    }

    func dismissSummary() { summary = nil }

    func suggestReply() {
        guard canUseAIWriting, let message = selected, detail != nil, !aiWritingBusy else { return }
        let previous = draft?.id
        reply(all: false)
        guard let draft, draft.id != previous, draft.original?.rowID == message.rowID else { return }
        draftWithAI()
    }
}

/// A flag a running query checks, so a newer list can stop an older one's SQL.
final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    func stop() { lock.withLock { stopped = true } }
    var isStopped: Bool { lock.withLock { stopped } }
    /// For `MailStore.page(stop:)`.
    var check: () -> Bool { { [self] in isStopped } }
}
