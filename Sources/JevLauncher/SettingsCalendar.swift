import SwiftUI

struct CalendarSettings: View {
    let openCalendar: () -> Void
    @AppStorage("calendarMeetingAlerts") private var alerts = true
    @AppStorage("calendarMeetingLead") private var lead = 5
    @AppStorage("calendarHourHeight") private var spacing = 62

    var body: some View {
        Form {
            Section("Day and week views") {
                Picker("Time grid spacing", selection: $spacing) {
                    Text("Compact").tag(48)
                    Text("Standard").tag(62)
                    Text("Spacious").tag(80)
                }
            }
            Section {
                Toggle("Alert before meetings", isOn: $alerts)
                Picker("Show alert", selection: $lead) {
                    ForEach(CalendarAlertCenter.leads, id: \.self) { minutes in
                        Text(minutes == 1 ? "1 minute before" : "\(minutes) minutes before").tag(minutes)
                    }
                }.disabled(!alerts)
            } header: { Text("Meeting reminders") } footer: {
                Text("Click the notice beside the notch to see meeting details or join a call.").settingsNote()
            }
            Section {
                LabeledContent("Calendars and accounts") {
                    Button("Open Calendar", action: openCalendar)
                }
            } header: { Text("Accounts") } footer: {
                Text("Choose calendars or connect Google from the calendar menu above the grid. Google access is read-only unless you allow changes when signing in.").settingsNote()
            }
        }.formStyle(.grouped)
    }
}
