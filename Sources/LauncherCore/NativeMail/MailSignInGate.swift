import Foundation

/// One account's limit on signing in after its server said it is too busy. All of the account's
/// IMAP connections share it, so sync, IDLE, queued changes, and draft saves cannot each ask
/// again on their own: until the wait ends they fail at once, without a connection.
final class MailSignInGate: @unchecked Sendable {
    private let lock = NSLock()
    private let base: TimeInterval
    private var refusals = 0
    private var until = Date.distantPast
    private var reason = ""
    /// Where the wait is kept, so a restart does not end it. Nil keeps it in memory only.
    private let file: URL?
    private struct Saved: Codable { var refusals: Int; var until: Date; var reason: String }

    init(base: TimeInterval = 300, file: URL? = nil) {
        self.base = base
        self.file = file
        guard let file, let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return }
        refusals = saved.refusals
        reason = saved.reason
        // A clock that was set back must not stretch the wait past its longest.
        until = min(saved.until, Date().addingTimeInterval(3600))
    }

    /// Called with the lock held. A wait that cannot be saved still holds until Jevcast quits.
    private func save() {
        guard let file else { return }
        guard refusals > 0 else { try? FileManager.default.removeItem(at: file); return }
        guard let data = try? JSONEncoder().encode(Saved(refusals: refusals, until: until, reason: reason)) else { return }
        try? NativeMailStore.makeFolder(file.deletingLastPathComponent())
        try? data.write(to: file, options: .atomic)
        chmod(file.path, 0o600)
    }

    /// The wait doubles with each refusal, up to an hour.
    static func delay(refusals: Int, base: TimeInterval) -> TimeInterval {
        min(3600, base * pow(2, Double(min(max(refusals, 1), 5) - 1)))
    }

    /// Seconds until a connection may sign in again.
    var remaining: TimeInterval { lock.withLock { max(0, until.timeIntervalSinceNow) } }
    /// When a connection may sign in again, or nil when it may now.
    var nextTry: Date? { lock.withLock { until > Date() ? until : nil } }
    /// The server refused last time, whether or not the wait is over.
    var isLimited: Bool { lock.withLock { refusals > 0 } }

    func check() throws {
        let blocked = lock.withLock { until > Date() ? reason : nil }
        if let blocked { throw MailError.signInUnavailable(blocked) }
    }

    /// Connections that asked at the same moment count as one refusal.
    func refused(_ text: String) {
        lock.withLock {
            guard until <= Date() else { return }
            refusals += 1
            reason = text
            until = Date().addingTimeInterval(Self.delay(refusals: refusals, base: base))
            save()
        }
    }

    func accepted() {
        lock.withLock {
            guard refusals > 0 else { return }
            refusals = 0; until = .distantPast
            save()
        }
    }

    /// The user asked for a try now. Another refusal still waits longer than the last.
    func open() { lock.withLock { until = .distantPast; save() } }
}
