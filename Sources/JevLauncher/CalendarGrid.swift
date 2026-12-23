import LauncherCore
import SwiftUI

/// Everything the days on screen show, read from the page once per change. Two equal states draw
/// the same calendar.
struct CalendarGridState: Equatable {
    let mode: CalendarPage.Mode
    let days: [Date]
    let byDay: [Date: [CalendarPage.Event]]
    let selectedID: String?
    let canWrite: Bool
    /// The month whose days show in full, in Month only.
    let month: Date?
    /// Whether an empty list still loads, in the list only.
    let loading: Bool

    @MainActor init(_ page: CalendarPage) {
        mode = page.mode; days = page.days; byDay = page.byDay
        selectedID = page.selectedEvent?.id
        canWrite = page.writer != nil
        month = page.mode == .month ? Calendar.current.dateInterval(of: .month, for: page.anchor)?.start : nil
        loading = page.mode == .list && page.loading
    }

    func events(on day: Date) -> [CalendarPage.Event] { byDay[day] ?? [] }
    func inMonth(_ day: Date) -> Bool { month.map { Calendar.current.isDate(day, equalTo: $0, toGranularity: .month) } ?? true }
}

/// The days on screen. It draws again only when `state` changes: a letter in the event editor, a
/// save in progress, or a refresh that found the same events leaves every event alone.
struct CalendarGrid: View, Equatable {
    let state: CalendarGridState
    /// For the actions; not watched.
    let page: CalendarPage

    nonisolated static func == (a: Self, b: Self) -> Bool { a.page === b.page && a.state == b.state }

    var body: some View {
        VStack(spacing: 0) {
            switch state.mode {
            case .month: month
            case .list: googleList
            case .day, .threeDays, .week: CalendarTimeGrid(state: state, page: page)
            }
        }
    }

    private var month: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(state.days.prefix(7), id: \.self) { day in
                    Text(day.formatted(.dateTime.weekday(.abbreviated)).uppercased())
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary).frame(maxWidth: .infinity)
                }
            }.padding(.vertical, 7)
            Divider()
            let weeks = stride(from: 0, to: state.days.count, by: 7).map { Array(state.days[$0..<min($0 + 7, state.days.count)]) }
            ForEach(weeks, id: \.first) { week in
                HStack(spacing: 0) {
                    ForEach(week, id: \.self) { day in
                        monthDay(day)
                        if day != week.last { Divider() }
                    }
                }.frame(maxHeight: .infinity)
                if week.first != weeks.last?.first { Divider() }
            }
        }
    }

    private func monthDay(_ day: Date) -> some View {
        let events = state.events(on: day)
        let today = Calendar.current.isDateInToday(day)
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Spacer()
                Button(day.formatted(.dateTime.day())) { page.showDay(day) }
                    .buttonStyle(.plain).font(.system(size: 12, weight: today ? .semibold : .medium)).monospacedDigit()
                    .foregroundStyle(today ? Color.white : .primary)
                    .frame(width: 23, height: 23)
                    .background(Circle().fill(today ? Color.accentColor : .clear))
            }
            ForEach(events.prefix(3)) { event in
                CalendarEventButton(event: event, selected: state.selectedID == event.id) { page.select(event) }.equatable().frame(height: 20)
            }
            if events.count > 3 {
                Button("+\(events.count - 3) more") { page.showDay(day) }.buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }.padding(5).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).opacity(state.inMonth(day) ? 1 : 0.5)
    }

    private var googleList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if state.byDay.isEmpty { Text(state.loading ? "Loading events…" : "No events in this week.").foregroundStyle(.secondary).padding() }
                ForEach(state.days, id: \.self) { day in
                    let events = state.events(on: day)
                    if !events.isEmpty {
                        Text(day.formatted(.dateTime.weekday(.wide).day().month(.wide))).font(.headline).padding(.top, 8)
                        ForEach(events) { event in
                            Button { page.select(event) } label: {
                                HStack(spacing: 12) {
                                    RoundedRectangle(cornerRadius: 2).fill(event.color).frame(width: 4)
                                    Text(event.allDay ? "All day" : event.start.formatted(date: .omitted, time: .shortened)).foregroundStyle(.secondary).frame(width: 78, alignment: .leading)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(event.title).fontWeight(.medium)
                                        Text([event.calendarName, event.location].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if event.meetingURL != nil { Image(systemName: "video") }
                                }.padding(10).background(RoundedRectangle(cornerRadius: 7).fill(event.color.opacity(state.selectedID == event.id ? 0.22 : 0.08)))
                            }.buttonStyle(.plain).accessibilityAddTraits(state.selectedID == event.id ? .isSelected : [])
                        }
                    }
                }
            }.padding(16)
        }
    }
}
