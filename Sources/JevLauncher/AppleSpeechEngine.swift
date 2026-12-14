import AVFoundation
import LauncherCore
import Speech

/// On-device transcription with SpeechAnalyzer and SpeechTranscriber (macOS 26).
@available(macOS 26, *)
final class AppleSpeechEngine: DictationEngine {
    let name = "apple-speech"
    let settings: DictationOptions
    let cache: SpeechModelCache
    private let partial: @MainActor (String) -> Void

    init(settings: DictationOptions = .init(), cache: SpeechModelCache = SpeechModelCache(),
         partial: @escaping @MainActor (String) -> Void = { _ in }) {
        self.settings = settings
        self.cache = cache
        self.partial = partial
    }

    private func transcriber(status: @escaping @MainActor (String) -> Void) async throws -> SpeechTranscriber {
        let requested = settings.locale
        let locale = try await cache.installed(for: requested) {
            guard SpeechTranscriber.isAvailable else { throw LauncherError("On-device transcription is not available on this Mac.") }
            guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else {
                throw LauncherError("Choose a supported language in Settings › Voice.")
            }
            let module = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
            try await self.ensureAssets(for: module, status: status)
            return locale
        }
        return SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
    }

    func prepare(status: @escaping @MainActor (String) -> Void) async throws {
        await cache.invalidate()
        let module = try await transcriber(status: status)
        try Task.checkCancellation()
        let analyzer = SpeechAnalyzer(modules: [module], options: .init(priority: .utility, modelRetention: .lingering))
        do {
            try await analyzer.prepareToAnalyze(in: nil)
        } catch {
            await cache.invalidate()
            throw error
        }
        await analyzer.cancelAndFinishNow()
    }

    private func ensureAssets(for transcriber: SpeechTranscriber, status: @escaping @MainActor (String) -> Void) async throws {
        switch await AssetInventory.status(forModules: [transcriber]) {
        case .installed: return
        case .unsupported: throw LauncherError("Choose a supported language in Settings › Voice.")
        case .supported, .downloading:
            await status("Downloading the speech model…")
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
        @unknown default: return
        }
    }

    func prepareSession(status: @escaping @MainActor (String) -> Void) async throws -> DictationTranscribing {
        try Task.checkCancellation()
        let module = try await transcriber(status: status)
        try Task.checkCancellation()
        let options = SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .lingering)
        let analyzer = SpeechAnalyzer(modules: [module], options: options)
        let vocabulary = settings.vocabulary
        if !vocabulary.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = vocabulary
            try? await analyzer.setContext(context)
        }
        do {
            try await analyzer.prepareToAnalyze(in: nil)
            try Task.checkCancellation()
        } catch {
            if !Task.isCancelled { await cache.invalidate() }
            Task { await analyzer.cancelAndFinishNow() }
            throw error
        }
        return AppleSpeechSession(transcriber: module, analyzer: analyzer, locale: settings.locale, cache: cache, partial: partial)
    }
}

@available(macOS 26, *)
private final class AppleSpeechSession: DictationTranscribing {
    let transcriber: SpeechTranscriber
    let analyzer: SpeechAnalyzer
    let locale: Locale
    let cache: SpeechModelCache
    let partial: @MainActor (String) -> Void

    init(transcriber: SpeechTranscriber, analyzer: SpeechAnalyzer, locale: Locale, cache: SpeechModelCache,
         partial: @escaping @MainActor (String) -> Void) {
        self.transcriber = transcriber
        self.analyzer = analyzer
        self.locale = locale
        self.cache = cache
        self.partial = partial
    }

    func transcribe(_ audio: AsyncThrowingStream<AVAudioPCMBuffer, Error>, format: AVAudioFormat) async throws -> String {
        try Task.checkCancellation()
        let target = await cache.target(for: format, locale: locale) {
            await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [self.transcriber], considering: format)
        }
        let converter = try PCMConverter(from: format, to: target)
        try Task.checkCancellation()
        let (inputs, feed) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .bufferingOldest(512))
        let analyzer = self.analyzer
        let collector = Task { [partial, transcriber] () throws -> String in
            var final = ""
            for try await result in transcriber.results {
                try Task.checkCancellation()
                let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                if result.isFinal {
                    if !text.isEmpty {
                        if !final.isEmpty { final.append(" ") }
                        final.append(text)
                    }
                    await partial(final)
                } else if !text.isEmpty {
                    await partial(final.isEmpty ? text : final + " " + text)
                }
            }
            return final
        }
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                try await analyzer.start(inputSequence: inputs)
                for try await buffer in audio {
                    try Task.checkCancellation()
                    if let converted = try converter.convert(buffer),
                       case .dropped = feed.yield(AnalyzerInput(buffer: converted)) {
                        throw LauncherError("Speech recognition fell behind. Try a shorter recording.")
                    }
                }
                feed.finish()
                // A cancelled dictation is not transcribed.
                try Task.checkCancellation()
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                return try await collector.value
            } catch {
                // Stop the analyzer too, so the results task ends instead of waiting forever.
                feed.finish()
                collector.cancel()
                // Cancellation already schedules teardown. Never wait on an unresponsive
                // analyzer before reporting a route or conversion failure to the controller.
                if !Task.isCancelled {
                    await cache.invalidate()
                    Task { await analyzer.cancelAndFinishNow() }
                }
                throw error
            }
        } onCancel: {
            feed.finish()
            collector.cancel()
            Task { await analyzer.cancelAndFinishNow() }
        }
    }
}

/// Converts microphone buffers to the analyzer's format, in memory.
struct PCMConverter {
    private let source: AVAudioFormat
    private let stages: [(converter: AVAudioConverter, target: AVAudioFormat)]

    init(from source: AVAudioFormat, to target: AVAudioFormat) throws {
        guard source.sampleRate.isFinite, source.sampleRate > 0, source.channelCount > 0,
              target.sampleRate.isFinite, target.sampleRate > 0, target.channelCount > 0 else {
            throw LauncherError("The microphone format is invalid.")
        }
        self.source = source
        if source == target {
            stages = []
            return
        }
        if let direct = AVAudioConverter(from: source, to: target) {
            stages = [(direct, target)]
            return
        }
        // Multi-channel devices (>2 ch or non-standard layouts) may need an intermediate mono float format.
        if let mono = AVAudioFormat(standardFormatWithSampleRate: source.sampleRate, channels: 1),
           let first = AVAudioConverter(from: source, to: mono),
           let second = AVAudioConverter(from: mono, to: target) {
            stages = [(first, mono), (second, target)]
            return
        }
        throw LauncherError("This microphone’s audio format is not supported for dictation.")
    }

    func convert(_ buffer: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer? {
        guard buffer.format == source else { throw AudioCapture.Failure.routeChanged }
        guard buffer.frameLength > 0 else { return nil }
        var current = buffer
        for stage in stages {
            guard let next = try Self.run(stage.converter, input: current, target: stage.target) else { return nil }
            current = next
        }
        return current
    }

    private static func run(_ converter: AVAudioConverter, input: AVAudioPCMBuffer, target: AVAudioFormat) throws -> AVAudioPCMBuffer? {
        let ratio = target.sampleRate / input.format.sampleRate
        let frames = (Double(input.frameLength) * ratio).rounded(.up) + 16
        guard frames.isFinite, (1...1_048_576).contains(frames),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(frames)) else {
            throw LauncherError("Could not allocate a microphone conversion buffer.")
        }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true
            status.pointee = .haveData
            return input
        }
        guard status != .error, error == nil else { throw LauncherError("Could not convert microphone audio.") }
        // A resampler can consume a short buffer before producing its first frame.
        return output.frameLength > 0 ? output : nil
    }
}
