import AVFoundation
import Combine
import os.log
@preconcurrency import Speech

/// Owns the short-lived microphone stream used for speech input.
///
/// Capture stays in memory and starting never prompts for permission.
@MainActor
final class SpeechService: ObservableObject {
    @Published private(set) var status: String = "Speech input is idle."
    @Published private(set) var isListening = false
    @Published private(set) var isStarting = false
    /// Set when a session ends with a failure; cleared on the next start or stop.
    @Published private(set) var errorMessage: String?

    var onTranscript: ((String) -> Void)?

    @Published private(set) var permissionsGranted = false

    private let capture: AudioCapturing
    private let recognition: LauncherRecognizing
    private let authorized: () -> Bool
    private let speakers: SpeakerGuard?
    private var starting: Task<Void, Never>?
    private var recognitionTask: Task<Void, Never>?
    private let logger = Logger(subsystem: AppIdentity.bundleID, category: "SpeechService")

    init(capture: AudioCapturing = AudioCapture(), recognition: LauncherRecognizing = LauncherRecognition(),
         muteSpeakers: Bool = true, authorized: @escaping () -> Bool = {
             SFSpeechRecognizer.authorizationStatus() == .authorized &&
                 AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
         }) {
        self.capture = capture
        self.recognition = recognition
        self.authorized = authorized
        speakers = muteSpeakers ? SpeakerGuard() : nil
    }

    func refreshPermissions() {
        let granted = authorized()
        if granted != permissionsGranted { permissionsGranted = granted }
    }

    /// Explicitly request the two permissions needed for speech input.
    /// `start()` deliberately does not call this method.
    func requestPermissions() async {
        let microphoneGranted = await withCheckedContinuation { continuation in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                continuation.resume(returning: granted)
            }
        }

        let speechAuthorization = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { authorization in
                continuation.resume(returning: authorization)
            }
        }

        refreshPermissions()
        guard microphoneGranted else {
            status = "Microphone access denied. Allow it in System Settings."
            return
        }

        guard speechAuthorization == .authorized else {
            status = "Speech Recognition denied. Allow it in System Settings."
            return
        }

        status = "Speech input is ready."
    }

    /// Starts a new on-device recognition session when permissions are ready.
    func start() {
        guard !isListening, !isStarting else { return }

        refreshPermissions()
        guard permissionsGranted else {
            status = "Voice needs microphone and speech access."
            return
        }

        isStarting = true
        errorMessage = nil
        status = "Starting speech input…"
        let requested = DispatchTime.now().uptimeNanoseconds
        starting = Task(priority: .userInitiated) { [weak self, capture] in
            guard !Task.isCancelled, self != nil else { return }
            self?.speakers?.engage()
            capture.onInterruption = { [weak self] in
                self?.finish(status: AudioCapture.Failure.routeChanged.localizedDescription, failed: true)
            }
            do {
                let input = try await capture.start(meter: nil)
                guard !Task.isCancelled, let self else { return }
                self.isStarting = false
                self.isListening = true
                self.status = "Listening."
                let elapsed = DispatchTime.now().uptimeNanoseconds &- requested
                self.logger.debug("Speech input ready after \(elapsed / 1_000_000, privacy: .public) ms")
                self.starting = nil
                self.recognize(input.audio)
            } catch {
                guard !Task.isCancelled else { return }
                self?.finish(status: error.localizedDescription, failed: true)
            }
        }
    }

    private func recognize(_ audio: AsyncThrowingStream<AVAudioPCMBuffer, Error>) {
        // Capture can buffer the next utterance immediately. The recognizer only accepts
        // one task at a time, so wait for the previous request to tear down.
        recognitionTask = Task(priority: .userInitiated) { [weak self, recognition, previous = recognitionTask] in
            await previous?.value
            guard !Task.isCancelled else { return }
            do {
                try await recognition.recognize(audio) { [weak self] text in
                    guard !Task.isCancelled, self?.isListening == true else { return }
                    self?.onTranscript?(text)
                }
                guard !Task.isCancelled else { return }
                self?.finish(status: "Speech input finished.")
            } catch {
                guard !Task.isCancelled else { return }
                self?.finish(status: error.localizedDescription, failed: true)
            }
        }
    }

    func stop() {
        // Typing calls this for every edit. Leave an idle session and its observers alone.
        guard isStarting || isListening || errorMessage != nil else { return }
        finish(status: "Speech input stopped.")
    }

    private func finish(status: String, failed: Bool = false) {
        starting?.cancel()
        starting = nil
        recognitionTask?.cancel()
        capture.stop()
        speakers?.release()
        isStarting = false
        isListening = false
        self.status = status
        errorMessage = failed ? status : nil
    }
}
