import AVFoundation
@preconcurrency import Speech

protocol LauncherRecognizing {
    func recognize(_ audio: AsyncThrowingStream<AVAudioPCMBuffer, Error>,
                   transcript: @escaping @MainActor (String) -> Void) async throws
}

/// The capture stream is already buffering when the recognizer connects. Each session
/// owns its own request and results so cancellation cannot reach a newer session.
struct LauncherRecognition: LauncherRecognizing {
    private let recognizer = SFSpeechRecognizer(locale: .current)

    func recognize(_ audio: AsyncThrowingStream<AVAudioPCMBuffer, Error>,
                   transcript: @escaping @MainActor (String) -> Void) async throws {
        try Task.checkCancellation()
        guard let recognizer, recognizer.supportsOnDeviceRecognition else {
            throw LauncherError("On-device speech recognition is unavailable for the current language.")
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        let (results, output) = AsyncThrowingStream.makeStream(of: String.self, bufferingPolicy: .bufferingNewest(1))
        let recognition = recognizer.recognitionTask(with: request) { result, error in
            if let text = result?.bestTranscription.formattedString, !text.isEmpty { output.yield(text) }
            if let error { output.finish(throwing: error) }
            else if result?.isFinal == true { output.finish() }
        }
        let feed = Task {
            defer { request.endAudio() }
            do {
                for try await buffer in audio {
                    try Task.checkCancellation()
                    request.append(buffer)
                }
            } catch { output.finish(throwing: error) }
        }
        defer {
            feed.cancel()
            recognition.cancel()
            output.finish()
        }
        var last = ""
        for try await text in results where text != last {
            try Task.checkCancellation()
            last = text
            await transcript(text)
        }
    }
}
