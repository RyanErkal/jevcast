import LauncherCore
import SwiftUI

struct CalendarPageView: View {
    @ObservedObject var page: CalendarPage
    let list: SourcePage
    @State private var pickingDate = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The event details beside the calendar: 284 points in the smallest panel, up to 352.
    static func inspectorWidth(_ total: CGFloat) -> CGFloat { min(352, max(284, (total * 0.285).rounded())) }

    var body: some View {
        VStack(spacing: 0) {
            header.disabled(page.hasUnsavedChanges)
            Divider()
            if let problem = page.problem, page.editing == nil {
                VStack(spacing: 12) {
                    Text(problem.text).foregroundStyle(.secondary)
                    Button("Allow Calendar Access") { page.grant() }
                    Button("Connect Google Calendar", action: signIn).disabled(page.google == nil)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let message = page.errorMessage, page.editing == nil {
                VStack(spacing: 12) {
                    Image(systemName: "calendar.badge.exclamationmark").font(.largeTitle).foregroundStyle(.secondary)
                    Text(message).multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 460)
                    HStack {
                        Button("Refresh") { page.refresh() }
                        Button("Sign in with Google", action: signIn).disabled(page.google == nil)
                    }
                }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if page.mode == .list && page.source == .mac {
                list.content()
            } else {
                GeometryReader { geometry in
                    HStack(spacing: 0) {
                        VStack(spacing: 0) {
                            switch page.mode {
                            case .month: month
                            case .list: googleList
                            case .day, .threeDays, .week: CalendarTimeGrid(page: page)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .disabled(page.hasUnsavedChanges)
                        if page.editing != nil {
                            Divider()
                            CalendarEventEditor(page: page)
                                .disabled(page.saving)
                                .frame(width: Self.inspectorWidth(geometry.size.width))
                                .transition(.move(edge: .trailing).combined(with: .opacity))
                        } else if let event = page.selectedEvent {
                            Divider()
                            CalendarEventDetail(event: event, close: page.clearSelection, open: page.open, openCalendar: { page.openInCalendar(event) },
                                                edit: { page.beginEdit(event) }, delete: { page.deleting = event },
                                                respond: invitationAction(event),
                                                duplicate: { page.beginCreate(duplicate: event) },
                                                reply: { page.respond(to: event, answer: $0) },
                                                editSeries: { page.beginSeriesEdit(event) })
                                .disabled(page.saving)
                                .frame(width: Self.inspectorWidth(geometry.size.width))
                                .transition(.move(edge: .trailing).combined(with: .opacity))
                        }
                    }
                    .animation(reduceMotion || UISnapshots.directory != nil ? nil : .easeOut(duration: 0.16), value: page.selectedEvent?.id)
                    .animation(reduceMotion || UISnapshots.directory != nil ? nil : .easeOut(duration: 0.16), value: page.editing != nil)
                }
            }
        }
        .alert(deleteTitle, isPresented: Binding(get: { page.deleting != nil }, set: { if !$0 { page.deleting = nil } })) {
            Button("Cancel", role: .cancel) { page.deleting = nil }
            if page.deleting?.recurring == true {
                Button("Delete This Event", role: .destructive) { page.confirmDelete(future: false) }
                if page.deleting?.googleTarget == nil {
                    Button("Delete This and Future Events", role: .destructive) { page.confirmDelete(future: true) }
                }
            } else {
                Button("Delete", role: .destructive) { page.confirmDelete(future: false) }
            }
        } message: {
            Text(page.deleting?.guests.isEmpty == false ? "Delete this event and notify its guests? This cannot be undone." : "The event is removed from its calendar on every device. This cannot be undone here.")
        }
        .overlay(alignment: .bottom) {
            // A failed change made outside the editor, such as a move or a delete.
            if page.editing == nil, let problem = page.editProblem {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(problem).lineLimit(2)
                    Button("Dismiss") { page.editProblem = nil }.buttonStyle(.link)
                }
                .font(.system(size: 12)).padding(.horizontal, 12).padding(.vertical, 8)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous)).padding(.bottom, 12)
            } else if page.undoChange != nil && !page.hasUnsavedChanges {
                HStack(spacing: 10) {
                    Text("Event changed.")
                    Button("Undo") { page.undoLastChange() }.buttonStyle(.link)
                    Button { page.undoChange = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).accessibilityLabel("Dismiss undo")
                }
                .font(.system(size: 12)).padding(.horizontal, 12).padding(.vertical, 8)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8)).padding(.bottom, 12)
            }
        }
    }

    private var deleteTitle: String { "Delete “" + (page.deleting?.title ?? "event") + "”?" }

    private func invitationAction(_ event: CalendarPage.Event) -> (() -> Void)? {
        guard let openMail = page.openMail, let reference = event.invitation else { return nil }
        return { openMail(reference) }
    }

    private func signIn() { page.signIn() }

    /// One row: the month and the steps on the left; the source, refresh, and views on the right.
    private var header: some View {
        HStack(spacing: 10) {
            if page.mode == .list && page.source == .mac {
                Text("Upcoming").font(.system(size: 15, weight: .semibold))
            } else {
                Button { pickingDate.toggle() } label: {
                    HStack(spacing: 6) {
                        Text(page.title).font(.system(size: 20, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.77)
                        Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain).help("Jump to date")
                .popover(isPresented: $pickingDate, arrowEdge: .bottom) {
                    DatePicker("Jump to date", selection: Binding(get: { page.anchor }, set: {
                        page.showDayKeepingMode($0); pickingDate = false
                    }), displayedComponents: .date)
                    .datePickerStyle(.graphical).labelsHidden().padding(12).frame(width: 280)
                }
                stepper
            }
            Spacer(minLength: 8)
            HStack(spacing: 1) {
                ForEach(CalendarPage.Mode.allCases, id: \.self) { mode in
                    Button { page.setMode(mode) } label: {
                        Text(mode.rawValue).font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 10).frame(height: 26)
                    }
                    .buttonStyle(WorkspaceButtonStyle(selected: mode == page.mode))
                    .accessibilityAddTraits(mode == page.mode ? .isSelected : [])
                }
            }
            .padding(3).fixedSize()
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
            .help("← and → switch views")
            Spacer(minLength: 4)
            if page.loading || page.saving { ProgressView().controlSize(.mini).help(page.saving ? "Saving changes" : "Loading events") }
            if let notice = page.notice {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).help(notice).accessibilityLabel(notice)
            }
            Group {
                if let accounts = page.accounts {
                    CalendarAccountControls(page: page, accounts: accounts, signIn: signIn)
                } else { Label("Calendars", systemImage: "calendar").labelStyle(.iconOnly) }
            }
            .font(.system(size: 14)).foregroundStyle(.secondary)
            Button { page.refresh() } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless).foregroundStyle(.secondary).help("Refresh events")
            if page.writer != nil, !(page.mode == .list && page.source == .mac) {
                Button { page.beginCreate() } label: {
                    Label("New event", systemImage: "plus").font(.system(size: 12, weight: .semibold))
                }.buttonStyle(WorkspaceCreateStyle()).help("New event (⌘N)")
                    .accessibilityLabel("New event")
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 18).frame(height: WorkspaceLayout.controlsHeight)
    }

    /// ‹ Today › in one quiet group.
    private var stepper: some View {
        HStack(spacing: 0) {
            Button { page.step(-1) } label: { Image(systemName: "chevron.left").frame(width: 28, height: 27).contentShape(Rectangle()) }
                .help("Previous (↑)").accessibilityLabel("Previous")
            Button { page.today() } label: { Text("Today").padding(.horizontal, 6).frame(height: 27).contentShape(Rectangle()) }
                .help("Go to today")
            Button { page.step(1) } label: { Image(systemName: "chevron.right").frame(width: 28, height: 27).contentShape(Rectangle()) }
                .help("Next (↓)").accessibilityLabel("Next")
        }
        .buttonStyle(.plain).font(.system(size: 12, weight: .medium))
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.06)))
    }

    private var month: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(page.days.prefix(7), id: \.self) { day in
                    Text(day.formatted(.dateTime.weekday(.abbreviated)).uppercased())
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary).frame(maxWidth: .infinity)
                }
            }.padding(.vertical, 7)
            Divider()
            let weeks = stride(from: 0, to: page.days.count, by: 7).map { Array(page.days[$0..<min($0 + 7, page.days.count)]) }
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
        let events = page.events(on: day)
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
                CalendarEventButton(event: event, selected: page.selectedEvent?.id == event.id) { page.select(event) }.frame(height: 20)
            }
            if events.count > 3 {
                Button("+\(events.count - 3) more") { page.showDay(day) }.buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }.padding(5).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).opacity(page.inMonth(day) ? 1 : 0.5)
    }

    private var googleList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if page.displayedEvents.isEmpty { Text(page.loading ? "Loading events…" : "No events in this week.").foregroundStyle(.secondary).padding() }
                ForEach(page.days, id: \.self) { day in
                    let events = page.events(on: day)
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
                                }.padding(10).background(RoundedRectangle(cornerRadius: 7).fill(event.color.opacity(page.selectedEvent?.id == event.id ? 0.22 : 0.08)))
                            }.buttonStyle(.plain).accessibilityAddTraits(page.selectedEvent?.id == event.id ? .isSelected : [])
                        }
                    }
                }
            }.padding(16)
        }
    }
}

/// Which calendars show: every source together, this Mac only, or Google only; each Google
/// account's calendars; and adding or removing a Google account.
private struct CalendarAccountControls: View {
    @ObservedObject var page: CalendarPage
    @ObservedObject var accounts: GoogleCalendarAccounts
    let signIn: () -> Void
    @State private var error: String?
    var body: some View {
        let connected = accounts.connected
        HStack(spacing: 10) {
            Menu {
                if !connected.isEmpty { Toggle("All Calendars", isOn: choice(.all)) }
                Toggle("On This Mac", isOn: choice(.mac))
                if !connected.isEmpty { Toggle(connected.count == 1 ? connected[0].label : "Google", isOn: choice(.google)) }
                ForEach(connected, id: \.slot) { account in
                    Divider()
                    Section(account.label) {
                        ForEach(account.calendars) { calendar in
                            Toggle(calendar.summary, isOn: Binding(get: { account.enabledIDs.contains(calendar.id) }, set: {
                                account.setEnabled(calendar.id, enabled: $0); page.refresh()
                            }))
                        }
                        Button(account.editingAllowed ? "Change editing access…" : "Sign in to allow editing…") { page.signIn(account) }
                        Button("Disconnect " + account.label) {
                            do { try page.disconnect(account) } catch { self.error = "Could not remove the Calendar token from the Keychain. Try again." }
                        }
                    }
                }
                Divider()
                Toggle("Alert Before Meetings", isOn: Binding(get: { CalendarAlertCenter.shared.enabled }, set: { CalendarAlertCenter.shared.enabled = $0 }))
                Picker("Alert time", selection: Binding(get: { CalendarAlertCenter.shared.leadMinutes }, set: { CalendarAlertCenter.shared.leadMinutes = $0 })) {
                    ForEach(CalendarAlertCenter.leads, id: \.self) { Text("\($0) min before").tag($0) }
                }
                Button(connected.isEmpty ? "Connect Google Calendar…" : "Add Another Google Account…", action: signIn)
            } label: { Label(title(connected), systemImage: "calendar") }
                .labelStyle(.iconOnly).fixedSize().menuStyle(.borderlessButton)
                .help("Choose calendars · " + title(connected)).accessibilityLabel("Choose calendars: " + title(connected))
        }.alert("Google Calendar", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
    }

    private func choice(_ source: CalendarPage.Source) -> Binding<Bool> {
        Binding(get: { page.source == source }, set: { if $0 { page.use(source) } })
    }

    private func title(_ connected: [GoogleCalendarAccount]) -> String {
        switch page.source {
        case .all: return "All Calendars"
        case .mac: return "On This Mac"
        case .google: return connected.count == 1 ? connected[0].label : "Google"
        }
    }
}

struct CalendarEventButton: View {
    /// `title` alone, for Month and all-day rows; `line` adds the start time after the title, for
    /// short events; `block` puts the time range under the title.
    enum Style { case title, line, block }
    let event: CalendarPage.Event
    var selected = false
    var style = Style.title
    var fillsHeight = false
    /// The room across, when the caller knows it. A narrow event, as in Week, drops what does not
    /// fit before it cuts the title: the call mark first, then the time.
    var width: CGFloat?
    let select: () -> Void

    @State private var hovered = false
    private var narrow: Bool { (width ?? .infinity) < 96 }
    private var tiny: Bool { (width ?? .infinity) < 62 }

    var body: some View {
        Button(action: select) {
            HStack(alignment: .top, spacing: narrow ? 3 : 5) {
                RoundedRectangle(cornerRadius: 1.5).fill(event.color).frame(width: 3)
                    .frame(maxHeight: style == .block ? .infinity : 14)
                content
                Spacer(minLength: 0)
                if event.meetingURL != nil && style != .title && !narrow {
                    Image(systemName: "video.fill").font(.system(size: 8)).foregroundStyle(.secondary).padding(.top, 3)
                }
            }
            .padding(.leading, 3).padding(.trailing, narrow ? 2 : 7).padding(.vertical, style == .block ? 4 : 2)
            .frame(maxWidth: .infinity, maxHeight: fillsHeight ? .infinity : nil, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(event.color.opacity(selected ? 0.37 : hovered ? 0.27 : event.allDay ? 0.22 : 0.15)))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(event.color.opacity(selected ? 0.9 : hovered ? 0.55 : 0.15), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(event.title + " · " + when)
        .onHover { hovered = $0 }
        .accessibilityLabel(event.title + ", " + when)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private var content: some View {
        let title = Text(event.title).font(.system(size: narrow ? 11 : 12.5, weight: .semibold)).allowsTightening(true)
        switch style {
        case .title: title.lineLimit(1)
        case .line:
            // The time gives way when the title needs the room.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) { title.lineLimit(1); time(start) }
                title.lineLimit(1)
            }
        case .block:
            VStack(alignment: .leading, spacing: 1) {
                // In a very narrow column one cut line reads better than a word split across two.
                title.lineLimit(tiny ? 1 : 2)
                ViewThatFits(in: .horizontal) {
                    time(start + " – " + event.end.formatted(date: .omitted, time: .shortened))
                    time(start)
                    Color.clear.frame(width: 0, height: 0)
                }
            }
        }
    }

    private func time(_ text: String) -> some View {
        Text(text).font(.system(size: 10.5)).monospacedDigit().foregroundStyle(.secondary).lineLimit(1).fixedSize()
    }

    private var start: String { event.start.formatted(date: .omitted, time: .shortened) }
    private var when: String { event.allDay ? "All day" : start }
}
