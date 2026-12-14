import AVFoundation
import Speech

/// Only successful model checks and format negotiation survive a recording. Each
/// utterance has its own analyzer, vocabulary, results and stateful PCM converter.
actor SpeechModelCache {
    private var model: (requested: Locale, installed: Locale)?
    private var format: (locale: Locale, input: AVAudioFormat, target: AVAudioFormat)?

    func installed(for requested: Locale, resolve: () async throws -> Locale) async throws -> Locale {
        if let model, model.requested == requested { return model.installed }
        let installed = try await resolve()
        try Task.checkCancellation()
        model = (requested, installed)
        return installed
    }

    func target(for input: AVAudioFormat, locale: Locale,
                resolve: () async -> AVAudioFormat?) async -> AVAudioFormat {
        if let format, format.locale == locale, format.input == input { return format.target }
        guard let target = await resolve() else { return input }
        format = (locale, input, target)
        return target
    }

    func invalidate() {
        model = nil
        format = nil
    }
}
