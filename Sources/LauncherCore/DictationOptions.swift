import Foundation

public struct DictationOptions: Codable, Equatable, Sendable {
    public enum Key: String, Codable, CaseIterable, Sendable {
        case command = "Right Command", option = "Right Option"
    }
    public enum Mode: String, Codable, CaseIterable, Sendable {
        case hold = "Hold to talk", toggle = "Tap to start and stop"
    }
    public var key: Key = .command
    public var mode: Mode = .hold
    public var language = ""
    public var dictionary = ""
    public var showPreview = true
    public var spokenFormatting = false
    public init() {}

    public var locale: Locale { language.isEmpty ? .current : Locale(identifier: language) }

    /// One spelling per line, optionally preceded by what the recognizer hears and "=".
    private var entries: [(heard: String, written: String)] {
        dictionary.split(whereSeparator: \.isNewline).prefix(100).compactMap { line in
            let pair = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard let heard = pair.first, let written = pair.last,
                  !heard.isEmpty, !written.isEmpty, max(heard.count, written.count) <= 100 else { return nil }
            return (heard, written)
        }
    }

    public var vocabulary: [String] { entries.map(\.written) }

    /// One pass, longest entry first. A replacement never triggers another entry or command.
    public func format(_ text: String, singleLine: Bool) -> String {
        var replacements = [String: String]()
        if spokenFormatting && locale.language.languageCode == .english {
            replacements = ["new paragraph": singleLine ? " " : "\n\n", "new line": singleLine ? " " : "\n",
                            "bullet point": singleLine ? "• " : "\n• ", "comma": ",", "full stop": ".",
                            "question mark": "?", "exclamation mark": "!", "open bracket": "(", "close bracket": ")"]
        }
        for entry in entries { replacements[entry.heard.lowercased()] = entry.written }
        guard !replacements.isEmpty else { return text }
        let keys = replacements.keys.sorted { $0.count > $1.count }.map(NSRegularExpression.escapedPattern(for:))
        let pattern = #"(?i)(?<![\p{L}\p{N}_])(?:"# + keys.joined(separator: "|") + #")(?![\p{L}\p{N}_])"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let source = text as NSString
        var output = "", cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let original = source.substring(with: match.range)
            output += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            output += replacements[original.lowercased()] ?? original
            cursor = NSMaxRange(match.range)
        }
        output += source.substring(from: cursor)
        guard spokenFormatting else { return output }
        return output.replacingOccurrences(of: #" *\n *"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
            .replacingOccurrences(of: #" +([,.?!\)])"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"(\() +"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #" {2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
