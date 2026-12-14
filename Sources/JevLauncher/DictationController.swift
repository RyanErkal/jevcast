import AppKit
import AVFoundation
import Combine
import LauncherCore
import Speech

/// A capture owns only the microphone. Releasing it hands an immutable destination and a
/// transcription task to the delivery queue. A slow finish never owns the next capture.
@MainActor
final class DictationController: ObservableObject {
    struct TargetApp: Equatable {
        let pid: pid_t
        let bundleID: String?
    }

    nonisolated static let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(AppIdentity.name + "/Dictation", isDirectory: true)
    nonisolated static let defaultFinishTimeout: TimeInterval = 12
    private static let settingsKey = "dictationOptions"
    let store: TranscriptStore
    @Published private(set) var preparing: String?
    @Published var options: DictationOptions {
        didSet {
            if let data = try? JSONEncoder().encode(options) { defaults.set(data, forKey: Self.settingsKey) }
            guard preferences.dictationEnabled else { return }
            hotkey.start(key: options.key, mode: options.mode)
            if options.language != oldValue.language { prepareModel() }
        }
    }

    let preferences: Preferences
    let model: LauncherModel
    private let defaults: UserDefaults
    private let engine: DictationEngine?
    private let capture: AudioCapturing
    let overlay: DictationOverlaying
    private let speakers: SpeakerGuard?
    private let startDelay: TimeInterval
    let finishTimeout: TimeInterval
    let insertText: (String) -> TextInserter.Outcome
    let frontmostApp: () -> TargetApp?
    private let simulated: Bool
    private let isTrusted: () -> Bool
    private let micAuthorization: () -> AVAuthorizationStatus
    private let requestMicAccess: (@escaping @Sendable (Bool) -> Void) -> Void
    private lazy var hotkey = DictationHotkey { [weak self] in self?.handle($0) }
    private var observers: Set<AnyCancellable> = []
    private var startTask: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var prepareTask: Task<Void, Never>?
    private var refusal: String?
    private(set) var recording: Recording?

    /// These tasks own no capture resources. They expire independently and deliver in release order.
    var deliveries: [UUID: Task<Void, Never>] = [:]
    var lastDelivery: Task<Void, Never>?
    var lastPaste: TimeInterval = 0
    var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    var notices: [DeliveryNotice] = []
    var finishing: Bool { !deliveries.isEmpty }

    @MainActor final class Recording {
        let destination: DictationDestination
        let options: DictationOptions
        var session: Task<String, Error>?
        var partial = ""
        var prefix = ""
        var retries = 0
        var pillVisible = false
        init(_ destination: DictationDestination, options: DictationOptions) {
            self.destination = destination
            self.options = options
        }
        var recovered: String { (prefix + partial).trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    init(preferences: Preferences, model: LauncherModel, folder: URL = DictationController.folder,
         engine: DictationEngine? = DictationEngines.make(), capture: AudioCapturing = AudioCapture(),
         overlay: DictationOverlaying? = nil, muteSpeakers: Bool = true,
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
         }, defaults: UserDefaults = .standard) {
        self.preferences = preferences; self.model = model; self.engine = engine
        self.capture = capture
        self.overlay = overlay ?? DictationOverlay()
        self.speakers = muteSpeakers ? SpeakerGuard() : nil
        self.startDelay = startDelay
        self.finishTimeout = finishTimeout
        self.insertText = insertText ?? { TextInserter.insert($0) }
        self.simulated = insertText != nil
        self.frontmostApp = frontmostApp
        self.isTrusted = isTrusted ?? { AXIsProcessTrusted() }
        self.micAuthorization = micAuthorization
        self.requestMicAccess = requestMicAccess
        self.defaults = defaults
        let stored = UISnapshots.directory == nil ? defaults.data(forKey: Self.settingsKey) : nil
        options = stored.flatMap { try? JSONDecoder().decode(DictationOptions.self, from: $0) } ?? .init()
        store = TranscriptStore(folder: folder)
    }

    func start() {
        store.prune(preferences.dictationRetention)
        preferences.$dictationEnabled.removeDuplicates().sink { [weak self] enabled in
            Task { @MainActor in self?.setActive(enabled) }
        }.store(in: &observers)
        preferences.$dictationRetention.dropFirst().sink { [weak self] retention in self?.store.prune(retention) }.store(in: &observers)
        let events = NSWorkspace.shared.notificationCenter
        events.publisher(for: NSWorkspace.willSleepNotification)
            .merge(with: events.publisher(for: NSWorkspace.sessionDidResignActiveNotification)).sink { [weak self] _ in
            Task { @MainActor in self?.setActive(false) }
        }.store(in: &observers)
        events.publisher(for: NSWorkspace.didWakeNotification)
            .merge(with: events.publisher(for: NSWorkspace.sessionDidBecomeActiveNotification)).sink { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.setActive(self.preferences.dictationEnabled)
            }
        }.store(in: &observers)
    }

    func setActive(_ enabled: Bool) {
        guard enabled, engine != nil else {
            hotkey.stop()
            cancel()
            for work in deliveries.values { work.cancel() }
            deliveries.removeAll()
            notices.removeAll()
            lastDelivery = nil
            prepareTask?.cancel(); prepareTask = nil
            preparing = nil
            overlay.hide()
            return
        }
        hotkey.start(key: options.key, mode: options.mode)
        prepareModel()
    }

    private func configuredEngine(for current: Recording? = nil) -> DictationEngine? {
        if #available(macOS 26, *), let engine = engine as? AppleSpeechEngine {
            return AppleSpeechEngine(settings: current?.options ?? options, cache: engine.cache) { [weak current] text in
                current?.partial = text
            }
        }
        return engine
    }

    func prepareModel() {
        guard let engine = configuredEngine() else { return }
        prepareTask?.cancel()
        prepareTask = Task { @MainActor [weak self] in
            do {
                try await engine.prepare { if !Task.isCancelled { self?.preparing = $0 } }
                guard !Task.isCancelled else { return }
                self?.preparing = nil
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { self?.preparing = error.localizedDescription }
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
        let pressed = ContinuousClock.now
        if recording != nil { cancel() }
        refusal = nil
        guard deliveries.count < 4 else { refuse("Four dictations are finishing. Try again shortly."); return }
        guard let destination = DictationDestination(app: frontmostApp(), simulated: simulated) else {
            refuse("Choose an editable text field to dictate."); return
        }
        guard destination.isLocal || isTrusted() else { refuse("Allow Accessibility in Settings › Voice."); return }
        guard engine != nil else { refuse("On-device dictation is unavailable."); return }
        let current = Recording(destination, options: options)
        recording = current
        startCapture(current, after: pressed + .seconds(options.mode == .toggle ? 0 : startDelay))
    }

    /// With immediate start, only an already authorised microphone can run during the
    /// shortcut window. The audio stream buffers in memory until the hold qualifies.
    private func startCapture(_ current: Recording, after deadline: ContinuousClock.Instant) {
        startTask = Task { @MainActor [weak self, current] in
            guard let self, self.recording === current, !Task.isCancelled else { return }
            let launcherListening = current.destination.isLocal && (self.model.speech.isListening || self.model.speech.isStarting)
            let early = !launcherListening && current.retries == 0 && current.options.mode == .hold &&
                self.preferences.dictationImmediateStart && self.micAuthorization() == .authorized
            if !early && deadline > .now { try? await Task.sleep(until: deadline, clock: .continuous) }
            guard self.recording === current, !Task.isCancelled else { return }
            switch self.micAuthorization() {
            case .authorized: break
            case .notDetermined:
                self.requestMicAccess { _ in }
                self.failed(current, message: "Allow the microphone, then dictate again.")
                return
            default:
                self.failed(current, message: "Allow the microphone in Settings › Voice.")
                return
            }
            guard let engine = self.configuredEngine(for: current) else { return }
            let timing = PerformanceTrace.start("DictationStart")
            defer { PerformanceTrace.end("DictationStart", timing) }
            if launcherListening { self.model.pauseListening() }
            if current.retries == 0 { current.destination.identifyField() }
            let attempt = current.retries
            self.capture.onInterruption = { [weak self, weak current] in
                Task { @MainActor [weak self, weak current] in
                    if deadline > .now { try? await Task.sleep(until: deadline, clock: .continuous) }
                    guard let self, let current, self.recording === current, current.retries == attempt else { return }
                    self.interrupted(current, error: AudioCapture.Failure.routeChanged)
                }
            }
            let preparation = Task(priority: .userInitiated) { [weak self, weak current] in
                try await engine.prepareSession { [weak self, weak current] status in
                    guard !Task.isCancelled, deadline <= .now, let current, current.retries == attempt, self?.recording === current else { return }
                    self?.overlay.show(.status(status))
                }
            }
            let meter = DictationMeter()
            // start() queues the microphone before yielding the main actor to the panel.
            self.watchdog = Task { @MainActor [weak self] in
                if deadline > .now { try? await Task.sleep(until: deadline, clock: .continuous) }
                guard !Task.isCancelled, self?.recording === current else { return }
                self?.speakers?.engage()
                current.pillVisible = true
                if current.retries == 0 { self?.overlay.show(.starting) }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled, let self, self.recording === current else { return }
                self.failed(current, message: "The microphone did not start. Try again.")
            }
            do {
                let (audio, format) = try await self.capture.start(meter: meter)
                guard !Task.isCancelled, self.recording === current else { preparation.cancel(); return }
                self.watchdog?.cancel(); self.watchdog = nil
                self.startTask = nil
                let buffering = deadline > .now
                if !buffering { self.showRecording(current, meter: meter) }
                current.session = Task { @MainActor [weak self, weak current] in
                    defer { preparation.cancel() }
                    if buffering { try await Task.sleep(until: deadline, clock: .continuous) }
                    try Task.checkCancellation()
                    // A qualifying release may already have handed this stream to delivery.
                    if buffering, let current, self?.recording === current {
                        self?.showRecording(current, meter: meter)
                    }
                    do {
                        let prepared = try await withTaskCancellationHandler {
                            try await preparation.value
                        } onCancel: { preparation.cancel() }
                        try Task.checkCancellation()
                        return try await prepared.transcribe(audio, format: format)
                    } catch {
                        if let self, let current, self.recording === current, current.retries == attempt, !Task.isCancelled {
                            self.interrupted(current, error: error)
                        }
                        throw error
                    }
                }
            } catch {
                preparation.cancel()
                if deadline > .now { try? await Task.sleep(until: deadline, clock: .continuous) }
                guard !Task.isCancelled, self.recording === current else { return }
                self.interrupted(current, error: error)
            }
        }
    }

    private func showRecording(_ current: Recording, meter: DictationMeter) {
        speakers?.engage()
        current.pillVisible = true
        overlay.show(.recording, meter: meter)
    }

    private func interrupted(_ current: Recording, error: Error) {
        if error is AudioCapture.Failure, current.retries < 2 {
            current.retries += 1
            watchdog?.cancel(); watchdog = nil
            startTask?.cancel(); startTask = nil
            current.session?.cancel()
            capture.stop()
            if !current.partial.isEmpty { current.prefix += current.partial + " "; current.partial = "" }
            current.session = nil
            speakers?.release()
            overlay.show(.starting)
            startCapture(current, after: .now + .milliseconds(250))
        } else {
            failed(current, message: error.localizedDescription)
        }
    }

    /// A shortcut should never flash an error for a permission it did not need.
    private func refuse(_ message: String) {
        if options.mode == .toggle { hotkey.reset(); overlay.show(.error(message)) }
        else { refusal = message }
    }

    private func failed(_ current: Recording, message: String) {
        cancel()
        hotkey.reset()
        if current.recovered.isEmpty { overlay.show(.error(message)) }
        else { overlay.offerCopy(current.recovered, message: message + " Copy partial text.") }
    }

    private func releaseCapture() {
        startTask?.cancel(); startTask = nil
        watchdog?.cancel(); watchdog = nil
        speakers?.release()
        capture.stop()
        recording = nil
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func cancel() {
        refusal = nil
        guard let current = recording else { return }
        current.session?.cancel()
        let visible = current.pillVisible
        releaseCapture()
        if !finishing, !notices.isEmpty { presentDeliveryNotices() }
        else if visible { overlay.hide() }
    }

    private func finish(duration: TimeInterval) {
        if let refusal { self.refusal = nil; overlay.show(.error(refusal)); return }
        guard let current = recording else { return }
        releaseCapture()
        guard let session = current.session, let engine else {
            if current.recovered.isEmpty { overlay.show(.error("Released before the microphone was ready.")) }
            else { overlay.offerCopy(current.recovered, message: "Recording interrupted. Copy partial text.") }
            return
        }
        overlay.show(.transcribing)
        enqueue(current, session: session, duration: duration, engineName: engine.name)
    }
}
