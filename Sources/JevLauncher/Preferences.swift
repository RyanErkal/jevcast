import AppKit
import Combine
import LauncherCore

@MainActor
final class Preferences: ObservableObject {
    let loginItem = LoginItemSettings()
    @Published var hotkey: Hotkey { didSet { defaults.set(hotkey.rawValue, forKey: "hotkey") } }
    @Published var voiceEnabled: Bool { didSet { defaults.set(voiceEnabled, forKey: "voiceEnabled") } }
    @Published var jevEnabled: Bool { didSet { defaults.set(jevEnabled, forKey: "jevEnabled") } }
    /// Jev also names the kind of request, and chooses again within that kind when the two differ.
    @Published var jevLayered: Bool { didSet { defaults.set(jevLayered, forKey: "jevLayered") } }
    /// AI writing writes and reads text when a request needs it. Off until the user turns it on.
    @Published var aiWritingEnabled: Bool { didSet { defaults.set(aiWritingEnabled, forKey: AIWritingStorageKeys.enabled) } }
    @Published var aiWritingEffort: ReasoningEffort { didSet { defaults.set(aiWritingEffort.rawValue, forKey: AIWritingStorageKeys.effort) } }
    /// Fast asks OpenRouter for the priority service tier. Off by default.
    @Published var aiWritingFast: Bool { didSet { defaults.set(aiWritingFast, forKey: AIWritingStorageKeys.fast) } }
    /// The OpenRouter model ID AI writing sends.
    @Published var aiWritingModel: String { didSet { defaults.set(aiWritingModel, forKey: AIWritingStorageKeys.model) } }
    /// Each kind of context AI writing may receive. What the user types is always allowed once AI writing is on.
    @Published var aiWritingSendsSelection: Bool { didSet { defaults.set(aiWritingSendsSelection, forKey: AIWritingStorageKeys.sendsSelection) } }
    @Published var aiWritingSendsMail: Bool { didSet { defaults.set(aiWritingSendsMail, forKey: AIWritingStorageKeys.sendsMail) } }
    @Published var aiWritingSendsCalendar: Bool { didSet { defaults.set(aiWritingSendsCalendar, forKey: AIWritingStorageKeys.sendsCalendar) } }
    /// Events of directly connected Google accounts. Apart from `aiWritingSendsCalendar`, which was allowed for this Mac's calendars only.
    @Published var aiWritingSendsGoogleCalendar: Bool { didSet { defaults.set(aiWritingSendsGoogleCalendar, forKey: AIWritingStorageKeys.sendsGoogleCalendar) } }
    @Published var aiWritingSendsUnreadMail: Bool { didSet { defaults.set(aiWritingSendsUnreadMail, forKey: AIWritingStorageKeys.sendsUnreadMail) } }
    /// AI writing cleans dictation transcripts. Off until the user turns it on.
    @Published var aiWritingSendsDictation: Bool { didSet { defaults.set(aiWritingSendsDictation, forKey: AIWritingStorageKeys.sendsDictation) } }
    /// Hold Right Command to dictate into the front app. Off until the user turns it on.
    @Published var dictationEnabled: Bool { didSet { defaults.set(dictationEnabled, forKey: "dictationEnabled") } }
    @Published var dictationImmediateStart: Bool { didSet { defaults.set(dictationImmediateStart, forKey: "dictationImmediateStart") } }
    @Published var dictationRetention: DictationRetention { didSet { defaults.set(dictationRetention.rawValue, forKey: "dictationRetention") } }
    @Published var edgeSnapping: Bool { didSet { defaults.set(edgeSnapping, forKey: "edgeSnapping") } }
    @Published var windowShortcuts: Bool { didSet { defaults.set(windowShortcuts, forKey: "windowShortcuts") } }
    @Published var gap: Double { didSet { defaults.set(gap, forKey: "gap") } }
    /// Caps Lock becomes Hyper: held, it runs the keys in `hyperBindings`. Off by default.
    @Published var hyperKeyEnabled: Bool { didSet { defaults.set(hyperKeyEnabled, forKey: "hyperKeyEnabled") } }
    @Published var hyperBindings: [HyperBinding] { didSet { save(hyperBindings, "hyperBindings") } }
    @Published var webEngine: String { didSet { defaults.set(webEngine, forKey: "webEngine") } }
    @Published var appFolders: [String] { didSet { defaults.set(appFolders, forKey: "appFolders") } }
    @Published var fileFolders: [String] { didSet { defaults.set(fileFolders, forKey: "fileFolders") } }
    @Published var favourites: [String] { didSet { defaults.set(favourites, forKey: "favourites") } }
    /// Apps left out of search and Jev, such as an old copy of an app you no longer use.
    @Published var hiddenApps: [String] { didSet { defaults.set(hiddenApps, forKey: "hiddenApps") } }
    /// Cleanup items you chose never to be offered again, by key, such as "server:node:3000".
    @Published var cleanupIgnored: [String] { didSet { defaults.set(cleanupIgnored, forKey: "cleanupIgnored") } }
    /// Requests to the user's other Tailscale devices, at their Tailscale addresses only. Off by default.
    @Published var tailnetChecks: Bool { didSet { defaults.set(tailnetChecks, forKey: "tailnetChecks") } }
    /// Tailnet pages the user hid, such as "studio-pc:5357".
    @Published var tailnetHiddenPages: [String] { didSet { defaults.set(tailnetHiddenPages, forKey: "tailnetHiddenPages") } }
    /// The pages the Tailnet view last listed, so a search can open them without asking the tailnet.
    @Published var tailnetPages: [TailnetKnownPage] { didSet { save(tailnetPages, "tailnetPages") } }
    @Published var aliases: [String: String] { didSet { defaults.set(aliases, forKey: "aliases") } }
    @Published var quicklinks: [Quicklink] { didSet { defaults.set(try? JSONEncoder().encode(quicklinks), forKey: "quicklinks") } }
    /// Commands the user writes. Only their names go to Jev.
    @Published var customCommands: [CustomCommand] { didSet { save(customCommands, "customCommands") } }
    @Published var workflows: [Workflow] { didSet { save(workflows, "workflows") } }
    @Published var snippets: [Snippet] { didSet { save(snippets, "snippets") } }
    /// Requests already resolved on this Mac, so they skip Jev next time.
    @Published private(set) var learned: LearnedIntents
    /// Clipboard history choices. The on switch also keeps its older key, so earlier versions read it.
    @Published var clipboardSettings: ClipboardSettings {
        didSet { save(clipboardSettings, "clipboardSettings"); defaults.set(clipboardSettings.enabled, forKey: "clipboardHistory") }
    }
    var clipboardHistory: Bool {
        get { clipboardSettings.enabled }
        set { clipboardSettings.enabled = newValue }
    }
    @Published var checksForUpdates: Bool { didSet { defaults.set(checksForUpdates, forKey: "checksForUpdates") } }
    /// Set once the welcome window has been shown, so it opens by itself only on a new install.
    @Published var welcomeShown: Bool { didSet { defaults.set(welcomeShown, forKey: "welcomeShown") } }
    /// Why the last update could not replace the app. Shown once at the next launch.
    var updateFailure: String? {
        get { defaults.string(forKey: "updateFailure") }
        set { defaults.set(newValue, forKey: "updateFailure") }
    }
    var lastUpdateCheck: Date? {
        get { defaults.object(forKey: "lastUpdateCheck") as? Date }
        set { defaults.set(newValue, forKey: "lastUpdateCheck") }
    }
    // Automations: app-side choices. Runner-shared values live in `AutomationSettings`.
    /// Notch alerts for automations at all.
    @Published var automationAlerts: Bool { didSet { defaults.set(automationAlerts, forKey: "automationAlerts") } }
    @Published var automationAlertFailures: Bool { didSet { defaults.set(automationAlertFailures, forKey: "automationAlertFailures") } }
    @Published var automationQuietHours: Bool { didSet { defaults.set(automationQuietHours, forKey: "automationQuietHours") } }
    /// Minutes after local midnight.
    @Published var automationQuietStart: Int { didSet { defaults.set(automationQuietStart, forKey: "automationQuietStart") } }
    @Published var automationQuietEnd: Int { didSet { defaults.set(automationQuietEnd, forKey: "automationQuietEnd") } }
    @Published var automationHideNames: Bool { didSet { defaults.set(automationHideNames, forKey: "automationHideNames") } }
    /// Seconds a failure alert stays up. The key replaced "automationAlertSeconds" when other kinds got their own timing.
    @Published var automationFailureSeconds: Double { didSet { defaults.set(automationFailureSeconds, forKey: "automationFailureSeconds") } }
    /// The live indicator for runs longer than 10 seconds. Off by default.
    @Published var automationLiveIndicator: Bool { didSet { defaults.set(automationLiveIndicator, forKey: "automationLiveIndicator") } }
    @Published var automationRunner: AgentRunner { didSet { defaults.set(automationRunner.rawValue, forKey: "automationRunner") } }
    @Published var automationCodexModel: String { didSet { defaults.set(automationCodexModel, forKey: "automationCodexModel") } }
    @Published var automationClaudeModel: String { didSet { defaults.set(automationClaudeModel, forKey: "automationClaudeModel") } }
    @Published var automationEffort: ReasoningEffort { didSet { defaults.set(automationEffort.rawValue, forKey: "automationEffort") } }
    @Published var automationFast: Bool { didSet { defaults.set(automationFast, forKey: "automationFast") } }
    @Published var automationAccess: AgentAccess { didSet { defaults.set(automationAccess.rawValue, forKey: "automationAccess") } }
    /// Minutes before a new automation's run is stopped.
    @Published var automationTimeoutMinutes: Int { didSet { defaults.set(automationTimeoutMinutes, forKey: "automationTimeoutMinutes") } }
    static let automationTimeoutChoices = [5, 10, 20, 30, 60]
    @Published var showCodexAutomations: Bool { didSet { defaults.set(showCodexAutomations, forKey: "showCodexAutomations") } }
    @Published private(set) var recentIDs: [String]
    @Published private(set) var frecency: Frecency
    private let defaults: UserDefaults
    /// The store these preferences use, for data kept beside them such as scheduled tasks.
    var storage: UserDefaults { defaults }
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let d = defaults
        // Any key an earlier version always wrote. Read before this init saves anything.
        let existingInstall = ["frecency", "usage", "hotkey", "recentIDs"].contains { d.object(forKey: $0) != nil }
        // New installs start on Option–Space, the shortcut the website shows. An earlier install
        // that never chose one was on Control–Shift–Space and keeps it.
        hotkey = (d.object(forKey: "hotkey") as? Int).flatMap(Hotkey.init(rawValue:))
            ?? (existingInstall ? .controlShiftSpace : .optionSpace)
        // New installs start with the microphone off; the welcome window offers it. Earlier installs keep listening.
        voiceEnabled = d.object(forKey: "voiceEnabled") as? Bool ?? existingInstall
        checksForUpdates = d.object(forKey: "checksForUpdates") as? Bool ?? true
        welcomeShown = d.object(forKey: "welcomeShown") as? Bool ?? existingInstall
        jevEnabled = d.bool(forKey: "jevEnabled")
        jevLayered = d.object(forKey: "jevLayered") as? Bool ?? true
        aiWritingEnabled = d.bool(forKey: AIWritingStorageKeys.enabled)
        aiWritingEffort = d.string(forKey: AIWritingStorageKeys.effort).flatMap(ReasoningEffort.init(storedAIWritingValue:))
            .flatMap { ReasoningEffort.aiWritingChoices.contains($0) ? $0 : nil } ?? .low
        aiWritingFast = d.bool(forKey: AIWritingStorageKeys.fast)
        aiWritingModel = d.string(forKey: AIWritingStorageKeys.model).flatMap { id in AIWritingModel.catalog.contains { $0.id == id } ? id : nil }
            ?? AIWritingModel.defaultID
        aiWritingSendsSelection = d.bool(forKey: AIWritingStorageKeys.sendsSelection)
        aiWritingSendsMail = d.bool(forKey: AIWritingStorageKeys.sendsMail)
        aiWritingSendsCalendar = d.bool(forKey: AIWritingStorageKeys.sendsCalendar)
        aiWritingSendsGoogleCalendar = d.bool(forKey: AIWritingStorageKeys.sendsGoogleCalendar)
        aiWritingSendsUnreadMail = d.bool(forKey: AIWritingStorageKeys.sendsUnreadMail)
        aiWritingSendsDictation = d.bool(forKey: AIWritingStorageKeys.sendsDictation)
        dictationEnabled = d.bool(forKey: "dictationEnabled")
        dictationImmediateStart = d.bool(forKey: "dictationImmediateStart")
        dictationRetention = d.string(forKey: "dictationRetention").flatMap(DictationRetention.init(rawValue:)) ?? .days30
        edgeSnapping = d.bool(forKey: "edgeSnapping")
        windowShortcuts = d.bool(forKey: "windowShortcuts")
        gap = d.object(forKey: "gap") as? Double ?? 8
        hyperKeyEnabled = d.bool(forKey: "hyperKeyEnabled")
        let storedHyper: [HyperBinding]? = Self.load(d, "hyperBindings")
        let hyper = storedHyper.map { HyperLayer.addingNewDefaults(to: $0, seenVersion: d.integer(forKey: "hyperDefaultsVersion")) }
            ?? HyperLayer.defaults
        hyperBindings = hyper
        if storedHyper != nil, storedHyper != hyper { d.set(try? JSONEncoder().encode(hyper), forKey: "hyperBindings") }
        d.set(HyperLayer.addedDefaultsVersion, forKey: "hyperDefaultsVersion")
        webEngine = d.string(forKey: "webEngine") ?? "Google"
        appFolders = d.stringArray(forKey: "appFolders") ?? []
        fileFolders = d.stringArray(forKey: "fileFolders") ?? [NSHomeDirectory()]
        favourites = d.stringArray(forKey: "favourites") ?? []
        hiddenApps = d.stringArray(forKey: "hiddenApps") ?? []
        cleanupIgnored = d.stringArray(forKey: "cleanupIgnored") ?? []
        tailnetChecks = d.bool(forKey: "tailnetChecks")
        tailnetHiddenPages = d.stringArray(forKey: "tailnetHiddenPages") ?? []
        tailnetPages = Self.load(d, "tailnetPages") ?? []
        aliases = d.dictionary(forKey: "aliases") as? [String: String] ?? [:]
        quicklinks = d.data(forKey: "quicklinks").flatMap { try? JSONDecoder().decode([Quicklink].self, from: $0) } ?? Quicklink.defaults
        customCommands = Self.load(d, "customCommands") ?? []
        workflows = Self.load(d, "workflows") ?? []
        snippets = Self.load(d, "snippets") ?? []
        learned = Self.load(d, "learnedIntents") ?? LearnedIntents()
        clipboardSettings = Self.load(d, "clipboardSettings") ?? {
            var settings = ClipboardSettings()
            settings.enabled = d.object(forKey: "clipboardHistory") as? Bool ?? true
            return settings
        }()
        automationAlerts = d.object(forKey: "automationAlerts") as? Bool ?? true
        automationAlertFailures = d.object(forKey: "automationAlertFailures") as? Bool ?? true
        automationQuietHours = d.bool(forKey: "automationQuietHours")
        automationQuietStart = d.object(forKey: "automationQuietStart") as? Int ?? 22 * 60
        automationQuietEnd = d.object(forKey: "automationQuietEnd") as? Int ?? 7 * 60
        // Alerts name the automation; hiding names, for screen sharing, is a choice in Settings › Automations.
        automationHideNames = d.object(forKey: "automationHideNames") as? Bool ?? false
        automationFailureSeconds = min(max(d.object(forKey: "automationFailureSeconds") as? Double ?? 8, 4), 30)
        automationLiveIndicator = d.bool(forKey: "automationLiveIndicator")
        automationRunner = d.string(forKey: "automationRunner").flatMap(AgentRunner.init(rawValue:)) ?? .codex
        automationCodexModel = d.string(forKey: "automationCodexModel") ?? ""
        automationClaudeModel = d.string(forKey: "automationClaudeModel") ?? ""
        automationEffort = d.string(forKey: "automationEffort").flatMap(ReasoningEffort.init(rawValue:)) ?? .high
        automationFast = d.bool(forKey: "automationFast")
        automationAccess = d.string(forKey: "automationAccess").flatMap(AgentAccess.init(rawValue:)) ?? .readOnly
        showCodexAutomations = d.object(forKey: "showCodexAutomations") as? Bool ?? true
        automationTimeoutMinutes = (d.object(forKey: "automationTimeoutMinutes") as? Int).flatMap { Self.automationTimeoutChoices.contains($0) ? $0 : nil } ?? 20
        recentIDs = d.stringArray(forKey: "recentIDs") ?? []
        if let data = d.data(forKey: "frecency"), let stored = try? JSONDecoder().decode(Frecency.self, from: data) {
            frecency = stored
        } else {
            frecency = Frecency(legacyUsage: d.dictionary(forKey: "usage") as? [String: Int] ?? [:])
            saveFrecency()
        }
        d.removeObject(forKey: "usage")
        // Stored now: the next launch counts as an existing install and must not flip these defaults.
        d.set(hotkey.rawValue, forKey: "hotkey")
        d.set(voiceEnabled, forKey: "voiceEnabled")
        d.set(welcomeShown, forKey: "welcomeShown")
    }
    /// Records a run for ranking. `query` is the typed text, used to learn which result it usually means.
    func record(_ id: String, query: String) {
        recentIDs = [id] + recentIDs.filter { $0 != id }.prefix(39)
        defaults.set(recentIDs, forKey: "recentIDs")
        frecency.record(id, query: query)
        saveFrecency()
    }
    func learn(_ query: String, id: String) {
        learned.record(query, id: id)
        save(learned, "learnedIntents")
    }
    func unlearn(_ query: String) {
        learned.forget(query)
        save(learned, "learnedIntents")
    }
    func clearLearned() {
        learned = LearnedIntents()
        save(learned, "learnedIntents")
    }
    private func save<T: Encodable>(_ value: T, _ key: String) { defaults.set(try? JSONEncoder().encode(value), forKey: key) }
    private static func load<T: Decodable>(_ defaults: UserDefaults, _ key: String) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
    private func saveFrecency() { defaults.set(try? JSONEncoder().encode(frecency), forKey: "frecency") }
    func toggleFavourite(_ id: String) {
        if favourites.contains(id) { favourites.removeAll { $0 == id } } else { favourites.append(id) }
    }
    /// The alert switches as the pure decision logic reads them.
    var automationAlertSettings: AlertSettings {
        AlertSettings(enabled: automationAlerts, failures: automationAlertFailures,
                      quietHours: automationQuietHours ? QuietHours(start: automationQuietStart, end: automationQuietEnd) : nil,
                      hideNames: automationHideNames, liveRunning: automationLiveIndicator,
                      failureSeconds: automationFailureSeconds)
    }
    /// A new agent task with the default runner, model, effort, and access. Fast applies to Codex only.
    func defaultAgentTask(prompt: String = "", workingDirectory: String = "") -> AgentTask {
        AgentTask(runner: automationRunner, prompt: prompt,
                  model: AgentModelCatalog.resolved(automationRunner == .codex ? automationCodexModel : automationClaudeModel, runner: automationRunner),
                  effort: automationEffort, fast: automationRunner == .codex && automationFast,
                  workingDirectory: workingDirectory, access: automationAccess)
    }
    /// The policy new automations start with.
    var defaultAutomationPolicy: Policy { Policy(timeout: automationTimeoutMinutes * 60, alertOnFailure: automationAlertFailures) }
}
