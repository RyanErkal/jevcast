import AudioToolbox
import CoreAudio
import Foundation

/// Mutes the Mac's built-in speakers while the microphone listens, so sound from
/// the speakers is not transcribed. Headphones and other outputs are left alone.
/// The output comes back only if this guard muted it.
@MainActor
final class SpeakerGuard {
    private static let queue = DispatchQueue(label: AppIdentity.bundleID + ".speakers", qos: .userInitiated)
    private static let output = SpeakerOutput()
    private var engaged = false

    nonisolated static func shouldMute(transport: UInt32?, terminals: [UInt32]) -> Bool {
        transport == kAudioDeviceTransportTypeBuiltIn && !terminals.isEmpty &&
            terminals.allSatisfy { $0 == kAudioStreamTerminalTypeSpeaker || $0 == kAudioStreamTerminalTypeLFESpeaker }
    }

    func engage() {
        guard !engaged else { return }
        engaged = true
        let output = Self.output
        Self.queue.async { output.acquire() }
    }

    func release() {
        guard engaged else { return }
        engaged = false
        let output = Self.output
        Self.queue.async { output.release() }
    }

    /// On quit, finish any pending restore before the process exits.
    static func shutdown() {
        let output = Self.output
        queue.sync { output.restore() }
    }
}

/// Accessed on SpeakerGuard.queue. An overlapping session must not undo another's mute.
private final class SpeakerOutput: @unchecked Sendable {
    private var users = 0

    func acquire() {
        users += 1
        if users == 1 { engage() }
    }

    func release() {
        users -= 1
        if users == 0 { restore() }
    }

    private enum Change { case muted(AudioDeviceID), volume(AudioDeviceID, Float32) }
    private var change: Change?

    private func engage() {
        guard change == nil,
              let device = AudioDeviceProperties.value(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice),
              let transport = AudioDeviceProperties.value(device, kAudioDevicePropertyTransportType),
              transport == kAudioDeviceTransportTypeBuiltIn else { return }
        let streams = AudioDeviceProperties.ids(device, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
        let terminals = streams.map {
            AudioDeviceProperties.value($0, kAudioStreamPropertyTerminalType) ?? kAudioStreamTerminalTypeUnknown
        }
        guard SpeakerGuard.shouldMute(transport: transport, terminals: terminals) else { return }
        if Self.isSettable(device, Self.mute) {
            guard Self.readUInt32(device, Self.mute) == 0, Self.writeUInt32(device, Self.mute, 1) else { return }
            change = .muted(device)
        } else if Self.isSettable(device, Self.volume), let level = Self.readFloat(device, Self.volume), level > 0,
                  Self.writeFloat(device, Self.volume, 0) {
            change = .volume(device, level)
        }
    }

    func restore() {
        guard let change else { return }
        self.change = nil
        switch change {
        case .muted(let device): _ = Self.writeUInt32(device, Self.mute, 0)
        case .volume(let device, let level): _ = Self.writeFloat(device, Self.volume, level)
        }
    }

    private static var mute: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    }
    private static var volume: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    }

    private static func isSettable(_ device: AudioDeviceID, _ address: AudioObjectPropertyAddress) -> Bool {
        var address = address
        var settable = DarwinBoolean(false)
        guard AudioObjectHasProperty(device, &address) else { return false }
        return AudioObjectIsPropertySettable(device, &address, &settable) == noErr && settable.boolValue
    }

    private static func readUInt32(_ device: AudioDeviceID, _ address: AudioObjectPropertyAddress) -> UInt32? {
        var address = address, value = UInt32(0), size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func writeUInt32(_ device: AudioDeviceID, _ address: AudioObjectPropertyAddress, _ value: UInt32) -> Bool {
        var address = address, value = value
        return AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }

    private static func readFloat(_ device: AudioDeviceID, _ address: AudioObjectPropertyAddress) -> Float32? {
        var address = address, value = Float32(0), size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func writeFloat(_ device: AudioDeviceID, _ address: AudioObjectPropertyAddress, _ value: Float32) -> Bool {
        var address = address, value = value
        return AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr
    }
}
