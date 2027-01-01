import AppKit

/// Update state for the menu and Settings. An automatic check runs at most once
/// a day and only while "Check for updates automatically" is on.
@MainActor
final class UpdateChecker: ObservableObject {
    enum State: Equatable {
        case idle, checking, current, failed(String)
        case available(AppRelease)
        /// Downloading and checking the new app.
        case installing(AppRelease)
        /// The new app is checked and replaces this one at the next quit.
        case ready(AppRelease)
    }
    @Published private(set) var state: State = .idle
    static let interval: TimeInterval = 24 * 60 * 60
    private let service: UpdateService
    private let preferences: Preferences
    private let currentVersion: String
    private let installer: UpdateInstaller
    private var scheduler: NSBackgroundActivityScheduler?
    /// Whether this copy can replace itself. Checked off the main thread, once an update is found.
    private var canInstall = false
    private var staged: (app: URL, release: AppRelease)?
    private var reopens = false

    init(preferences: Preferences, service: UpdateService = UpdateService(), installer: UpdateInstaller = .live,
         currentVersion: String = AppIdentity.version) {
        self.preferences = preferences; self.service = service; self.installer = installer; self.currentVersion = currentVersion
    }

    /// The newer release, from the moment it is found until the app restarts into it.
    var available: AppRelease? { Self.release(in: state) }
    static func release(in state: State) -> AppRelease? {
        switch state {
        case .available(let release), .installing(let release), .ready(let release): return release
        case .idle, .checking, .current, .failed: return nil
        }
    }

    /// The button and menu title for `available`.
    var actionTitle: String {
        switch state {
        case .available(let release) where installs(release): return "Update to \(release.version) and Restart"
        case .available(let release): return "Open \(release.version) Release Page"
        case .installing(let release): return "Downloading \(release.version)…"
        case .ready(let release): return "Restart to Update to \(release.version)"
        case .idle, .checking, .current, .failed: return ""
        }
    }
    var isInstalling: Bool { if case .installing = state { return true }; return false }
    private func installs(_ release: AppRelease) -> Bool { release.archive != nil && canInstall }

    /// One click: downloads and checks the release, then quits, replaces the app, and opens it again.
    /// Without a signed app to install, opens the release page.
    func update() {
        switch state {
        case .available(let release) where installs(release):
            // Set here, so a second click cannot start a second download.
            state = .installing(release)
            Task { await install(release) }
        case .available(let release): Frontmost.open(release.page)
        case .ready: restart()
        case .idle, .checking, .current, .failed, .installing: break
        }
    }

    private func install(_ release: AppRelease) async {
        do {
            staged = (try await installer.prepare(release), release)
            state = .ready(release)
            restart()
        } catch {
            state = .available(release)
            installer.report("\(AppIdentity.name) \(release.version) was not installed", error.localizedDescription)
        }
    }

    private func restart() {
        reopens = true
        installer.quit()
    }

    /// Mail or Calendar stopped the quit. The update waits for the next one.
    func quitCancelled() { reopens = false }

    /// Called as the app quits, when nothing can stop it any more.
    func finishQuit() {
        guard let staged else { return }
        self.staged = nil
        do { try installer.replace(staged.app, staged.release) } catch { preferences.updateFailure = error.localizedDescription }
        if reopens { installer.reopen() }
    }

    /// Checks soon after launch when a day has passed, then lets the system pick an idle moment each day.
    func start() {
        if let failure = preferences.updateFailure {
            preferences.updateFailure = nil
            installer.report("The update was not installed", failure)
        }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            await self?.checkIfDue()
        }
        let scheduler = NSBackgroundActivityScheduler(identifier: AppIdentity.bundleID + ".update-check")
        scheduler.repeats = true
        scheduler.interval = Self.interval
        scheduler.tolerance = 60 * 60
        scheduler.qualityOfService = .utility
        scheduler.schedule { [weak self] completion in
            Task { @MainActor in
                await self?.checkIfDue()
                completion(.finished)
            }
        }
        self.scheduler = scheduler
    }

    func checkIfDue(now: Date = Date()) async {
        guard preferences.checksForUpdates else { return }
        if let last = preferences.lastUpdateCheck, now.timeIntervalSince(last) < Self.interval { return }
        await check()
    }

    /// A second call while a check runs waits for that check instead of starting another.
    func check() async {
        if let running { await running.value; return }
        // A download or a waiting update is not replaced by a new check.
        if staged != nil || isInstalling { return }
        state = .checking
        let task = Task { await performCheck() }
        running = task
        await task.value
        running = nil
    }
    private var running: Task<Void, Never>?
    private func performCheck() async {
        do {
            let release = try await service.newerRelease(than: currentVersion)
            if release?.archive != nil { canInstall = await Task.detached { [installer] in installer.isSupported() }.value }
            state = release.map(State.available) ?? .current
            preferences.lastUpdateCheck = Date()
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// The menu command: check now, then report the result in an alert.
    func checkAndReport() {
        Task {
            await check()
            NSApp.activate()
            let alert = NSAlert()
            switch state {
            case .available(let release), .ready(let release):
                alert.messageText = "\(AppIdentity.name) \(release.version) is available"
                alert.informativeText = "You have version \(currentVersion)."
                alert.addButton(withTitle: actionTitle)
                alert.addButton(withTitle: "Later")
                if alert.runModal() == .alertFirstButtonReturn { update() }
            case .current:
                alert.messageText = "\(AppIdentity.name) is up to date"
                alert.informativeText = "Version \(currentVersion) is the newest version."
                alert.runModal()
            case .failed(let message):
                alert.messageText = "Could not check for updates"
                alert.informativeText = message
                alert.alertStyle = .warning
                alert.runModal()
            case .idle, .checking, .installing:
                break
            }
        }
    }
}
