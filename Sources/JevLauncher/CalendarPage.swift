import AppKit
import Combine
import EventKit
import LauncherCore
import SwiftUI

/// Local Calendar and opt-in Google Calendar. Data is copied into values before drawing.
@MainActor
final class CalendarPage: ObservableObject, LauncherPage {
    /// In ← and → order. Calendar opens on 3 Days.
    enum Mode: String, CaseIterable { case day = "Day", threeDays = "3 Days", week = "Week", month = "Month", list = "List" }
    enum Source: String, CaseIterable { case all = "All Calendars", mac = "On This Mac", google = "Google" }
    struct Event: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let start: Date
        let end: Date
        let allDay: Bool
        let color: Color
        var notes = ""
        var location = ""
        var calendarName = ""
        var organizer = ""
        var guests: [CalendarGuest] = []
        var attachments: [CalendarAttachment] = []
        var meetingURL: URL?
        var webURL: URL?
        var localID: String?
        var timeZone: String?
        /// True for an editable Mac event or a Google event the connected organizer can change.
        var editable = false
        var recurring = false
        var calendarID: String?
        /// Your own answer to an invitation: accepted, declined, tentative, or needsAction.
        var myResponse: String?
        var uid: String?
        var organizerEmail: String?
        var accountEmail: String?
        var googleTarget: GoogleCalendarTarget?
        var guestEmails: [String]?
        var free = false
        var accountID: UUID?
        var localVersion: CalendarLocalVersion?
        var seriesID: String?

        var invitation: CalendarInvitationReference? {
            guard let uid, !uid.isEmpty else { return nil }
            return .init(uid: uid, start: start, title: title, organizer: organizerEmail, accountEmail: accountEmail)
        }
    }

    let id = ViewID.calendar
    private let list: SourcePage
    /// False for snapshot runs, which never read real events.
    let readsEvents: Bool
    @Published private(set) var mode: Mode = .threeDays
    @Published private(set) var source: Source = .mac
    @Published private(set) var selectedEvent: Event?
    @Published private(set) var loading = false
    @Published private(set) var errorMessage: String?
    /// A problem with one source of a merged view. The other sources still show.
    @Published private(set) var notice: String?
    let google: GoogleCalendarAccount?
    let accounts: GoogleCalendarAccounts?
    let defaults: UserDefaults?
    private let hideLauncher: () -> Void
    private let openSignIn: @MainActor (GoogleCalendarAccount) -> Void
    /// Opens Mail with a search, for answering an invitation where the invitation is.
    let openMail: ((CalendarInvitationReference) -> Void)?
    let writer: CalendarWriting?
    /// Any day inside the month or week on screen.
    @Published private(set) var anchor = Date()
    /// The days on screen and each day's events, worked out once per change, not per redraw.
    @Published private(set) var days: [Date] = []
    @Published private(set) var byDay: [Date: [Event]] = [:]
    @Published private(set) var problem: SourceProblem?
    /// The open event editor, for a new event or a change.
    @Published var editing: CalendarEditing? { didSet { recovery?.checkpoint(editing) } }
    @Published var saving = false
    @Published var undoChange: CalendarUndo?
    var hasUnsavedChanges: Bool { editing != nil || saving }
    private let recovery: CalendarDraftRecovery?
    /// An event waiting for Delete to be confirmed.
    @Published var deleting: Event?
    @Published var editProblem: String?
    var events: [Event] = []
    private var filterText = ""
    private var work: Task<Void, Never>?
    private var fetchTask: Task<[Event], Never>?
    private var changeObserver: NSObjectProtocol?
    private var accountObserver: NSObjectProtocol?
    private var refreshTask: Task<Void, Never>?
    private var changeWork: Task<Void, Never>?
    /// Fetched windows, newest last, kept across openings so the view shows at once. Each window covers
    /// the month on screen and the months either side, so ↑ and ↓ and a week inside it need no fetch.
    /// Windows with this Mac's events go when Calendar changes. Google events are read again once they are two minutes old.
    private struct Window { let key: String; let range: DateInterval; let events: [Event]; let at: Date }
    private static var cache: [Window] = []
    private static var cacheObserver: NSObjectProtocol?
    private var listOpened = false
    private var calendar: Calendar { Calendar.current }
    var usesMac: Bool { source != .google }
    var usesGoogle: Bool { source != .mac }
    var googleAccounts: [GoogleCalendarAccount] { accounts?.all ?? [] }
    var connectedGoogle: [GoogleCalendarAccount] { googleAccounts.filter(\.connected) }

    init(list: SourcePage, readsEvents: Bool, google: GoogleCalendarAccount? = nil, defaults: UserDefaults? = nil,
         hideLauncher: @escaping () -> Void = {},
         openSignIn: @escaping @MainActor (GoogleCalendarAccount) -> Void = { CalendarGoogleSignInWindow.shared.show(account: $0) },
         accounts: GoogleCalendarAccounts? = nil, writer: CalendarWriting? = nil, openMail: ((CalendarInvitationReference) -> Void)? = nil) {
        self.list = list; self.readsEvents = readsEvents
        self.google = google ?? (readsEvents ? .shared : nil)
        self.defaults = defaults ?? (readsEvents ? .standard : nil)
        recovery = readsEvents && defaults == nil && google == nil && accounts == nil ? CalendarDraftRecovery() : nil
        // An injected account stands alone. The app's own account brings the further accounts with it.
        if let accounts { self.accounts = accounts }
        else if let google { self.accounts = GoogleCalendarAccounts(primary: google, defaults: nil, make: { _ in google }) }
        else { self.accounts = readsEvents ? .shared : nil }
        self.writer = writer ?? (readsEvents ? EventKitCalendarWriter() : nil)
        self.hideLauncher = hideLauncher; self.openSignIn = openSignIn; self.openMail = openMail
        let stored = self.defaults?.string(forKey: "calendarSource").flatMap(Source.init(rawValue:))
        if let stored, stored == .mac || !connectedGoogle.isEmpty { source = stored }
    }

    var canPopOut: Bool { source == .google || list.canPopOut }
    var isTyping: Bool { editing != nil }
    var openTitle: String {
        guard let event = selectedEvent else { return "Details" }
        if event.meetingURL != nil { return "Join Call" }
        return event.editable ? "Edit" : event.localID == nil ? "Open in Google Calendar" : ""
    }
    var backTitle: String? { editing != nil ? "Cancel" : nil }
    var footerHints: [(title: String, key: String)] {
        if editing != nil { return [("Save", "⌘↩")] }
        var hints: [(title: String, key: String)] = []
        if let event = selectedEvent {
            hints.append(("Next event", "↓"))
            if event.editable { hints += [("Edit", "⌘E"), ("Delete", "⌫")] }
        }
        if writer != nil { hints.append(("New event", "⌘N")) }
        return hints + [("Today", "⌘T")]
    }
    var footerChanges: AnyPublisher<Void, Never> {
        $selectedEvent.map { _ in () }.merge(with: $editing.map { _ in () }).eraseToAnyPublisher()
    }
    func popOut() {
        guard readsEvents else { return }
        if source == .google { Frontmost.open(URL(string: "https://calendar.google.com/")!) } else { list.popOut() }
    }
    func select(_ event: Event) { if editing == nil { selectedEvent = event } }
    /// Signs in the first free account, or one more account when every account is in use.
    func signIn(_ account: GoogleCalendarAccount? = nil) {
        guard let target = account ?? accounts?.accountForSignIn() ?? google else { return }
        // Hide first, so app activation focuses the sign-in window instead of the launcher.
        hideLauncher()
        openSignIn(target)
    }
    func clearSelection() { selectedEvent = nil }
    func use(_ next: Source) {
        source = next; selectedEvent = nil; undoChange = nil
        defaults?.set(next.rawValue, forKey: "calendarSource")
        events = []; byDay = [:]; problem = nil; errorMessage = nil; notice = nil
        if next == .mac, mode == .list, !listOpened { listOpened = true; list.opened() }
        load()
    }
    func disconnect(_ account: GoogleCalendarAccount) throws {
        if let accounts { try accounts.disconnect(account) } else { try account.disconnect() }
        Self.cache = []
        if connectedGoogle.isEmpty { use(.mac) } else { load() }
    }
    func refresh() { load(refreshGoogle: true) }
    func showDay(_ day: Date) { anchor = day; setStoredMode(.day); selectedEvent = nil; load() }
    private func setStoredMode(_ next: Mode) {
        mode = next
        defaults?.set(next.rawValue, forKey: "calendarMode")
    }
    var displayedEvents: [Event] {
        var seen = Set<String>()
        return days.flatMap { events(on: $0) }.filter { seen.insert($0.id).inserted }
    }

    func open(_ url: URL) { if readsEvents { Frontmost.open(url) } }
    func openInCalendar(_ event: Event) {
        guard readsEvents else { return }
        if let id = event.localID, let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                let url = URL(string: "ical://ekevent/\(encoded)?method=show&options=more") { open(url) }
        else if let web = event.webURL { open(web) }
        else { CalendarSource.openApp("com.apple.iCal") }
    }

    func opened() {
        // Follow today until the user navigates away from it.
        mode = defaults?.string(forKey: "calendarMode").flatMap(Mode.init(rawValue:)) ?? .threeDays
        anchor = (defaults?.object(forKey: "calendarAnchor") as? Date) ?? Date()
        listOpened = false; selectedEvent = nil; deleting = nil; editProblem = nil
        if let restored = recovery?.restore() {
            editing = restored
            editProblem = "Recovered an unfinished event. Check the calendar for changes before saving."
            anchor = restored.draft.start
            if mode == .list && source == .mac { setStoredMode(.day) }
        }
        accounts?.prune()
        if mode == .list, source == .mac { listOpened = true; list.opened() }
        if readsEvents { Self.watchStore() }
        load()
        if readsEvents {
            accountObserver = NotificationCenter.default.addObserver(forName: GoogleCalendarAccount.connectionChanged, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, let account = note.object as? GoogleCalendarAccount, self.googleAccounts.contains(where: { $0 === account }) else { return }
                    if account.connected { self.use(self.source == .all ? .all : .google) }
                }
            }
            refreshTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(120))
                    guard !Task.isCancelled, let self else { return }
                    if self.usesGoogle && !self.loading && !self.saving { self.load() }
                }
            }
        }
        // Changes made in Calendar show while the view is open. A burst of changes reloads once.
        changeObserver = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.changeWork?.cancel()
                self.changeWork = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    guard !Task.isCancelled, let self else { return }
                    Self.forgetMacEvents(); if self.usesMac { self.load() }
                }
            }
        }
    }
    func closed(handingOff: Bool) {
        undoChange = nil
        if listOpened { list.closed(handingOff: handingOff) }
        work?.cancel(); fetchTask?.cancel(); changeWork?.cancel()
        refreshTask?.cancel(); refreshTask = nil
        if let accountObserver { NotificationCenter.default.removeObserver(accountObserver) }
        accountObserver = nil
        loading = false
        if let changeObserver { NotificationCenter.default.removeObserver(changeObserver) }
        changeObserver = nil
    }

    func filter(_ text: String) {
        guard text != filterText else { return }
        filterText = text
        list.filter(text)
        if mode != .list || source != .mac { group() }
    }

    func handle(_ key: PageKey) -> Bool {
        if deleting != nil || hasUnsavedChanges { return true }
        switch (mode, key) {
        case (_, .left): cycle(-1); return true
        case (_, .right): cycle(1); return true
        case (.list, _) where source == .mac: return list.handle(key)
        // With an event selected, ↑ and ↓ go to the event before and after it.
        case (_, .up): if selectedEvent != nil { selectNeighbour(-1) } else { step(-1) }; return true
        case (_, .down): if selectedEvent != nil { selectNeighbour(1) } else { step(1) }; return true
        case (_, .open):
            if let event = selectedEvent {
                // A call is joined, an event of this Mac is edited, and a Google event opens its web page.
                if let url = event.meetingURL { open(url) } else if event.editable { beginEdit(event) }
                else if event.localID == nil { openInCalendar(event) }
            }
            else if let event = events(on: calendar.startOfDay(for: anchor)).first ?? displayedEvents.first { select(event) }
            return true
        case (_, .delete):
            if let event = selectedEvent, event.editable { deleting = event }
            return true
        }
    }
    /// ⌘N writes a new event, ⌘E changes the selected one, and ⌘T returns to today.
    func handleEvent(_ event: NSEvent) -> Bool {
        guard !hasUnsavedChanges, deleting == nil, mode != .list || source != .mac else { return false }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard flags == .command, let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        switch key {
        case "n": beginCreate(); return writer != nil
        case "e": if let selected = selectedEvent, selected.editable { beginEdit(selected); return true }; return false
        case "t": today(); return true
        default: return false
        }
    }
    /// The event before or after the selected one, in time order, among the days on screen.
    private func selectNeighbour(_ delta: Int) {
        let all = displayedEvents.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
        guard let current = selectedEvent, let index = all.firstIndex(where: { $0.id == current.id }) else { selectedEvent = all.first; return }
        let next = index + delta
        if all.indices.contains(next) { selectedEvent = all[next] }
    }
    func back() -> Bool {
        if deleting != nil { deleting = nil; return true }
        if editing != nil { cancelEdit(); return true }
        if selectedEvent != nil { selectedEvent = nil; return true }
        return mode == .list && source == .mac ? list.back() : false
    }

    func setMode(_ next: Mode) {
        guard next != mode else { return }
        setStoredMode(next); selectedEvent = nil
        // The list loads its rows the first time it shows, not while the grid is on screen.
        if next == .list, source == .mac, !listOpened { listOpened = true; list.opened() }
        load()
    }
    func cycle(_ delta: Int) {
        let all = Mode.allCases
        let index = all.firstIndex(of: mode) ?? 0
        setMode(all[(index + delta + all.count) % all.count])
    }
    /// The previous or next day, three days, week, or month.
    func step(_ delta: Int) {
        selectedEvent = nil
        let (unit, size): (Calendar.Component, Int) = switch mode {
        case .day: (.day, 1)
        case .threeDays: (.day, 3)
        case .month: (.month, 1)
        case .week, .list: (.weekOfYear, 1)
        }
        anchor = calendar.date(byAdding: unit, value: delta * size, to: anchor) ?? anchor
        load()
    }
    func today() { anchor = Date(); selectedEvent = nil; load() }
    /// Shows `day` in the view already on screen.
    func showDayKeepingMode(_ day: Date) { anchor = day; selectedEvent = nil; load() }

    /// The days on screen: whole weeks covering the month, the one week, or days from the anchor.
    private func computeDays() -> [Date] {
        let range: DateInterval?
        if mode == .day || mode == .threeDays {
            let first = calendar.startOfDay(for: anchor)
            range = calendar.date(byAdding: .day, value: mode == .day ? 1 : 3, to: first).map { DateInterval(start: first, end: $0) }
        } else if mode == .week || mode == .list {
            range = calendar.dateInterval(of: .weekOfYear, for: anchor)
        } else if let month = calendar.dateInterval(of: .month, for: anchor),
                  let first = calendar.dateInterval(of: .weekOfYear, for: month.start),
                  let last = calendar.dateInterval(of: .weekOfYear, for: month.end.addingTimeInterval(-1)) {
            range = DateInterval(start: first.start, end: last.end)
        } else { range = nil }
        guard let range else { return [] }
        var result: [Date] = []
        var day = range.start
        while day < range.end {
            result.append(day)
            day = calendar.date(byAdding: .day, value: 1, to: day) ?? range.end
        }
        return result
    }
    /// The month on screen, or both months when the days cross into the next one.
    var title: String {
        guard mode != .month, let first = days.first, let last = days.last,
              !calendar.isDate(first, equalTo: last, toGranularity: .month) else { return (mode == .month ? anchor : days.first ?? anchor).formatted(.dateTime.month(.wide).year()) }
        let sameYear = calendar.isDate(first, equalTo: last, toGranularity: .year)
        return first.formatted(sameYear ? .dateTime.month(.abbreviated) : .dateTime.month(.abbreviated).year())
            + " – " + last.formatted(.dateTime.month(.abbreviated).year())
    }
    func events(on day: Date) -> [Event] { byDay[day] ?? [] }
    /// Puts each event on every day it covers, with the filter applied. One pass over the events.
    private func group() {
        let words = filterText.trimmingCharacters(in: .whitespaces)
        var result: [Date: [Event]] = [:]
        guard let first = days.first, let last = days.last else { set(\.byDay, [:]); return }
        let calendar = calendar
        // The filter reads the title, place, calendar, people, and notes.
        for event in events where words.isEmpty || CalendarEventFilter.matches(words, fields:
            [event.title, event.location, event.calendarName, event.organizer, event.notes] + event.guests.map(\.name)) {
            var day = max(calendar.startOfDay(for: event.start), first)
            // An event that ends exactly at midnight does not show on the next day.
            let end = event.end > event.start ? event.end : event.start.addingTimeInterval(1)
            while day < end && day <= last {
                result[day, default: []].append(event)
                guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
                day = next
            }
        }
        // The same events again, as most refreshes find, draw nothing.
        if byDay != result { byDay = result }
        // The details follow the event when it changes, and close when it is gone.
        if let selected = selectedEvent, editing == nil {
            let next = events.first { $0.id == selected.id }
                ?? events.first { $0.localID != nil && $0.localID == selected.localID && $0.start == selected.start }
            if next != selected { selectedEvent = next }
        }
    }
    func reload() { load() }

    private var cacheKey: String {
        // The account object is part of the key, so two accounts never share fetched events.
        let google = usesGoogle ? connectedGoogle.map { $0.identity.uuidString + "=" + $0.enabledIDs.sorted().map { Data($0.utf8).base64EncodedString() }.joined(separator: ",") }.joined(separator: ";") : ""
        return source.rawValue + "|" + google
    }

    private func load(refreshGoogle: Bool = false) {
        if calendar.isDateInToday(anchor) { defaults?.removeObject(forKey: "calendarAnchor") }
        else { defaults?.set(anchor, forKey: "calendarAnchor") }
        work?.cancel(); fetchTask?.cancel()
        // Each value is set only when it differs, so a refresh that finds nothing new draws nothing.
        set(\.errorMessage, nil); set(\.problem, nil)
        guard mode != .list || source != .mac else { set(\.loading, false); return }
        set(\.days, computeDays())
        guard readsEvents else { events = Self.demoEvents(around: anchor); group(); return }
        let macAllowed = EKEventStore.authorizationStatus(for: .event) == .fullAccess
        let readsMac = usesMac && macAllowed, google = usesGoogle ? connectedGoogle : []
        if !readsMac && google.isEmpty {
            events = []; group(); set(\.notice, nil); set(\.loading, false)
            if usesMac && !macAllowed { set(\.problem, SourceProblem(text: "Allow Calendar access to see your events.", access: .calendars)) }
            else { set(\.errorMessage, GoogleCalendarError.signInRequired.localizedDescription) }
            return
        }
        guard let start = days.first, let last = days.last, let end = calendar.date(byAdding: .day, value: 1, to: last) else { return }
        let range = DateInterval(start: start, end: end)
        let window = fetchWindow(covering: range), key = cacheKey
        // A cached range shows at once. The wider window is fetched in the background when missing or
        // old, so the next step is cached too. On a miss the old events stay until the fetch arrives.
        let shown = Self.cached(range, key: key)
        if let shown { events = shown; group() }
        let maxAge: TimeInterval? = google.isEmpty ? nil : 120
        if shown != nil, !refreshGoogle, Self.cached(window, key: key, maxAge: maxAge) != nil { set(\.loading, false); return }
        set(\.loading, shown == nil && !google.isEmpty)
        nonisolated(unsafe) let store = Permissions.events
        let priority: TaskPriority = shown == nil ? .userInitiated : .utility
        let macTask: Task<[Event], Never>? = readsMac ? Task.detached(priority: priority) { Self.fetch(store, window) } : nil
        fetchTask = macTask
        // What is known now stands in for each source until that source answers: the cached events, or
        // the ones on screen, such as after a change in one of this Mac's calendars.
        let seen = Self.within(range, shown ?? events)
        work = Task { @MainActor [weak self] in
            enum Part { case saved(Int, GoogleCalendarCache.Snapshot?), mac([Event]), google(Int, Result<[Event], Error>) }
            var local = readsMac ? seen.filter { $0.accountID == nil } : []
            var parts: [Int: [Event]] = [:]
            for (index, account) in google.enumerated() {
                // Without a calendar you just turned off.
                let enabled = Set(account.enabledIDs.map(account.destination))
                let known = seen.filter { $0.accountID == account.identity && $0.calendarID.map(enabled.contains) != false }
                if shown != nil || !known.isEmpty { parts[index] = known }
            }
            func combined() -> [Event] { Self.merged(local: local, google: google.indices.flatMap { parts[$0] ?? [] }) }
            var failure: String?, answered: Set<Int> = []
            // Everything starts at once, and each part shows as it arrives.
            await withTaskGroup(of: Part.self) { group in
                if let macTask { group.addTask { .mac(await macTask.value) } }
                for (index, account) in google.enumerated() {
                    if parts[index] == nil { group.addTask { .saved(index, await account.savedEvents(covering: range)) } }
                    group.addTask { @MainActor in
                        do { return .google(index, .success(try await Self.googleEvents(account, window, refreshCalendars: refreshGoogle, saves: true))) }
                        catch { return .google(index, .failure(error)) }
                    }
                }
                for await part in group {
                    guard !Task.isCancelled else { return }
                    switch part {
                    case .mac(let events): local = events
                    case .saved(let index, let saved):
                        guard let saved, !answered.contains(index) else { continue }
                        parts[index] = Self.events(saved.events, of: google[index], calendars: saved.calendars)
                    case .google(let index, .success(let events)):
                        answered.insert(index)
                        parts[index] = events
                    case .google(let index, .failure(let error)):
                        guard !(error is CancellationError) else { continue }
                        failure = error.localizedDescription
                        // A failed account keeps the events it had. One that must sign in again does not
                        // show its saved events, which would hide that they are old.
                        guard error as? GoogleCalendarError == .signInRequired else { continue }
                        answered.insert(index)
                        google[index].forgetSavedEvents()
                        guard shown == nil else { continue }
                        parts[index] = nil
                    }
                    self?.show(combined(), in: range)
                }
            }
            guard !Task.isCancelled, let self else { return }
            self.set(\.loading, false)
            let found = Self.inOrder(combined())
            if let failure, !readsMac, found.isEmpty, shown == nil {
                self.events = []; self.group(); self.set(\.errorMessage, failure)
                return
            }
            self.set(\.notice, failure)
            // A failed source is tried again at the next step.
            if failure == nil { Self.store(window, found, key: self.cacheKey) }
            self.show(found, in: range)
        }
    }

    /// A published value draws the whole calendar again even when it is set to what it already is.
    private func set<Value: Equatable>(_ value: ReferenceWritableKeyPath<CalendarPage, Value>, _ new: Value) {
        if self[keyPath: value] != new { self[keyPath: value] = new }
    }
    private static func within(_ range: DateInterval, _ events: [Event]) -> [Event] {
        events.filter { $0.start < range.end && ($0.end > range.start || $0.start >= range.start) }
    }
    private static func inOrder(_ events: [Event]) -> [Event] {
        events.sorted { ($0.allDay ? 0 : 1, $0.start, $0.id) < ($1.allDay ? 0 : 1, $1.start, $1.id) }
    }
    /// Shows the events of the days on screen.
    private func show(_ found: [Event], in range: DateInterval) {
        events = Self.inOrder(Self.within(range, found))
        group()
    }
    private struct Occurrence: Hashable {
        let uid: String
        let start: Date

        init?(_ event: Event) {
            guard let uid = event.uid, !uid.isEmpty else { return nil }
            self.uid = uid
            start = event.start
        }
    }
    /// Only merge the same iCalendar occurrence. Titles are never event identifiers.
    nonisolated static func merged(local: [Event], google: [Event]) -> [Event] {
        var result = local, indexes: [Occurrence: Int] = [:]
        for (index, event) in local.enumerated() {
            if let id = Occurrence(event) { indexes[id] = index }
        }
        for event in google {
            if let id = Occurrence(event), let index = indexes.removeValue(forKey: id) {
                if event.editable || (event.googleTarget != nil && !result[index].editable) { result[index] = event }
            } else { result.append(event) }
        }
        return result
    }
    nonisolated static func addedByGoogle(_ google: [Event], to local: [Event]) -> [Event] {
        var seen = Set(local.compactMap(Occurrence.init))
        return google.compactMap { event in
            if let occurrence = Occurrence(event), !seen.insert(occurrence).inserted { return nil }
            var event = event
            event.editable = false; event.googleTarget = nil
            return event
        }
    }
    /// The month on screen with a month either side, in whole weeks.
    private func fetchWindow(covering range: DateInterval) -> DateInterval {
        guard let month = calendar.dateInterval(of: .month, for: anchor),
              let before = calendar.date(byAdding: .month, value: -1, to: month.start),
              let after = calendar.date(byAdding: .month, value: 2, to: month.start),
              let first = calendar.dateInterval(of: .weekOfYear, for: before),
              let last = calendar.dateInterval(of: .weekOfYear, for: after) else { return range }
        return DateInterval(start: min(first.start, range.start), end: max(last.end, range.end))
    }
    /// Events in `range` from a cached window that covers it, in the fetched order.
    private static func cached(_ range: DateInterval, key: String, maxAge: TimeInterval? = nil) -> [Event]? {
        let now = Date()
        guard let hit = cache.last(where: { entry in
            entry.key == key && entry.range.start <= range.start && entry.range.end >= range.end
                && (maxAge == nil || now.timeIntervalSince(entry.at) < maxAge!)
        }) else { return nil }
        if hit.range == range { return hit.events }
        return within(range, hit.events)
    }
    private static func store(_ range: DateInterval, _ events: [Event], key: String) {
        cache.removeAll { $0.key == key && $0.range == range }
        cache.append(Window(key: key, range: range, events: events, at: Date()))
        if cache.count > 8 { cache.removeFirst(cache.count - 8) }
    }
    /// Forgets fetched events, so the next load reads them again. Used after a change made here.
    static func clearCache() { cache = [] }
    /// This Mac's calendars changed. A Google-only window holds none of their events, so it stays.
    private static func forgetMacEvents() { cache.removeAll { !$0.key.hasPrefix(Source.google.rawValue + "|") } }
    /// Drops windows with this Mac's events when Calendar changes, also while the view is closed.
    private static func watchStore() {
        guard cacheObserver == nil else { return }
        cacheObserver = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { forgetMacEvents() }
        }
    }
    /// Reads EventKit off the main thread. Cancelled events and declined invitations are left out.
    nonisolated static func fetch(_ store: EKEventStore, _ range: DateInterval) -> [Event] {
        let predicate = store.predicateForEvents(withStart: range.start, end: range.end, calendars: nil)
        var colours: [String: Color] = [:]
        return store.events(matching: predicate).filter { event in
            event.status != .canceled && !(event.attendees ?? []).contains { $0.isCurrentUser && $0.participantStatus == .declined }
        }
        .sorted { ($0.isAllDay ? 0 : 1, $0.startDate) < ($1.isAllDay ? 0 : 1, $1.startDate) }
        .map { event in
            let key = event.calendar?.calendarIdentifier ?? ""
            let colour = colours[key] ?? color(of: event.calendar)
            colours[key] = colour
            return Event(id: (event.eventIdentifier ?? UUID().uuidString) + ":\(event.startDate.timeIntervalSince1970)",
                         title: event.title ?? "Untitled event", start: event.startDate, end: event.endDate, allDay: event.isAllDay,
                         color: colour, notes: event.notes ?? "", location: event.location ?? "", calendarName: event.calendar?.title ?? "",
                         organizer: event.organizer?.name ?? event.organizer?.url.absoluteString.replacingOccurrences(of: "mailto:", with: "") ?? "",
                         guests: (event.attendees ?? []).map { CalendarGuest(name: $0.name ?? $0.url.absoluteString.replacingOccurrences(of: "mailto:", with: ""), response: Self.response($0.participantStatus)) },
                         meetingURL: MeetingLink.find(in: [event.url?.absoluteString, event.location, event.notes]),
                         webURL: CalendarLinks.web(event.url?.absoluteString), localID: event.eventIdentifier, timeZone: event.timeZone?.identifier,
                         editable: event.eventIdentifier != nil && event.calendar?.allowsContentModifications == true
                             && (event.organizer == nil || event.organizer?.isCurrentUser == true),
                         recurring: event.hasRecurrenceRules, calendarID: event.calendar?.calendarIdentifier,
                         myResponse: (event.attendees ?? []).first(where: \.isCurrentUser).map { Self.response($0.participantStatus) },
                         uid: event.calendarItemExternalIdentifier,
                         organizerEmail: event.organizer.flatMap { $0.url.scheme == "mailto" ? String($0.url.absoluteString.dropFirst(7)) : nil },
                         free: event.availability == .free, localVersion: CalendarLocalVersion.read(event))
        }
    }
    /// The calendar's own colour. `cgColor` keeps it in its colour space; a missing or
    /// near-black colour falls back to the accent colour so the event never draws as a black dot.
    nonisolated static func color(of calendar: EKCalendar?) -> Color {
        guard let cg = calendar?.cgColor, let rgb = NSColor(cgColor: cg)?.usingColorSpace(.sRGB),
              rgb.redComponent + rgb.greenComponent + rgb.blueComponent > 0.15 else { return .accentColor }
        return Color(nsColor: rgb)
    }
    nonisolated private static func response(_ status: EKParticipantStatus) -> String {
        switch status {
        case .accepted: return "accepted"
        case .declined: return "declined"
        case .tentative: return "tentative"
        default: return "needsAction"
        }
    }
    func grant() { Task { await Permissions.request(.calendars); load() } }

    /// Invented events for `--snapshot-ui`, so the layout can be checked without real data.
    private static func demoEvents(around anchor: Date) -> [Event] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: anchor)
        let items: [(Int, Int, Int, String, Color, Bool)] = [
            (0, 9, 30, "Team stand-up", .blue, false), (0, 13, 60, "Lunch with Sam", .orange, false),
            (0, 16, 45, "Design review", .purple, false), (0, 18, 30, "Gym", .green, false),
            (1, 0, 0, "Holiday", .red, true), (2, 11, 60, "Dentist", .teal, false),
            (-2, 10, 90, "Workshop", .pink, false), (-1, 15, 30, "Call with Alex", .blue, false),
            (2, 11, 45, "Planning", .indigo, false)
        ]
        return items.enumerated().compactMap { index, item in
            guard let day = cal.date(byAdding: .day, value: item.0, to: today),
                  let start = cal.date(byAdding: .minute, value: item.1 * 60, to: day) else { return nil }
            let end = item.5 ? cal.date(byAdding: .day, value: 1, to: day)! : start.addingTimeInterval(Double(item.2) * 60)
            return Event(id: "demo\(index)", title: item.3, start: start, end: end, allDay: item.5, color: item.4,
                         notes: index == 0 ? "Review this week's priorities.\n\nMeeting notes\n• Confirm the launch checklist\n• Assign next steps and owners\n• Share the final designs" : "",
                         location: index == 0 ? "Google Meet" : "", calendarName: "Work", organizer: index == 0 ? "Sam Taylor" : "",
                         guests: index == 0 ? [CalendarGuest(name: "Alex Morgan", response: "accepted"), CalendarGuest(name: "Sam Taylor", response: "accepted")] : [],
                         attachments: index == 0 ? [CalendarAttachment(title: "Meeting notes", url: URL(string: "https://docs.google.com/document/d/demo")!)] : [],
                         meetingURL: index == 0 ? URL(string: "https://meet.google.com/abc-defg-hij") : nil,
                         webURL: index == 0 ? URL(string: "https://calendar.google.com/") : nil,
                         // Your own demo events can be changed; the one you were invited to shows your answer.
                         localID: "demo\(index)", editable: index != 0, calendarID: "work", myResponse: index == 0 ? "accepted" : nil)
        }
    }

    func content() -> AnyView { AnyView(CalendarPageView(page: self, list: list)) }
    func setEvents(_ next: [Event]) { events = next; group() }

    /// One Google account's events as calendar events. The ID carries the account, so two accounts never collide.
    /// `saves` keeps them for the next opening.
    static func googleEvents(_ account: GoogleCalendarAccount, _ range: DateInterval, refreshCalendars: Bool, saves: Bool = false) async throws -> [Event] {
        let found = try await account.load(range, refreshCalendars: refreshCalendars)
        if saves { account.saveEvents(found, in: range) }
        return events(found, of: account, calendars: account.calendars)
    }

    /// The events Calendar saved last for these accounts' chosen calendars, without asking Google.
    /// An account's events count when they cover `needed`. `incomplete` is true when some of `range` has none.
    static func savedGoogleEvents(_ accounts: [GoogleCalendarAccount], in range: DateInterval, covering needed: DateInterval) async -> (events: [Event], incomplete: Bool) {
        var found: [Event] = [], incomplete = false
        for account in accounts {
            guard let saved = await account.savedEvents(covering: needed) else { incomplete = true; continue }
            if saved.end < range.end { incomplete = true }
            let inside = saved.events.filter { $0.start < range.end && ($0.end > range.start || $0.start >= range.start) }
            found += events(inside, of: account, calendars: saved.calendars)
        }
        let current = Set(accounts.filter(\.connected).map(\.identity))
        return (found.filter { $0.accountID.map(current.contains) == true }, incomplete)
    }

    private static func events(_ found: [GoogleCalendarEvent], of account: GoogleCalendarAccount, calendars: [GoogleCalendarInfo]) -> [Event] {
        let calendars = Dictionary(calendars.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let prefix = account.identity.uuidString + ":"
        return found.map { event in
            let info = calendars[event.calendarID]
            let target = account.canEdit(event.calendarID) ? event.etag.map {
                GoogleCalendarTarget(calendarID: event.calendarID, eventID: event.resourceID, etag: $0)
            } : nil
            return Event(id: prefix + event.id, title: event.title, start: event.start, end: event.end, allDay: event.allDay,
                color: googleColor(info?.backgroundColor), notes: event.notes, location: event.location, calendarName: info?.summary ?? "Google Calendar",
                organizer: event.organizer, guests: event.guests, attachments: event.attachments, meetingURL: event.meetingURL, webURL: event.webURL,
                timeZone: event.timeZone, editable: target != nil && event.isOrganizer, recurring: event.recurring,
                calendarID: account.destination(event.calendarID), myResponse: event.isOrganizer ? nil : event.myResponse,
                uid: event.uid, organizerEmail: event.organizerEmail, accountEmail: event.myEmail,
                googleTarget: target, guestEmails: event.guestEmails, free: event.free, accountID: account.identity,
                seriesID: event.seriesID)
        }
    }

    static func googleColor(_ hex: String?) -> Color {
        guard let hex, hex.range(of: #"^#[0-9a-fA-F]{6}$"#, options: .regularExpression) != nil,
              let value = UInt32(hex.dropFirst(), radix: 16) else { return .blue }
        return Color(red: Double((value >> 16) & 255) / 255, green: Double((value >> 8) & 255) / 255, blue: Double(value & 255) / 255)
    }
}
