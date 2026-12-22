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

    init(base: TimeInterval = 300) { self.base = base }

    /// The wait doubles with each refusal, up to an hour.
    static func delay(refusals: Int, base: TimeInterval) -> TimeInterval {
        min(3600, base * pow(2, Double(min(max(refusals, 1), 5) - 1)))
    }

    /// Seconds until a connection may sign in again.
    var remaining: TimeInterval { lock.withLock { max(0, until.timeIntervalSinceNow) } }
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
        }
    }

    func accepted() { lock.withLock { refusals = 0; until = .distantPast } }

    /// The user asked for a try now. Another refusal still waits longer than the last.
    func open() { lock.withLock { until = .distantPast } }
}
