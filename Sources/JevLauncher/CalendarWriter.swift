import EventKit
import LauncherCore
import SwiftUI

/// A calendar an event can be saved to.
struct WritableCalendar: Identifiable, Equatable {
    let id: String
    let title: String
    let account: String
    let color: Color
}

/// An EventKit write has no If-Match. Compare the precise occurrence, known revision,
/// guest state and changed fields immediately before a reverse write.
struct CalendarLocalVersion: Equatable, Codable, Sendable {
    let id: String
    let calendarID: String
    let start: Date
    let end: Date
    let modified: Date?
    let title: String
    let location: String
    let notes: String
    let hasGuests: Bool
    let recurring: Bool

    static func read(_ event: EKEvent) -> Self? {
        guard let id = event.eventIdentifier, let calendarID = event.calendar?.calendarIdentifier,
              let start = event.startDate, let end = event.endDate else { return nil }
        return Self(id: id, calendarID: calendarID, start: start, end: end,
                    modified: event.lastModifiedDate, title: event.title ?? "", location: event.location ?? "",
                    notes: event.notes ?? "", hasGuests: event.hasAttendees, recurring: event.hasRecurrenceRules)
    }
}

/// The open editor: a new event, or a change to the event with `eventID`.
struct CalendarEditing: Equatable, Codable {
    var draft: CalendarEventDraft
    /// Nil for a new event.
    var eventID: String?
    /// The start of the occurrence being changed, so one day of a repeating event can be found.
    var occurrence: Date?
    var recurring = false
    /// For a repeating event: this event only, or this and every later one.
    var future = false
    var google: GoogleCalendarTarget?
    var original: CalendarEventDraft?
    var canChangeGuests = true
    var requestID = UUID()
    var localVersion: CalendarLocalVersion?
    var wholeSeries: Bool?
    var replaceRecurrence: Bool?
    var isNew: Bool { eventID == nil && google == nil }
}

/// Changes to events on this Mac's calendars. Tests use a fake; the app uses EventKit.
@MainActor
protocol CalendarWriting {
    func calendars() -> [WritableCalendar]
    var defaultCalendarID: String? { get }
    /// True when the Mac allows Jevcast to change events. Asks once when the user has not answered.
    func allowed() async -> Bool
    func save(_ draft: CalendarEventDraft, eventID: String?, occurrence: Date?, future: Bool) throws
    func saveChecked(_ draft: CalendarEventDraft, eventID: String?, occurrence: Date?, future: Bool,
                     expected: CalendarLocalVersion?) throws -> CalendarLocalVersion?
    func delete(eventID: String, occurrence: Date?, future: Bool) throws
}

extension CalendarWriting {
    func saveChecked(_ draft: CalendarEventDraft, eventID: String?, occurrence: Date?, future: Bool,
                     expected: CalendarLocalVersion?) throws -> CalendarLocalVersion? {
        guard expected == nil else { throw CalendarWriteError.missing }
        try save(draft, eventID: eventID, occurrence: occurrence, future: future)
        return nil
    }
}

enum CalendarWriteError: LocalizedError {
    case noAccess, missing, noCalendar, readOnly
    var errorDescription: String? {
        switch self {
        case .noAccess: return "Allow Calendar access in System Settings › Privacy & Security › Calendars."
        case .missing: return "This event changed or was removed. Refresh and try again."
        case .noCalendar: return "No calendar on this Mac accepts new events. Add an account in System Settings › Internet Accounts."
        case .readOnly: return "This calendar does not allow changes."
        }
    }
}

/// Writes through EventKit, so the change reaches the account's server without Calendar open.
/// Every change is one the user made in the editor or confirmed in a dialog.
@MainActor
struct EventKitCalendarWriter: CalendarWriting {
    private var store: EKEventStore { Permissions.events }

    func calendars() -> [WritableCalendar] {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return [] }
        return store.calendars(for: .event).filter(\.allowsContentModifications)
            .sorted { ($0.source.title, $0.title) < ($1.source.title, $1.title) }
            .map { WritableCalendar(id: $0.calendarIdentifier, title: $0.title, account: $0.source.title, color: CalendarPage.color(of: $0)) }
    }

    var defaultCalendarID: String? {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return nil }
        if let calendar = store.defaultCalendarForNewEvents, calendar.allowsContentModifications { return calendar.calendarIdentifier }
        return calendars().first?.id
    }

    func allowed() async -> Bool {
        if EKEventStore.authorizationStatus(for: .event) == .notDetermined { await Permissions.request(.calendars) }
        return EKEventStore.authorizationStatus(for: .event) == .fullAccess
    }

    func save(_ draft: CalendarEventDraft, eventID: String?, occurrence: Date?, future: Bool) throws {
        _ = try saveChecked(draft, eventID: eventID, occurrence: occurrence, future: future, expected: nil)
    }

    func saveChecked(_ draft: CalendarEventDraft, eventID: String?, occurrence: Date?, future: Bool,
                     expected: CalendarLocalVersion?) throws -> CalendarLocalVersion? {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { throw CalendarWriteError.noAccess }
        let event: EKEvent
        if let eventID {
            guard let found = find(eventID, occurrence: occurrence) else { throw CalendarWriteError.missing }
            guard let expected, CalendarLocalVersion.read(found) == expected else { throw CalendarWriteError.missing }
            guard found.calendar?.allowsContentModifications == true, found.organizer == nil || found.organizer?.isCurrentUser == true else { throw CalendarWriteError.readOnly }
            event = found
        } else { event = EKEvent(eventStore: store) }
        if let id = draft.calendarID {
            guard let calendar = store.calendar(withIdentifier: id), calendar.allowsContentModifications else { throw CalendarWriteError.noCalendar }
            if event.calendar?.calendarIdentifier != id { event.calendar = calendar }
        } else if event.calendar == nil {
            guard let fallback = defaultCalendarID.flatMap(store.calendar(withIdentifier:)) else { throw CalendarWriteError.noCalendar }
            event.calendar = fallback
        }
        let times = draft.storedTimes()
        event.title = draft.trimmedTitle
        event.isAllDay = draft.allDay
        if !draft.allDay { event.timeZone = TimeZone(identifier: draft.timeZoneID) }
        if let minutes = draft.reminderMinutes {
            event.alarms = minutes < 0 ? [] : [EKAlarm(relativeOffset: -Double(minutes) * 60)]
        }
        if (eventID == nil || future), draft.repeatEvery != .never {
            let frequency: EKRecurrenceFrequency
            switch draft.repeatEvery {
            case .daily: frequency = .daily
            case .weekly: frequency = .weekly
            case .monthly: frequency = .monthly
            case .yearly: frequency = .yearly
            case .never: throw CalendarWriteError.missing
            }
            event.recurrenceRules = [EKRecurrenceRule(recurrenceWith: frequency, interval: draft.repeatInterval,
                                                      end: draft.repeatCount.map { EKRecurrenceEnd(occurrenceCount: $0) })]
        }
        event.startDate = times.start
        // EventKit's all-day end is the last day itself, not the day after.
        event.endDate = draft.allDay ? times.end.addingTimeInterval(-1) : times.end
        event.location = draft.location.isEmpty ? nil : draft.location
        event.notes = draft.notes.isEmpty ? nil : draft.notes
        try store.save(event, span: future ? .futureEvents : .thisEvent, commit: true)
        return CalendarLocalVersion.read(event)
    }

    func delete(eventID: String, occurrence: Date?, future: Bool) throws {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { throw CalendarWriteError.noAccess }
        guard let event = find(eventID, occurrence: occurrence) else { throw CalendarWriteError.missing }
        guard event.calendar?.allowsContentModifications == true else { throw CalendarWriteError.readOnly }
        try store.remove(event, span: future ? .futureEvents : .thisEvent, commit: true)
    }

    /// The event, or for a repeating event the one occurrence that starts at `occurrence`.
    private func find(_ id: String, occurrence: Date?) -> EKEvent? {
        if let occurrence {
            let predicate = store.predicateForEvents(withStart: occurrence.addingTimeInterval(-1), end: occurrence.addingTimeInterval(86_400), calendars: nil)
            if let match = store.events(matching: predicate).first(where: { $0.eventIdentifier == id && abs($0.startDate.timeIntervalSince(occurrence)) < 1 }) {
                return match
            }
        }
        guard let event = store.event(withIdentifier: id) else { return nil }
        // Without the occurrence, only an event that does not repeat is safe to change.
        return occurrence == nil || !event.hasRecurrenceRules ? event : nil
    }
}
