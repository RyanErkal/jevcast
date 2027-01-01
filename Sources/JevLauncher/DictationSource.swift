import AppKit
import LauncherCore

/// "dictation history": past dictations, newest first. Paste one again or copy it.
@MainActor
final class DictationSource: ThingSource {
    let section = "Dictation History"
    private let store: TranscriptStore
    private let clipboard: ClipboardHistory
    private let pasteTarget: () -> pid_t?
    init(store: TranscriptStore = TranscriptStore(folder: DictationController.folder), clipboard: ClipboardHistory,
         pasteTarget: @escaping () -> pid_t?) {
        self.store = store; self.clipboard = clipboard; self.pasteTarget = pasteTarget
    }

    func load(_ filter: String) async throws -> [LauncherResult] {
        let store = self.store, clipboard = self.clipboard
        let target = pasteTarget()
        let (empty, matches) = await Task.detached(priority: .userInitiated) {
            let all = store.all()
            let terms = filter.split(whereSeparator: \.isWhitespace).map(String.init)
            let matches = all.lazy.filter { entry in
                terms.allSatisfy { entry.text.localizedCaseInsensitiveContains($0) || entry.target?.localizedCaseInsensitiveContains($0) == true }
            }
            return (all.isEmpty, Array(matches.prefix(100)))
        }.value
        try Task.checkCancellation()
        guard !matches.isEmpty else {
            throw SourceProblem(text: empty ? "No dictations yet. Turn on dictation in Settings › Voice." : "No dictation matches.")
        }
        return matches.prefix(100).enumerated().map { index, entry in
            let text = entry.text
            let paste = Verb(title: "Paste Again", after: .close) {
                guard let change = clipboard.copy(text) else { throw LauncherError("Could not copy to the clipboard.") }
                clipboard.pasteSoon(change, to: target)
                return nil
            }
            let copy = Verb(title: "Copy", after: .stay) {
                guard clipboard.copy(text) != nil else { throw LauncherError("Could not copy to the clipboard.") }
                return "Copied."
            }
            let edit = Verb(title: "Edit Transcript", after: .stay) {
                guard let value = Self.edited(text), value != text else { return nil }
                try await store.edit(entry, text: value)
                return "Transcript updated."
            }
            return LauncherResult(id: "dictation:\(entry.date.timeIntervalSince1970):\(text.hashValue):\(index)", title: text,
                                  detail: entry.date.formatted(.relative(presentation: .named)),
                                  symbol: "waveform", action: .thing(Thing(verbs: [paste, copy, edit])), score: 3000 - Double(index))
        }
    }

    private static func edited(_ original: String) -> String? {
        let alert = NSAlert()
        alert.messageText = "Edit Transcript"
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 400, height: 180)
        guard let view = scroll.documentView as? NSTextView else { return nil }
        view.isRichText = false
        view.font = .systemFont(ofSize: 14)
        view.string = original
        view.allowsUndo = true
        alert.accessoryView = scroll
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = view
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let text = view.string.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}
