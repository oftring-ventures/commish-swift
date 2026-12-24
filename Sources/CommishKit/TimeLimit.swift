import Dispatch
import Foundation

/// When a send must have ended. Counted on a clock that nobody can set.
struct Deadline: Sendable {
    private let end: Double

    init(in seconds: TimeInterval) { end = Self.now + seconds }

    /// How many seconds are left. Zero or less when it has passed.
    var left: TimeInterval { end - Self.now }

    private static var now: Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }
}

/// Runs `work` and stops waiting for it after `seconds`, with ``AttestFailure/timedOut``.
/// A late result is dropped.
///
/// With `stopping`, the work is cancelled at the limit and when the caller is cancelled.
/// Apple's calls can't be stopped, so they go without it. Cancelling doesn't end the wait
/// for them either: a key Apple has just made or vouched for is worth keeping, and the
/// limit ends the wait anyway.
func withLimit<T: Sendable>(
    _ seconds: TimeInterval, stopping: Bool = false, _ work: @escaping @Sendable () async throws -> T
) async throws -> T {
    let work = Task { try await work() }
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<T, any Error>) in
            let first = FirstResult(waiter)
            let timer = Task {
                do { try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000)) } catch { return }
                first.take(.failure(AttestFailure.timedOut))
                if stopping { work.cancel() }
            }
            Task {
                let result = await work.result
                timer.cancel()
                first.take(result)
            }
        }
    } onCancel: {
        if stopping { work.cancel() }
    }
}

/// Hands the first result to whoever waits, and drops every later one.
private final class FirstResult<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var waiter: CheckedContinuation<T, any Error>?

    init(_ waiter: CheckedContinuation<T, any Error>) { self.waiter = waiter }

    func take(_ result: Result<T, any Error>) {
        lock.lock()
        let waiter = self.waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume(with: result)
    }
}
