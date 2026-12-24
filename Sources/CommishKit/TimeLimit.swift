import Foundation

/// Runs `work` and stops waiting for it after `seconds`, with ``AttestFailure/timedOut``.
///
/// Apple's calls can't be stopped, so the work goes on and its late result is dropped.
/// Cancelling doesn't end the wait either: a key Apple has just made or vouched for is
/// worth keeping, and the limit ends the wait anyway.
func withLimit<T: Sendable>(
    _ seconds: TimeInterval, _ work: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<T, any Error>) in
        let first = FirstResult(waiter)
        let timer = Task {
            do { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) } catch { return }
            first.take(.failure(AttestFailure.timedOut))
        }
        Task {
            let result: Result<T, any Error>
            do { result = .success(try await work()) } catch { result = .failure(error) }
            timer.cancel()
            first.take(result)
        }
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
