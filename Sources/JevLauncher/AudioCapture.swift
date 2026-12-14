import AVFoundation
import Foundation

typealias CapturedAudio = (audio: AsyncThrowingStream<AVAudioPCMBuffer, Error>, format: AVAudioFormat)

protocol AudioCapturing: AnyObject {
    /// A route can disappear while a recognizer is still preparing to read its stream.
    @MainActor var onInterruption: (() -> Void)? { get set }
    /// Returns once input arrives. The first buffer stays in the stream.
    @MainActor func start(meter: DictationMeter?) async throws -> CapturedAudio
    func stop()
}

final class AudioCapture: AudioCapturing, @unchecked Sendable {
    enum Failure: LocalizedError {
        case routeChanged
        var errorDescription: String? { "The microphone changed. Try again." }
    }

    // Serialize device work, including the handoff from launcher speech to dictation.
    private static let queue = DispatchQueue(label: AppIdentity.bundleID + ".audio.capture", qos: .userInitiated)
    private let devices: () -> [Microphone]
    private let makeEngine: () -> MicrophoneEngine
    private let lock = NSLock()
    private var requestedToken: UInt64 = 0
    @MainActor var onInterruption: (() -> Void)?

    // Confined to queue. Only a cleanly stopped engine can be reused.
    private var idle: (Microphone, MicrophoneEngine)?
    private var active: Session?

    private final class Session {
        let token: UInt64
        let device: Microphone
        let engine: MicrophoneEngine
        let format: AVAudioFormat
        let stream: MicrophoneStream
        var waiting: CheckedContinuation<CapturedAudio, Error>?

        init(_ token: UInt64, _ device: Microphone, _ engine: MicrophoneEngine, _ format: AVAudioFormat,
             _ stream: MicrophoneStream, _ waiting: CheckedContinuation<CapturedAudio, Error>) {
            self.token = token
            self.device = device
            self.engine = engine
            self.format = format
            self.stream = stream
            self.waiting = waiting
        }
    }

    init(devices: @escaping () -> [Microphone] = Microphone.available,
         makeEngine: @escaping () -> MicrophoneEngine = { SystemMicrophoneEngine() }) {
        self.devices = devices
        self.makeEngine = makeEngine
    }

    @MainActor func start(meter: DictationMeter?) async throws -> CapturedAudio {
        let token = nextToken()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { result in
                Self.queue.async { self.open(token, meter, result) }
            }
        } onCancel: {
            let cancelled = self.lock.withLock {
                guard self.requestedToken == token else { return false }
                self.requestedToken &+= 1
                return true
            }
            if cancelled { Self.queue.async { if self.active?.token == token { self.close() } } }
        }
    }

    func stop() {
        let stop = nextToken()
        Self.queue.async {
            if let session = self.active, session.token < stop { self.close() }
        }
    }

    private func nextToken() -> UInt64 {
        lock.withLock {
            requestedToken &+= 1
            return requestedToken
        }
    }

    private func requested(_ token: UInt64) -> Bool { lock.withLock { requestedToken == token } }

    private func open(_ token: UInt64, _ meter: DictationMeter?, _ result: CheckedContinuation<CapturedAudio, Error>,
                      remaining: ArraySlice<Microphone>? = nil) {
        guard requested(token) else { result.resume(throwing: CancellationError()); return }
        close()
        var candidates = remaining ?? devices()[...]
        while let device = candidates.popFirst() {
            // Retry a stale graph once with a fresh one before moving to the next input.
            let cached = idle?.0 == device ? idle?.1 : nil
            idle = nil
            if let cached, tryStart(cached, device, token, meter, result, candidates) { return }
            guard requested(token) else { break }
            if tryStart(makeEngine(), device, token, meter, result, candidates) { return }
        }
        if !requested(token) { result.resume(throwing: CancellationError()) }
        else { result.resume(throwing: LauncherError("Could not start the microphone. Check the audio input.")) }
    }

    private func tryStart(_ engine: MicrophoneEngine, _ device: Microphone, _ token: UInt64,
                          _ meter: DictationMeter?, _ result: CheckedContinuation<CapturedAudio, Error>,
                          _ remaining: ArraySlice<Microphone>) -> Bool {
        guard requested(token) else { return false }
        let stream = MicrophoneStream()
        let format = engine.prepare(device, receive: { [weak self] buffer in
            guard let self, self.requested(token) else { return }
            if stream.receive(buffer, bluetooth: device.kind == .bluetooth, meter: meter) {
                Self.queue.async { self.ready(stream) }
            }
        }, changed: { [weak self] in
            Self.queue.async { [weak self] in
                guard let self, self.active?.stream === stream else { return }
                if self.active?.waiting == nil {
                    Task { @MainActor [weak self] in
                        guard let self, self.requested(token) else { return }
                        self.onInterruption?()
                    }
                }
                self.close(error: Failure.routeChanged)
            }
        })
        guard let format else { return false }
        guard requested(token), engine.start(device), requested(token) else {
            _ = engine.stop()
            stream.end.finish()
            return false
        }
        active = Session(token, device, engine, format, stream, result)
        // A disconnected interface can accept start() but deliver no callbacks. Give
        // the next microphone a chance within the hold's existing five-second deadline.
        let timeout = device.kind != .bluetooth && !remaining.isEmpty ? 0.45 : 5.0
        Self.queue.asyncAfter(deadline: .now() + timeout) { [weak self, weak stream, weak meter] in
            guard let self, let stream, let session = self.active, session.stream === stream,
                  let waiting = session.waiting else { return }
            let error = LauncherError("No audio received. Check the microphone.")
            guard !remaining.isEmpty, self.requested(token) else { self.close(error: error); return }
            session.waiting = nil
            self.close(error: error)
            self.open(token, meter, waiting, remaining: remaining)
        }
        return true
    }

    private func ready(_ stream: MicrophoneStream) {
        guard let session = active, session.stream === stream, requested(session.token) else { return }
        session.waiting?.resume(returning: (stream.audio, session.format))
        session.waiting = nil
    }

    private func close(error: Error? = nil) {
        guard let session = active else { return }
        active = nil
        if session.engine.stop(), error == nil { idle = (session.device, session.engine) }
        session.waiting?.resume(throwing: error ?? CancellationError())
        session.stream.end.finish(throwing: error)
    }
}

/// The tap can run before engine.start() returns. Keep the first sample in the same bounded
/// stream as subsequent audio, and only signal readiness once per attempt.
private final class MicrophoneStream {
    let (audio, end) = AsyncThrowingStream.makeStream(of: AVAudioPCMBuffer.self, bufferingPolicy: .bufferingNewest(1024))
    private var started = false

    func receive(_ buffer: AVAudioPCMBuffer, bluetooth: Bool, meter: DictationMeter?) -> Bool {
        guard buffer.frameLength > 0 else { return false }
        // Bluetooth can deliver zero-filled buffers while the hands-free link connects.
        if !started && bluetooth && !buffer.hasInputSignal { return false }
        meter?.record(buffer)
        if case .dropped = end.yield(buffer) {
            end.finish(throwing: LauncherError("The microphone buffer filled. Try a shorter recording."))
        }
        guard !started else { return false }
        started = true
        return true
    }
}

private extension AVAudioPCMBuffer {
    var hasInputSignal: Bool {
        guard let channels = floatChannelData else { return false }
        for channel in 0..<Int(format.channelCount) {
            for frame in 0..<Int(frameLength) where channels[channel][frame * stride] != 0 { return true }
        }
        return false
    }
}
