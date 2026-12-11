import SwiftUI

/// Settings › Voice: dictation where supported, then voice input in the launcher.
struct VoicePane: View {
    @ObservedObject var preferences: Preferences
    let speech: SpeechService
    let dictation: DictationController
    let openAIWritingSettings: () -> Void
    let resized: () -> Void

    var body: some View {
        Form {
            if DictationEngines.isSupported {
                DictationSettings(preferences: preferences, dictation: dictation, openAIWritingSettings: openAIWritingSettings)
            }
            VoiceSettings(preferences: preferences, speech: speech)
            MissingPermissions(permissions, changed: resized)
        }
        .formStyle(.grouped)
    }

    private var permissions: [MissingPermissions.Item] {
        var items: [MissingPermissions.Item] = [
            .init(.microphone, request: VoicePermissions.request(.microphone, speech: speech)),
            .init(.speech, request: VoicePermissions.request(.speech, speech: speech))
        ]
        if DictationEngines.isSupported {
            items.append(.init(.accessibility, note: "Dictation needs Accessibility to detect the shortcut and paste in other apps."))
        }
        return items
    }
}
