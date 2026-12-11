import AppKit
import LauncherCore

/// A single pending main-queue probe even if the UI hangs for hours. No user text or paths.
final class AppHealth: @unchecked Sendable {
    private static let shared = AppHealth()
    private let queue = DispatchQueue(label: AppIdentity.bundleID + ".health", qos: .utility)
    private let timer: DispatchSourceTimer
    private static let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(AppIdentity.name).appendingPathComponent("Diagnostics")
    private struct Sample: Codable {
        let at: Date
        let stage: String
        let milliseconds: Int
        let peakMemoryMiB: Int
    }
    // Confined to queue, including the timer handler.
    private var pending: TimeInterval?
    private var reported = false
    private var enabled = false
    private var samples: [Sample] = []
    private var lastWrite: TimeInterval = 0
    private var lastMemory: TimeInterval = 0
    private init() { timer = DispatchSource.makeTimerSource(queue: queue) }

    static func start() {
        let health = shared
        health.queue.async {
            guard !health.enabled else { return }
            health.enabled = true
            if Bundle.main.bundleIdentifier == AppIdentity.bundleID, Bundle.main.bundleURL.pathExtension == "app" {
                let observer = Process()
                observer.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/jevcast-runner")
                observer.arguments = ["--observe-app-exit"]
                do { try observer.run() } catch { health.record("ObserverUnavailable", ms: 0) }
            }
            if let data = try? AppRecovery.timings(in: directory),
               let old = try? JSONDecoder().decode([Sample].self, from: data) {
                health.samples = Array(old.suffix(199))
            }
            health.record("Launch", ms: 0)
            health.timer.setEventHandler { health.check() }
            health.timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
            health.timer.resume()
        }
    }

    @MainActor static func reveal() { NSWorkspace.shared.open(directory) }

    static func slow(_ stage: StaticString, milliseconds: Double) {
        shared.queue.async {
            if shared.enabled { shared.record(String(describing: stage), ms: Int(milliseconds)) }
        }
    }

    private func check() {
        let now = ProcessInfo.processInfo.systemUptime
        if let pending {
            if !reported, now - pending >= 2 {
                reported = true
                record("UIStall", ms: Int((now - pending) * 1000))
            }
        } else {
            pending = now
            DispatchQueue.main.async { [self] in
                let elapsed = ProcessInfo.processInfo.systemUptime - now
                queue.async { [self] in
                    if elapsed > 0.25 { record(reported ? "UIRecovered" : "UIDelay", ms: Int(elapsed * 1000)) }
                    pending = nil
                    reported = false
                }
            }
        }
        if now - lastMemory > 900 {
            lastMemory = now
            record("Memory", ms: 0)
        }
        if now - lastWrite >= 5 { flush() }
    }

    private var dirty = false
    private func record(_ stage: String, ms: Int) {
        var info = rusage()
        getrusage(RUSAGE_SELF, &info)
        samples.append(Sample(at: Date(), stage: stage, milliseconds: ms, peakMemoryMiB: Int(info.ru_maxrss) / 1_048_576))
        if samples.count > 200 { samples.removeFirst(samples.count - 200) }
        dirty = true
        if stage == "UIStall" { flush() }
    }

    private func flush() {
        guard dirty else { return }
        lastWrite = ProcessInfo.processInfo.systemUptime
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .deferredToDate
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try AppRecovery.saveTimings(encoder.encode(samples), in: Self.directory)
            dirty = false
        } catch { /* Diagnostics never block the app. */ }
    }
}
