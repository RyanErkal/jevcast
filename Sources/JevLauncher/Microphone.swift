import CoreAudio

/// Only physical inputs are candidates. A virtual loopback can contain unrelated system audio.
struct Microphone: Equatable, Sendable {
    enum Kind: Int, Sendable { case wired, builtIn, bluetooth }
    let id: AudioDeviceID
    let kind: Kind

    init?(id: AudioDeviceID, transport: UInt32, headset: Bool = false) {
        self.id = id
        switch transport {
        case kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt,
             kAudioDeviceTransportTypeFireWire, kAudioDeviceTransportTypePCI,
             kAudioDeviceTransportTypeContinuityCaptureWired:
            kind = .wired
        case kAudioDeviceTransportTypeBuiltIn:
            kind = headset ? .wired : .builtIn
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            kind = .bluetooth
        default: return nil
        }
    }

    static func ordered(_ devices: [Self], preferred: AudioDeviceID?) -> [Self] {
        devices.sorted {
            if $0.kind != $1.kind { return $0.kind.rawValue < $1.kind.rawValue }
            return $0.id == preferred && $1.id != preferred
        }
    }

    /// Recheck on the capture queue for every press, including after sleep and hot-plug.
    static func available() -> [Self] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let preferred = AudioDeviceProperties.value(system, kAudioHardwarePropertyDefaultInputDevice)
        let inputs = AudioDeviceProperties.ids(system, kAudioHardwarePropertyDevices).compactMap { id -> Self? in
            guard AudioDeviceProperties.value(id, kAudioDevicePropertyDeviceIsAlive) == 1,
                  let transport = AudioDeviceProperties.value(id, kAudioDevicePropertyTransportType) else { return nil }
            let streams = AudioDeviceProperties.ids(id, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
            guard !streams.isEmpty else { return nil }
            let headset = transport == kAudioDeviceTransportTypeBuiltIn && streams.contains {
                AudioDeviceProperties.value($0, kAudioStreamPropertyTerminalType) == kAudioStreamTerminalTypeHeadsetMicrophone
            }
            return Self(id: id, transport: transport, headset: headset)
        }
        return ordered(inputs, preferred: preferred)
    }
}

/// Read-only Core Audio properties shared by the input and speaker queues.
enum AudioDeviceProperties {
    static func value(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var result: UInt32 = 0, bytes = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &bytes, &result) == noErr else { return nil }
        return result
    }

    static func ids(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                            scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var bytes: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &bytes) == noErr, bytes > 0 else { return [] }
        let stride = MemoryLayout<AudioObjectID>.stride
        var result = [AudioObjectID](repeating: 0, count: Int(bytes) / stride)
        guard Int(bytes).isMultiple(of: stride),
              AudioObjectGetPropertyData(id, &address, 0, nil, &bytes, &result) == noErr else { return [] }
        return Array(result.prefix(Int(bytes) / stride))
    }
}
