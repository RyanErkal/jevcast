import LauncherCore

/// Which typed requests are commands, although a word such as "list" or "find" also reads as a file search.
extension LauncherModel {
    /// True when `text` names a command, a site keyword, or a source. Called only for an explicit file
    /// query. Words that name files, such as "pdf" or "in downloads", keep the search on this Mac.
    func namesCommand(_ text: String, over files: FileSearchQuery) -> Bool {
        let words = text.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = words.first else { return false }
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines), phrase = words.joined(separator: " ")
        if isCommandName(phrase) { return true }
        if ["remind", "add", "new", "create", "reminder:", "event:"].contains(first), CreateQuery.parse(query) != nil { return true }
        if files.hasLocalFilter { return false }

        if isExclusiveCommand(query) || ClipboardHistory.filter(for: query) != nil { return true }
        if Quicklink.match(query, in: preferences.quicklinks) != nil || namesSiteSearch(phrase) { return true }
        if preferences.customCommands.contains(where: { $0.takesInput && phrase.hasPrefix($0.name.lowercased() + " ") }) { return true }
        let timer = TimerQuery.parse(query) != nil
        if timer && words.contains("timer") { return true }

        if files.namesFiles { return false }
        if timer || PortQuery.parse(query) != nil || CreateQuery.parse(query) != nil { return true }
        return SourceQuery.parse(query).map { source($0.kind) != nil } ?? false
    }

    /// The whole name of a command or saved item, such as "show hidden files".
    private func isCommandName(_ phrase: String) -> Bool {
        func same(_ name: String) -> Bool { name.caseInsensitiveCompare(phrase) == .orderedSame }
        return SystemCommands.all.contains { same($0.title) || $0.aliases.contains(where: same) }
            || preferences.customCommands.contains { same($0.name) }
            || preferences.workflows.contains { same($0.name) }
            || preferences.snippets.contains { same($0.name) }
            || ShortcutsCatalogue.shared.names.contains(where: same)
    }

    /// "search github for list views" or "look up file systems on wikipedia". "find" stays a file search.
    private func namesSiteSearch(_ phrase: String) -> Bool {
        guard ["search ", "look ", "lookup "].contains(where: phrase.hasPrefix) else { return false }
        return preferences.quicklinks.contains { link in
            [link.name.lowercased(), link.keyword.lowercased()].contains { name in
                phrase.hasPrefix("search \(name) for ") || phrase.hasPrefix("search on \(name) for ") || phrase.hasSuffix(" on \(name)")
            }
        }
    }
}
