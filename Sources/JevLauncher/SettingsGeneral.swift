import SwiftUI

/// Settings › General: the shortcut, permissions, and network in General; clipboard history in Clipboard.
struct GeneralSettings: View {
    enum Part: String, CaseIterable { case general = "General", clipboard = "Clipboard" }
    @ObservedObject var preferences: Preferences
    @ObservedObject var status: LauncherStatus
    @ObservedObject var updates: UpdateChecker
    @ObservedObject var speech: SpeechService
    let windows: WindowManager
    @ObservedObject var keys: JevKeyCache
    let history: ClipboardHistory
    let changed: () -> Void
    let resized: () -> Void
    @AppStorage("restartAfterCrash") private var restartAfterCrash = true
    @AppStorage("settingsGeneralPart") private var part: Part = .general
    var body: some View {
        Form {
            Section { PaneSections(selection: $part) }
            switch part {
            case .general: generalSections
            case .clipboard: ClipboardSettingsSections(preferences: preferences, history: history)
            }
        }
        .formStyle(.grouped)
        .onChange(of: part) { _, _ in resized() }
        .onChange(of: preferences.hotkey) { _, _ in changed() }
        .task { await keys.load() }
    }

    @ViewBuilder private var generalSections: some View {
            Section("Shortcut") {
                Picker("Open \(AppIdentity.name)", selection: $preferences.hotkey) {
                    ForEach(Hotkey.allCases) { Text($0.title).tag($0) }
                }
                if let message = status.hotkeyMessage {
                    Label(message, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                } else {
                    Text("Free the shortcut in Spotlight or other launchers first.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                LoginItemRows(preferences: preferences)
                Toggle("Reopen after a crash", isOn: $restartAfterCrash)
                Button("Show Local Diagnostics…") { AppHealth.reveal() }
                    .help("Only exit codes, timing and memory use are recorded. Nothing is sent.")
            }
            Section("Launcher") {
                Picker("Search the web with", selection: $preferences.webEngine) {
                    Text("Google").tag("Google"); Text("DuckDuckGo").tag("DuckDuckGo")
                }
            }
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
            Section {
                Toggle("Check for updates once a day", isOn: $preferences.checksForUpdates)
                Toggle("Check tailnet devices", isOn: $preferences.tailnetChecks)
                LabeledContent("Jev matching") { Text(keys.hasKey && preferences.jevEnabled ? "On" : "Off").foregroundStyle(.secondary) }
                LabeledContent("AI writing") { Text(preferences.aiWritingEnabled ? "On" : "Off").foregroundStyle(.secondary) }
                HStack {
                    Text(updateStatus).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if let release = updates.available {
                        Button("Download \(release.version)") { Frontmost.open(release.page) }.controlSize(.small)
                    } else {
                        Button("Check Now") { updates.checkAndReport() }.controlSize(.small).disabled(updates.state == .checking)
                    }
                }
            } header: { Text("Network") } footer: {
                InfoCaption("These, and web images in mail, are the only network use. Change Jev and AI writing in Settings › AI.",
                            detail: "HTML mail loads web images, fonts, and styles unless you turn that off in Settings › Mail. The update check asks GitHub for the newest version and sends nothing else. Tailnet checks ask your other Tailscale devices, only at their Tailscale addresses, for their load and the pages they share. Jev gets request text and candidate names. AI writing gets only what Settings › AI › Writing allows. File paths, clipboard history, and audio are never sent.")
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
        case .available(let release): return "Version \(release.version) is available. You have \(AppIdentity.version)."
        case .checking: return "Checking…"
        default: return "Version \(AppIdentity.version)."
        }
    }
}
