import AudioInput
import AVFoundation
import Foundation

/// Microphone capture surface used by `DictationController`, so tests can inject a fake.
protocol AudioCapturing: AnyObject {
    @MainActor func start(meter: DictationMeter) async throws -> (audio: AsyncThrowingStream<AVAudioPCMBuffer, Error>, format: AVAudioFormat)
    func stop()
}

/// Microphone audio for one dictation. Buffers stay in memory and are never written to disk.
/// Engine setup and teardown run on a dedicated serial queue so `@MainActor` never stalls.
final class AudioCapture: AudioCapturing, @unchecked Sendable {
    enum Failure: LocalizedError {
        case routeChanged
        var errorDescription: String? { "The microphone changed. Try again." }
    }
    /// Bound memory if recognition stalls. The device may deliver larger buffers than requested.
    static let maxBufferedBuffers = 1024

    private let queue = DispatchQueue(label: AppIdentity.bundleID + ".dictation.capture", qos: .userInitiated)
    private let lock = NSLock()
    private var requestedToken: UInt64 = 0

    // Accessed only on `queue`.
    private var engine: AVAudioEngine?
    private var continuation: AsyncThrowingStream<AVAudioPCMBuffer, Error>.Continuation?
    private var configurationObserver: NSObjectProtocol?
    private var activeToken: UInt64?

    /// Starts the microphone on the capture queue. The stream ends when `stop()` runs,
    /// or throws if the audio input configuration changes mid-recording.
    @MainActor func start(meter: DictationMeter) async throws -> (audio: AsyncThrowingStream<AVAudioPCMBuffer, Error>, format: AVAudioFormat) {
        let token = nextToken()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { result in
                queue.async { [weak self] in
                    guard let self else { result.resume(throwing: CancellationError()); return }
                    self.startOnQueue(token: token, meter: meter, result: result)
                }
            }
        } onCancel: { [weak self] in
            self?.stopIfMatching(token)
        }
    }

    func stop() {
        let stop = nextToken()
        queue.async { [weak self] in
            guard let self, let active = self.activeToken, active < stop else { return }
            self.stopOnQueue(error: nil)
        }
    }

    private func stopIfMatching(_ token: UInt64) {
        let shouldStop = lock.withLock { () -> Bool in
            guard requestedToken == token else { return false }
            requestedToken &+= 1
            return true
        }
        guard shouldStop else { return }
        queue.async { [weak self] in
            guard let self, self.activeToken == token else { return }
            self.stopOnQueue(error: nil)
        }
    }

    private func nextToken() -> UInt64 {
        lock.withLock {
            requestedToken &+= 1
            return requestedToken
        }
    }

    private func isRequested(_ token: UInt64) -> Bool {
        lock.withLock { requestedToken == token }
    }

    private func startOnQueue(token: UInt64, meter: DictationMeter,
                              result: CheckedContinuation<(audio: AsyncThrowingStream<AVAudioPCMBuffer, Error>, format: AVAudioFormat), Error>) {
        guard isRequested(token) else { result.resume(throwing: CancellationError()); return }
        stopOnQueue(error: nil)
        let engine = AVAudioEngine()
        let (stream, continuation) = AsyncThrowingStream.makeStream(
            of: AVAudioPCMBuffer.self,
            bufferingPolicy: .bufferingNewest(Self.maxBufferedBuffers)
        )
        guard let format = JevPrepareInput(engine, 1024, { [weak self] buffer, _ in
            guard let self, self.isRequested(token) else { return }
            meter.record(buffer)
            if case .dropped = continuation.yield(buffer) {
                continuation.finish(throwing: LauncherError("The microphone buffer filled. Try a shorter recording."))
            }
        }) else {
            continuation.finish()
            result.resume(throwing: LauncherError("Could not prepare the microphone. Check the audio input."))
            return
        }
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            self?.queue.async { [weak self] in
                guard let self, self.activeToken == token else { return }
                self.stopOnQueue(error: Failure.routeChanged)
            }
        }
        guard isRequested(token) else {
            NotificationCenter.default.removeObserver(observer)
            JevStopInput(engine)
            continuation.finish()
            result.resume(throwing: CancellationError())
            return
        }
        guard JevStartInput(engine) else {
            NotificationCenter.default.removeObserver(observer)
            JevStopInput(engine)
            continuation.finish()
            result.resume(throwing: LauncherError("The microphone could not start."))
            return
        }
        guard isRequested(token) else {
            NotificationCenter.default.removeObserver(observer)
            JevStopInput(engine)
            continuation.finish()
            result.resume(throwing: CancellationError())
            return
        }
        self.engine = engine
        self.continuation = continuation
        self.configurationObserver = observer
        self.activeToken = token
        result.resume(returning: (stream, format))
    }

    private func stopOnQueue(error: Error?) {
        if let observer = configurationObserver {
            NotificationCenter.default.removeObserver(observer)
            configurationObserver = nil
        }
        if let engine { JevStopInput(engine) }
        engine = nil
        activeToken = nil
        if let error {
            continuation?.finish(throwing: error)
        } else {
            continuation?.finish()
        }
        continuation = nil
    }
}
