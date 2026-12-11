import SwiftUI

@MainActor
final class SettingsNavigation: ObservableObject {
    @Published var selection = SettingsWindow.Tab.general
    @Published var query = ""
    func select(_ tab: SettingsWindow.Tab, fromSearch: Bool = false) {
        if fromSearch && !query.isEmpty {
            let term = query.lowercased()
            func matches(_ words: String...) -> Bool { words.contains(where: term.contains) }
            switch tab {
            case .general:
                let part: GeneralSettings.Part = matches("clip") ? .clipboard :
                    matches("permi", "access", "disk", "contacts") ? .permissions : .general
                SettingsParts.store.set(part.rawValue, forKey: "settingsGeneralPart")
            case .ai:
                let part: AISettings.Part = matches("usage") ? .usage : matches("jev") ? .jev : .writing
                SettingsParts.store.set(part.rawValue, forKey: "settingsAIPart")
            case .library:
                let part: CommandSettings.Part = matches("snippet") ? .snippets : matches("workflow") ? .workflows : .commands
                SettingsParts.store.set(part.rawValue, forKey: "settingsLibraryPart")
            case .automations:
                let part: AutomationSettingsPane.Part = matches("agent", "codex", "claude") ? .agents :
                    matches("alert", "quiet", "notch") ? .alerts : .runner
                SettingsParts.store.set(part.rawValue, forKey: "settingsAutomationsPart")
            default: break
            }
        }
        query = ""
        selection = tab
    }
}

extension SettingsWindow.Tab {
    var tint: Color {
        switch self {
        case .general, .keys: return .gray
        case .search, .mail: return .blue
        case .voice: return .pink
        case .calendar: return .red
        case .ai: return .purple
        case .windows: return .indigo
        case .automations: return .orange
        case .library: return .teal
        }
    }

    private var summary: String {
        switch self {
        case .general: return "Startup, clipboard history, permissions and updates"
        case .keys: return "Keyboard shortcuts and the Hyper key"
        case .voice: return "Dictation, personal dictionary and voice input"
        case .calendar: return "Meeting reminders and calendar connections"
        case .mail: return "Accounts, reading preferences and message display"
        case .search: return "Apps, files and search results"
        case .library: return "Commands, links and snippets"
        case .windows: return "Window placement and snapping"
        case .ai: return "Jev matching, AI writing and usage"
        case .automations: return "Scheduled tasks, approvals and run history"
        }
    }

    /// A pane name wins over matches inside a longer word (for example, AI in Mail).
    static func results(for query: String, ordered tabs: [Self]) -> [Self] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return tabs }
        if let exact = tabs.first(where: { $0.title.localizedCaseInsensitiveCompare(term) == .orderedSame }) {
            return [exact]
        }
        return tabs.filter { $0.matches(term) }
    }

    private func matches(_ text: String) -> Bool {
        let extra: String = switch self {
        case .general: "hotkey open login diagnostics crash access network tailnet full disk contacts"
        case .keys: "caps lock remap"
        case .voice: "microphone speech transcripts language hold tap recording punctuation"
        case .calendar: "google events alert time grid compact standard spacious"
        case .mail: "email inbox gmail imap smtp fonts size images compact preview plain text layout"
        case .search: "index folders"
        case .library: "quicklinks workflows"
        case .windows: "resize display"
        case .ai: "openrouter model provider api"
        case .automations: "runner scripts agents codex claude alerts quiet hours notch"
        }
        let haystack = title + " " + summary + " " + extra
        return text.split(whereSeparator: \.isWhitespace).allSatisfy { haystack.localizedStandardContains(String($0)) }
    }
}

struct SettingsLayout: View {
    typealias Tab = SettingsWindow.Tab
    @ObservedObject var navigation: SettingsNavigation
    let pane: (Tab, SettingsParts) -> AnyView
    private var parts = SettingsParts()
    @FocusState private var searching: Bool
    @State private var revealingSearch = false
    @State private var hovered: Tab?
    private let groups: [(String, [Tab])] = [
        ("Jevcast", [.general, .keys, .voice]),
        ("Apps", [.mail, .calendar]),
        ("Tools", [.search, .library, .windows, .ai, .automations])
    ]

    init(navigation: SettingsNavigation, pane: @escaping (Tab, SettingsParts) -> AnyView) {
        self.navigation = navigation
        self.pane = pane
    }

    var body: some View {
        let tab = navigation.selection
        let results = Tab.results(for: navigation.query, ordered: groups.flatMap(\.1))
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Button { revealingSearch = true; searching = true } label: {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain).keyboardShortcut("f").accessibilityLabel("Find settings")
                    if revealingSearch {
                        TextField("Find settings", text: $navigation.query)
                            .onAppear { searching = true }
                            .textFieldStyle(.plain).focused($searching)
                            .onSubmit {
                                if !navigation.query.isEmpty, let match = results.first { show(match) }
                            }
                            .onExitCommand { navigation.query = ""; searching = false; revealingSearch = false }
                    } else {
                        Button { revealingSearch = true } label: {
                            HStack { Text("Find settings"); Spacer(); ShortcutCap("⌘F") }
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                    if !navigation.query.isEmpty {
                        Button { navigation.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, 9).frame(height: 32)
                .contentShape(Rectangle())
                .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(searching ? Color.accentColor : .clear))
                .padding(.horizontal, 14).padding(.top, 16)
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(groups, id: \.0) { group in
                            let visible = group.1.filter { results.contains($0) }
                            if !visible.isEmpty {
                                Text(group.0).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                                    .padding(.leading, 10).padding(.top, 12).padding(.bottom, 4)
                                ForEach(visible, id: \.self) { item in
                                    link(item, opensOnReturn: !navigation.query.isEmpty && results.first == item)
                                }
                            }
                        }
                        if results.isEmpty {
                            Text("No matching settings").foregroundStyle(.secondary).padding(10)
                        }
                    }.padding(.horizontal, 10).padding(.bottom, 12)
                }
            }
            .frame(width: 202).background(.thinMaterial)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 16) {
                    Text(tab.title).font(.system(size: 21, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    parts.picker(for: tab)
                }
                .padding(.horizontal, 20).frame(height: 58)
                Divider()
                pane(tab, parts).id(tab).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: searching) { _, active in
            if !active && navigation.query.isEmpty { revealingSearch = false }
        }
        .onChange(of: navigation.selection) { _, _ in searching = false; revealingSearch = false }
    }

    private func show(_ tab: Tab) {
        searching = false
        revealingSearch = false
        navigation.select(tab, fromSearch: true)
    }

    private func link(_ item: Tab, opensOnReturn: Bool) -> some View {
        let selected = item == navigation.selection
        return Button { show(item) } label: {
            HStack(spacing: 10) {
                Image(systemName: item.symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(.white)
                    .frame(width: 23, height: 23).background(item.tint.gradient, in: RoundedRectangle(cornerRadius: 6))
                Text(item.title).font(.system(size: 13, weight: selected ? .semibold : .regular))
                Spacer()
                if opensOnReturn { Image(systemName: "return").font(.caption).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 9).frame(height: 35)
            .background(selected ? Color.accentColor.opacity(0.17) : Color.primary.opacity(hovered == item ? 0.06 : 0),
                        in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .onHover { over in if over { hovered = item } else if hovered == item { hovered = nil } }
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
