import CoreAudio
import Foundation

/// Only physical inputs are candidates. A virtual loopback can contain unrelated system audio.
struct Microphone: Equatable, Sendable {
    enum Kind: Int, Sendable { case builtIn, wired, bluetooth }
    let id: AudioDeviceID
    let uid: String
    private let transport: UInt32
    let kind: Kind

    init?(id: AudioDeviceID, uid: String, transport: UInt32, headset: Bool = false,
          name: String = "", model: String = "") {
        guard !uid.isEmpty, !Self.isPhone(uid: uid, name: name, model: model) else { return nil }
        self.id = id
        self.uid = uid
        self.transport = transport
        switch transport {
        case kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt,
             kAudioDeviceTransportTypeFireWire, kAudioDeviceTransportTypePCI:
            kind = .wired
        case kAudioDeviceTransportTypeBuiltIn:
            kind = headset ? .wired : .builtIn
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            kind = .bluetooth
        default: return nil
        }
    }

    // Some USB audio drivers expose a phone as an ordinary interface.
    private static func isPhone(uid: String, name: String, model: String) -> Bool {
        let metadata = [uid, name, model].joined(separator: " ").lowercased()
        return ["iphone", "continuity", "iosdevice", "ipad"].contains { metadata.contains($0) }
    }

    func matches(uid: String, transport: UInt32, name: String, model: String) -> Bool {
        self.uid == uid && self.transport == transport && !Self.isPhone(uid: uid, name: name, model: model)
    }

    static func ordered(_ devices: [Self], preferred: AudioDeviceID?) -> [Self] {
        // Never switch away from the Mac’s own mic if it is slow to start.
        if let local = devices.first(where: { $0.kind == .builtIn }) { return [local] }
        return devices.sorted {
            if $0.kind != $1.kind { return $0.kind.rawValue < $1.kind.rawValue }
            return $0.id == preferred && $1.id != preferred
        }
    }

    /// Recheck on the capture queue for every press, including after sleep and hot-plug.
    static func available() -> [Self] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let preferred = AudioDeviceProperties.value(system, kAudioHardwarePropertyDefaultInputDevice)
        let inputs = AudioDeviceProperties.ids(system, kAudioHardwarePropertyDevices).compactMap { id -> Self? in
            guard let transport = AudioDeviceProperties.value(id, kAudioDevicePropertyTransportType),
                  transport != kAudioDeviceTransportTypeContinuityCaptureWired,
                  transport != kAudioDeviceTransportTypeContinuityCaptureWireless,
                  AudioDeviceProperties.value(id, kAudioDevicePropertyDeviceIsAlive) == 1,
                  let uid = AudioDeviceProperties.string(id, kAudioDevicePropertyDeviceUID) else { return nil }
            let streams = AudioDeviceProperties.ids(id, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
            guard !streams.isEmpty else { return nil }
            let headset = transport == kAudioDeviceTransportTypeBuiltIn && streams.contains {
                AudioDeviceProperties.value($0, kAudioStreamPropertyTerminalType) == kAudioStreamTerminalTypeHeadsetMicrophone
            }
            return Self(id: id, uid: uid, transport: transport, headset: headset,
                        name: AudioDeviceProperties.string(id, kAudioObjectPropertyName) ?? "",
                        model: AudioDeviceProperties.string(id, kAudioDevicePropertyModelUID) ?? "")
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

    static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var result: Unmanaged<CFString>?
        var bytes = UInt32(MemoryLayout.size(ofValue: result))
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &bytes, &result) == noErr else { return nil }
        return result?.takeRetainedValue() as String?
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
