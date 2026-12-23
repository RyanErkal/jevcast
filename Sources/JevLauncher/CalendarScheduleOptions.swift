import SwiftUI
import LauncherCore

struct CalendarScheduleOptions: View {
    @ObservedObject var page: CalendarPage
    @Binding var draft: CalendarEventDraft
    let isNew: Bool

    var body: some View {
        Group {
            if !draft.allDay {
                CalendarZonePicker(zone: $draft.timeZoneID).equatable()
                conflicts
            }
            Picker("Reminder", selection: $draft.reminderMinutes) {
                Text(isNew ? "Calendar default" : "Keep existing").tag(Int?.none)
                Text("None").tag(Optional(-1))
                Text("At start").tag(Optional(0))
                ForEach([5, 10, 15, 30, 60, 1440], id: \.self) { minutes in
                    Text(minutes == 1440 ? "1 day before" : "\(minutes) min before").tag(Optional(minutes))
                }
            }
            if page.editing?.future == true, page.editing?.google == nil {
                Toggle("Replace repeat schedule from here", isOn: Binding(get: {
                    page.editing?.replaceRecurrence == true
                }, set: { enabled in
                    page.editing?.replaceRecurrence = enabled
                    if enabled && draft.repeatEvery == .never { draft.repeatEvery = .weekly }
                }))
            }
            if isNew || (page.editing?.replaceRecurrence == true && (page.editing?.future == true || page.editing?.wholeSeries == true)) {
                Picker("Repeat", selection: $draft.repeatEvery) {
                    ForEach(CalendarRepeat.allCases.filter { isNew || $0 != .never }, id: \.self) { Text($0.rawValue).tag($0) }
                }
                if draft.repeatEvery != .never {
                    Stepper("Every \(draft.repeatInterval) \(unit)", value: $draft.repeatInterval, in: 1...99)
                    Toggle("End after a set number", isOn: Binding(get: { draft.repeatCount != nil }, set: { draft.repeatCount = $0 ? 10 : nil }))
                    if let count = draft.repeatCount {
                        Stepper("\(count) occurrences", value: Binding(get: { draft.repeatCount ?? count }, set: { draft.repeatCount = $0 }), in: 2...999)
                    }
                }
            } else if page.editing?.wholeSeries == true {
                Text("Custom repeat schedule kept. Change its rules in Google Calendar.").font(.caption).foregroundStyle(.secondary)
            }
        }.controlSize(.small)
    }

    private var unit: String {
        let unit: String
        switch draft.repeatEvery {
        case .daily: unit = "day"
        case .weekly: unit = "week"
        case .monthly: unit = "month"
        case .yearly: unit = "year"
        case .never: unit = ""
        }
        return unit + (draft.repeatInterval > 1 ? "s" : "")
    }

    @ViewBuilder private var conflicts: some View {
        let busy = page.events.filter { event in
            guard !event.free && !event.allDay && event.end > event.start else { return false }
            if isNew { return true }
            if let target = page.editing?.google { return event.googleTarget != target || event.calendarID != draft.calendarID }
            return event.localID != page.editing?.eventID || event.start != page.editing?.occurrence
        }
        if let conflict = busy.first(where: { $0.start < draft.end && $0.end > draft.start }) {
            Text("Overlaps \(conflict.title)").foregroundStyle(.orange).lineLimit(2)
            if let last = page.days.last, let end = Calendar.current.date(byAdding: .day, value: 1, to: last),
               let next = draft.nextAvailable(busy: busy.map { .init(start: $0.start, end: $0.end) }, until: end) {
                Button("Next free time: " + next.formatted(date: .abbreviated, time: .shortened)) {
                    let length = draft.end.timeIntervalSince(draft.start)
                    draft.start = next; draft.end = next.addingTimeInterval(length)
                }.buttonStyle(.link).help("Uses events in the calendars shown here.")
            }
        }
    }
}

/// More than 400 time zones. The menu is made again only when the chosen one changes, not at every
/// letter typed elsewhere in the editor.
private struct CalendarZonePicker: View, Equatable {
    @Binding var zone: String
    private static let zones = [TimeZone.current.identifier] + TimeZone.knownTimeZoneIdentifiers.filter { $0 != TimeZone.current.identifier }

    nonisolated static func == (a: Self, b: Self) -> Bool { a.shown == b.shown }
    /// The zone this menu was made with; reading the binding gives the one chosen now.
    private let shown: String

    init(zone: Binding<String>) { _zone = zone; shown = zone.wrappedValue }

    var body: some View {
        Picker("Time zone", selection: $zone) {
            ForEach(Self.zones, id: \.self) { zone in Text(zone.replacingOccurrences(of: "_", with: " ")).tag(zone) }
        }
    }
}
