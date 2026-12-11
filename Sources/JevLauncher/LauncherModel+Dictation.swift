import Foundation
import LauncherCore

/// Dictation clean-up. Local clean-up always runs; AI clean-up runs only when the user allows
/// "Dictation transcripts", and `sendAIWriting` checks that switch again for each request.
extension LauncherModel {
    static let dictationAIWritingTimeout: TimeInterval = 0.65

    struct CleanedDictation: Equatable {
        let text: String
        let usedAIWriting: Bool
    }

    func cleanDictation(_ transcript: String, options: DictationOptions = .init(), singleLine: Bool = false) async -> CleanedDictation {
        let local = DictationText.clean(transcript, fillers: options.locale.language.languageCode == .english)
        // Apply custom spellings locally after optional cleanup. Never append the dictionary to a request.
        let fallback = CleanedDictation(text: options.format(local, singleLine: singleLine), usedAIWriting: false)
        guard !local.isEmpty, local.count <= AIWritingRequest.maxDictation,
              preferences.aiWritingEnabled, preferences.aiWritingSendsDictation else { return fallback }
        let request = AIWritingRequest.cleanDictation(local)
        let work = Task { @MainActor in try await self.sendAIWriting(request).text }
        let reply = try? await DictationDeadline.value(of: work, within: Self.dictationAIWritingTimeout, message: "Cleanup timed out.")
        // The writing model may only tidy what was said. A reply that adds or answers is dropped.
        guard let reply, DictationText.isFaithful(reply, to: local) else { return fallback }
        return .init(text: options.format(reply, singleLine: singleLine), usedAIWriting: true)
    }
}
