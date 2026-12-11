import Foundation

/// An analyzer or network task may ignore cancellation. A task group would still wait for that
/// task at scope exit. Finish the stream instead; there is only one consumer, and late results
/// are discarded. The waiter holds no controller, editor or clipboard state.
enum DictationDeadline {
    static func value<T: Sendable>(of task: Task<T, Error>, within seconds: TimeInterval, message: String) async throws -> T {
        let (stream, end) = AsyncThrowingStream<T, Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let waiter = Task {
            do {
                let result = try await task.value
                end.yield(result)
                end.finish()
            } catch { end.finish(throwing: error) }
        }
        let timer = Task {
            try await Task.sleep(nanoseconds: UInt64(max(0.01, seconds) * 1_000_000_000))
            end.finish(throwing: LauncherError(message))
        }
        defer {
            end.finish()
            timer.cancel()
            waiter.cancel()
            task.cancel()
        }
        var next = stream.makeAsyncIterator()
        guard let result = try await next.next() else { throw CancellationError() }
        try Task.checkCancellation()
        return result
    }
}
