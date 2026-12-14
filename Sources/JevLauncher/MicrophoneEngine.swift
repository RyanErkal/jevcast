import AudioInput
import AVFoundation

/// Confined to the capture queue. A stopped graph has no tap and holds no session buffers.
protocol MicrophoneEngine: AnyObject {
    func prepare(_ device: Microphone, receive: @escaping (AVAudioPCMBuffer) -> Void,
                 changed: @escaping () -> Void) -> AVAudioFormat?
    func start(_ device: Microphone) -> Bool
    func stop() -> Bool
}

final class SystemMicrophoneEngine: MicrophoneEngine {
    private let engine = AVAudioEngine()
    private var observer: NSObjectProtocol?

    func prepare(_ device: Microphone, receive: @escaping (AVAudioPCMBuffer) -> Void,
                 changed: @escaping () -> Void) -> AVAudioFormat? {
        guard let format = JevPrepareInput(engine, device.id, 1024, { buffer, _ in receive(buffer) }) else { return nil }
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { _ in changed() }
        return format
    }

    func start(_ device: Microphone) -> Bool { JevStartInput(engine, device.id) }

    func stop() -> Bool {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        return JevStopInput(engine)
    }
}
