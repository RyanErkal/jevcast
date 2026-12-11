import AppKit
import EventKit
import LauncherCore

/// A mark in the notch a few minutes before a meeting starts, with Join when the event has a call
/// link. It reads this Mac's calendars and the Google accounts connected in Calendar. It never
/// opens a window, and it shows as the small mark until clicked.
@MainActor
final class CalendarAlertCenter {
    static let shared = CalendarAlertCenter()
    static let alertPrefix = "calendar-meeting:"
    static let enabledKey = "calendarMeetingAlerts"
    private static let joinAction = "calendar-join", openAction = "calendar-open"

    var openCalendar: (() -> Void)?
    private let defaults: UserDefaults
    private let show: @MainActor (NotchAlert) -> Void
    private let open: @MainActor (URL) -> Void
    private var loop: Task<Void, Never>?
    private var announced: Set<String> = []
    private var links: [String: URL] = [:]
    private var google: [UUID: [CalendarPage.Event]] = [:]
    private var googleReadAt: [UUID: Date] = [:]
    private var googleSelection: [UUID: Set<String>] = [:]
    static let leads = [1, 5, 10, 15, 30, 60]
    var leadMinutes: Int {
        get {
            let saved = defaults.integer(forKey: "calendarMeetingLead")
            return Self.leads.contains(saved) ? saved : 5
        }
        set { defaults.set(newValue, forKey: "calendarMeetingLead") }
    }

    private var revision = UUID()
    func invalidate(_ change: GoogleCalendarChange, for account: GoogleCalendarAccount) {
        revision = UUID()
        googleReadAt[account.identity] = nil
        switch change {
        case .edit(let target, _, _), .remove(let target), .respond(let target, _, _):
            google[account.identity]?.removeAll {
                $0.googleTarget == target || ($0.seriesID == target.eventID && $0.calendarID == account.destination(target.calendarID))
            }
        case .create: break
        }
    }

    init(defaults: UserDefaults = .standard, show: @escaping @MainActor (NotchAlert) -> Void = { NotchAlertController.shared.show($0) },
         open: @escaping @MainActor (URL) -> Void = { Frontmost.open($0) }) {
        self.defaults = defaults; self.show = show; self.open = open
    }

    /// On unless turned off in the Calendar menu.
    var enabled: Bool {
        get { defaults.object(forKey: Self.enabledKey) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Self.enabledKey) }
    }

    func start() {
        guard loop == nil else { return }
        loop = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await self?.check()
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
    }

    private func check(now: Date = Date()) async {
        guard enabled else { return }
        var events: [CalendarPage.Event] = []
        if EKEventStore.authorizationStatus(for: .event) == .fullAccess {
            nonisolated(unsafe) let store = Permissions.events
            let range = DateInterval(start: now.addingTimeInterval(-120), end: now.addingTimeInterval(3660))
            events += await Task.detached(priority: .utility) { CalendarPage.fetch(store, range) }.value
        }
        // Announce local and cached meetings before waiting for any network responses.
        let accounts = GoogleCalendarAccounts.shared.connected
        let current = Set(accounts.map(\.identity))
        google = google.filter { current.contains($0.key) }
        googleReadAt = googleReadAt.filter { current.contains($0.key) }
        googleSelection = googleSelection.filter { current.contains($0.key) }
        for account in accounts where googleSelection[account.identity] != account.enabledIDs {
            google[account.identity] = nil; googleReadAt[account.identity] = nil
            googleSelection[account.identity] = account.enabledIDs
        }
        let cached = accounts.flatMap { google[$0.identity] ?? [] }
        announce(CalendarPage.merged(local: events, google: cached), now: now)
        let started = revision
        await withTaskGroup(of: (UUID, [CalendarPage.Event]?).self) { group in
            for account in accounts where now.timeIntervalSince(googleReadAt[account.identity] ?? .distantPast) >= 600 {
                let identity = account.identity
                googleReadAt[identity] = now
                group.addTask { @MainActor in
                    let range = DateInterval(start: now.addingTimeInterval(-120), duration: 12 * 3600)
                    return (identity, try? await CalendarPage.googleEvents(account, range, refreshCalendars: false))
                }
            }
            for await (id, result) in group {
                guard revision == started, let account = accounts.first(where: { $0.connected && $0.identity == id }),
                      let result, result.allSatisfy({ event in
                          account.enabledIDs.contains { account.destination($0) == event.calendarID }
                      }) else { continue }
                google[id] = result; googleReadAt[id] = now; googleSelection[id] = account.enabledIDs
            }
        }
        guard enabled else { return }
        let remote = accounts.filter { $0.connected && googleSelection[$0.identity] == $0.enabledIDs }.flatMap { google[$0.identity] ?? [] }
        announce(CalendarPage.merged(local: events, google: remote), now: now)
    }

    func announce(_ events: [CalendarPage.Event], now: Date) {
        let due = MeetingAlert.due(events.map { .init(id: $0.uid ?? $0.id, start: $0.start, allDay: $0.allDay) },
                                   now: now, lead: Double(leadMinutes * 60), announced: announced)
        for candidate in due {
            guard let event = events.first(where: { ($0.uid ?? $0.id) == candidate.id && $0.start == candidate.start }) else { continue }
            announced.insert(candidate.key)
            let id = Self.alertPrefix + candidate.key
            var actions: [NotchAlert.Action] = []
            if let link = event.meetingURL {
                links[id] = link
                actions.append(.init(link.host == "meet.google.com" ? "Join Google Meet" : "Join Call", id: Self.joinAction, primary: true))
            }
            actions.append(.init("Open Calendar", id: Self.openAction, primary: event.meetingURL == nil))
            actions.append(.init("Dismiss", id: NotchAlert.dismissAction))
            let place = event.location.isEmpty || event.meetingURL != nil ? "" : " · " + event.location
            var alert = NotchAlert(id: id, kind: .info, symbol: event.meetingURL == nil ? "calendar" : "video.fill", title: event.title,
                                   message: MeetingAlert.when(event.start, now: now) + " · " + event.start.formatted(date: .omitted, time: .shortened) + place,
                                   actions: actions)
            alert.minimized = true
            show(alert)
        }
        // Old keys leave after a day, so the set stays small.
        if announced.count > 500 { announced.removeAll(); links.removeAll() }
    }

    /// True when the action belongs to a meeting notice.
    @discardableResult func handle(alert: NotchAlert, action: String) -> Bool {
        guard alert.id.hasPrefix(Self.alertPrefix) else { return false }
        if action == Self.joinAction, let link = links[alert.id] { open(link) }
        else if action == Self.openAction { openCalendar?() }
        return true
    }
}
