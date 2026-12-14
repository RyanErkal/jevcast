import AVFoundation

/// Setup and teardown run on the capture queue. Each start has its own sample receiver.
protocol MicrophoneEngine: AnyObject {
    func prepare(_ device: Microphone, receive: @escaping (AVAudioPCMBuffer) -> Void,
                 changed: @escaping () -> Void) -> Bool
    func start(_ device: Microphone) -> Bool
    func stop() -> Bool
}

/// An AVAudioEngine input node opens the system default before it can be redirected.
/// Attach exactly one device by UID instead, even when the system default is an iPhone.
final class SystemMicrophoneEngine: MicrophoneEngine {
    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private let samples = DispatchQueue(label: AppIdentity.bundleID + ".audio.samples", qos: .userInitiated)
    private var input: AVCaptureDeviceInput?
    private var receiver: MicrophoneReceiver?
    private var observers: [NSObjectProtocol] = []

    func prepare(_ device: Microphone, receive: @escaping (AVAudioPCMBuffer) -> Void,
                 changed: @escaping () -> Void) -> Bool {
        guard let source = AVCaptureDevice(uniqueID: device.uid),
              source.isConnected, source.hasMediaType(.audio), !source.isContinuityCamera,
              device.matches(uid: source.uniqueID, transport: UInt32(bitPattern: source.transportType),
                             name: source.localizedName, model: source.modelID) else { return false }
        if input == nil {
            guard let input = try? AVCaptureDeviceInput(device: source), session.canAddInput(input) else { return false }
            session.addInput(input)
            self.input = input
            output.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM]
            guard session.canAddOutput(output) else { return false }
            session.addOutput(output)
        }
        guard input?.device === source, output.connection(with: .audio) != nil else { return false }
        let receiver = MicrophoneReceiver(receive: receive, changed: changed)
        self.receiver = receiver
        output.setSampleBufferDelegate(receiver, queue: samples)
        observe(AVCaptureDevice.wasDisconnectedNotification, object: source, changed: changed)
        observe(AVCaptureSession.runtimeErrorNotification, object: session, changed: changed)
        observe(AVCaptureSession.wasInterruptedNotification, object: session, changed: changed)
        observe(AVCaptureSession.didStopRunningNotification, object: session, changed: changed)
        return true
    }

    private func observe(_ name: Notification.Name, object: AnyObject, changed: @escaping () -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { _ in
            changed()
        })
    }

    func start(_ device: Microphone) -> Bool {
        guard let source = input?.device, source.uniqueID == device.uid, source.isConnected else { return false }
        session.startRunning()
        return session.isRunning && source.isConnected
    }

    func stop() -> Bool {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        output.setSampleBufferDelegate(nil, queue: nil)
        session.stopRunning()
        receiver = nil
        return !session.isRunning
    }
}

final class MicrophoneReceiver: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    private var source: AVAudioFormat?
    private var converter: AVAudioConverter?
    private let receive: (AVAudioPCMBuffer) -> Void
    private let changed: () -> Void

    init(receive: @escaping (AVAudioPCMBuffer) -> Void, changed: @escaping () -> Void) {
        self.receive = receive
        self.changed = changed
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        consume(sampleBuffer)
    }

    /// Copy out of AVFoundation's reusable sample pool before yielding to the recognizer.
    func consume(_ sample: CMSampleBuffer) {
        let count = sample.numSamples
        guard count > 0 else { return }
        guard let description = sample.formatDescription,
              let audio = description.audioStreamBasicDescription,
              audio.mFormatID == kAudioFormatLinearPCM, audio.mSampleRate.isFinite, audio.mSampleRate > 0,
              audio.mChannelsPerFrame > 0, let frames = AVAudioFrameCount(exactly: count) else { changed(); return }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        if source == nil {
            // The meter and Bluetooth readiness check both consume float samples.
            if format.commonFormat != .pcmFormatFloat32 {
                guard let target = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: format.channelCount),
                      let converter = AVAudioConverter(from: format, to: target) else { changed(); return }
                self.converter = converter
            }
            source = format
        }
        guard format == source, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            changed()
            return
        }
        buffer.frameLength = frames
        do {
            try sample.copyPCMData(fromRange: 0..<count, into: buffer.mutableAudioBufferList)
            guard let converter else { receive(buffer); return }
            guard let converted = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: frames) else {
                changed()
                return
            }
            try converter.convert(to: converted, from: buffer)
            receive(converted)
        } catch { changed() }
    }
}
