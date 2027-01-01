import AppKit
import Contacts
import EventKit
import LauncherCore

/// Upcoming events. "calendar" lists today and tomorrow; "calendar week" the next seven days;
/// "calendar tomorrow" one day; other words search titles over the next 30 days.
@MainActor
final class CalendarSource: ThingSource {
    let section = "Calendar"
    private var store: EKEventStore { Permissions.events }
    /// Connected Google accounts whose saved events are listed too. Nil lists this Mac's calendars only.
    private let google: GoogleCalendarAccounts?
    private let access: () -> EKAuthorizationStatus

    init(google: GoogleCalendarAccounts? = nil,
         access: @escaping () -> EKAuthorizationStatus = { EKEventStore.authorizationStatus(for: .event) }) {
        self.google = google; self.access = access
    }

    func load(_ filter: String) async throws -> [LauncherResult] {
        let status = access(), readsMac = status == .fullAccess
        let accounts = google?.connected ?? []
        if !readsMac && accounts.isEmpty {
            if status == .notDetermined { throw SourceProblem(text: "Allow Calendar access to list your events.", access: .calendars) }
            throw SourceProblem(text: "Calendar access is off. Turn on Jevcast in Privacy & Security › Calendars.", access: .calendars)
        }
        let cal = Calendar.current
        let now = Date(), today = cal.startOfDay(for: now)
        let words = filter.lowercased()
        var start = now, end = cal.date(byAdding: .day, value: 2, to: today)!, text = ""
        switch words {
        case "": break
        case "today": end = cal.date(byAdding: .day, value: 1, to: today)!
        case "tomorrow": start = cal.date(byAdding: .day, value: 1, to: today)!; end = cal.date(byAdding: .day, value: 2, to: today)!
        case "week", "this week", "next 7 days": end = cal.date(byAdding: .day, value: 7, to: today)!
        default: end = cal.date(byAdding: .day, value: 30, to: today)!; text = filter
        }
        let saved = await CalendarPage.savedGoogleEvents(accounts, in: DateInterval(start: start, end: end),
                                                         covering: DateInterval(start: start, end: min(end, start.addingTimeInterval(86_400))))
        try Task.checkCancellation()
        // EventKit reads, filtering, and link detection run off the main thread; rows are built here.
        nonisolated(unsafe) let store: EKEventStore? = readsMac ? self.store : nil
        let found = await Task.detached(priority: .userInitiated) { [start, end, text] () -> [(event: Found, link: URL?)] in
            // Cancelled events and invitations the user declined are not on their day.
            let events = (store.map { $0.events(matching: $0.predicateForEvents(withStart: start, end: end, calendars: nil)) } ?? []).filter { event in
                event.status != .canceled && !(event.attendees ?? []).contains { $0.isCurrentUser && $0.participantStatus == .declined }
            }
            let local = saved.events.isEmpty ? [] : events.map { event in
                CalendarPage.Event(id: "", title: event.title ?? "", start: event.startDate, end: event.endDate, allDay: event.isAllDay, color: .blue,
                                   uid: event.calendarItemExternalIdentifier)
            }
            var all: [Found] = events.map { .mac($0) }
            all += CalendarPage.addedByGoogle(saved.events, to: local).map { .google($0) }
            all.sort { $0.start < $1.start }
            let matching = text.isEmpty ? all : all.filter { SearchRanking.score(query: text, title: $0.title) != nil }
            return matching.prefix(60).map { ($0, $0.link) }
        }.value
        try Task.checkCancellation()
        if found.isEmpty && saved.incomplete { throw SourceProblem(text: "Open Calendar to load your Google events, then search again.") }
        return found.enumerated().map { index, item in
            let score = 3000 - Double(index)
            switch item.event {
            case .mac(let event): return row(event, link: item.link, score: score)
            case .google(let event): return row(event, score: score)
            }
        }
    }

    private enum Found: @unchecked Sendable {
        case mac(EKEvent), google(CalendarPage.Event)
        var title: String { switch self { case .mac(let event): event.title ?? ""; case .google(let event): event.title } }
        var start: Date { switch self { case .mac(let event): event.startDate; case .google(let event): event.start } }
        var link: URL? {
            switch self {
            case .mac(let event): MeetingLink.find(in: [event.url?.absoluteString, event.location, event.notes])
            case .google(let event): event.meetingURL
            }
        }
    }

    /// A Google event opens on its own web page. It is changed in Calendar, not from this list.
    private func row(_ event: CalendarPage.Event, score: Double) -> LauncherResult {
        let when = Self.when(start: event.start, end: event.end, allDay: event.allDay), link = event.meetingURL
        var parts = [when, event.calendarName]
        if !event.location.isEmpty { parts.append(event.location) }
        if link != nil { parts.append("video call") }
        var verbs: [Verb] = []
        if let link { verbs.append(Verb(title: "Join Call") { Frontmost.open(link); return nil }) }
        let page = event.webURL ?? URL(string: "https://calendar.google.com/")!
        verbs.append(Verb(title: "Open in Google Calendar") { Frontmost.open(page); return nil })
        verbs.append(Verb(title: "Copy Details", after: .keepOpen) {
            copyText([event.title, when, event.location, link?.absoluteString ?? ""].filter { !$0.isEmpty }.joined(separator: "\n"))
            return "Details copied."
        })
        return LauncherResult(id: "event:" + event.id + ":\(event.start.timeIntervalSince1970)", title: event.title,
                              detail: parts.joined(separator: " · "), symbol: link != nil ? "video" : "calendar",
                              action: .thing(Thing(verbs: verbs)), score: score)
    }

    private func row(_ event: EKEvent, link: URL?, score: Double) -> LauncherResult {
        var parts = [Self.when(event)]
        if let name = event.calendar?.title { parts.append(name) }
        if let location = event.location, !location.isEmpty { parts.append(location) }
        if link != nil { parts.append("video call") }
        let eventID = event.eventIdentifier
        let id = eventID ?? UUID().uuidString
        var verbs: [Verb] = []
        if let link { verbs.append(Verb(title: "Join Call") { Frontmost.open(link); return nil }) }
        verbs.append(Verb(title: "Open in Calendar") {
            // ical://ekevent is not documented. Without an identifier, open Calendar itself.
            let url = eventID.flatMap { URL(string: "ical://ekevent/\($0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? $0)?method=show&options=more") }
            if url.map({ Frontmost.open($0) }) != true { Self.openApp("com.apple.iCal") }
            return nil
        })
        // Only the organizer's own events move. Moving an invitation makes a local change the server may undo.
        let ownEvent = event.organizer == nil || event.organizer?.isCurrentUser == true
        if !event.isAllDay && ownEvent && event.calendar?.allowsContentModifications == true {
            for (title, minutes) in [("Move 15 Minutes Later", 15), ("Move 1 Hour Later", 60)] {
                verbs.append(Verb(title: title, after: .stay) { [store] in
                    // The event may have changed in Calendar since the list loaded.
                    guard event.refresh() else { throw LauncherError("This event changed or was deleted. The list is up to date now.") }
                    event.startDate = event.startDate.addingTimeInterval(Double(minutes) * 60)
                    event.endDate = event.endDate.addingTimeInterval(Double(minutes) * 60)
                    try store.save(event, span: .thisEvent, commit: true)
                    return "Moved \(event.title ?? "the event") to \(event.startDate.formatted(date: .omitted, time: .shortened))."
                })
            }
        }
        verbs.append(Verb(title: "Copy Details", after: .keepOpen) {
            var text = (event.title ?? "") + "\n" + Self.when(event)
            if let location = event.location, !location.isEmpty { text += "\n" + location }
            if let link { text += "\n" + link.absoluteString }
            copyText(text); return "Details copied."
        })
        return LauncherResult(id: "event:" + id + ":\(event.startDate.timeIntervalSince1970)", title: event.title ?? "Untitled event",
                              detail: parts.joined(separator: " · "), symbol: link != nil ? "video" : "calendar",
                              action: .thing(Thing(verbs: verbs)), score: score)
    }

    static func when(_ event: EKEvent) -> String { when(start: event.startDate, end: event.endDate, allDay: event.isAllDay) }

    /// "Today 14:00–15:00", "Tomorrow, all day", "Fri 26 Sep 09:00–09:30".
    static func when(start: Date, end: Date, allDay: Bool) -> String {
        let day = dayName(start)
        if allDay { return day + ", all day" }
        let first = start.formatted(date: .omitted, time: .shortened)
        let last = end.formatted(date: .omitted, time: .shortened)
        let now = Date()
        if start <= now && end > now { return "Now until \(last)" }
        return "\(day) \(first)–\(last)"
    }

    static func dayName(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "Today" }
        if cal.isDateInTomorrow(date) { return "Tomorrow" }
        return date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
    }

    static func openApp(_ bundleID: String) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return }
        Frontmost.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }
}

/// Open reminders, overdue and soonest first. Words filter titles.
@MainActor
final class RemindersSource: ThingSource {
    let section = "Reminders"
    private var store: EKEventStore { Permissions.events }

    func load(_ filter: String) async throws -> [LauncherResult] {
        switch EKEventStore.authorizationStatus(for: .reminder) {
        case .fullAccess: break
        case .notDetermined: throw SourceProblem(text: "Allow Reminders access to list your reminders.", access: .reminders)
        default: throw SourceProblem(text: "Reminders access is off. Turn on Jevcast in Privacy & Security › Reminders.", access: .reminders)
        }
        let predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
        let reminders: [EKReminder] = await withCheckedContinuation { continuation in
            store.fetchReminders(matching: predicate) { found in
                nonisolated(unsafe) let found = found ?? []
                continuation.resume(returning: found)
            }
        }
        let cal = Calendar.current
        let sorted = reminders.sorted { lhs, rhs in
            let l = lhs.dueDateComponents.flatMap { cal.date(from: $0) } ?? .distantFuture
            let r = rhs.dueDateComponents.flatMap { cal.date(from: $0) } ?? .distantFuture
            return l != r ? l < r : (lhs.title ?? "") < (rhs.title ?? "")
        }
        let matching = filter.isEmpty ? sorted : sorted.filter { SearchRanking.score(query: filter, title: $0.title ?? "") != nil }
        return matching.prefix(80).enumerated().map { index, reminder in row(reminder, score: 3000 - Double(index)) }
    }

    private func row(_ reminder: EKReminder, score: Double) -> LauncherResult {
        var parts: [String] = []
        let cal = Calendar.current
        var overdue = false
        if let components = reminder.dueDateComponents, let due = cal.date(from: components) {
            let hasTime = components.hour != nil
            overdue = hasTime ? due < Date() : due < cal.startOfDay(for: Date())
            let day = CalendarSource.dayName(due)
            parts.append((overdue ? "Overdue · " : "") + (hasTime ? day + " " + due.formatted(date: .omitted, time: .shortened) : day))
        }
        if let list = reminder.calendar?.title { parts.append(list) }
        if let notes = reminder.notes?.split(whereSeparator: \.isNewline).first { parts.append(String(notes.prefix(60))) }
        let id = reminder.calendarItemIdentifier
        let verbs = [
            Verb(title: "Complete", after: .stay) { [store] in
                guard reminder.refresh() else { throw LauncherError("This reminder changed or was deleted.") }
                reminder.isCompleted = true
                try store.save(reminder, commit: true)
                return "Completed \(reminder.title ?? "the reminder")."
            },
            Verb(title: "Open in Reminders") {
                let url = URL(string: "x-apple-reminderkit://REMCDReminder/" + id)
                if url.map({ Frontmost.open($0) }) != true { CalendarSource.openApp("com.apple.reminders") }
                return nil
            },
            Verb(title: "Move to Tomorrow", after: .stay) { [store] in
                let tomorrow = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: Date()))!
                var components = cal.dateComponents([.year, .month, .day], from: tomorrow)
                if let old = reminder.dueDateComponents, let hour = old.hour { components.hour = hour; components.minute = old.minute ?? 0 }
                guard reminder.refresh() else { throw LauncherError("This reminder changed or was deleted.") }
                let oldDue = reminder.dueDateComponents.flatMap { cal.date(from: $0) }
                reminder.dueDateComponents = components
                // Time alarms move with the reminder. Location and relative alarms stay as they are.
                if let oldDue, let newDue = cal.date(from: components) {
                    let shift = newDue.timeIntervalSince(oldDue)
                    for alarm in reminder.alarms ?? [] where alarm.absoluteDate != nil {
                        alarm.absoluteDate = alarm.absoluteDate?.addingTimeInterval(shift)
                    }
                } else if components.hour != nil, let date = cal.date(from: components) { reminder.addAlarm(EKAlarm(absoluteDate: date)) }
                try store.save(reminder, commit: true)
                return "Moved \(reminder.title ?? "the reminder") to tomorrow."
            },
            Verb(title: "Copy Title", after: .stay) { copyText(reminder.title ?? ""); return "Title copied." }
        ]
        return LauncherResult(id: "reminder:" + id, title: reminder.title ?? "Untitled reminder", detail: parts.joined(separator: " · "),
                              symbol: overdue ? "exclamationmark.circle" : "circle", action: .thing(Thing(verbs: verbs)), score: score)
    }
}

/// People from Contacts, by name, then by email or phone number. Return writes an email when there is an address.
@MainActor
final class ContactsSource: ThingSource {
    let section = "Contacts"
    /// Writes to the address in Jevcast's Mail view, or nil to use the default mail app.
    private let compose: ((String) -> Void)?
    init(compose: ((String) -> Void)? = nil) { self.compose = compose }

    struct Person: Sendable {
        let id: String, name: String, organization: String
        let emails: [String], phones: [String]
    }

    func load(_ filter: String) async throws -> [LauncherResult] {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized: break
        case .notDetermined: throw SourceProblem(text: "Allow Contacts access to find people.", access: .contacts)
        default: throw SourceProblem(text: "Contacts access is off. Turn on Jevcast in Privacy & Security › Contacts.", access: .contacts)
        }
        guard !filter.isEmpty else { throw SourceProblem(text: "Type a name after “contact”, such as “contact sam”.") }
        let people = await Task.detached(priority: .userInitiated) { Self.search(filter) }.value
        return people.prefix(20).enumerated().map { index, person in row(person, score: 3000 - Double(index)) }
    }

    nonisolated static func search(_ text: String) -> [Person] {
        let store = CNContactStore()
        let keys: [CNKeyDescriptor] = [CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
                                       CNContactOrganizationNameKey as CNKeyDescriptor, CNContactEmailAddressesKey as CNKeyDescriptor,
                                       CNContactPhoneNumbersKey as CNKeyDescriptor]
        var found: [CNContact] = (try? store.unifiedContacts(matching: CNContact.predicateForContacts(matchingName: text), keysToFetch: keys)) ?? []
        if found.isEmpty, text.contains("@") {
            found = (try? store.unifiedContacts(matching: CNContact.predicateForContacts(matchingEmailAddress: text), keysToFetch: keys)) ?? []
        }
        if found.isEmpty, text.filter(\.isNumber).count >= 4 {
            let number = CNPhoneNumber(stringValue: text)
            found = (try? store.unifiedContacts(matching: CNContact.predicateForContacts(matching: number), keysToFetch: keys)) ?? []
        }
        return found.map { contact in
            let name = CNContactFormatter.string(from: contact, style: .fullName) ?? contact.organizationName
            return Person(id: contact.identifier, name: name.isEmpty ? "No name" : name, organization: contact.organizationName,
                          emails: contact.emailAddresses.map { String($0.value) },
                          phones: contact.phoneNumbers.map { $0.value.stringValue })
        }
    }

    private func row(_ person: Person, score: Double) -> LauncherResult {
        var verbs: [Verb] = []
        for email in person.emails.prefix(3) {
            // Jevcast's composer opens in the panel, so the panel stays open for it.
            verbs.append(Verb(title: "Email " + email, after: compose == nil ? .closeKeepFocus : .keepOpen) { [compose] in
                if let compose { compose(email) } else if let url = URL(string: "mailto:" + email) { Frontmost.open(url) }
                return nil
            })
        }
        for phone in person.phones.prefix(3) {
            let digits = phone.filter { $0.isNumber || $0 == "+" }
            verbs.append(Verb(title: "Message " + phone) {
                if let url = URL(string: "sms:" + digits) { Frontmost.open(url) }
                return nil
            })
            verbs.append(Verb(title: "Call " + phone) {
                if let url = URL(string: "tel:" + digits) { Frontmost.open(url) }
                return nil
            })
        }
        verbs.append(Verb(title: "Open in Contacts") {
            if let url = URL(string: "addressbook://" + person.id) { Frontmost.open(url) }
            return nil
        })
        for email in person.emails.prefix(3) { verbs.append(Verb(title: "Copy " + email, after: .stay) { copyText(email); return "Email copied." }) }
        for phone in person.phones.prefix(3) { verbs.append(Verb(title: "Copy " + phone, after: .stay) { copyText(phone); return "Number copied." }) }
        let detail = ([person.organization] + person.emails.prefix(1) + person.phones.prefix(1)).filter { !$0.isEmpty }.joined(separator: " · ")
        return LauncherResult(id: "contact:" + person.id, title: person.name, detail: detail, symbol: "person.crop.circle",
                              action: .thing(Thing(verbs: verbs)), score: score)
    }
}

@MainActor func copyText(_ text: String) {
    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
}
