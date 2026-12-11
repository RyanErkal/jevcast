import SwiftUI
import Speech
import LauncherCore

struct DictationSettings: View {
    @ObservedObject var preferences: Preferences
    @ObservedObject var dictation: DictationController
    let openAIWritingSettings: () -> Void
    @State private var confirmDelete = false
    @State private var languages: [String] = []
    @State private var showDictionary = false
    @State private var dictionary = ""

    var body: some View {
        Section {
            Toggle("Enable dictation", isOn: $preferences.dictationEnabled)
            if let preparing = dictation.preparing { Text(preparing).font(.caption).foregroundStyle(.secondary) }
            Picker("Shortcut", selection: $dictation.options.key) {
                ForEach(DictationOptions.Key.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Picker("Recording", selection: $dictation.options.mode) {
                ForEach(DictationOptions.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            if dictation.options.mode == .hold {
                Toggle(isOn: $preferences.dictationImmediateStart) {
                    Text("Start listening on key down")
                    Text("The mic starts immediately. Short taps and shortcuts discard the audio without transcribing it.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Picker("Language", selection: $dictation.options.language) {
                Text("Mac language").tag("")
                if !dictation.options.language.isEmpty, !languages.contains(dictation.options.language) {
                    Text(name(dictation.options.language)).tag(dictation.options.language)
                }
                ForEach(languages, id: \.self) { Text(name($0)).tag($0) }
            }.task {
                if #available(macOS 26, *) {
                    let locales = await SpeechTranscriber.supportedLocales
                    languages = Set(locales.map(\.identifier)).sorted { name($0) < name($1) }
                }
            }
            Toggle("Spoken punctuation and paragraphs", isOn: $dictation.options.spokenFormatting)
                .disabled(dictation.options.locale.language.languageCode != .english)
            LabeledContent("Personal dictionary") {
                Text("\(dictation.options.vocabulary.count) entries").foregroundStyle(.secondary)
                Button("Edit…") { dictionary = dictation.options.dictionary; showDictionary = true }
            }
            LabeledContent("AI clean-up") {
                Text(preferences.aiWritingEnabled && preferences.aiWritingSendsDictation ? "On" : "Off").foregroundStyle(.secondary)
                Button("Writing Settings…", action: openAIWritingSettings)
            }
        } header: { Text("Dictation") } footer: {
            InfoCaption(shortcutHint, detail: "For English formatting, say “new paragraph”, “bullet point” or “question mark”. Audio stays on this Mac. AI clean-up sends text only when allowed.")
        }
        .sheet(isPresented: $showDictionary) { dictionarySheet }
        Section {
            Picker("Keep transcripts", selection: $preferences.dictationRetention) {
                ForEach(DictationRetention.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Button("Delete All Transcripts…", role: .destructive) { confirmDelete = true }
                .confirmationDialog("Delete all dictation transcripts?", isPresented: $confirmDelete) {
                    Button("Delete All", role: .destructive) { dictation.deleteHistory() }
                }
        } header: { Text("History") } footer: {
            Text("Type “dictation history” in the launcher to search, edit or paste a transcript.").settingsNote()
        }
    }

    private var shortcutHint: String {
        let key = dictation.options.key.rawValue
        return dictation.options.mode == .hold
            ? "Hold \(key) to dictate. Release it to insert text."
            : "Tap \(key) to dictate. Tap again to finish or press Escape to cancel."
    }

    private func name(_ id: String) -> String { Locale.current.localizedString(forIdentifier: id) ?? id }

    private var dictionarySheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Personal dictionary").font(.headline)
            Text("One spelling per line, such as Jevcast. To correct a phrase, write “Jeff cast = Jevcast”. Up to 100 entries, 100 characters per spelling.")
                .foregroundStyle(.secondary)
            TextEditor(text: $dictionary)
                .font(.body)
                .frame(height: 220)
                .accessibilityLabel("Dictionary entries")
            HStack {
                Spacer()
                Button("Cancel") { showDictionary = false }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    dictation.options.dictionary = dictionary
                    showDictionary = false
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!validDictionary)
            }
        }.padding(20).frame(width: 440)
    }

    private var validDictionary: Bool {
        let entries = dictionary.split(whereSeparator: \.isNewline)
        return entries.count <= 100 && entries.allSatisfy { line in
            line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).allSatisfy {
                (1...100).contains($0.trimmingCharacters(in: .whitespaces).count)
            }
        }
    }
}
