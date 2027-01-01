import AppKit
import Combine
import UserNotifications
import SwiftUI
import Carbon
import LauncherCore

@main
struct JevLauncherApp {
    @MainActor static func main() {
        if CommandLine.arguments.contains("--diagnose") { Diagnostics.run(); return }
        if CommandLine.arguments.contains("--store-jev-key") { Diagnostics.storeJevKey(); return }
        if let index = CommandLine.arguments.firstIndex(of: "--diagnose-jev"), CommandLine.arguments.indices.contains(index + 1) {
            Diagnostics.jev(Array(CommandLine.arguments[(index + 1)...])); return
        }
        if let index = CommandLine.arguments.firstIndex(of: "--diagnose-mail-actions"), CommandLine.arguments.indices.contains(index + 1) {
            Diagnostics.mailActions(to: CommandLine.arguments[index + 1]); return
        }
        if CommandLine.arguments.contains("--hyper-led-test") { HyperKeyController.runLightTest(); return }
        // The notch panel alone, before any launcher, menu, preference, or store. It never runs beside Jevcast,
        // whose own notch panel would sit in the same place.
        if CommandLine.arguments.contains("--notch-demo") {
            guard !InstanceGuard.isHeld() else { print("Jevcast is running. Quit it before --notch-demo."); return }
            NotchDemo.run(); return
        }
        if CommandLine.arguments.contains("--diagnose-mail") { Diagnostics.mail(); return }
        if CommandLine.arguments.contains("--diagnose-native-mail") { Diagnostics.nativeMail(); return }
        if CommandLine.arguments.contains("--diagnose-mail-setup") { Diagnostics.mailSetup(); return }
        if let index = CommandLine.arguments.firstIndex(of: "--diagnose-mail-reconnect") {
            guard CommandLine.arguments.count == index + 2 else {
                print("Usage: --diagnose-mail-reconnect <configured-email>"); return
            }
            Diagnostics.reconnectMail(email: CommandLine.arguments[index + 1]); return
        }
        if CommandLine.arguments.contains("--cleanup") { Diagnostics.cleanup(apply: CommandLine.arguments.contains("--apply")); return }
        if let index = CommandLine.arguments.firstIndex(of: "--diagnose-source"), CommandLine.arguments.indices.contains(index + 1) {
            Diagnostics.source(CommandLine.arguments[index + 1]); return
        }
        if let index = CommandLine.arguments.firstIndex(of: "--diagnose-files"), CommandLine.arguments.indices.contains(index + 1) {
            Diagnostics.searchFiles(CommandLine.arguments[index + 1]); return
        }
        // One copy at a time. A second copy shows the running one's launcher and exits.
        if InstanceGuard.check() == .handOff { return }
        if !SingleInstance.isDiagnostic(CommandLine.arguments) { AppHealth.start() }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

/// Runtime state that Settings shows but does not persist.
@MainActor
final class LauncherStatus: ObservableObject {
    @Published var launcherHotkeyMessage: String?
    @Published var windowHotkeyMessage: String?
    var hotkeyMessage: String? { launcherHotkeyMessage ?? windowHotkeyMessage }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, AppCommands, UNUserNotificationCenterDelegate {
    private let preferences = Preferences()
    private lazy var updates = UpdateChecker(preferences: preferences)
    private var welcome: WelcomeWindow?
    private let catalogue = AppCatalogue()
    /// Snapshot runs keep clipboard history in memory, so they never read or change the stored history.
    private lazy var model = LauncherModel(preferences: preferences, catalogue: catalogue, jev: JevService(usage: .shared),
                                           clipboard: ClipboardHistory(folder: UISnapshots.directory == nil ? ClipboardStore.defaultFolder : nil),
                                           usage: .shared)
    private lazy var dictation = DictationController(preferences: preferences, model: model)
    private let hotkeys = HotkeyCenter()
    private lazy var hyper = HyperKeyController(preferences: preferences)
    private var launcherHotkey: (hotkey: Hotkey, token: UInt32)?
    private var windowHotkeyIDs: [UInt32] = []
    private var windowShortcutsApplied = false
    private var edgeSnappingActive = false
    private let status = LauncherStatus()
    private var panel: LauncherPanel!
    private var settings: SettingsWindow?
    private var workspaces: [ViewID: PageWindow] = [:]
    /// The shell behind the Terminal view. It keeps running while the launcher is closed.
    private var terminal: TerminalView?
    /// One mail model for the Mail view, kept between visits so drafts and sends outlive the panel. Made on first use.
    private var madeMailModel: MailModel?
    /// Set once quitting starts, while a message in its undo time still goes to Mail.
    private var quitting = false
    private var mailModel: MailModel {
        if let madeMailModel { return madeMailModel }
        let made = MailModel(aiWriting: { [unowned self] in try await self.model.sendAIWriting($0) },
                             aiWritingAllowed: { [unowned self] in self.model.allowedAIWritingContext.contains(.mailMessage) })
        made.onSendFailure = { [weak self] text in self?.mailSendFailed(text) }
        madeMailModel = made
        return made
    }
    private var viewSizeWatch: AnyCancellable?
    private var resultWindow: ScheduledBriefResultWindow?
    private var statusMenu: StatusMenu?
    private var keyMonitor: Any?
    private var wasVisible = false
    private let backdrop = LauncherBackdrop()
    private var previousApp: NSRunningApplication?
    private let preview = FilePreview()
    private let resultActions = ResultActions()
    /// Background automations. Snapshot runs use a throwaway store and never touch the real folder.
    private lazy var automations: AutomationCenter = {
        guard UISnapshots.directory != nil else { return AutomationCenter() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jevcast-snapshot-automations-\(getpid())", isDirectory: true)
        return AutomationCenter(isolatedStore: AutomationStore(root: root))
    }()
    private var automationsWindow: AutomationsWindow?
    /// Holds demo Automations views on screen for `--snapshot-ui --demo`.
    private var automationSnapshotWindow: NSWindow?
    /// `--automation-alerts`: the runner opened the app to show alerts. No welcome, no launcher.
    private let alertLaunch = CommandLine.arguments.contains("--automation-alerts")
    /// Snapshot, capture, and demo runs: no global shortcuts, watchers, runner, or Hyper remap.
    private let diagnostic = SingleInstance.isDiagnostic(CommandLine.arguments)
    private var showObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        panel = LauncherPanel()
        let content = LauncherView(model: model, speech: model.speech, catalogue: catalogue,
                                   actions: { [weak self] in self?.showActions() })
        panel.host(content)
        panel.delegate = self
        model.clipboardPasteTarget = { [weak self] in self?.previousApp?.processIdentifier }
        model.onClose = { [weak self] restore in self?.hide(restoreFocus: restore) }
        model.openAIWritingSettings = { [weak self] in self?.showSettings(tab: .ai, aiPart: .writing) }
        // Keys moved out of Settings › Windows, which now has one part.
        if UISnapshots.directory == nil { UserDefaults.standard.removeObject(forKey: "settingsWindowsPart") }
        model.openSettingsTab = { [weak self] name in
            if name == "dictation" { self?.showSettings(tab: .voice); return }
            if let tab = SettingsWindow.Tab(rawValue: name) { self?.showSettings(tab: tab) }
        }
        model.openMail = { [weak self] rowID in self?.showMail(select: rowID) }
        model.openTaskRun = { [weak self] run in self?.showRunView(run) }
        model.openView = { [weak self] id in if let view = ViewID(rawValue: id) { self?.showView(view) } }
        model.makePage = { [weak self] id in
            guard let self else { return nil }
            return LauncherPages.make(id, model: self.model, links: self.pageLinks, snapshot: false)
        }
        viewSizeWatch = model.$page.map { $0?.id }.removeDuplicates().sink { [weak self] view in self?.panel.setViewSize(view) }
        if !diagnostic { UNUserNotificationCenter.current().delegate = self }
        configureAutomations()
        // Snapshot runs never run tasks.
        if UISnapshots.directory == nil { model.scheduledBriefs.start() }
        // Timers still pending with macOS come back to the list after a relaunch.
        if UISnapshots.directory == nil { Task { await model.timers.restore() } }
        model.composeMail = { [weak self] address in self?.showMail(compose: address) }
        model.onFailure = { [weak self] text in
            guard let self else { return }
            self.show(); self.model.message = text
        }
        AppMenus.install(commands: self)
        // Snapshot and diagnostic runs add no menu-bar item, so only the running copy ever shows one.
        if !diagnostic {
            statusMenu = StatusMenu(preferences: preferences, updates: updates, commands: self, tasks: model.scheduledBriefs, automations: automations,
                                    isOpen: { [weak self] in self?.wasVisible ?? false }, toggle: { [weak self] in self?.toggle() },
                                    openSettings: { [weak self] tab in self?.showSettings(tab: tab) })
        }
        // Snapshot runs leave global shortcuts to the running copy of the app.
        if UISnapshots.directory == nil, !diagnostic {
            configureHotkeys()
            TextInserter.onRestore = { [weak self] count in self?.model.clipboard.ignoreChangeCount(count) }
            dictation.start()
            hyper.perform = { [weak self] action, flags in self?.performHyper(action, flags: flags) }
            hyper.launch()
        }
        if !diagnostic {
            // A second copy asks this one to show the launcher, then exits.
            showObserver = DistributedNotificationCenter.default().addObserver(forName: InstanceGuard.showNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.show() }
            }
        }
        if !diagnostic {
            Task { await JevKeyCache.shared.load() }
            observeAppSwitches()
            catalogue.refresh(extra: preferences.appFolders)
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if self.workspaces.values.contains(where: { $0.handle(event) }) { return nil }
            guard self.wasVisible, event.window === self.panel else { return event }
            // An input method composing text owns Return, arrows, and Escape until it commits.
            if let editor = self.panel.firstResponder as? NSTextView, editor.hasMarkedText() { return event }
            // A view such as Mail takes ↑↓, Return, ⌫, and Escape; other keys type in the filter.
            if self.model.page != nil { return self.model.handleViewKey(event) ? nil : event }
            // With the AI answer showing, Escape goes back to the rows and row keys do nothing.
            if self.model.aiWritingAnswer != nil {
                switch event.keyCode {
                case 53: self.model.dismissAIWriting(); return nil
                case 36, 76: self.model.handleSearchReturn(event); return nil
                case 125, 126, 51: return event.keyCode == 51 ? event : nil
                default: if event.modifierFlags.contains(.command) { return event.charactersIgnoringModifiers == "c" ? event : nil }
                }
            }
            switch event.keyCode {
            case 53:
                self.hide()
                return nil
            case 36, 76: self.model.handleSearchReturn(event); return nil
            case 51:
                // ⌫ stops a port's process once the row is picked; ⌘⌫ stops it at once. Otherwise ⌫ edits the search.
                guard case .stopProcess = self.model.selected?.action,
                      event.modifierFlags.contains(.command) || self.model.manualSelection
                        || self.model.pendingConfirmID == self.model.selectedID else { return event }
                self.model.stopSelectedPort()
                return nil
            case 6 where event.modifierFlags.contains(.command) && !event.modifierFlags.contains(.shift):
                // ⌘Z undoes a Jev pick. Otherwise the search field keeps its own undo.
                return self.model.undoJevPick() ? nil : event
            case 125: self.model.moveSelection(1); self.preview.update(path: self.model.selected?.path); return nil
            case 126: self.model.moveSelection(-1); self.preview.update(path: self.model.selected?.path); return nil
            case 48 where event.modifierFlags.isDisjoint(with: [.command, .shift, .option, .control]):
                // Tab completes a "/" or "$" row's name.
                return self.model.completePrefix() ? nil : event
            case 40 where event.modifierFlags.contains(.command): self.showActions(); return nil
            case 16 where event.modifierFlags.contains(.command): self.togglePreview(); return nil
            case 15 where event.modifierFlags.contains(.command): self.model.revealSelected(); return nil
            case 8 where event.modifierFlags.contains([.command, .shift]): self.model.copyPath(); return nil
            default: return event
            }
        }
        // A menu-bar app stays quiet at login; `--open` shows the panel for diagnostics.
        // A new install shows the welcome window once instead.
        if let directory = UISnapshots.directory { runSnapshots(to: directory); return }
        automations.start()
        if CommandLine.arguments.contains("--turn-on-runner") { automations.turnOnRunner() }
        updates.start()
        NativeMailCenter.shared.start()
        MailFeatureCenter.shared.openMessage = { [weak self] in self?.showMail(select: $0) }
        MailFeatureCenter.shared.start(model: mailModel)
        CalendarAlertCenter.shared.openCalendar = { [weak self] in self?.showView(.calendar) }
        // Handled here whenever Jevcast writes mail: a link refused for an open draft stays here
        // with Mail's note and never goes on to another mail app.
        MailLinkRouter.compose = { [weak self] link in
            guard let self, self.writesMailLinks else { return false }
            self.composeMail(link)
            return true
        }
        mailLinksReady = true
        if let link = pendingMailLink {
            pendingMailLink = nil
            DispatchQueue.main.async { [weak self] in self?.openMailLink(link) }
        }
        if !MailIOPolicy.isOffline { CalendarAlertCenter.shared.start() }
        // The runner opened the app for an alert: AutomationCenter shows it; nothing else opens.
        if alertLaunch { return }
        if CommandLine.arguments.contains("--terminal") { showView(.terminal, fromHyper: true) }
        else if CommandLine.arguments.contains("--open") { show() }
        else if !preferences.welcomeShown || CommandLine.arguments.contains("--welcome") { showWelcome() }
    }
    /// Renders each state in turn. Every capture waits for the previous step, so a
    /// slow step cannot make two captures share one state. Snapshot mode does not
    /// take key focus, activate the app, block clicks, or show windows on screen.
    private func runSnapshots(to directory: String) {
        let demo = DemoData.isEnabled
        if demo, CommandLine.arguments.contains("--workspaces-only") {
            WorkspaceSnapshots.write(to: directory)
            return
        }
        if demo, CommandLine.arguments.contains("--mail-only") {
            MailSnapshots.writeAll(to: directory)
            return
        }
        if demo, CommandLine.arguments.contains("--calendar-only") {
            CalendarSnapshots.writeAll(to: directory)
            return
        }
        let settingsOnly = demo && CommandLine.arguments.contains("--settings-only")
        if demo && !settingsOnly {
            DictationSnapshots.write(to: directory)
            if CommandLine.arguments.contains("--dictation-only") { NSApp.terminate(nil); return }
        }
        let rig = LauncherSnapshotRig(catalogue: catalogue, demo: demo)
        if settingsOnly { rig.seedClipboard() } else { rig.open() }
        let model = rig.model
        // Demo Settings and welcome captures use the rig's fresh preferences, not this Mac's.
        let shownPreferences = demo ? model.preferences : preferences
        let shownModel = demo ? model : self.model
        let launcher: () -> NSView? = { rig.panel.hostedView }
        let settingsView: () -> NSView? = { [weak self] in self?.settings?.window?.contentView }
        var steps: [(name: String, wait: Double, view: () -> NSView?, action: () -> Void)] = [
            ("launcher-empty", 1.0, launcher, {}),
            ("launcher-suggestions", 0.6, launcher, { rig.seedSuggestions() }),
            ("launcher-query", 0.8, launcher, { model.updateQuery("saf", typed: true) }),
            ("launcher-calculator", 0.6, launcher, { model.updateQuery("10 km in mi", typed: true) }),
            ("launcher-sum", 0.6, launcher, { model.updateQuery("12 * (8 + 2)", typed: true) }),
            ("launcher-windows", 0.6, launcher, { model.updateQuery("left", typed: true) }),
            ("launcher-files-loading", 0.05, launcher, { model.updateQuery(demo ? "in:downloads" : "kind:pdf in:downloads", typed: true) }),
            ("launcher-files", 2.0, launcher, {}),
            ("launcher-files-empty", 2.0, launcher, { model.updateQuery("find file zzqxv-no-match", typed: true) }),
            ("launcher-clipboard", 0.6, launcher, { rig.seedClipboard(); model.updateQuery("clip", typed: true) }),
            ("launcher-message", 0.6, launcher, {
                model.updateQuery("saf", typed: true)
                model.message = "This app moved or was removed. Refresh apps in Settings › Search › Advanced."
            })
        ]
        // Views in the panel. Mail, Calendar, and Clean Up render empty: snapshots never read them.
        steps += ViewID.allCases.map { id in ("view-" + id.rawValue, 1.0, launcher, { model.closeAllViews(); model.showView(id) }) }
        for (name, id) in [("view-clipboard-image", DemoClipboard.imageID), ("view-clipboard-code", DemoClipboard.codeID)] {
            steps.append((name, 1.2, launcher, {
                model.closeAllViews(); model.showView(.clipboard); (model.page as? ClipboardPage)?.select(id)
            }))
        }
        steps.append(("view-calendar-week", 1.0, launcher, {
            model.closeAllViews(); model.showView(.calendar); (model.page as? CalendarPage)?.setMode(.week)
        }))
        if settingsOnly { steps.removeAll() }
        steps.append(("", 0, { nil }, { [weak self] in
            guard let self else { return }
            if !settingsOnly { rig.close() }
            self.settings = SettingsWindow(preferences: shownPreferences, model: shownModel, catalogue: shownModel.catalogue, status: self.status, updates: self.updates,
                                           dictation: DictationController(preferences: shownPreferences, model: shownModel),
                                           automations: self.automations,
                                           hyper: HyperKeyController(preferences: shownPreferences), changed: {}, openMail: {})
            self.settings?.window?.alphaValue = 0
            self.settings?.window?.ignoresMouseEvents = true
            self.settings?.window?.orderFrontRegardless()
        }))
        // Render each section using the snapshot rig’s private preferences.
        for tab in SettingsWindow.Tab.allCases {
            let parts: (key: String, values: [String])? = switch tab {
            case .general: ("settingsGeneralPart", GeneralSettings.Part.allCases.map(\.rawValue))
            case .ai: ("settingsAIPart", AISettings.Part.allCases.map(\.rawValue))
            case .library: ("settingsLibraryPart", CommandSettings.Part.allCases.map(\.rawValue))
            case .automations: ("settingsAutomationsPart", AutomationSettingsPane.Part.allCases.map(\.rawValue))
            default: nil
            }
            guard let parts else {
                steps.append(("settings-" + tab.rawValue, 0.9, settingsView, { [weak self] in self?.settings?.select(tab) }))
                continue
            }
            for value in parts.values {
                let slug = value.lowercased().replacingOccurrences(of: " & ", with: "-").replacingOccurrences(of: " ", with: "-")
                steps.append(("settings-\(tab.rawValue)-\(slug)", 0.9, settingsView, { [weak self] in
                    SettingsParts.store.set(value, forKey: parts.key)
                    self?.settings?.select(tab)
                }))
            }
        }
        if settingsOnly {
            steps.append(("settings-general-compact-light", 0.9, settingsView, { [weak self] in
                SettingsParts.store.set(GeneralSettings.Part.general.rawValue, forKey: "settingsGeneralPart")
                self?.settings?.select(.general)
                if let window = self?.settings?.window {
                    window.appearance = NSAppearance(named: .aqua)
                    window.setContentSize(SettingsWindow.minimumContentSize)
                }
            }))
            run(0)
            return
        }
        // Automations screens, demo only: they show invented runs and files, never this Mac's.
        if demo {
            steps.append(("", 0.05, { nil }, { NotchSnapshots.writeAll(to: directory) }))
            let shots: [(String, AnyView, NSSize)] = AutomationsWindow.snapshotWindows() + [
                ("automations-approval", AnyView(AutomationsWindow.snapshotApproval()), NSSize(width: 760, height: 640)),
                ("automations-editor", AnyView(AutomationsWindow.snapshotEditor(.dataRefresh).frame(width: 720, height: 820)), NSSize(width: 720, height: 820)),
                ("automations-appearance", AnyView(AutomationsWindow.snapshotAppearance()), NSSize(width: 640, height: 420))
            ] + MailSnapshots.windows
            for (name, view, size) in shots {
                steps.append((name, 1.2, { [weak self] in self?.automationSnapshotWindow?.contentView }, { [weak self] in
                    guard let self else { return }
                    self.settings?.window?.orderOut(nil)
                    self.automationSnapshotWindow?.orderOut(nil)
                    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    window.contentView = NSHostingView(rootView: view)
                    window.alphaValue = 0
                    window.ignoresMouseEvents = true
                    window.orderFrontRegardless()
                    self.automationSnapshotWindow = window
                }))
            }
        }
        for page in WelcomePage.allCases {
            steps.append(("welcome-" + page.rawValue, 0.9, { [weak self] in self?.welcome?.window?.contentView }, { [weak self] in
                guard let self else { return }
                self.settings?.window?.orderOut(nil)
                self.automationSnapshotWindow?.orderOut(nil)
                self.welcome?.close()
                self.welcome = WelcomeWindow(preferences: shownPreferences, model: shownModel, status: self.status, page: page,
                                             changed: {}, openSettings: { _ in }, tryQuery: { _ in })
                self.welcome?.window?.alphaValue = 0
                self.welcome?.window?.ignoresMouseEvents = true
                self.welcome?.window?.orderFrontRegardless()
            }))
        }
        func run(_ index: Int) {
            guard index < steps.count else { rig.removePreferences(); NSApp.terminate(nil); return }
            let step = steps[index]
            step.action()
            DispatchQueue.main.asyncAfter(deadline: .now() + step.wait) {
                if !step.name.isEmpty, let view = step.view() {
                    UISnapshots.write(view, name: step.name, to: directory)
                    let window = view.window?.frame.size ?? .zero
                    print("[Jev snapshot] \(step.name) window=\(Int(window.width))x\(Int(window.height)) content=\(Int(view.bounds.width))x\(Int(view.bounds.height))")
                    fflush(stdout)
                }
                run(index + 1)
            }
        }
        run(0)
    }
    /// Applies shortcut and snapping preferences. Each part changes only when its preference changed.
    func configureHotkeys() {
        applyLauncherHotkey()
        applyWindowShortcuts()
        model.windows.gap = preferences.gap
        if preferences.edgeSnapping != edgeSnappingActive {
            edgeSnappingActive = preferences.edgeSnapping
            if edgeSnappingActive { model.windows.startEdgeSnapping() } else { model.windows.stopEdgeSnapping() }
        }
    }
    private func applyLauncherHotkey() {
        let outcome = HotkeySwap.apply(requested: preferences.hotkey, active: launcherHotkey, register: { hotkey in
            self.hotkeys.register(key: hotkey.keyCode, modifiers: hotkey.carbonModifiers) { [weak self] in self?.toggle() }
        }, unregister: { self.hotkeys.unregister($0) })
        switch outcome {
        case .unchanged: break
        case let .switched(hotkey, token):
            launcherHotkey = (hotkey, token)
            status.launcherHotkeyMessage = nil
        case let .failed(keep):
            let requested = preferences.hotkey
            if let keep {
                status.launcherHotkeyMessage = "\(requested.title) is in use by another app. \(keep.title) is still active."
                preferences.hotkey = keep
            } else {
                status.launcherHotkeyMessage = "\(requested.title) is in use by another app. Choose another shortcut."
                model.message = status.launcherHotkeyMessage
            }
        }
    }
    private func applyWindowShortcuts() {
        guard preferences.windowShortcuts != windowShortcutsApplied else { return }
        windowShortcutsApplied = preferences.windowShortcuts
        windowHotkeyIDs.forEach(hotkeys.unregister)
        windowHotkeyIDs = []
        status.windowHotkeyMessage = nil
        guard preferences.windowShortcuts else { return }
        let mods = UInt32(controlKey | optionKey | cmdKey)
        let keys: [(Int, WindowAction)] = [
            (kVK_LeftArrow, .leftHalf), (kVK_RightArrow, .rightHalf), (kVK_UpArrow, .topHalf), (kVK_DownArrow, .bottomHalf),
            (kVK_ANSI_U, .topLeftQuarter), (kVK_ANSI_I, .topRightQuarter), (kVK_ANSI_J, .bottomLeftQuarter), (kVK_ANSI_K, .bottomRightQuarter),
            (kVK_ANSI_1, .leftThird), (kVK_ANSI_2, .centerThird), (kVK_ANSI_3, .rightThird),
            (kVK_Return, .maximize), (kVK_ANSI_Z, .restore), (kVK_ANSI_N, .nextDisplay), (kVK_ANSI_P, .previousDisplay)
        ]
        for (key, action) in keys {
            let id = hotkeys.register(key: UInt32(key), modifiers: mods) { [weak self] in self?.performWindowAction(action) }
            if let id { windowHotkeyIDs.append(id) } else { status.windowHotkeyMessage = "One or more window shortcuts are in use by another app." }
        }
    }
    private var windowShortcut: Task<Void, Never>?

    /// Capture at key-down, then apply cycling shortcuts in the order they arrived.
    private func performWindowAction(_ action: WindowAction) {
        let capture = panel.isVisible ? model.windowCapture : NSWorkspace.shared.frontmostApplication.map {
            WindowManager.captureTarget(appPID: $0.processIdentifier)
        }
        windowShortcut = Task { [weak self, previous = windowShortcut] in
            await previous?.value
            let target = await capture?.value
            guard let self else { return }
            do { try model.windows.execute(action, captured: target, cycle: true) }
            catch { show(); model.message = error.localizedDescription }
        }
    }
    /// Runs a Hyper key action. Built-in IDs are checked against the fixed list; nothing else runs.
    private func performHyper(_ action: HyperAction, flags: CGEventFlags) {
        switch action {
        case .builtIn(let id):
            guard let item = HyperBuiltIn(rawValue: id) else { return }
            if let window = item.windowAction { performWindowAction(window); return }
            switch item {
            case .launcher:
                // A second Hyper–Space closes search; from a view (such as Mail), it returns to search.
                if wasVisible {
                    if model.page != nil { model.closeAllViews(); model.focusInput() } else { hide() }
                } else {
                    show()
                }
            case .mail: showView(.mail, fromHyper: true)
            case .calendar: showView(.calendar, fromHyper: true)
            case .automations: showAutomations()
            case .clipboard: showView(.clipboard, fromHyper: true)
            case .notifications: NotchAlertController.shared.showLast()
            case .terminal:
                // A second Hyper–T closes the view; the shell keeps running.
                if wasVisible, model.page?.id == .terminal { hide(); return }
                showView(.terminal, fromHyper: true)
            default: break
            }
        case .openApp(let bundleID):
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
                show(); model.message = "The app for this Hyper key was not found."; return
            }
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        case .sendKey(let code):
            HyperKeyTap.post(keyCode: code, flags: flags)
        }
    }
    @objc private func toggle() { if panel.isVisible { hide() } else { show() } }
    private func show() {
        guard !panel.isVisible else { return }
        dismissWorkspaces()
        let trace = PerformanceTrace.start("PanelOpen")
        defer { PerformanceTrace.end("PanelOpen", trace) }
        let frontmost = NSWorkspace.shared.frontmostApplication
        previousApp = frontmost?.processIdentifier == getpid() ? nil : frontmost
        model.begin()
        let pointer = NSEvent.mouseLocation
        panel.place(on: NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main)
        wasVisible = true
        backdrop.show { [weak self] in self?.hide() }
        // The panel is non-activating: it takes typing without activating the app, so no Space switch.
        panel.makeKeyAndOrderFront(nil)
        model.focusInput()
        traceInteraction("opened")
        panel.displayIfNeeded()
        NotificationCenter.default.post(name: .launcherDidOpen, object: nil)
    }
    private func showActions() {
        guard let view = panel.contentView else { return }
        let row = model.selectedRowRect?().map { view.convert($0, from: nil) }
        let anchor = row.map { NSPoint(x: $0.minX + 60, y: $0.minY) } ?? NSPoint(x: view.bounds.width - 195, y: 45)
        resultActions.show(model: model, in: view, at: anchor, preview: { [weak self] in self?.togglePreview() }, dismissed: { [weak self] in self?.hide() })
    }
    private func togglePreview() {
        model.pauseListening()
        preview.toggle(path: model.selected?.path, beside: panel)
    }
    private func hide(restoreFocus: Bool = true) {
        guard wasVisible else { return }
        wasVisible = false
        resultActions.dismiss()
        preview.close(); panel.orderOut(nil); model.end(); model.closeAllViews(); backdrop.close()
        let previous = previousApp
        previousApp = nil
        traceInteraction("closed")
        if restoreFocus, NSApp.isActive, let previous, !previous.isTerminated {
            previous.activate(options: [])
        }
    }
    private func traceInteraction(_ event: String) {
        guard CommandLine.arguments.contains("--trace-interaction") else { return }
        let editing = panel.firstResponder is NSTextView
        let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "none"
        print("[Jev interaction] \(event) visible=\(wasVisible) active=\(NSApp.isActive) key=\(panel.isKeyWindow) editing=\(editing) size=\(Int(panel.frame.width))x\(Int(panel.frame.height)) frontmost=\(front) queryLength=\(model.query.count)")
        fflush(stdout)
    }
    /// Command-Tab or a click on another app's window must not leave the launcher floating.
    private func observeAppSwitches() {
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != getpid() else { return }
            MainActor.assumeIsolated {
                self.dismissWorkspaces()
                if self.wasVisible { self.hide(restoreFocus: false) }
            }
        }
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        guard wasVisible else { return }
        panel.makeKeyAndOrderFront(nil)
        model.focusInput()
    }
    func windowDidBecomeKey(_ notification: Notification) {
        if notification.object as? NSWindow === panel, wasVisible { model.focusInput(); traceInteraction("focused") }
    }
    func applicationDidResignActive(_ notification: Notification) {
        dismissWorkspaces()
        hide(restoreFocus: false)
    }
    func applicationDidHide(_ notification: Notification) {
        dismissWorkspaces()
        hide(restoreFocus: false)
    }
    /// Command-W on the launcher runs the normal dismissal instead of a bare window close.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === panel else { return true }
        hide()
        return false
    }
    func applicationDidChangeScreenParameters(_ notification: Notification) {
        // Never leave a stale click catcher after a display is disconnected.
        hide()
    }
    // MARK: Automations

    /// Connects the automation center to preferences, windows, and the notch panel. Snapshot runs leave it isolated.
    private func configureAutomations() {
        model.automationCenter = automations
        automations.alertSettings = { [weak self] in self?.preferences.automationAlertSettings ?? AlertSettings() }
        automations.openWindow = { [weak self] automationID, runID in self?.showAutomations(automationID: automationID, runID: runID) }
        automations.openSettings = { [weak self] in self?.showSettings(tab: .automations) }
        NotchAlertController.shared.stillApplies = { [weak self] alert in
            alert.id.hasPrefix(MailNotificationCenter.alertPrefix) || alert.id.hasPrefix(CalendarAlertCenter.alertPrefix)
                || (self?.automations.alertStillApplies(alert) ?? false)
        }
        NotchAlertController.shared.onPresented = { [weak self] alert in self?.automations.alertPresented(alert) }
        NotchAlertController.shared.onAction = { [weak self] alert, action in
            if MailFeatureCenter.shared.notifications.handle(alert: alert, action: action) { return }
            if CalendarAlertCenter.shared.handle(alert: alert, action: action) { return }
            let id = alert.id
            guard let self, !self.automations.handleAlertAction(id, action, approval: alert.approvalManifest) else { return }
            guard id.hasPrefix("brief:"), action == "open" else { return }
            let runID = String(id.dropFirst("brief:".count))
            if let run = self.model.scheduledBriefs.runs.first(where: { $0.id == runID }) { self.showRun(run) }
        }
        // Scheduled brief failures use the notch panel; successes stay silent in the history.
        model.scheduledBriefs.onFailure = { [weak self] run in
            guard let self, self.preferences.automationAlerts, UISnapshots.directory == nil else { return }
            let hide = self.preferences.automationHideNames
            NotchAlertController.shared.failureSeconds = self.preferences.automationFailureSeconds
            NotchAlertController.shared.show(NotchAlert(id: "brief:" + run.id, symbol: "sparkles",
                                                        title: hide ? "A scheduled brief" : run.taskName,
                                                        message: hide ? "It did not finish." : run.preview, tone: .failure,
                                                        actions: [.init("Open", id: "open", primary: true), .init("Later", id: "later")]))
        }
    }

    /// The Automations window, made on first use.
    func showAutomations(automationID: String? = nil, runID: String? = nil) {
        hide(restoreFocus: false)
        if automationsWindow == nil {
            let window = AutomationsWindow(center: automations, briefCenter: model.scheduledBriefs)
            window.model.configureNewDraft = { [weak self] draft in
                guard let self else { return }
                draft.applyDefaults(self.preferences)
            }
            // Scheduled briefs are made by typing a schedule in the launcher, so open it with an example to edit.
            window.onNewScheduledBrief = { [weak self] in
                self?.show()
                self?.model.query = "every morning at 8 brief me on my meetings"
            }
            automationsWindow = window
        }
        automationsWindow?.show(automationID: automationID, runID: runID)
    }

    @objc func showAutomationsWindow() { showAutomations() }

    /// A scheduled task's result.
    func showRun(_ run: ScheduledBriefRun) {
        hide(restoreFocus: false)
        resultWindow = ScheduledBriefResultWindow(run: run)
        resultWindow?.show()
    }
    /// Shows timer and command notifications while Jevcast is in front too.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
    /// A send that fails while Mail is not on screen, such as after the panel closed, shows
    /// in the launcher like any other failure. Mail on screen shows it in its banner.
    private func mailSendFailed(_ text: String) {
        // While Jevcast quits there is nothing left to show it in.
        guard !quitting, workspaces[.mail]?.isKey != true else { return }
        model.showFailure(text)
    }
    /// Mail in its own window, optionally on one message, or with a new message to an address.
    /// An open draft with text is kept, with a note, instead of a new one.
    func showMail(select rowID: Int64? = nil, compose address: String? = nil) {
        showView(.mail)
        if let rowID { (workspaces[.mail]?.page as? MailPage)?.show(rowID) }
        if let address { mailModel.compose(to: address) }
    }
    private var mailLinksReady = false
    private var pendingMailLink: MailtoLink?
    /// True when mail links open as new messages here: Jevcast's own mail accounts are in use.
    private var writesMailLinks: Bool { NativeMailCenter.isActive && !NativeMailCenter.shared.accounts.isEmpty && UISnapshots.directory == nil }
    /// A `mailto:` link as a new message in the panel. False when Jevcast's own mail accounts are
    /// not in use, or when the new message did not open because an open draft you changed stays.
    @discardableResult
    func composeMail(_ link: MailtoLink) -> Bool {
        guard writesMailLinks else { return false }
        showView(.mail)
        return mailModel.compose(link: link)
    }
    /// macOS sends mail links here when Jevcast is the default mail app.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let link = urls.lazy.filter({ $0.scheme?.lowercased() == "mailto" }).compactMap(MailtoLink.init).first else { return }
        // A link that started the app arrives before the app is ready. It opens once launch is done.
        guard mailLinksReady else { pendingMailLink = link; return }
        openMailLink(link)
    }
    private func openMailLink(_ link: MailtoLink) {
        guard writesMailLinks else { model.showFailure("Add a mail account in Settings › Mail to write mail in Jevcast."); return }
        // Refused only while a draft you changed is open; Mail shows it with a note.
        composeMail(link)
    }
    /// The running shell, or a new one. When the shell exits, the view closes and the next
    /// Hyper–T starts a new shell. Nil when libghostty cannot start.
    private func runningTerminal() -> TerminalView? {
        if let terminal { return terminal }
        guard let app = GhosttyRuntime.shared.app, let view = TerminalView(app: app) else { return nil }
        view.onClose = { [weak self, weak view] in
            guard let self, let view, self.terminal === view else { return }
            self.terminal = nil
            if self.model.page?.id == .terminal { self.hide() }
            view.close()
        }
        terminal = view
        return view
    }
    /// The launcher is transient. Mail and Calendar keep their own filters, focus and navigation.
    private func workspace(_ view: ViewID) -> PageWindow {
        if let existing = workspaces[view] { return existing }
        let made = PageWindow(make: { field in
            if view == .mail {
                let mail = self.mailModel
                return MailPage(mail: mail, clearQuery: { [weak field, weak mail] in
                    field?.stringValue = ""
                    mail?.search = ""
                }, features: .shared, sidebarDefaults: .standard)
            }
            let list = SourcePage(.calendar, source: CalendarSource(), model: self.model, scope: "week",
                                  hasDetail: true, emptyText: "Nothing in the next seven days.",
                                  popOut: { CalendarSource.openApp("com.apple.iCal") })
            return CalendarPage(list: list, readsEvents: true, openMail: self.pageLinks.openInvitation)
        }, settings: { [weak self] in
            self?.showSettings(tab: view == .mail ? .mail : .calendar)
        }) { [weak self] in self?.showView(view == .mail ? .calendar : .mail) }
        workspaces[view] = made
        return made
    }

    private func dismissWorkspaces(except view: ViewID? = nil) {
        for (id, workspace) in workspaces where id != view { workspace.dismiss() }
    }

    /// Other views share the launcher panel.
    /// `fromHyper` makes Escape close the launcher instead of going back to search.
    func showView(_ view: ViewID, fromHyper: Bool = false) {
        if view == .mail || view == .calendar {
            hide(restoreFocus: false)
            dismissWorkspaces(except: view)
            workspace(view).present()
            return
        }
        show(); model.showView(view, fromHyper: fromHyper)
    }
    private func showRunView(_ run: ScheduledBriefRun) {
        showView(.tasks)
        (model.page as? SourcePage)?.showDetail(AIWritingStorageKeys.runRowPrefix + run.id)
    }
    /// What views share with the app: Mail's model, the task result window, and the shell.
    private var pageLinks: LauncherPages.Links {
        .init(mail: { [unowned self] in self.mailModel },
              openInvitation: { [weak self] reference in
                  self?.showMail()
                  (self?.workspaces[.mail]?.page as? MailPage)?.openInvitation(reference)
              },
              runWindow: { [weak self] run in self?.showRun(run) },
              terminal: { [weak self] in self?.runningTerminal() })
    }
    func showSettings(tab: SettingsWindow.Tab, aiPart: AISettings.Part? = nil) {
        if let aiPart { UserDefaults.standard.set(aiPart.rawValue, forKey: "settingsAIPart") }
        showSettings()
        settings?.select(tab)
    }
    @objc func showSettings() {
        dismissWorkspaces()
        hide(restoreFocus: false)
        if settings == nil {
            settings = SettingsWindow(preferences: preferences, model: model, catalogue: catalogue, status: status, updates: updates,
                                      dictation: dictation, automations: automations, hyper: hyper,
                                      changed: { [weak self] in self?.configureHotkeys() },
                                      openMail: { [weak self] in self?.showMail() },
                                      openCalendar: { [weak self] in self?.openCalendar() })
        }
        settings?.showWindow(nil)
        if let window = settings?.window { Frontmost.show(window) }
    }
    @objc func showWelcome() {
        hide(restoreFocus: false)
        preferences.welcomeShown = true
        // A new window each time, so Help › Welcome Guide starts at the first step.
        welcome?.close()
        welcome = WelcomeWindow(preferences: preferences, model: model, status: status,
                                changed: { [weak self] in self?.configureHotkeys() },
                                openSettings: { [weak self] tab in self?.showSettings(tab: tab) },
                                tryQuery: { [weak self] text in self?.tryQuery(text) })
        NSApp.activate()
        welcome?.showWindow(nil)
    }
    /// Opens the launcher with a welcome-guide example typed in.
    private func tryQuery(_ text: String) {
        show()
        // Typed, so a voice transcript does not replace the example.
        model.updateQuery(text, typed: true)
    }
    @objc func checkForUpdates() { updates.checkAndReport() }
    @objc func openMail() { showView(.mail) }
    @objc func openCalendar() { showView(.calendar) }
    @objc func showCleanup() { showView(.cleanup) }
    @objc func showTaskResults() { showView(.tasks) }
    @objc func showAbout() { AboutPanel.show() }
    @objc func openWebsite() { Frontmost.open(AppIdentity.website) }
    @objc func openSourceCode() { Frontmost.open(AppIdentity.repository) }
    @objc func reportIssue() { Frontmost.open(AppIdentity.issues) }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Jevcast opening itself to bring a window forward is not a request for the launcher.
        if Frontmost.selfActivating { return false }
        show(); return true
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if UISnapshots.directory != nil { return .terminateNow }
        if let calendar = workspaces[.calendar], calendar.hasUnsavedChanges {
            calendar.explainPendingEdit()
            updates.quitCancelled()
            return .terminateCancel
        }
        let mail = madeMailModel
        let features = MailFeatureCenter.shared
        let pending = mail?.needsQuitCheckpoint == true || !features.schedules.dispatching.isEmpty
        features.stop()
        quitting = true
        mail?.sendPendingNow()
        var replied = false
        var deadline: Timer?
        let reply: @MainActor (Bool) -> Void = { [self] saved in
            guard !replied else { return }
            replied = true
            deadline?.invalidate()
            deadline = nil
            // Never authorize an older revision, even if the timeout wins during a save.
            let ready = saved && mail?.needsQuitCheckpoint != true && features.schedules.dispatching.isEmpty
            sender.reply(toApplicationShouldTerminate: ready)
            if !ready {
                quitting = false
                updates.quitCancelled()
                model.clipboard.resumeAfterCancelledQuit()
                if let mail {
                    features.start(model: mail)
                    mail.banner = "Mail is still sending or has unsaved changes. Check Mail before quitting."
                    showMail()
                }
            }
        }
        let modes: [RunLoop.Mode] = [.common, .modalPanel, .default]
        Task { @MainActor in
            if mail?.sending == true { await mail?.finishSends() }
            await features.schedules.waitForDispatches()
            guard !replied else { return }
            let saved = await mail?.prepareMailForQuit() ?? true
            guard !replied else { return }
            if saved { await model.clipboard.prepareForQuit() }
            RunLoop.main.perform(inModes: modes) { MainActor.assumeIsolated { reply(saved) } }
        }
        let timer = Timer(timeInterval: pending ? 90 : 2, repeats: false) { _ in
            MainActor.assumeIsolated { reply(true) }
        }
        deadline = timer
        for mode in modes { RunLoop.main.add(timer, forMode: mode) }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        backdrop.close(); resultActions.dismiss(); preview.close()
        model.end(); model.windows.stopEdgeSnapping(); hotkeys.clear()
        if UISnapshots.directory == nil {
            dictation.setActive(false)
            SpeakerGuard.shutdown()
            hyper.shutdown()
        }
        terminal?.close()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        updates.finishQuit()
    }
}
