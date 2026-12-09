import AVFoundation
import Foundation

/// Microphone capture surface used by `DictationController`, so tests can inject a fake.
protocol AudioCapturing: AnyObject {
    func start() async throws -> (audio: AsyncThrowingStream<AVAudioPCMBuffer, Error>, format: AVAudioFormat)
    func stop()
}

/// Microphone audio for one dictation. Buffers stay in memory and are never written to disk.
/// Engine setup and teardown run on a dedicated serial queue so `@MainActor` never stalls.
final class AudioCapture: AudioCapturing, @unchecked Sendable {
    /// Caps buffered PCM audio in memory (~85 s at 48 kHz / 4096 frames) if the consumer stalls.
    static let maxBufferedBuffers = 1024

    private let queue = DispatchQueue(label: AppIdentity.bundleID + ".dictation.capture")
    private let lock = NSLock()
    private var requestedToken: UInt64 = 0

    // Accessed only on `queue`.
    private var engine: AVAudioEngine?
    private var continuation: AsyncThrowingStream<AVAudioPCMBuffer, Error>.Continuation?
    private var configurationObserver: NSObjectProtocol?
    private var activeToken: UInt64?

    /// Starts the microphone on the capture queue. The stream ends when `stop()` runs,
    /// or throws if the audio input configuration changes mid-recording.
    func start() async throws -> (audio: AsyncThrowingStream<AVAudioPCMBuffer, Error>, format: AVAudioFormat) {
        let token = nextToken()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { result in
                queue.async { [weak self] in
                    guard let self else { result.resume(throwing: CancellationError()); return }
                    self.startOnQueue(token: token, result: result)
                }
            }
        } onCancel: { [weak self] in
            self?.stopIfMatching(token)
        }
    }

    func stop() {
        _ = nextToken()
        queue.async { [weak self] in
            self?.stopOnQueue(error: nil)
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
            self?.stopOnQueue(error: nil)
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

    private func startOnQueue(token: UInt64,
                              result: CheckedContinuation<(audio: AsyncThrowingStream<AVAudioPCMBuffer, Error>, format: AVAudioFormat), Error>) {
        stopOnQueue(error: nil)
        guard isRequested(token) else { result.resume(throwing: CancellationError()); return }

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            result.resume(throwing: LauncherError("No microphone is available."))
            return
        }
        let (stream, continuation) = AsyncThrowingStream.makeStream(
            of: AVAudioPCMBuffer.self,
            bufferingPolicy: .bufferingNewest(Self.maxBufferedBuffers)
        )
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            guard let self, self.isRequested(token) else { return }
            continuation.yield(buffer)
        }
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            self?.queue.async { [weak self] in
                guard let self, self.activeToken == token else { return }
                self.stopOnQueue(error: LauncherError("Audio input changed. Try again."))
            }
        }
        engine.prepare()
        guard isRequested(token) else {
            NotificationCenter.default.removeObserver(observer)
            input.removeTap(onBus: 0)
            continuation.finish()
            result.resume(throwing: CancellationError())
            return
        }
        do {
            try engine.start()
        } catch {
            NotificationCenter.default.removeObserver(observer)
            input.removeTap(onBus: 0)
            continuation.finish()
            result.resume(throwing: LauncherError("The microphone could not start."))
            return
        }
        guard isRequested(token) else {
            NotificationCenter.default.removeObserver(observer)
            input.removeTap(onBus: 0)
            engine.stop()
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
        engine?.inputNode.removeTap(onBus: 0)
        if let engine, engine.isRunning { engine.stop() }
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
