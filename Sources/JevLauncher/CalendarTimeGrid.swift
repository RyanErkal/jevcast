import LauncherCore
import SwiftUI

/// Day, 3 Days, and Week: the day headers, all-day events, and a scrolling hourly grid.
struct CalendarTimeGrid: View {
    let state: CalendarGridState
    /// For the actions. The grid draws from `state` and does not watch the page.
    let page: CalendarPage
    private let rail: CGFloat = 62
    @AppStorage("calendarHourHeight") private var spacing = 62
    private var hourHeight: CGFloat { [48, 62, 80].contains(spacing) ? CGFloat(spacing) : 62 }
    /// Room above midnight and below the last hour, so their labels are not cut off.
    private let top: CGFloat = 8
    private var calendar: Calendar { .current }
    private var gridHeight: CGFloat { hourHeight * 24 + top * 2 }

    var body: some View {
        VStack(spacing: 0) {
            dayHeaders
            if allDayRows > 0 { allDay }
            Divider()
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    ZStack(alignment: .topLeading) {
                        // Each hour's row starts `top` above its line, so scrolling to it shows the label.
                        VStack(spacing: 0) {
                            ForEach(0..<24) { hour in Color.clear.frame(height: hourHeight).id(hour) }
                            Color.clear.frame(height: top * 2)
                        }
                        GeometryReader { geometry in
                            let dayWidth = max(1, (geometry.size.width - rail) / CGFloat(max(1, state.days.count)))
                            todayTint(dayWidth: dayWidth, height: gridHeight).offset(x: rail)
                            lines(width: geometry.size.width, dayWidth: dayWidth)
                            CalendarCreationArea(page: page, days: state.days, dayWidth: dayWidth, hourHeight: hourHeight)
                                .frame(width: max(0, geometry.size.width - rail), height: hourHeight * 24).offset(x: rail, y: top)
                            // One timer draws both the faint line under the events and the clock over them.
                            TimelineView(.periodic(from: .now, by: 30)) { context in
                                ZStack(alignment: .topLeading) {
                                    nowAcross(now: context.date, width: geometry.size.width)
                                    ForEach(Array(state.days.enumerated()), id: \.element) { index, day in
                                        eventColumn(day: day, width: dayWidth, index: index)
                                    }
                                    clock(now: context.date, width: geometry.size.width, dayWidth: dayWidth)
                                }
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            }
                        }
                    }
                    .frame(height: gridHeight)
                }
                .onAppear { proxy.scrollTo(firstHour, anchor: .top) }
            }
        }
    }

    /// Opens at 08:00, or earlier when an event on screen starts earlier.
    private var firstHour: Int {
        let starts = state.days.flatMap { day in
            state.events(on: day).filter { !$0.allDay && calendar.isDate($0.start, inSameDayAs: day) }
                .map { calendar.component(.hour, from: $0.start) }
        }
        return min(8, starts.min() ?? 8)
    }

    private var dayHeaders: some View {
        HStack(spacing: 0) {
            Text(TimeZone.current.abbreviation() ?? "").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                .frame(width: rail - 10, alignment: .trailing).padding(.trailing, 10)
                .help(TimeZone.current.identifier.replacingOccurrences(of: "_", with: " "))
            ForEach(state.days, id: \.self) { day in
                Button { if state.mode != .day { page.showDay(day) } } label: { dayLabel(day) }
                    .buttonStyle(.plain).help(state.mode == .day ? "" : "Show this day")
            }
        }
        .frame(height: 49)
    }

    @ViewBuilder private func dayLabel(_ day: Date) -> some View {
        let today = calendar.isDateInToday(day)
        let number = Text(day.formatted(.dateTime.day())).font(.system(size: 15, weight: .semibold)).monospacedDigit()
            .foregroundStyle(today ? Color.white : .primary)
            .frame(width: 28, height: 28)
            .background(Capsule().fill(today ? Color.accentColor : .clear))
        let weekday = { (style: Date.FormatStyle.Symbol.Weekday) in
            Text(day.formatted(.dateTime.weekday(style))).foregroundStyle(today ? Color.accentColor : .secondary)
        }
        Group {
            if state.days.count <= 3 {
                HStack(spacing: 8) {
                    number
                    weekday(.wide).font(.system(size: 14, weight: .medium))
                    if state.mode == .day { Text(day.formatted(.dateTime.month(.wide))).font(.system(size: 13)).foregroundStyle(.secondary) }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
            } else {
                HStack(spacing: 5) { weekday(.abbreviated).font(.system(size: 12)); number }
                    .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
        .background(today && state.days.count > 1 ? Color.accentColor.opacity(0.055) : .clear)
    }

    private var allDayRows: Int { min(3, state.days.map { state.events(on: $0).filter(\.allDay).count }.max() ?? 0) }

    private var allDay: some View {
        HStack(alignment: .top, spacing: 0) {
            Text("All day").font(.system(size: 10)).foregroundStyle(.secondary)
                .frame(width: rail - 10, alignment: .trailing).padding(.trailing, 10).padding(.top, 9)
            ForEach(state.days, id: \.self) { day in
                let events = state.events(on: day).filter(\.allDay)
                VStack(spacing: 2) {
                    ForEach(events.prefix(3)) { event in
                        CalendarEventButton(event: event, selected: state.selectedID == event.id) { page.select(event) }.equatable().frame(height: 20)
                    }
                    if events.count > 3 {
                        Button("+\(events.count - 3) more") { page.showDay(day); page.setMode(.list) }
                            .buttonStyle(.plain).font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 3).padding(.vertical, 5)
                .frame(maxWidth: .infinity, minHeight: CGFloat(allDayRows) * 22 + 10, alignment: .top)
                .background(calendar.isDateInToday(day) && state.days.count > 1 ? Color.accentColor.opacity(0.055) : .clear)
            }
        }
    }

    @ViewBuilder private func todayTint(dayWidth: CGFloat, height: CGFloat) -> some View {
        if state.days.count > 1, let index = state.days.firstIndex(where: calendar.isDateInToday) {
            Rectangle().fill(Color.accentColor.opacity(0.055)).frame(width: dayWidth, height: height)
                .offset(x: CGFloat(index) * dayWidth).allowsHitTesting(false)
        }
    }

    private func lines(width: CGFloat, dayWidth: CGFloat) -> some View {
        Path { path in
            for hour in 0...24 {
                let y = top + CGFloat(hour) * hourHeight
                path.move(to: CGPoint(x: rail, y: y)); path.addLine(to: CGPoint(x: width, y: y))
            }
            for day in 0...state.days.count {
                let x = rail + CGFloat(day) * dayWidth
                path.move(to: CGPoint(x: x, y: top)); path.addLine(to: CGPoint(x: x, y: top + hourHeight * 24))
            }
        }.stroke(Color.secondary.opacity(0.16), lineWidth: 0.5).allowsHitTesting(false)
    }

    /// Where the current time falls in the grid, when today is on screen.
    private func now(_ date: Date) -> (index: Int, y: CGFloat)? {
        guard let index = state.days.firstIndex(where: { calendar.isDate($0, inSameDayAs: date) }) else { return nil }
        return (index, top + CGFloat(CalendarTimeLayout.minute(date, on: state.days[index], calendar: calendar)) / 60 * hourHeight)
    }

    /// A faint line for the current time across the other days, under their events.
    @ViewBuilder private func nowAcross(now date: Date, width: CGFloat) -> some View {
        if state.days.count > 1, let y = now(date)?.y {
            Rectangle().fill(Color.red.opacity(0.3)).frame(width: max(0, width - rail), height: 1)
                .offset(x: rail, y: y - 0.5).allowsHitTesting(false)
        }
    }

    /// Hour labels and the current time. A label near the current time gives way to it.
    private func clock(now date: Date, width: CGFloat, dayWidth: CGFloat) -> some View {
        let current = now(date)
        let midnight = calendar.startOfDay(for: date)
        return ZStack(alignment: .topLeading) {
            ForEach(0..<25) { hour in
                let y = top + CGFloat(hour) * hourHeight
                if current.map({ abs($0.y - y) >= 11 }) ?? true {
                    Text((calendar.date(byAdding: .hour, value: hour % 24, to: midnight) ?? midnight).formatted(date: .omitted, time: .shortened))
                        .font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                        .frame(width: rail - 10, alignment: .trailing).offset(y: y - 6)
                }
            }
            if let current {
                HStack(spacing: 0) {
                    Circle().fill(Color.red).frame(width: 7, height: 7)
                    Rectangle().fill(Color.red).frame(height: 1.5)
                }
                .frame(width: dayWidth + 3.5).offset(x: rail + CGFloat(current.index) * dayWidth - 3.5, y: current.y - 3.5)
                Text(date.formatted(date: .omitted, time: .shortened)).font(.system(size: 10, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(.white).padding(.horizontal, 4).frame(height: 15).background(Capsule().fill(Color.red))
                    .fixedSize().frame(width: rail - 6, alignment: .trailing).offset(y: current.y - 7.5)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
    }

    @ViewBuilder private func eventColumn(day: Date, width: CGFloat, index: Int) -> some View {
        let events = state.events(on: day).filter { !$0.allDay }
        let byID = Dictionary(events.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let placements = CalendarTimeLayout.placements(events.map { .init(id: $0.id, start: $0.start, end: $0.end) }, on: day)
        ForEach(placements, id: \.id) { placement in
            if let event = byID[placement.id] {
                let lane = (width - 6) / CGFloat(placement.columns)
                let height = max(18, CGFloat(placement.endMinute - placement.startMinute) / 60 * hourHeight - 2)
                let across = max(10, lane - (placement.column + 1 < placement.columns ? 2 : 0))
                CalendarGridEvent(page: page, event: event, selected: state.selectedID == event.id, canChange: state.canWrite && event.editable,
                                  block: height >= 38, dayWidth: width, hourHeight: hourHeight, across: across)
                    .equatable()
                    .frame(width: across, height: height)
                    .offset(x: rail + CGFloat(index) * width + 3 + CGFloat(placement.column) * lane,
                            y: top + CGFloat(placement.startMinute) / 60 * hourHeight + 1)
            }
        }
    }
}

/// Drag across an empty slot for a draft of that length; only the editor can save the draft.
private struct CalendarCreationArea: View {
    let page: CalendarPage
    let days: [Date]
    let dayWidth: CGFloat
    let hourHeight: CGFloat
    @GestureState private var range: DragGesture.Value?

    var body: some View {
        Color.clear.contentShape(Rectangle())
            .overlay(alignment: .topLeading) {
                if let range {
                    let slot = selection(range)
                    RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.22))
                        .frame(width: max(1, dayWidth - 4), height: max(19, CGFloat(slot.length) * hourHeight / 60))
                        .overlay(alignment: .topLeading) {
                            Text(time(slot.start) + " – " + time(slot.start + slot.length))
                                .font(.system(size: 11, weight: .semibold)).monospacedDigit().lineLimit(1)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                        }
                        .offset(x: CGFloat(slot.day) * dayWidth + 2, y: CGFloat(slot.start) * hourHeight / 60)
                        .allowsHitTesting(false)
                }
            }
            .onTapGesture(count: 2) { point in
                let index = Int(point.x / dayWidth)
                guard days.indices.contains(index) else { return }
                page.beginCreate(on: days[index], minute: Int(point.y / hourHeight * 60))
            }
            .gesture(DragGesture(minimumDistance: 9)
                .updating($range) { value, state, _ in state = value }
                .onEnded { value in
                    let slot = selection(value)
                    guard days.indices.contains(slot.day) else { return }
                    page.beginCreate(on: days[slot.day], minute: slot.start, duration: slot.length)
                })
    }

    private func time(_ minutes: Int) -> String {
        String(format: "%02d:%02d", minutes / 60, minutes % 60)
    }

    private func selection(_ value: DragGesture.Value) -> (day: Int, start: Int, length: Int) {
        let lower = min(value.startLocation.y, value.location.y), upper = max(value.startLocation.y, value.location.y)
        let start = min(1410, max(0, Int(lower / hourHeight * 4) * 15))
        let end = min(1440, max(start + 15, Int(ceil(upper / hourHeight * 4)) * 15))
        return (Int(value.startLocation.x / dayWidth), start, end - start)
    }
}

/// One event in the hourly grid. An event Jevcast can change moves when dragged: up and down by
/// quarter hours, sideways by days. It is saved when dropped. It draws again only when what it
/// shows changes, so selecting one event leaves the others alone.
private struct CalendarGridEvent: View, Equatable {
    let page: CalendarPage
    let event: CalendarPage.Event
    let selected: Bool
    let canChange: Bool
    let block: Bool
    let dayWidth: CGFloat
    let hourHeight: CGFloat
    let across: CGFloat
    @State private var drag = CGSize.zero
    @GestureState private var resize: CGFloat = 0

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.page === b.page && a.selected == b.selected && a.canChange == b.canChange && a.block == b.block && a.dayWidth == b.dayWidth
            && a.hourHeight == b.hourHeight && a.across == b.across && a.event == b.event
    }

    var body: some View {
        let button = CalendarEventButton(event: event, selected: selected,
                                         style: block ? .block : .line, fillsHeight: true, width: across) { page.select(event) }
        if canChange {
            button.offset(snapped).zIndex(drag == .zero ? 0 : 1).opacity(drag == .zero ? 1 : 0.8)
                .simultaneousGesture(DragGesture(minimumDistance: 6)
                    .onChanged { drag = $0.translation }
                    .onEnded { value in
                        let move = Self.move(value.translation, dayWidth: dayWidth, hourHeight: hourHeight)
                        drag = .zero
                        page.move(event, minutes: move.minutes, days: move.days)
                    })
                .overlay(alignment: .bottom) {
                    if selected {
                        Capsule().fill(event.color).frame(width: min(24, across), height: 4)
                            .padding(.vertical, 4).contentShape(Rectangle())
                            .offset(y: resize)
                            .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
                                .updating($resize) { value, state, _ in state = value.translation.height }
                                .onEnded { value in
                                    let change = CalendarEventDraft.snappedMinutes(Double(value.translation.height / hourHeight * 60))
                                    page.move(event, minutes: change, days: 0, resizing: true)
                                })
                            .help("Drag to change the end time")
                    }
                }
        } else { button }
    }

    /// The dragged distance as whole days and quarter hours.
    static func move(_ translation: CGSize, dayWidth: CGFloat, hourHeight: CGFloat) -> (minutes: Int, days: Int) {
        (CalendarEventDraft.snappedMinutes(Double(translation.height / hourHeight * 60)), Int((translation.width / max(1, dayWidth)).rounded()))
    }

    private var snapped: CGSize {
        let move = Self.move(drag, dayWidth: dayWidth, hourHeight: hourHeight)
        return CGSize(width: CGFloat(move.days) * dayWidth, height: CGFloat(move.minutes) / 60 * hourHeight)
    }
}
