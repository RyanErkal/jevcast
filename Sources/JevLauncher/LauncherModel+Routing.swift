import LauncherCore

/// Which typed requests are commands, although a word such as "list" or "find" also reads as a file search.
extension LauncherModel {
    enum FileRoute { case files, localCommand, other }

    func fileRoute(for query: String, files: FileSearchQuery) -> FileRoute {
        guard files.isExplicitFileSearch, ClipboardHistory.filter(for: query) == nil else { return .other }
        if preferences.customCommands.contains(where: { $0.input(in: query) != nil }) {
            return files.hasLocalFilter ? .localCommand : .other
        }
        return namesCommand(query, over: files) ? .other : .files
    }

    private func namesCommand(_ query: String, over files: FileSearchQuery) -> Bool {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = words.first else { return false }
        let phrase = words.joined(separator: " ")
        if isCommandName(phrase) { return true }
        if ["remind", "add", "new", "create", "reminder:", "event:"].contains(first), CreateQuery.parse(query) != nil { return true }
        if files.hasLocalFilter { return false }

        if isExclusiveCommand(query) { return true }
        if Quicklink.match(query, in: preferences.quicklinks) != nil || siteSearchText(phrase) != nil { return true }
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
    func siteSearchText(_ text: String) -> String? {
        let phrase = text.lowercased()
        guard let verb = ["search ", "look up ", "look ", "lookup "].first(where: phrase.hasPrefix) else { return nil }
        for link in preferences.quicklinks {
            for name in [link.name.lowercased(), link.keyword.lowercased()] {
                for prefix in ["search \(name) for ", "search on \(name) for "] where phrase.hasPrefix(prefix) {
                    return String(text.dropFirst(prefix.count))
                }
                let suffix = " on \(name)"
                if phrase.hasSuffix(suffix) { return String(text.dropFirst(verb.count).dropLast(suffix.count)) }
            }
        }
        return nil
    }
}
