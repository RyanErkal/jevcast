import AVFoundation
import CoreAudio
import XCTest
@testable import JevLauncher

final class SpeechStartupTests: XCTestCase {
    private let usb = Microphone(id: 1, transport: kAudioDeviceTransportTypeUSB)!
    private let builtIn = Microphone(id: 2, transport: kAudioDeviceTransportTypeBuiltIn)!
    private let headset = Microphone(id: 3, transport: kAudioDeviceTransportTypeBluetooth)!

    func testMicrophonePriorityUsesDefaultOnlyToBreakTies() throws {
        let wired = try XCTUnwrap(Microphone(id: 4, transport: kAudioDeviceTransportTypeBuiltIn, headset: true))
        let inputs = [headset, builtIn, usb, wired]
        XCTAssertEqual(Microphone.ordered(inputs, preferred: headset.id), [usb, wired, builtIn, headset])
        XCTAssertEqual(Microphone.ordered(inputs, preferred: wired.id), [wired, usb, builtIn, headset])
        XCTAssertEqual(Microphone.ordered([headset, builtIn], preferred: headset.id), [builtIn, headset])
        XCTAssertEqual(Microphone.ordered([headset], preferred: nil), [headset])
        XCTAssertNil(Microphone(id: 5, transport: kAudioDeviceTransportTypeVirtual))
        XCTAssertNil(Microphone(id: 6, transport: kAudioDeviceTransportTypeAggregate))
    }

    func testOnlyConfirmedBuiltInSpeakersCanBeMuted() {
        let builtIn = kAudioDeviceTransportTypeBuiltIn
        XCTAssertTrue(SpeakerGuard.shouldMute(transport: builtIn, terminals: [kAudioStreamTerminalTypeSpeaker]))
        XCTAssertFalse(SpeakerGuard.shouldMute(transport: builtIn, terminals: [kAudioStreamTerminalTypeHeadphones]))
        XCTAssertFalse(SpeakerGuard.shouldMute(transport: builtIn, terminals: []))
        XCTAssertFalse(SpeakerGuard.shouldMute(transport: builtIn, terminals: [kAudioStreamTerminalTypeUnknown]))
        XCTAssertFalse(SpeakerGuard.shouldMute(transport: kAudioDeviceTransportTypeBluetooth, terminals: [kAudioStreamTerminalTypeSpeaker]))
    }

    @MainActor func testReusesOnlyStoppedEnginesAndRechecksInputAfterUnplug() async throws {
        let factory = EngineFixture()
        let capture = AudioCapture(devices: { [usb, builtIn] in factory.starts.count < 2 ? [usb, builtIn] : [builtIn] },
                                   makeEngine: factory.make)
        for _ in 0..<3 {
            let input = try await capture.start(meter: nil)
            capture.stop()
            var samples = [Float]()
            for try await buffer in input.audio { samples.append(buffer.floatChannelData![0][0]) }
            XCTAssertEqual(samples, [0.25])
        }
        XCTAssertEqual(factory.starts, [usb, usb, builtIn])
        XCTAssertEqual(factory.created, 2)
        XCTAssertEqual(factory.stops, 3)
    }

    @MainActor func testBrokenWiredDeviceFallsThroughToBuiltInBeforeBluetooth() async throws {
        let factory = EngineFixture()
        factory.reject = usb
        let capture = AudioCapture(devices: { [usb, builtIn, headset] in [usb, builtIn, headset] }, makeEngine: factory.make)
        let input = try await capture.start(meter: nil)
        capture.stop()
        for try await _ in input.audio {}
        XCTAssertEqual(factory.starts, [usb, builtIn])
        XCTAssertEqual(factory.stops, 2)
    }

    @MainActor func testStalledWiredInputRetriesWithBuiltInAndRetainsItsFirstBuffer() async throws {
        let factory = EngineFixture()
        factory.stall = usb
        let capture = AudioCapture(devices: { [usb, builtIn] in [usb, builtIn] }, makeEngine: factory.make)
        let input = try await capture.start(meter: nil)
        capture.stop()
        var samples = [Float]()
        for try await buffer in input.audio { samples.append(buffer.floatChannelData![0][0]) }
        XCTAssertEqual(samples, [0.25])
        XCTAssertEqual(factory.starts, [usb, builtIn])
        XCTAssertEqual(factory.stops, 2)
    }

    @MainActor func testConfigurationChangeRetiresEngineAndOldCallbacksCannotAffectNextSession() async throws {
        let factory = EngineFixture()
        let capture = AudioCapture(devices: { [builtIn] in [builtIn] }, makeEngine: factory.make)
        let old = try await capture.start(meter: nil)
        let first = try XCTUnwrap(factory.last)
        first.changed()
        do {
            for try await _ in old.audio {}
            XCTFail("Expected a route change")
        } catch { XCTAssertTrue(error is AudioCapture.Failure) }
        let next = try await capture.start(meter: nil)
        first.changed()
        first.send(0.75)
        capture.stop()
        var samples = [Float]()
        for try await buffer in next.audio { samples.append(buffer.floatChannelData![0][0]) }
        XCTAssertEqual(samples, [0.25])
        XCTAssertEqual(factory.created, 2)
    }

    @MainActor func testLauncherWaitsForBluetoothAudioAndRetainsFirstSample() async throws {
        let factory = EngineFixture()
        factory.firstSample = 0
        let capture = AudioCapture(devices: { [headset] in [headset] }, makeEngine: factory.make)
        let speech = SpeechService(capture: capture, recognition: EchoRecognition(), muteSpeakers: false, authorized: { true })
        var results = [String]()
        speech.onTranscript = { results.append($0) }
        speech.start()
        defer { speech.stop() }
        try await until { factory.last != nil }
        let tap = try XCTUnwrap(factory.last)
        tap.send(0)
        XCTAssertTrue(speech.isStarting)
        XCTAssertFalse(speech.isListening)
        tap.send(0.5)
        try await until { !results.isEmpty }
        XCTAssertTrue(speech.isListening)
        XCTAssertEqual(results, ["0.5"])
        speech.stop()
        try await until { factory.stops == 1 }
        XCTAssertFalse(speech.isListening)
        XCTAssertFalse(speech.isStarting)
    }

    @MainActor func testStopDuringStartDiscardsOldAudioAndStopsHardware() async throws {
        let factory = EngineFixture()
        factory.firstSample = 0
        let capture = AudioCapture(devices: { [headset] in [headset] }, makeEngine: factory.make)
        let speech = SpeechService(capture: capture, recognition: EchoRecognition(), muteSpeakers: false, authorized: { true })
        var results = [String]()
        speech.onTranscript = { results.append($0) }
        speech.start()
        defer { speech.stop() }
        try await until { factory.last != nil }
        let old = try XCTUnwrap(factory.last)
        speech.stop()
        speech.start()
        try await until { factory.starts.count == 2 }
        old.send(0.75)
        try XCTUnwrap(factory.last).send(0.25)
        try await until { !results.isEmpty }
        XCTAssertEqual(results, ["0.25"])
        XCTAssertNil(speech.errorMessage)
        speech.stop()
        try await until { factory.stops == 2 }
    }

    @MainActor func testNewAudioBuffersUntilPreviousRecognizerHasStopped() async throws {
        let factory = EngineFixture()
        let capture = AudioCapture(devices: { [builtIn] in [builtIn] }, makeEngine: factory.make)
        let recognition = GatedRecognition()
        let speech = SpeechService(capture: capture, recognition: recognition, muteSpeakers: false, authorized: { true })
        var results = [String]()
        speech.onTranscript = { results.append($0) }
        defer { recognition.resume(); speech.stop() }
        speech.start()
        try await until { recognition.waiting }
        speech.stop()
        speech.start()
        try await until { speech.isListening && factory.starts.count == 2 }
        XCTAssertEqual(recognition.count, 1)
        recognition.resume()
        try await until { !results.isEmpty }
        XCTAssertEqual(recognition.count, 2)
        XCTAssertEqual(results, ["0.25"])
    }

    @MainActor func testDeniedPermissionNeverStartsInput() {
        let factory = EngineFixture()
        let capture = AudioCapture(devices: { XCTFail("Opened input without permissions"); return [] }, makeEngine: factory.make)
        let speech = SpeechService(capture: capture, recognition: EchoRecognition(), muteSpeakers: false, authorized: { false })
        speech.start()
        XCTAssertFalse(speech.isStarting)
        XCTAssertFalse(speech.isListening)
        XCTAssertFalse(speech.permissionsGranted)
    }

    func testSpeechCacheReusesOnlyMatchingLanguageAndFormatAndInvalidatesOnError() async throws {
        let cache = SpeechModelCache()
        let english = Locale(identifier: "en_GB"), french = Locale(identifier: "fr_FR")
        let input = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let target = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        var checks = 0, formats = 0
        for language in [english, english, french] {
            let resolved = try await cache.installed(for: language) { checks += 1; return language }
            let converted = await cache.target(for: input, locale: language) { formats += 1; return target }
            XCTAssertEqual(resolved, language)
            XCTAssertEqual(converted, target)
        }
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(formats, 2)
        _ = await cache.target(for: target, locale: french) { formats += 1; return target }
        XCTAssertEqual(formats, 3)
        await cache.invalidate()
        _ = try await cache.installed(for: french) { checks += 1; return french }
        XCTAssertEqual(checks, 3)
    }

    @MainActor private func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
        if !condition() { throw LauncherError("Timed out waiting for fake input.") }
    }
}

private struct EchoRecognition: LauncherRecognizing {
    func recognize(_ audio: AsyncThrowingStream<AVAudioPCMBuffer, Error>,
                   transcript: @escaping @MainActor (String) -> Void) async throws {
        for try await buffer in audio { await transcript(String(buffer.floatChannelData![0][0])) }
    }
}

private final class EngineFixture {
    struct Tap {
        let receive: (AVAudioPCMBuffer) -> Void
        let changed: () -> Void
        func send(_ value: Float) {
            let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1)!
            buffer.frameLength = 1
            buffer.floatChannelData![0][0] = value
            receive(buffer)
        }
    }

    private let lock = NSLock()
    private var attempts = [(Microphone, Tap)]()
    private var stopCount = 0
    var last: Tap? { lock.withLock { attempts.last?.1 } }
    var starts: [Microphone] { lock.withLock { attempts.map(\.0) } }
    var stops: Int { lock.withLock { stopCount } }
    var created = 0
    var firstSample: Float = 0.25
    var reject: Microphone?
    var stall: Microphone?

    func make() -> MicrophoneEngine {
        XCTAssertFalse(Thread.isMainThread)
        created += 1
        return Engine(fixture: self)
    }

    private final class Engine: MicrophoneEngine {
        let fixture: EngineFixture
        var tap: Tap?
        init(fixture: EngineFixture) { self.fixture = fixture }

        func prepare(_ device: Microphone, receive: @escaping (AVAudioPCMBuffer) -> Void,
                     changed: @escaping () -> Void) -> AVAudioFormat? {
            tap = Tap(receive: receive, changed: changed)
            return AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)
        }

        func start(_ device: Microphone) -> Bool {
            XCTAssertFalse(Thread.isMainThread)
            guard let tap else { return false }
            if device != fixture.stall { tap.send(fixture.firstSample) }
            fixture.lock.withLock { fixture.attempts.append((device, tap)) }
            return device != fixture.reject
        }

        func stop() -> Bool {
            XCTAssertFalse(Thread.isMainThread)
            tap = nil
            fixture.lock.withLock { fixture.stopCount += 1 }
            return true
        }
    }
}

private final class GatedRecognition: LauncherRecognizing {
    private let lock = NSLock()
    private var gate: CheckedContinuation<Void, Never>?
    private var calls = 0
    var waiting: Bool { lock.withLock { gate != nil } }
    var count: Int { lock.withLock { calls } }

    func resume() {
        let continuation = lock.withLock { let result = gate; gate = nil; return result }
        continuation?.resume()
    }

    func recognize(_ audio: AsyncThrowingStream<AVAudioPCMBuffer, Error>,
                   transcript: @escaping @MainActor (String) -> Void) async throws {
        let first = lock.withLock { calls += 1; return calls == 1 }
        if first {
            await withCheckedContinuation { continuation in lock.withLock { gate = continuation } }
            await transcript("late")
        } else {
            try await EchoRecognition().recognize(audio, transcript: transcript)
        }
    }
}
