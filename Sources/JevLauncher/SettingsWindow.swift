import AppKit
import SwiftUI

/// Keep the window still when changing sections. Each grouped form manages its own scrolling.
@MainActor
final class SettingsWindow: NSWindowController {
    private let permissions = PermissionRefresh()
    static let minimumContentSize = NSSize(width: 790, height: 480)

    enum Tab: String, CaseIterable {
        case general, keys, search, library, windows, voice, ai, automations, mail, calendar
        var title: String {
            switch self {
            case .general: return "General"; case .search: return "Search"
            case .library: return "Library"; case .windows: return "Windows"
            case .keys: return "Keys"; case .voice: return "Voice"; case .ai: return "AI"; case .mail: return "Mail"
            case .automations: return "Automations"; case .calendar: return "Calendar"
            }
        }
        var symbol: String {
            switch self {
            case .general: return "gearshape"; case .search: return "magnifyingglass"
            case .library: return "books.vertical"; case .windows: return "macwindow"
            case .keys: return "keyboard"; case .voice: return "waveform"; case .ai: return "sparkles"; case .mail: return "envelope"
            case .automations: return "bolt.badge.clock"; case .calendar: return "calendar"
            }
        }
    }

    private let navigation = SettingsNavigation()
    private let openCalendar: () -> Void
    private let preferences: Preferences
    private let model: LauncherModel
    private let catalogue: AppCatalogue
    private let status: LauncherStatus
    private let updates: UpdateChecker
    private let dictation: DictationController
    private let automations: AutomationCenter
    private let hyper: HyperKeyController
    private let changed: () -> Void
    private let openMail: () -> Void

    init(preferences: Preferences, model: LauncherModel, catalogue: AppCatalogue, status: LauncherStatus, updates: UpdateChecker,
         dictation: DictationController, automations: AutomationCenter, hyper: HyperKeyController, changed: @escaping () -> Void, openMail: @escaping () -> Void, openCalendar: @escaping () -> Void = {}) {
        self.openCalendar = openCalendar
        self.preferences = preferences; self.model = model; self.catalogue = catalogue; self.status = status; self.updates = updates
        self.dictation = dictation; self.automations = automations; self.hyper = hyper; self.changed = changed; self.openMail = openMail
        let frame = NSRect(x: 0, y: 0, width: 870, height: min(700, (NSScreen.main?.visibleFrame.height ?? 790) - 75))
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = AppIdentity.name + " Settings"
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        super.init(window: window)
        window.delegate = permissions
        let hosting = NSHostingView(rootView: SettingsLayout(navigation: navigation) { [weak self] tab, parts in
            guard let self else { return AnyView(EmptyView()) }
            return AnyView(self.pane(for: tab, parts: parts))
        }.environment(\.permissionRefresh, permissions.updates))
        hosting.sizingOptions = []
        window.contentView = hosting
        // Installing a hosting view resets the previous content size limits.
        window.contentMinSize = Self.minimumContentSize
        window.center()
        if UISnapshots.directory == nil { window.setFrameAutosaveName("Jevcast.Settings") }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func select(_ tab: Tab) { navigation.select(tab) }

    @ViewBuilder private func pane(for tab: Tab, parts: SettingsParts) -> some View {
        switch tab {
        case .general: GeneralSettings(preferences: preferences, status: status, updates: updates, speech: model.speech, windows: model.windows, keys: model.keys, history: model.clipboard, changed: changed, part: parts.general)
        case .search: SearchSettings(preferences: preferences, catalogue: catalogue)
        case .keys: Form { KeysSettings(preferences: preferences, controller: hyper, dictation: dictation, resized: resized) }.formStyle(.grouped)
        case .windows: WindowSettings(preferences: preferences, windows: model.windows, changed: changed, resized: resized)
        case .library: CommandSettings(preferences: preferences, catalogue: catalogue, part: parts.library)
        case .voice: VoicePane(preferences: preferences, speech: model.speech, dictation: dictation,
                               openAIWritingSettings: { [weak self] in
                                   UserDefaults.standard.set(AISettings.Part.writing.rawValue, forKey: "settingsAIPart")
                                   self?.select(.ai)
                               }, resized: resized)
        case .ai: AISettings(preferences: preferences, model: model, part: parts.ai)
        case .automations: AutomationSettingsPane(preferences: preferences, center: automations, part: parts.automations)
        case .mail: MailSettings(preferences: preferences, openMail: openMail)
        case .calendar: CalendarSettings(openCalendar: openCalendar)
        }
    }

    // Older panes signal content changes. The form now scrolls inside a stable window.
    private var resized: () -> Void { {} }
}
