import Foundation
import LauncherCore

/// Single-step Undo. No guest notifications, series changes, removals, or inferred revisions.
enum CalendarUndo {
    case local(before: CalendarEventDraft, expected: CalendarLocalVersion)
    case google(before: CalendarEventDraft, after: CalendarEventDraft, expected: GoogleCalendarTarget)

    static func local(before: CalendarEventDraft?, after: CalendarEventDraft, original: CalendarLocalVersion?,
                      saved: CalendarLocalVersion?) -> Self? {
        guard let before, let original, let saved, original.id == saved.id,
              saved.modified != nil, original.calendarID == saved.calendarID,
              !original.hasGuests, !saved.hasGuests, !original.recurring, !saved.recurring,
              saved.start == after.start, saved.end == after.end, saved.title == after.trimmedTitle,
              !before.allDay, !after.allDay, after.reminderMinutes == nil else { return nil }
        return .local(before: before, expected: saved)
    }

    static func google(change: GoogleCalendarChange, saved: GoogleCalendarTarget?) -> Self? {
        guard case .edit(_, let before, let after) = change, let saved,
              before.guests.isEmpty, after.guests.isEmpty, before.notes == after.notes,
              after.reminderMinutes == nil, !after.addMeet, before.repeatEvery == .never, after.repeatEvery == .never else { return nil }
        return .google(before: before, after: after, expected: saved)
    }
}

extension CalendarPage {
    func undoLastChange() {
        guard let undoChange, !hasUnsavedChanges, deleting == nil else { return }
        self.undoChange = nil
        switch undoChange {
        case .local(let before, let expected):
            do {
                guard let writer, !expected.hasGuests, expected.modified != nil else { throw CalendarWriteError.missing }
                _ = try writer.saveChecked(before, eventID: expected.id, occurrence: expected.start, future: false, expected: expected)
                editProblem = nil; Self.clearCache(); showDayKeepingMode(before.start)
            } catch { editProblem = error.localizedDescription }
        case .google(let before, let after, let expected):
            guard let destination = destination(after.calendarID), destination.calendar == expected.calendarID else {
                editProblem = CalendarWriteError.missing.localizedDescription; return
            }
            submit(.edit(expected, before: after, after: before), account: destination.account, allowUndo: false) { [weak self] in
                self?.showDayKeepingMode(before.start)
            }
        }
    }
}
