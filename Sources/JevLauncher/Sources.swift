import AppKit
import LauncherCore

/// A source of things on the Mac, such as scheduled jobs or calendar events.
/// `load` runs when the query names the source, and again after a verb that stays open.
@MainActor
protocol ThingSource: AnyObject {
    /// The group label above the rows, such as "Scheduled Tasks".
    var section: String { get }
    /// Rows that match `filter`, best first. Throws `SourceProblem` when access is missing.
    func load(_ filter: String) async throws -> [LauncherResult]
    /// Drops cached data, so the next load reads the Mac again.
    func invalidate()
}

extension ThingSource {
    func invalidate() {}
}

/// A source that learns more after a load returns, such as the Tailnet view's pages. The view it
/// shows in sets `onUpdate` to load it again.
@MainActor
protocol UpdatingSource: ThingSource {
    var onUpdate: (() -> Void)? { get set }
}

/// Why a source shows nothing, with the button that fixes it.
struct SourceProblem: LocalizedError, Equatable {
    let text: String
    var access: SourceAccess?
    var errorDescription: String? { text }
}

extension LauncherModel {
    /// The source for a query kind, made once per launcher.
    func source(_ kind: SourceQuery.Kind) -> ThingSource? {
        if let existing = sources[kind] { return existing }
        let made: ThingSource?
        switch kind {
        case .scheduled: made = ScheduledSource(timers: timers, catalogue: catalogue, tasks: scheduledBriefs, openRun: { [weak self] in self?.openTaskRun?($0) },
                                                automations: automationCenter, showCodex: { [weak self] in self?.preferences.showCodexAutomations ?? false })
        case .automations: made = automationCenter.map { AutomationsSource(center: $0) }
        case .help: made = HelpSource()
        case .cleanup: made = CleanupSource(preferences: preferences)
        case .taskRuns: made = TaskRunsSource(tasks: scheduledBriefs, openRun: { [weak self] in self?.openTaskRun?($0) })
        case .calendar: made = CalendarSource(google: UISnapshots.directory == nil ? .shared : nil)
        case .reminders: made = RemindersSource()
        case .contacts: made = ContactsSource(compose: Self.usesJevcastMail ? { [weak self] address in self?.composeMail?(address) } : nil)
        case .tabs: made = TabsSource()
        case .history: made = HistorySource()
        case .mail: made = MailSource(model: self)
        case .dictation: made = DictationEngines.isSupported ? DictationSource(clipboard: clipboard, pasteTarget: { [weak self] in self?.clipboardPasteTarget?() }) : nil
        case .tailnet: made = TailnetSource(preferences: preferences)
        }
        sources[kind] = made
        return made
    }

    /// Jevcast writes mail for people who use Apple Mail, where it can read it and it opens mailto
    /// links, and for Jevcast's own accounts, which it sends itself.
    static var usesJevcastMail: Bool {
        guard case .ready = MailStore.status() else { return false }
        if NativeMailCenter.isActive { return true }
        guard let mailto = URL(string: "mailto:x@example.com"),
              let handler = NSWorkspace.shared.urlForApplication(toOpen: mailto) else { return false }
        return Bundle(url: handler)?.bundleIdentifier == MailActions.bundleID
    }

    /// Loads the rows for the source query in the search field. A newer load cancels an older one.
    func loadSource(revision current: UUID, delay: UInt64 = 0) {
        guard let sourceQuery, let source = source(sourceQuery.kind) else { return }
        isLoadingSource = !sourceRows.contains(where: \.isCurrent)
        sourceProblem = nil
        sourceTask?.cancel()
        let filter = sourceQuery.filter
        (source as? MailSource)?.explicit = sourceQuery.explicit
        sourceTask = Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            guard !Task.isCancelled, let self, self.visible, self.revision == current else { return }
            self.rebuild()
            let outcome: Result<[LauncherResult], Error>
            do { outcome = .success(try await source.load(filter)) } catch { outcome = .failure(error) }
            guard !Task.isCancelled, self.visible, self.revision == current else { return }
            let rows: [LauncherResult]
            switch outcome {
            case .success(let matches):
                rows = self.viewRow(for: sourceQuery) + matches
                self.sourceProblem = nil
            case .failure(let error):
                let problem = error as? SourceProblem ?? SourceProblem(text: error.localizedDescription)
                rows = sourceQuery.kind == .calendar && problem.access == nil ? self.viewRow(for: sourceQuery) : []
                self.sourceProblem = problem
            }
            self.sourceRows = rows.map { row in var row = row; row.section = .named(source.section); return row }
            self.isLoadingSource = false
            self.rebuild()
        }
    }

    /// "calendar", "task results", "clean up", and "tailnet" also offer their view in the panel.
    private func viewRow(for query: SourceQuery) -> [LauncherResult] {
        guard query.filter.isEmpty else { return [] }
        let view: ViewID
        switch query.kind {
        case .calendar: view = .calendar
        case .taskRuns: view = .tasks
        case .cleanup: view = .cleanup
        case .tailnet: view = .tailnet
        default: return []
        }
        return viewRow(view, detail: "Show it in a larger view", score: 9000).map { [$0] } ?? []
    }

    /// Reloads the list after a verb that keeps the launcher open. The source reads fresh data.
    func reloadSource() {
        guard let sourceQuery else { rebuild(); return }
        source(sourceQuery.kind)?.invalidate()
        loadSource(revision: revision)
    }

    /// The strip text for a source: a permission problem, a verb's result, or why the list is empty.
    var sourceNotice: Notice? {
        guard sourceQuery != nil else { return nil }
        if let sourceProblem {
            return Notice(symbol: "lock", text: sourceProblem.text, tone: .info, action: sourceProblem.access.map { .grant($0) })
        }
        if let sourceNote { return Notice(symbol: "checkmark.circle", text: sourceNote, tone: .info) }
        if isLoadingSource { return Notice(symbol: "hourglass", text: "Loading…", tone: .info) }
        return nil
    }

    /// Asks for the permission a source needs, then loads it again.
    func grant(_ access: SourceAccess) {
        Task { @MainActor [weak self] in
            await Permissions.request(access)
            self?.reloadSource()
        }
    }
}
