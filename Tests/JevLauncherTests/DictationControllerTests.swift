import AppKit
import AVFoundation
import LauncherCore
import XCTest
@testable import JevLauncher

final class DictationControllerTests: XCTestCase {
    @MainActor private func makeHarness(
        engine: DictationEngine,
        capture: FakeAudioCapture = FakeAudioCapture(),
        overlay: FakeDictationOverlay? = nil,
        startDelay: TimeInterval = 0.05,
        finishTimeout: TimeInterval = 2,
        frontApp: @escaping () -> DictationController.TargetApp? = { .init(pid: 100, bundleID: "com.apple.Notes") },
        insertText: @escaping (String) -> TextInserter.Outcome = { _ in .pasted }
    ) -> (DictationController, Preferences, FakeAudioCapture, FakeDictationOverlay, () -> Void) {
        let overlay = overlay ?? FakeDictationOverlay()
        let suite = "JevLauncherTests.DictationController." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let preferences = Preferences(defaults: defaults)
        preferences.voiceEnabled = false; preferences.jevEnabled = false; preferences.fileFolders = []
        preferences.aiWritingEnabled = false; preferences.aiWritingSendsDictation = false
        let model = LauncherModel(preferences: preferences, catalogue: AppCatalogue(loadCache: false),
                                  keys: JevKeyCache(key: nil), clipboard: ClipboardHistory(pasteboard: FakePasteboard()),
                                  aiWriting: FakeAIWriting(), aiWritingKeys: JevKeyCache(key: nil),
                                  aiWritingLog: AIWritingActivityLog(defaults: defaults))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("DictationControllerTests-" + UUID().uuidString)
        let controller = DictationController(
            preferences: preferences, model: model, folder: folder, engine: engine,
            capture: capture, overlay: overlay, muteSpeakers: false,
            startDelay: startDelay, finishTimeout: finishTimeout,
            insertText: insertText, frontmostApp: frontApp,
            isTrusted: { true }, micAuthorization: { .authorized }, requestMicAccess: { $0(true) }, defaults: defaults
        )
        return (controller, preferences, capture, overlay, {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        })
    }

    @MainActor func testShortTapOrChordNeverStartsMicOrOverlay() async throws {
        let engine = FakeDictationEngine(result: .success("hello"))
        let (controller, _, capture, overlay, cleanup) = makeHarness(engine: engine, startDelay: 0.2)
        defer { cleanup() }

        controller.handle(.start)
        try await Task.sleep(nanoseconds: 40_000_000)
        controller.handle(.cancel)
        try await Task.sleep(nanoseconds: 220_000_000)

        XCTAssertEqual(capture.startCount, 0, "A chord or short tap must not open the microphone.")
        XCTAssertEqual(engine.transcribeCount, 0, "A chord or short tap must not spin up the speech engine.")
        XCTAssertTrue(overlay.shown.isEmpty, "A chord or short tap must not flash the pill.")
    }

    @MainActor func testImmediateStartDiscardsShortcutAndKeepsFirstAudioOfNextHold() async throws {
        let engine = FakeDictationEngine(result: .success("first word"))
        var pasted = [String]()
        let (controller, preferences, capture, overlay, cleanup) = makeHarness(
            engine: engine, startDelay: 0.35, insertText: { pasted.append($0); return .pasted })
        defer { cleanup() }
        preferences.dictationImmediateStart = true
        controller.handle(.start)
        try await waitForMicrophone(controller)
        capture.emit(1)
        controller.handle(.cancel)
        XCTAssertTrue(overlay.shown.isEmpty)
        XCTAssertEqual(engine.transcribeCount, 0)

        controller.handle(.start)
        try await waitForMicrophone(controller)
        capture.emit(2)
        XCTAssertEqual(engine.transcribeCount, 0, "The mic can buffer before recognition starts")
        XCTAssertTrue(overlay.shown.isEmpty)
        try await Task.sleep(for: .milliseconds(400))
        capture.emit(3)
        controller.handle(.finish(duration: 0.4))
        await controller.lastDelivery?.value
        XCTAssertEqual(engine.samples, [2, 3])
        XCTAssertEqual(pasted, ["First word"])
        XCTAssertEqual(overlay.shown, [.recording, .transcribing, .completed])
    }

    @MainActor func testPreparationOverlapsInputStartupWithoutTranscribingUntilReady() async throws {
        let engine = FakeDictationEngine(result: .success("ready"))
        let (controller, _, capture, overlay, cleanup) = makeHarness(engine: engine, startDelay: 0)
        defer { cleanup() }
        let (gate, release) = AsyncStream.makeStream(of: Void.self)
        defer { release.finish() }
        let opening = expectation(description: "capture started")
        let preparing = expectation(description: "recognizer preparing")
        capture.onOpen = {
            opening.fulfill()
            for await _ in gate { break }
        }
        engine.onPrepare = { preparing.fulfill() }
        controller.handle(.start)
        await fulfillment(of: [opening, preparing], timeout: 2)
        XCTAssertEqual(engine.transcribeCount, 0)
        XCTAssertFalse(overlay.shown.contains(.recording))
        release.yield(())
        try await waitForMicrophone(controller)
        XCTAssertEqual(overlay.shown.last, .recording)
        controller.handle(.finish(duration: 1))
        await controller.lastDelivery?.value
        XCTAssertEqual(engine.transcribeCount, 1)
    }

    @MainActor func testHoldPastDelayRecordsTranscribesPastesAndSaves() async throws {
        let engine = FakeDictationEngine(result: .success("hello world"))
        var pasted: [String] = []
        let (controller, _, capture, overlay, cleanup) = makeHarness(
            engine: engine, startDelay: 0.02, insertText: { pasted.append($0); return .pasted }
        )
        defer { cleanup() }

        controller.handle(.start)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(capture.startCount, 1)
        XCTAssertEqual(overlay.shown.last, .recording)

        controller.handle(.finish(duration: 1.0))
        try await Task.sleep(nanoseconds: 120_000_000)

        XCTAssertEqual(pasted, ["Hello world"])
        XCTAssertEqual(controller.store.all().map(\.text), ["Hello world"])
        XCTAssertFalse(controller.finishing)
        XCTAssertEqual(overlay.shown.suffix(2), [.transcribing, .completed])
    }

    @MainActor func testCaptureFeedsOnlyItsOwnPillAndCancelNeverSignalsSuccess() async throws {
        let (controller, _, capture, overlay, cleanup) = makeHarness(engine: StreamReadingEngine(), startDelay: 0)
        defer { cleanup() }
        controller.handle(.start)
        try await waitForMicrophone(controller)
        let first = try XCTUnwrap(capture.meter)
        XCTAssertTrue(overlay.meter === first)

        controller.handle(.cancel)
        XCTAssertEqual(overlay.hideCount, 1)
        controller.handle(.start)
        try await waitForMicrophone(controller)
        let second = try XCTUnwrap(capture.meter)
        XCTAssertFalse(second === first)
        XCTAssertTrue(overlay.meter === second)
        controller.handle(.cancel)
        XCTAssertFalse(overlay.shown.contains(.completed))
    }

    @MainActor func testClipboardFallbackDoesNotSignalInsertion() async throws {
        let (controller, _, _, overlay, cleanup) = makeHarness(
            engine: FakeDictationEngine(result: .success("hello")), startDelay: 0,
            insertText: { _ in .onClipboard }
        )
        defer { cleanup() }
        controller.handle(.start)
        try await waitForMicrophone(controller)
        controller.handle(.finish(duration: 1))
        await controller.lastDelivery?.value
        XCTAssertEqual(overlay.shown.last, .message("Copied. Allow Accessibility to paste."))
        XCTAssertFalse(overlay.shown.contains(.completed))
    }

    @MainActor func testStalledTranscriptionTimesOutAndUnlocksDictation() async throws {
        let engine = FakeDictationEngine(hang: true)
        let (controller, _, _, overlay, cleanup) = makeHarness(engine: engine, startDelay: 0.01, finishTimeout: 0.1)
        defer { cleanup() }

        controller.handle(.start)
        try await Task.sleep(nanoseconds: 60_000_000)
        controller.handle(.finish(duration: 1.0))
        try await Task.sleep(nanoseconds: 250_000_000)

        XCTAssertFalse(controller.finishing, "Timeout must clear finishing so dictation is not permanently locked.")
        XCTAssertEqual(overlay.shown.last, .error("Transcription timed out."))
        XCTAssertTrue(engine.wasCancelled)

        // A subsequent dictation works again.
        engine.hang = false
        engine.result = .success("recovered")
        controller.handle(.start)
        try await Task.sleep(nanoseconds: 60_000_000)
        controller.handle(.finish(duration: 0.8))
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(controller.store.all().map(\.text), ["Recovered"])
    }

    @MainActor func testDisablingDictationWhileFinishingCancelsAndResets() async throws {
        let engine = FakeDictationEngine(hang: true)
        let (controller, _, _, overlay, cleanup) = makeHarness(engine: engine, startDelay: 0.01, finishTimeout: 10)
        defer { cleanup() }

        controller.handle(.start)
        try await waitForMicrophone(controller)
        // The engine records a cancel only once it is transcribing.
        let deadline = Date().addingTimeInterval(2)
        while engine.transcribeCount == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        controller.handle(.finish(duration: 1.0))
        XCTAssertTrue(controller.finishing)

        controller.setActive(false)
        while controller.finishing || !engine.wasCancelled, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(controller.finishing)
        XCTAssertTrue(overlay.hideCount >= 1)
        XCTAssertTrue(engine.wasCancelled)
    }

    @MainActor func testAppSwitchDuringTranscriptionSavesToHistoryWithoutPasting() async throws {
        var activeApp = DictationController.TargetApp(pid: 100, bundleID: "com.apple.Notes")
        let engine = FakeDictationEngine(result: .success("important note"), delay: 0.08)
        var pasted: [String] = []
        let (controller, preferences, _, overlay, cleanup) = makeHarness(
            engine: engine, startDelay: 0,
            frontApp: { activeApp },
            insertText: { pasted.append($0); return .pasted }
        )
        defer { cleanup() }

        controller.handle(.start)
        try await waitForMicrophone(controller)
        controller.handle(.finish(duration: 1.5))
        // Switch app while transcribing.
        activeApp = .init(pid: 200, bundleID: "com.apple.Safari")
        await controller.lastDelivery?.value

        XCTAssertTrue(pasted.isEmpty, "Must not paste into a different app.")
        XCTAssertEqual(controller.store.all().map(\.text), ["important note"], "Non-empty transcript is saved to history.")
        XCTAssertEqual(overlay.shown.last, .message("Not pasted: app changed. Saved to dictation history."))

        // With retention .none, nothing is saved.
        preferences.dictationRetention = .none
        controller.deleteHistory()
        activeApp = .init(pid: 100, bundleID: "com.apple.Notes")
        controller.handle(.start)
        try await waitForMicrophone(controller)
        controller.handle(.finish(duration: 1.0))
        activeApp = .init(pid: 200, bundleID: "com.apple.Safari")
        await controller.lastDelivery?.value

        XCTAssertTrue(pasted.isEmpty, "Changing apps must also block pasting when history is off.")
        XCTAssertTrue(controller.store.all().isEmpty)
        XCTAssertEqual(overlay.shown.last, .message("Not pasted: the app in front changed."))
    }

    @MainActor func testAudioRouteChangeSurfacesError() async throws {
        let capture = FakeAudioCapture()
        let engine = StreamReadingEngine()
        let (controller, _, _, overlay, cleanup) = makeHarness(engine: engine, capture: capture, startDelay: 0.01)
        defer { cleanup() }

        controller.handle(.start)
        try await Task.sleep(nanoseconds: 60_000_000)
        capture.failStream(with: LauncherError("Audio input changed. Try again."))
        controller.handle(.finish(duration: 1.0))
        try await Task.sleep(nanoseconds: 120_000_000)

        XCTAssertEqual(overlay.shown.last, .error("Audio input changed. Try again."))
    }

    /// A click reaches the hotkey's monitors as a mouse event. Reading `keyCode` from one raises an
    /// exception, and an exception in a local monitor drops the click before any window gets it.
    @MainActor func testAMouseClickPassesThroughTheHotkeyAndCancelsAHold() throws {
        var outputs: [DictationHold.Output] = []
        let hotkey = DictationHotkey(isAppActive: { true }, isSecureInput: { false }) { outputs.append($0) }
        let rightCmdDown = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | DictationHotkey.rightCommandMask)
        for type in [NSEvent.EventType.leftMouseDown, .rightMouseDown, .otherMouseDown] {
            let click = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: [], timestamp: 1, windowNumber: 0,
                                                         context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            hotkey.handle(click)
        }
        XCTAssertTrue(outputs.isEmpty, "A click alone starts nothing")

        // ⌘-click during a hold is a chord: it cancels the recording.
        hotkey.handleEvent(type: .flagsChanged, keyCode: DictationHold.rightCommandKeyCode, modifierFlags: rightCmdDown, timestamp: 10)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: .command, timestamp: 10.1,
                                                     windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        hotkey.handle(click)
        XCTAssertEqual(outputs, [.start, .cancel])
    }

    @MainActor func testHotkeyIgnoresOtherModifiersAndSecureInput() {
        var outputs: [DictationHold.Output] = []
        var secure = false
        let hotkey = DictationHotkey(isAppActive: { false }, isSecureInput: { secure }) { outputs.append($0) }
        let rightCmdDown = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | DictationHotkey.rightCommandMask)

        // Shift held before Right Command must not start dictation.
        hotkey.handleEvent(type: .flagsChanged, keyCode: DictationHold.rightCommandKeyCode,
                           modifierFlags: rightCmdDown.union(.shift), timestamp: 10)
        XCTAssertTrue(outputs.isEmpty)

        // Left Command held before Right Command must not start dictation.
        let bothCmd = NSEvent.ModifierFlags(rawValue: rightCmdDown.rawValue | DictationHotkey.leftCommandMask)
        hotkey.handleEvent(type: .flagsChanged, keyCode: DictationHold.rightCommandKeyCode,
                           modifierFlags: bothCmd, timestamp: 11)
        XCTAssertTrue(outputs.isEmpty)

        // Caps Lock on does not block Right Command dictation.
        hotkey.handleEvent(type: .flagsChanged, keyCode: DictationHold.rightCommandKeyCode,
                           modifierFlags: rightCmdDown.union(.capsLock), timestamp: 12)
        hotkey.handleEvent(type: .flagsChanged, keyCode: DictationHold.rightCommandKeyCode,
                           modifierFlags: .capsLock, timestamp: 13)
        XCTAssertEqual(outputs, [.start, .finish(duration: 1)])
        outputs.removeAll()

        // Secure Input in another app prevents starting on Right Command.
        secure = true
        hotkey.handleEvent(type: .flagsChanged, keyCode: DictationHold.rightCommandKeyCode,
                           modifierFlags: rightCmdDown, timestamp: 14)
        XCTAssertTrue(outputs.isEmpty)

        // If Secure Input starts mid-hold and release is missed, watchRelease cancels instead of finishing.
        secure = false
        hotkey.handleEvent(type: .flagsChanged, keyCode: DictationHold.rightCommandKeyCode,
                           modifierFlags: rightCmdDown, timestamp: 15)
        secure = true
        hotkey.checkRelease(commandDown: false, now: 15.5)
        XCTAssertEqual(outputs, [.start, .cancel])
    }

    @MainActor private func waitForMicrophone(_ controller: DictationController) async throws {
        let until = Date().addingTimeInterval(2)
        while controller.recording?.session == nil, Date() < until { await Task.yield() }
        _ = try XCTUnwrap(controller.recording?.session)
    }

    @MainActor func testOneThousandConsecutiveCapturesWithFakeAudioAndNoClipboard() async throws {
        let engine = FakeDictationEngine(result: .success("hello"))
        var count = 0
        let (controller, preferences, capture, _, cleanup) = makeHarness(engine: engine, startDelay: 0, insertText: { text in
            if text == "Hello" { count += 1 }
            return .pasted
        })
        defer { cleanup() }
        preferences.dictationRetention = .none
        for _ in 0..<1000 {
            controller.handle(.start)
            try await waitForMicrophone(controller)
            controller.handle(.finish(duration: 1))
            await controller.lastDelivery?.value
        }
        XCTAssertEqual(capture.startCount, 1000)
        XCTAssertEqual(count, 1000)
        XCTAssertFalse(controller.finishing)
        XCTAssertTrue(controller.store.all().isEmpty)
    }

    @MainActor func testConsecutiveHoldsDoNotDropOrReorderResults() async throws {
        var pasted = [String]()
        let (controller, _, capture, overlay, cleanup) = makeHarness(engine: OutOfOrderEngine(), startDelay: 0,
            insertText: { pasted.append($0); return .pasted })
        defer { cleanup() }
        controller.handle(.start)
        try await waitForMicrophone(controller)
        controller.handle(.finish(duration: 1))
        controller.handle(.start)
        try await waitForMicrophone(controller)
        XCTAssertEqual(capture.startCount, 2)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(pasted.isEmpty, "Never post a paste while the next modifier is down.")
        XCTAssertEqual(overlay.shown.last, .recording)
        controller.handle(.finish(duration: 1))
        await controller.lastDelivery?.value
        XCTAssertEqual(pasted, ["First", "Second"])
        XCTAssertEqual(controller.store.all().map(\.text), ["Second", "First"])
        XCTAssertFalse(controller.finishing)
    }

    @MainActor func testNonCooperativeTaskCannotHoldUpTheDeadlineOrPasteLate() async throws {
        var pasted = [String]()
        let (controller, _, _, overlay, cleanup) = makeHarness(engine: OutOfOrderEngine(delay: 0.8), startDelay: 0,
            finishTimeout: 0.05, insertText: { pasted.append($0); return .pasted })
        defer { cleanup() }
        let start = Date()
        controller.handle(.start)
        try await waitForMicrophone(controller)
        controller.handle(.finish(duration: 1))
        await controller.lastDelivery?.value
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.6)
        XCTAssertEqual(overlay.shown.last, .error("Transcription timed out."))
        controller.handle(.start)
        try await waitForMicrophone(controller)
        controller.handle(.finish(duration: 1))
        await controller.lastDelivery?.value
        try await Task.sleep(nanoseconds: 850_000_000)
        XCTAssertEqual(pasted, ["Second"])
        XCTAssertFalse(controller.finishing)
    }

    @MainActor func testReleaseWhileStartingDoesNotFailSilently() {
        let (controller, _, _, overlay, cleanup) = makeHarness(engine: FakeDictationEngine(), startDelay: 3)
        defer { cleanup() }
        controller.handle(.start)
        controller.handle(.finish(duration: 0.3))
        XCTAssertEqual(overlay.shown.last, .error("Released before the microphone was ready."))
    }

    @MainActor func testToggleOnRightOptionIgnoresChordsAndCancelsOnEscape() {
        var outputs = [DictationHold.Output]()
        let hotkey = DictationHotkey(isAppActive: { true }, isSecureInput: { false }, key: .option, mode: .toggle) { outputs.append($0) }
        func tap(_ time: TimeInterval, chord: Bool = false) {
            hotkey.handleEvent(type: .flagsChanged, keyCode: 61, modifierFlags: .init(rawValue: 0x40), timestamp: time)
            if chord { hotkey.handleEvent(type: .keyDown, keyCode: 0, modifierFlags: [.option], timestamp: time) }
            hotkey.handleEvent(type: .flagsChanged, keyCode: 61, modifierFlags: [], timestamp: time + 0.125)
        }
        tap(1, chord: true)
        tap(2)
        tap(5)
        tap(6)
        hotkey.handleEvent(type: .keyDown, keyCode: 53, modifierFlags: [], timestamp: 8)
        XCTAssertEqual(outputs, [.start, .finish(duration: 3), .start, .cancel])
    }

    @MainActor func testRouteChangeWhilePreparingRestartsOnceAndIgnoresOldAttempt() async throws {
        let engine = FakeDictationEngine()
        engine.onPrepare = { try await Task.sleep(for: .seconds(30)) }
        let (controller, _, capture, overlay, cleanup) = makeHarness(engine: engine, startDelay: 0)
        defer { cleanup() }
        controller.handle(.start)
        try await waitForMicrophone(controller)
        let previous = try XCTUnwrap(capture.onInterruption)
        previous()
        let limit = Date().addingTimeInterval(2)
        while capture.startCount < 2, Date() < limit { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(capture.startCount, 2)
        try await waitForMicrophone(controller)
        previous()
        await Task.yield()
        XCTAssertEqual(controller.recording?.retries, 1)
        XCTAssertEqual(overlay.shown.last, .recording)
        XCTAssertEqual(engine.transcribeCount, 0)
        controller.handle(.cancel)
    }

    @MainActor func testRouteChangeRestartsOnlyTheActiveHold() async throws {
        let (controller, _, capture, _, cleanup) = makeHarness(engine: StreamReadingEngine(), startDelay: 0)
        defer { cleanup() }
        controller.handle(.start)
        try await waitForMicrophone(controller)
        capture.failStream(with: AudioCapture.Failure.routeChanged)
        let until = Date().addingTimeInterval(2)
        while capture.startCount < 2, Date() < until { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(capture.startCount, 2)
        controller.handle(.cancel)
        XCTAssertNil(controller.recording)
    }

    @MainActor func testNativeInsertionRespectsEditorSelectionAndReadOnlyState() {
        let editor = NSTextView(frame: .zero)
        editor.string = "Meet on Tuesday."
        editor.setSelectedRange(NSRange(location: 8, length: 7))
        XCTAssertEqual(DictationDestination.insertLocally("next\nFriday", in: editor, singleLine: true), .pasted)
        XCTAssertEqual(editor.string, "Meet on next Friday.")
        editor.isEditable = false
        XCTAssertEqual(DictationDestination.insertLocally("rejected", in: editor, singleLine: false), .failed)
        XCTAssertEqual(editor.string, "Meet on next Friday.")
    }

    func testConverterRefusesMidStreamFormatChangeBeforeCallingAVFoundation() throws {
        let source = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let changed = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let converter = try PCMConverter(from: source, to: source)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: changed, frameCapacity: 480))
        buffer.frameLength = 480
        XCTAssertThrowsError(try converter.convert(buffer)) { XCTAssertTrue($0 is AudioCapture.Failure) }
    }

    func testPCMConverterResamplesStereoFloatToMonoInt16() throws {
        guard #available(macOS 26, *) else { return }
        let source = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let target = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false))
        let converter = try PCMConverter(from: source, to: target)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 480))
        buffer.frameLength = 480
        let converted = try XCTUnwrap(converter.convert(buffer))
        XCTAssertEqual(converted.format, target)
        XCTAssertGreaterThan(converted.frameLength, 0)
    }
}

/// The first finalization ignores cancellation. Later calls complete immediately.
private actor OutOfOrderEngine: DictationEngine, DictationTranscribing {
    nonisolated let name = "slow"
    private let delay: TimeInterval
    private var calls = 0
    init(delay: TimeInterval = 0.1) { self.delay = delay }
    func prepare(status: @escaping @MainActor (String) -> Void) async throws {}
    func prepareSession(status: @escaping @MainActor (String) -> Void) async throws -> DictationTranscribing { self }
    func transcribe(_ audio: AsyncThrowingStream<AVAudioPCMBuffer, Error>, format: AVAudioFormat) async throws -> String {
        calls += 1
        let first = calls == 1
        for try await _ in audio {}
        if !first { return "second" }
        return await withCheckedContinuation { result in
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { result.resume(returning: "first") }
        }
    }
}

private final class FakeAudioCapture: AudioCapturing {
    var onInterruption: (() -> Void)?
    var onOpen: (() async -> Void)?
    var startCount = 0
    var stopCount = 0
    private(set) var meter: DictationMeter?
    private var continuation: AsyncThrowingStream<AVAudioPCMBuffer, Error>.Continuation?

    func start(meter: DictationMeter?) async throws -> (audio: AsyncThrowingStream<AVAudioPCMBuffer, Error>, format: AVAudioFormat) {
        self.meter = meter
        startCount += 1
        await onOpen?()
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: AVAudioPCMBuffer.self)
        self.continuation = continuation
        return (stream, format)
    }

    func stop() {
        stopCount += 1
        continuation?.finish()
        continuation = nil
    }

    func failStream(with error: Error) {
        continuation?.finish(throwing: error)
        continuation = nil
    }

    func emit(_ sample: Float) {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1)!
        buffer.frameLength = 1
        buffer.floatChannelData![0][0] = sample
        continuation?.yield(buffer)
    }
}

@MainActor
private final class FakeDictationOverlay: DictationOverlaying {
    var shown: [DictationOverlay.Phase] = []
    var hideCount = 0
    private(set) var meter: DictationMeter?
    func show(_ phase: DictationOverlay.Phase, meter: DictationMeter?) {
        self.meter = meter
        shown.append(phase)
    }
    func hide() { hideCount += 1 }
}

private final class FakeDictationEngine: DictationEngine, DictationTranscribing, @unchecked Sendable {
    let name = "fake-speech"
    var result: Result<String, Error>
    var hang: Bool
    var delay: TimeInterval
    var onPrepare: (() async throws -> Void)?
    var transcribeCount = 0
    var samples = [Float]()
    var wasCancelled = false

    init(result: Result<String, Error> = .success(""), hang: Bool = false, delay: TimeInterval = 0) {
        self.result = result; self.hang = hang; self.delay = delay
    }

    func prepare(status: @escaping @MainActor (String) -> Void) async throws {}

    func prepareSession(status: @escaping @MainActor (String) -> Void) async throws -> DictationTranscribing {
        try await onPrepare?()
        return self
    }
    func transcribe(_ audio: AsyncThrowingStream<AVAudioPCMBuffer, Error>, format: AVAudioFormat) async throws -> String {
        transcribeCount += 1
        do {
            for try await buffer in audio { samples.append(buffer.floatChannelData![0][0]) }
            if hang {
                try await Task.sleep(nanoseconds: 30_000_000_000)
            } else if delay > 0 {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            return try result.get()
        } catch is CancellationError {
            wasCancelled = true
            throw CancellationError()
        }
    }
}

private final class StreamReadingEngine: DictationEngine, DictationTranscribing, @unchecked Sendable {
    let name = "stream-reader"
    func prepare(status: @escaping @MainActor (String) -> Void) async throws {}
    func prepareSession(status: @escaping @MainActor (String) -> Void) async throws -> DictationTranscribing { self }
    func transcribe(_ audio: AsyncThrowingStream<AVAudioPCMBuffer, Error>, format: AVAudioFormat) async throws -> String {
        for try await _ in audio {}
        return ""
    }
}
