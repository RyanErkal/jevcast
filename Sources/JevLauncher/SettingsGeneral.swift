import SwiftUI

/// General preferences, clipboard history and app permissions.
struct GeneralSettings: View {
    enum Part: String, CaseIterable { case general = "General", clipboard = "Clipboard", permissions = "Permissions" }
    @ObservedObject var preferences: Preferences
    @ObservedObject var status: LauncherStatus
    @ObservedObject var updates: UpdateChecker
    let speech: SpeechService
    let windows: WindowManager
    @ObservedObject var keys: JevKeyCache
    let history: ClipboardHistory
    let changed: () -> Void
    @AppStorage("restartAfterCrash") private var restartAfterCrash = true
    let part: Part
    var body: some View {
        Form {
            switch part {
            case .general: generalSections
            case .permissions: permissionSection
            case .clipboard: ClipboardSettingsSections(preferences: preferences, history: history)
            }
        }
        .formStyle(.grouped)
        .id(part)
        .onChange(of: preferences.hotkey) { _, _ in changed() }
        .task { await keys.load() }
    }

    private var permissionSection: some View {
        Section {
            PermissionRow(permission: .accessibility) { windows.requestPermission() }
            PermissionRow(permission: .microphone, request: VoicePermissions.request(.microphone, speech: speech))
            PermissionRow(permission: .speech, request: VoicePermissions.request(.speech, speech: speech))
            PermissionRow(permission: .inputMonitoring, request: Permission.requestInputMonitoring)
            ForEach(SourcePermissionRowKind.allCases) { SourcePermissionRow(kind: $0) }
        } header: { Text("Permissions") } footer: {
            Text("Each feature asks when you first use it. macOS does not tell apps about Full Disk Access or Automation.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var generalSections: some View {
        Section("Launcher") {
            Picker("Open \(AppIdentity.name)", selection: $preferences.hotkey) {
                ForEach(Hotkey.allCases) { Text($0.title).tag($0) }
            }
            if let message = status.hotkeyMessage {
                Label(message, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
            }
            Picker("Search the web with", selection: $preferences.webEngine) {
                Text("Google").tag("Google"); Text("DuckDuckGo").tag("DuckDuckGo")
            }
        }
        Section("Startup and recovery") {
            LoginItemRows(item: preferences.loginItem)
            Toggle("Reopen after a crash", isOn: $restartAfterCrash)
            Button("Show Local Diagnostics…") { AppHealth.reveal() }
                .help("Only exit codes, timing and memory use are recorded. Nothing is sent.")
        }
        Section {
            Toggle("Check for updates once a day", isOn: $preferences.checksForUpdates)
            Toggle("Check tailnet devices", isOn: $preferences.tailnetChecks)
            LabeledContent("Jev matching") { Text(keys.hasKey && preferences.jevEnabled ? "On" : "Off").foregroundStyle(.secondary) }
            LabeledContent("AI writing") { Text(preferences.aiWritingEnabled ? "On" : "Off").foregroundStyle(.secondary) }
            HStack {
                Text(updateStatus).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if updates.available != nil {
                    Button(updates.actionTitle) { updates.update() }.controlSize(.small).disabled(updates.isInstalling)
                } else {
                    Button("Check Now") { updates.checkAndReport() }.controlSize(.small).disabled(updates.state == .checking)
                }
            }
        } header: { Text("Network") } footer: {
            InfoCaption("Change Jev and AI writing in Settings › AI.",
                        detail: "HTML mail loads web images, fonts, and styles unless you turn that off in Settings › Mail. The update check asks GitHub for the newest version and sends nothing else. An update downloads from GitHub only when you click it. Tailnet checks ask your other Tailscale devices, only at their Tailscale addresses, for their load and the pages they share. Jev gets request text and candidate names. AI writing gets only what Settings › AI › Writing allows. File paths, clipboard history, and audio are never sent.")
        }
        if !preferences.tailnetHiddenPages.isEmpty {
            Section("Hidden Tailnet Pages") {
                ForEach(preferences.tailnetHiddenPages, id: \.self) { key in
                    HStack {
                        Text(key)
                        Spacer()
                        Button("Show Again") { preferences.tailnetHiddenPages.removeAll { $0 == key } }.controlSize(.small)
                    }
                }
            }
        }
        if !preferences.cleanupIgnored.isEmpty {
            Section("Ignored by Clean Up") {
                ForEach(preferences.cleanupIgnored, id: \.self) { key in
                    HStack {
                        Text(key)
                        Spacer()
                        Button("Offer Again") { preferences.cleanupIgnored.removeAll { $0 == key } }.controlSize(.small)
                    }
                }
            }
        }
    }
    private var updateStatus: String {
        switch updates.state {
        case .available(let release), .installing(let release), .ready(let release): return "Version \(release.version) is available. You have \(AppIdentity.version)."
        case .checking: return "Checking…"
        default: return "Version \(AppIdentity.version)."
        }
    }
}
