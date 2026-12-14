import AVFoundation

protocol DictationEngine: AnyObject {
    var name: String { get }
    /// Downloads and warms the language model when dictation is enabled.
    func prepare(status: @escaping @MainActor (String) -> Void) async throws
    /// May run while the microphone is starting. Never receives shortcut audio.
    func prepareSession(status: @escaping @MainActor (String) -> Void) async throws -> DictationTranscribing
}

protocol DictationTranscribing: AnyObject {
    func transcribe(_ audio: AsyncThrowingStream<AVAudioPCMBuffer, Error>, format: AVAudioFormat) async throws -> String
}

enum DictationEngines {
    /// Dictation needs SpeechAnalyzer, so the feature is hidden before macOS 26.
    static var isSupported: Bool {
        if #available(macOS 26, *) { return true }
        return false
    }

    static func make() -> DictationEngine? {
        if #available(macOS 26, *) { return AppleSpeechEngine() }
        return nil
    }
}
