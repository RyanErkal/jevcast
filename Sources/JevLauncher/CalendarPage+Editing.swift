import AppKit
import EventKit
import LauncherCore

/// A draft always names a specific destination. Never fall back to a different account at save.
extension CalendarPage {
    var writableCalendars: [WritableCalendar] {
        if let editing, !editing.isNew, editing.google == nil { return writer?.calendars() ?? [] }
        let remote = connectedGoogle.flatMap { account in
            account.calendars.filter { account.canEdit($0.id) }.map { calendar in
                WritableCalendar(id: account.destination(calendar.id), title: calendar.summary, account: account.label,
                                 color: Self.googleColor(calendar.backgroundColor))
            }
        }
        if let target = editing?.google {
            return remote.filter { $0.id == editing?.draft.calendarID && $0.id.hasSuffix(":" + target.calendarID) }
        }
        if source == .google { return remote }
        return (writer?.calendars() ?? []) + (source == .all ? remote : [])
    }

    func destination(_ id: String?) -> (account: GoogleCalendarAccount, calendar: String)? {
        for account in connectedGoogle {
            if let calendar = account.calendars.first(where: { account.destination($0.id) == id && account.canEdit($0.id) }) {
                return (account, calendar.id)
            }
        }
        return nil
    }

    /// Opens the editor for a new event on `day` (today's anchor when nil), at `minute` of the day when given.
    func beginCreate(on day: Date? = nil, minute: Int? = nil, duration: Int? = nil, duplicate: Event? = nil) {
        guard let writer, editing == nil, !saving else { return }
        editProblem = nil
        let target = day ?? (Calendar.current.isDateInToday(anchor) || days.contains(where: Calendar.current.isDateInToday) ? Date() : anchor)
        var draft = CalendarEventDraft.new(on: target, minute: minute)
        if let duration { draft.end = draft.start.addingTimeInterval(Double(duration) * 60) }
        if let duplicate {
            draft.title = duplicate.title; draft.start = duplicate.start
            draft.end = duplicate.allDay ? duplicate.end.addingTimeInterval(-1) : duplicate.end
            draft.allDay = duplicate.allDay; draft.notes = duplicate.notes; draft.location = duplicate.location
        }
        Task { @MainActor [weak self] in
            guard let self, self.editing == nil else { return }
            if self.source == .mac || (self.source == .all && self.writableCalendars.isEmpty) {
                guard await writer.allowed() else { self.editProblem = CalendarWriteError.noAccess.localizedDescription; return }
            }
            guard self.editing == nil else { return }
            let choices = self.writableCalendars
            if self.source == .google, choices.isEmpty {
                self.editProblem = "Sign in with event editing enabled or switch to a writable Mac calendar."
                return
            }
            let preferred = duplicate?.calendarID ?? self.defaults?.string(forKey: "calendarLastWritten")
            draft.calendarID = choices.first { $0.id == preferred }?.id
                ?? choices.first { $0.id == writer.defaultCalendarID }?.id ?? choices.first?.id
            guard draft.calendarID != nil else { self.editProblem = CalendarWriteError.noCalendar.localizedDescription; return }
            self.clearSelection()
            self.editing = CalendarEditing(draft: draft)
        }
    }

    func beginEdit(_ event: Event) {
        guard writer != nil, event.editable, editing == nil, !saving, event.localID != nil || event.googleTarget != nil else { return }
        editProblem = nil
        // An all-day event ends at the start of the next day; the editor shows its last day.
        let end = event.allDay ? max(event.start, event.end.addingTimeInterval(-1)) : event.end
        var draft = CalendarEventDraft(title: event.title, start: event.start, end: end, allDay: event.allDay,
                                       calendarID: event.calendarID, location: event.location, notes: event.notes)
        draft.timeZoneID = event.timeZone ?? TimeZone.current.identifier
        draft.guests = event.guestEmails?.joined(separator: ", ") ?? ""
        editing = CalendarEditing(draft: draft, eventID: event.localID, occurrence: event.start, recurring: event.recurring,
                                  google: event.googleTarget, original: draft, canChangeGuests: event.guestEmails != nil,
                                  localVersion: event.localVersion)
    }

    func beginSeriesEdit(_ event: Event) {
        guard !hasUnsavedChanges, event.editable, let seriesID = event.seriesID, let uid = event.uid,
              let destination = destination(event.calendarID) else { return }
        saving = true; editProblem = nil
        Task { @MainActor in
            defer { saving = false }
            do {
                let series = try await destination.account.series(calendar: destination.calendar, seriesID: seriesID, uid: uid)
                guard let etag = series.etag, destination.account.destination(destination.calendar) == event.calendarID else {
                    throw GoogleCalendarError.changed
                }
                var draft = CalendarEventDraft(title: series.title, start: series.start,
                    end: series.allDay ? series.end.addingTimeInterval(-1) : series.end, allDay: series.allDay,
                    calendarID: event.calendarID, location: series.location, notes: series.notes)
                draft.timeZoneID = series.timeZone ?? TimeZone.current.identifier
                draft.guests = series.guestEmails?.joined(separator: ", ") ?? ""
                let simple = draft.readSimpleRecurrence(series.recurrence ?? [])
                let target = GoogleCalendarTarget(calendarID: destination.calendar, eventID: seriesID, etag: etag)
                editing = CalendarEditing(draft: draft, recurring: true, google: target, original: draft,
                                          canChangeGuests: series.guestEmails != nil, wholeSeries: true, replaceRecurrence: simple)
            } catch { editProblem = error.localizedDescription }
        }
    }

    func cancelEdit() { if !saving { editing = nil; editProblem = nil } }

    /// Saves the open editor. A problem stays in the editor; nothing is saved until it is fixed.
    func saveEdit() {
        guard let writer, let editing, !saving else { return }
        if let problem = editing.draft.problem { editProblem = problem; return }
        let draft = editing.draft
        if let destination = destination(draft.calendarID) {
            let change: GoogleCalendarChange
            if let target = editing.google, let before = editing.original, target.calendarID == destination.calendar,
               before.calendarID == draft.calendarID {
                change = .edit(target, before: before, after: draft)
            } else if editing.isNew {
                change = .create(calendarID: destination.calendar, draft: draft, id: editing.requestID)
            } else { editProblem = CalendarWriteError.missing.localizedDescription; return }
            submit(change, account: destination.account, allowUndo: editing.wholeSeries != true) { [weak self] in
                self?.defaults?.set(draft.calendarID, forKey: "calendarLastWritten")
                self?.editing = nil
                if editing.wholeSeries != true { self?.anchorIfHidden(draft.start) }
            }
            return
        }
        guard editing.google == nil, !draft.addMeet, draft.guests.isEmpty,
              writer.calendars().contains(where: { $0.id == draft.calendarID }) else {
            editProblem = CalendarWriteError.readOnly.localizedDescription; return
        }
        do {
            var local = draft
            if !editing.isNew && !(editing.future && editing.replaceRecurrence == true) { local.repeatEvery = .never }
            let saved = try writer.saveChecked(local, eventID: editing.eventID, occurrence: editing.occurrence,
                                               future: editing.recurring && editing.future, expected: editing.localVersion)
            undoChange = .local(before: editing.original, after: local, original: editing.localVersion, saved: saved)
            if let id = editing.draft.calendarID { defaults?.set(id, forKey: "calendarLastWritten") }
            self.editing = nil; editProblem = nil
            anchorIfHidden(editing.draft.start)
            changed()
        } catch { editProblem = error.localizedDescription }
    }

    /// Deletes the event waiting in `deleting`, after the user confirmed it.
    func confirmDelete(future: Bool) {
        guard let writer, let event = deleting, event.editable, !saving else { deleting = nil; return }
        deleting = nil
        if let target = event.googleTarget, let account = destination(event.calendarID)?.account {
            submit(.remove(target), account: account) { [weak self] in self?.clearSelection() }
            return
        }
        guard let id = event.localID else { editProblem = CalendarWriteError.missing.localizedDescription; return }
        do {
            try writer.delete(eventID: id, occurrence: event.start, future: event.recurring && future)
            undoChange = nil
            clearSelection(); editProblem = nil
            changed()
        } catch { editProblem = error.localizedDescription }
    }

    /// Moves a dropped event by whole quarter hours and days. A repeating event moves this one day only.
    func move(_ event: Event, minutes: Int, days: Int, resizing: Bool = false) {
        guard let writer, event.editable, !saving, editing == nil, minutes != 0 || days != 0 else { return }
        let end = event.allDay ? max(event.start, event.end.addingTimeInterval(-1)) : event.end
        var before = CalendarEventDraft(title: event.title, start: event.start, end: end, allDay: event.allDay, calendarID: event.calendarID,
                                        location: event.location, notes: event.notes)
        before.timeZoneID = event.timeZone ?? TimeZone.current.identifier
        var draft = before.moved(minutes: minutes, days: days)
        if resizing { draft.start = before.start; draft.end = max(draft.end, before.start.addingTimeInterval(900)) }
        if let problem = draft.problem { editProblem = problem; return }
        if !event.guests.isEmpty || event.localVersion?.hasGuests == true || (event.googleTarget != nil && event.guestEmails == nil) {
            beginEdit(event); editing?.draft.start = draft.start; editing?.draft.end = draft.end
            return
        }
        if let target = event.googleTarget, let account = destination(event.calendarID)?.account {
            submit(.edit(target, before: before, after: draft), account: account) {}
            return
        }
        guard let id = event.localID else { editProblem = CalendarWriteError.missing.localizedDescription; return }
        do {
            let saved = try writer.saveChecked(draft, eventID: id, occurrence: event.start, future: false, expected: event.localVersion)
            undoChange = .local(before: before, after: draft, original: event.localVersion, saved: saved)
            editProblem = nil
            changed()
        } catch { editProblem = error.localizedDescription }
    }

    func respond(to event: Event, answer: CalendarInvite.Response) {
        guard !saving, let target = event.googleTarget, let address = event.accountEmail,
              let account = destination(event.calendarID)?.account else { return }
        submit(.respond(target, address: address, answer: answer), account: account) { [weak self] in self?.clearSelection() }
    }

    func submit(_ change: GoogleCalendarChange, account: GoogleCalendarAccount, allowUndo: Bool = true, success: @escaping @MainActor () -> Void) {
        let identity = account.identity
        saving = true; editProblem = nil
        Task { @MainActor in
            defer { saving = false }
            do {
                let saved = try await account.change(change, identity: identity)
                undoChange = allowUndo ? .google(change: change, saved: saved) : nil
                success()
                CalendarAlertCenter.shared.invalidate(change, for: account)
                // The saved copy still has the event as it was.
                account.dropSavedEvents()
                changed()
            } catch { editProblem = error.localizedDescription }
        }
    }

    /// Shows the day of a saved event when it is not on screen.
    private func anchorIfHidden(_ date: Date) {
        let day = Calendar.current.startOfDay(for: date)
        if !days.contains(day) { showDayKeepingMode(day) }
    }

    /// The store also posts its own change notice. Reading now keeps the grid in step at once.
    private func changed() {
        Self.clearCache()
        reload()
    }
}
