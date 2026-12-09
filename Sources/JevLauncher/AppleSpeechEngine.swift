import AVFoundation
import Speech

/// On-device transcription with SpeechAnalyzer and SpeechTranscriber (macOS 26).
@available(macOS 26, *)
final class AppleSpeechEngine: DictationEngine {
    let name = "apple-speech"

    private func transcriber() async throws -> SpeechTranscriber {
        guard SpeechTranscriber.isAvailable else { throw LauncherError("On-device transcription is not available on this Mac.") }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) else {
            throw LauncherError("Dictation does not support the language of this Mac yet.")
        }
        return SpeechTranscriber(locale: locale, preset: .transcription)
    }

    func prepare(status: @escaping @MainActor (String) -> Void) async throws {
        try await ensureAssets(for: transcriber(), status: status)
    }

    private func ensureAssets(for transcriber: SpeechTranscriber, status: @escaping @MainActor (String) -> Void) async throws {
        switch await AssetInventory.status(forModules: [transcriber]) {
        case .installed: return
        case .unsupported: throw LauncherError("Dictation does not support the language of this Mac yet.")
        case .supported, .downloading:
            await status("Downloading the speech model…")
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
        @unknown default: return
        }
    }

    func transcribe(_ audio: AsyncThrowingStream<AVAudioPCMBuffer, Error>, format: AVAudioFormat,
                    status: @escaping @MainActor (String) -> Void) async throws -> String {
        try Task.checkCancellation()
        let transcriber = try await transcriber()
        try Task.checkCancellation()
        try await ensureAssets(for: transcriber, status: status)
        try Task.checkCancellation()
        let options = SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .lingering)
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: options)
        let target = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber], considering: format) ?? format
        let converter = try PCMConverter(from: format, to: target)
        try Task.checkCancellation()
        let (inputs, feed) = AsyncStream.makeStream(of: AnalyzerInput.self)
        let collector = Task { () throws -> String in
            var parts: [String] = []
            for try await result in transcriber.results {
                guard result.isFinal else { continue }
                parts.append(String(result.text.characters))
            }
            return parts.joined(separator: " ")
        }
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                try await analyzer.start(inputSequence: inputs)
                for try await buffer in audio {
                    try Task.checkCancellation()
                    if let converted = converter.convert(buffer) { feed.yield(AnalyzerInput(buffer: converted)) }
                }
                feed.finish()
                // A cancelled dictation is not transcribed.
                try Task.checkCancellation()
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                return try await collector.value
            } catch {
                // Stop the analyzer too, so the results task ends instead of waiting forever.
                feed.finish()
                await analyzer.cancelAndFinishNow()
                collector.cancel()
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
    private let stages: [(converter: AVAudioConverter, target: AVAudioFormat)]

    init(from source: AVAudioFormat, to target: AVAudioFormat) throws {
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

    func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        var current = buffer
        for stage in stages {
            guard let next = Self.run(stage.converter, input: current, target: stage.target) else { return nil }
            current = next
        }
        return current
    }

    private static func run(_ converter: AVAudioConverter, input: AVAudioPCMBuffer, target: AVAudioFormat) -> AVAudioPCMBuffer? {
        let ratio = target.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount((Double(input.frameLength) * ratio).rounded(.up)) + 16
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
        var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true
            status.pointee = .haveData
            return input
        }
        return error == nil && output.frameLength > 0 ? output : nil
    }
}
