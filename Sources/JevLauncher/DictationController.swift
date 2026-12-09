import AppKit
import AVFoundation
import Combine
import LauncherCore

/// Hold Right Command to dictate into the front app. Audio stays in memory on this Mac;
/// only the text is kept, and only as long as the retention setting allows.
@MainActor
final class DictationController: ObservableObject {
    struct TargetApp: Equatable {
        let pid: pid_t
        let bundleID: String?
    }

    nonisolated static let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(AppIdentity.name + "/Dictation", isDirectory: true)
    nonisolated static let defaultFinishTimeout: TimeInterval = 30

    let store: TranscriptStore
    @Published private(set) var preparing: String?
    private let preferences: Preferences
    private let model: LauncherModel
    private let engine: DictationEngine?
    private let capture: AudioCapturing
    private let overlay: DictationOverlaying
    private let speakers: SpeakerGuard?
    private let startDelay: TimeInterval
    private let finishTimeout: TimeInterval
    private let insertText: (String) -> TextInserter.Outcome
    private let frontmostApp: () -> TargetApp?
    private let isTrusted: () -> Bool
    private let micAuthorization: () -> AVAuthorizationStatus
    private let requestMicAccess: (@escaping @Sendable (Bool) -> Void) -> Void
    private lazy var hotkey = DictationHotkey { [weak self] in self?.handle($0) }
    private var holdGeneration: UInt64 = 0
    private var startTask: Task<Void, Never>?
    private var session: Task<String, Error>?
    private var finishTask: Task<Void, Never>?
    private var prepareTask: Task<Void, Never>?
    private var target: TargetApp?
    /// A transcript is being made or pasted.
    private(set) var finishing = false
    /// Why a hold did not record. Shown on release, so a chord such as ⌘C shows nothing.
    private var refusal: String?
    private var observers: Set<AnyCancellable> = []
    /// Dictation waits while the launcher is open, because the launcher may be listening.
    var canStart: () -> Bool = { true }

    init(preferences: Preferences, model: LauncherModel, folder: URL = DictationController.folder,
         engine: DictationEngine? = DictationEngines.make(),
         capture: AudioCapturing = AudioCapture(),
         overlay: DictationOverlaying? = nil,
         muteSpeakers: Bool = true,
         startDelay: TimeInterval = DictationHold.minimumHold,
         finishTimeout: TimeInterval = DictationController.defaultFinishTimeout,
         insertText: (@MainActor (String) -> TextInserter.Outcome)? = nil,
         frontmostApp: @escaping () -> TargetApp? = {
             NSWorkspace.shared.frontmostApplication.map { TargetApp(pid: $0.processIdentifier, bundleID: $0.bundleIdentifier) }
         },
         isTrusted: (@MainActor () -> Bool)? = nil,
         micAuthorization: @escaping () -> AVAuthorizationStatus = { AVCaptureDevice.authorizationStatus(for: .audio) },
         requestMicAccess: @escaping (@escaping @Sendable (Bool) -> Void) -> Void = {
             AVCaptureDevice.requestAccess(for: .audio, completionHandler: $0)
         }) {
        self.preferences = preferences; self.model = model; self.engine = engine
        self.capture = capture
        self.overlay = overlay ?? DictationOverlay()
        self.speakers = muteSpeakers ? SpeakerGuard() : nil
        self.startDelay = startDelay
        self.finishTimeout = finishTimeout
        self.insertText = insertText ?? { TextInserter.insert($0) }
        self.frontmostApp = frontmostApp
        self.isTrusted = isTrusted ?? { NSApp.isActive || AXIsProcessTrusted() }
        self.micAuthorization = micAuthorization
        self.requestMicAccess = requestMicAccess
        store = TranscriptStore(folder: folder)
    }

    /// Follows the Settings switch and the retention choice.
    func start() {
        store.prune(preferences.dictationRetention)
        preferences.$dictationEnabled.removeDuplicates().sink { [weak self] enabled in
            Task { @MainActor in self?.setActive(enabled) }
        }.store(in: &observers)
        preferences.$dictationRetention.dropFirst().sink { [weak self] retention in self?.store.prune(retention) }.store(in: &observers)
    }

    func setActive(_ enabled: Bool) {
        guard enabled, engine != nil else {
            hotkey.stop()
            holdGeneration &+= 1
            refusal = nil
            startTask?.cancel(); startTask = nil
            speakers?.release()
            capture.stop()
            session?.cancel(); session = nil
            finishTask?.cancel(); finishTask = nil
            prepareTask?.cancel(); prepareTask = nil
            finishing = false
            overlay.hide()
            return
        }
        hotkey.start()
        prepareModel()
    }

    /// Downloads the language model ahead of the first dictation.
    func prepareModel() {
        guard let engine else { return }
        prepareTask?.cancel()
        prepareTask = Task { @MainActor [weak self] in
            do {
                try await engine.prepare { self?.preparing = $0 }
                guard !Task.isCancelled else { return }
                self?.preparing = nil
            } catch is CancellationError {
            } catch {
                self?.preparing = error.localizedDescription
            }
        }
    }

    func deleteHistory() {
        store.deleteAll()
        objectWillChange.send()
    }

    func handle(_ output: DictationHold.Output) {
        switch output {
        case .start: begin()
        case .cancel: cancel()
        case .finish(let duration): finish(duration: duration)
        }
    }

    private func begin() {
        // One dictation at a time, so a new hold cannot restore the clipboard or pill of the last one.
        guard let engine, canStart(), !finishing else { return }
        // Without Accessibility, keys in other apps are not seen, so a chord such as ⌘C would look like a hold.
        guard isTrusted() else { refusal = "Allow Accessibility in Settings › Voice."; return }
        switch micAuthorization() {
        case .authorized, .notDetermined: break
        default:
            refusal = "Allow the microphone in Settings › Voice."
            return
        }
        holdGeneration &+= 1
        let generation = holdGeneration
        target = frontmostApp()
        startTask?.cancel()
        // Wait past `minimumHold` before opening the mic or showing the pill, so shortcuts such as ⌘C
        // never flash the pill, switch Bluetooth headsets to HFP, or spin up SpeechAnalyzer.
        startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if self.startDelay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(self.startDelay * 1_000_000_000))
            }
            guard !Task.isCancelled, self.holdGeneration == generation, self.canStart(), !self.finishing else { return }
            switch self.micAuthorization() {
            case .authorized: break
            case .notDetermined:
                self.requestMicAccess { _ in }
                return
            default:
                self.refusal = "Allow the microphone in Settings › Voice."
                return
            }
            do {
                let (audio, format) = try await self.capture.start()
                guard !Task.isCancelled, self.holdGeneration == generation, self.canStart(), !self.finishing else {
                    self.capture.stop()
                    return
                }
                self.speakers?.engage()
                self.session = Task { [weak self] in
                    try await engine.transcribe(audio, format: format) { status in
                        guard let self, self.holdGeneration == generation || self.finishing else { return }
                        self.overlay.show(.status(status))
                    }
                }
                self.overlay.show(.recording)
                self.startTask = nil
            } catch is CancellationError {
                return
            } catch {
                guard self.holdGeneration == generation else { return }
                self.refusal = error.localizedDescription
            }
        }
    }

    private func cancel() {
        holdGeneration &+= 1
        refusal = nil
        startTask?.cancel()
        startTask = nil
        speakers?.release()
        // Nothing records, so the pill of a dictation still transcribing stays.
        let hadSession = session != nil
        capture.stop()
        session?.cancel()
        session = nil
        if hadSession { overlay.hide() }
    }

    private func finish(duration: TimeInterval) {
        holdGeneration &+= 1
        startTask?.cancel()
        startTask = nil
        speakers?.release()
        capture.stop()
        if let refusal {
            self.refusal = nil
            overlay.show(.error(refusal))
            return
        }
        guard let session, let engine else { return }
        self.session = nil
        // The launcher opened during the hold, such as with ⌘Space: a shortcut, not dictation.
        guard canStart() else { session.cancel(); overlay.hide(); return }
        finishing = true
        overlay.show(.transcribing)
        let target = self.target
        let timeout = self.finishTimeout
        finishTask?.cancel()
        finishTask = Task { @MainActor [weak self] in
            defer {
                self?.finishing = false
                self?.finishTask = nil
            }
            guard let self else { return }
            do {
                let raw = try await Self.awaitWithTimeout(session, seconds: timeout)
                // Another app came forward, as after ⌘Tab, whose Tab key the monitors do not see.
                // Checked before AI clean-up and again before the paste, so text never goes to the wrong app.
                guard self.isFront(target) else {
                    self.notPasted(raw, duration: duration, target: target?.bundleID, engineName: engine.name)
                    return
                }
                let cleaned = await self.model.cleanDictation(raw)
                guard !cleaned.text.isEmpty else { self.overlay.show(.message("No speech heard.")); return }
                let engineName = engine.name + (cleaned.usedAIWriting ? AIWritingStorageKeys.transcriptEngineSuffix : "")
                guard self.isFront(target) else {
                    self.notPasted(cleaned.text, duration: duration, target: target?.bundleID, engineName: engineName)
                    return
                }
                switch self.insertText(cleaned.text) {
                case .pasted: self.overlay.hide()
                case .onClipboard: self.overlay.show(.message("Copied. Allow Accessibility to paste."))
                }
                self.saveTranscript(cleaned.text, duration: duration, target: target?.bundleID, engineName: engineName)
            } catch is CancellationError {
                self.overlay.hide()
            } catch {
                self.overlay.show(.error(error.localizedDescription))
            }
        }
    }

    private static func awaitWithTimeout(_ session: Task<String, Error>, seconds: TimeInterval) async throws -> String {
        try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask { try await session.value }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(max(seconds, 0.05) * 1_000_000_000))
                    session.cancel()
                    throw LauncherError("Transcription timed out.")
                }
                defer { group.cancelAll() }
                guard let first = try await group.next() else { throw CancellationError() }
                return first
            }
        } onCancel: {
            session.cancel()
        }
    }

    private func isFront(_ target: TargetApp?) -> Bool {
        guard canStart(), let target, let front = frontmostApp() else { return false }
        return front.pid == target.pid
    }

    private func saveTranscript(_ text: String, duration: TimeInterval, target: String?, engineName: String) {
        let entry = Transcript(text: text, date: Date(), duration: duration, target: target, engine: engineName)
        try? store.append(entry, retention: preferences.dictationRetention)
        store.prune(preferences.dictationRetention)
    }

    /// Refuses to paste into a different app, but keeps non-empty speech in Dictation History
    /// (when retention allows) so switching apps during transcription does not lose a long dictation.
    private func notPasted(_ text: String, duration: TimeInterval, target: String?, engineName: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { overlay.hide(); return }
        if preferences.dictationRetention != .none {
            saveTranscript(trimmed, duration: duration, target: target, engineName: engineName)
            overlay.show(.message("Not pasted: app changed. Saved to dictation history."))
        } else {
            overlay.show(.message("Not pasted: the app in front changed."))
        }
    }
}
