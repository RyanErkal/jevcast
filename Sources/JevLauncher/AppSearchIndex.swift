import LauncherCore

/// Prepared names avoid repeating Unicode and CamelCase work while typing.
struct AppSearchIndex {
    private struct Entry {
        let title: String
        let aliases: [String]
        let candidate: SearchRanking.Candidate
    }
    private var entries: [String: Entry] = [:]
    private var actionEntries: [String: Entry] = [:]

    /// Pre-built candidates for fixed built-in actions so they are never normalized again per keystroke.
    static let windowCandidates: [(action: WindowAction, candidate: SearchRanking.Candidate)] = WindowAction.allCases.map {
        ($0, SearchRanking.Candidate(title: $0.title, aliases: $0.aliases))
    }
    static let systemCommandCandidates: [(command: SystemCommand, candidate: SearchRanking.Candidate)] = SystemCommands.all.map {
        ($0, SearchRanking.Candidate(title: $0.title, aliases: $0.aliases))
    }

    mutating func score(_ app: AppEntry, query: SearchRanking.Query, settings: SettingsQuery, aliases: [String]) -> Double? {
        let isPane = app.launchURL != nil
        let appQuery = settings.pane.map { SearchRanking.Query(literal: $0.literal + " settings") } ?? query
        guard let effectiveQuery = isPane ? settings.pane : appQuery else { return nil }
        let title = isPane && app.name.hasSuffix(" Settings") ? String(app.name.dropLast(" Settings".count)) : app.name
        let names = aliases + (app.bundleID == "com.apple.systempreferences" ? ["settings", "system preferences", "preferences"] : [])
        let cached = entries[app.id]
        let candidate: SearchRanking.Candidate
        if let cached, cached.title == title, cached.aliases == names { candidate = cached.candidate }
        else {
            candidate = SearchRanking.Candidate(title: title, aliases: names, style: .name)
            entries[app.id] = Entry(title: title, aliases: names, candidate: candidate)
        }
        guard let score = SearchRanking.score(query: effectiveQuery, candidate: candidate), !isPane || score >= 0.5 else { return nil }
        return score
    }

    /// Scores a dynamic item (custom command, quicklink, workflow, shortcut, snippet, menu item) using a cached candidate.
    mutating func scoreAction(id: String, title: String, aliases: [String] = [], query: SearchRanking.Query) -> Double? {
        let candidate: SearchRanking.Candidate
        if let cached = actionEntries[id], cached.title == title, cached.aliases == aliases {
            candidate = cached.candidate
        } else {
            if actionEntries.count >= 1_200 { actionEntries.removeAll(keepingCapacity: true) }
            candidate = SearchRanking.Candidate(title: title, aliases: aliases)
            actionEntries[id] = Entry(title: title, aliases: aliases, candidate: candidate)
        }
        return SearchRanking.score(query: query, candidate: candidate)
    }

    mutating func retain(_ ids: Set<String>) { entries = entries.filter { ids.contains($0.key) } }
    mutating func clearActions() { actionEntries.removeAll(keepingCapacity: true) }
}
