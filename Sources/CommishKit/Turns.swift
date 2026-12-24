import Foundation

/// Lets one piece of work run at a time, in the order asked. An actor alone does not do
/// this: it takes the next call whenever the current one waits for something.
actor Turns {
    private var isTaken = false
    private var waiting: [(id: UUID, turn: CheckedContinuation<Void, any Error>)] = []

    func take<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
        try await wait()
        defer { pass() }
        return try await work()
    }

    private func wait() async throws {
        guard isTaken else {
            isTaken = true
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (turn: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    turn.resume(throwing: CancellationError())
                } else {
                    waiting.append((id: id, turn: turn))
                }
            }
        } onCancel: {
            Task { await self.leave(id) }
        }
    }

    private func pass() {
        if waiting.isEmpty {
            isTaken = false
        } else {
            waiting.removeFirst().turn.resume()
        }
    }

    /// A cancelled call stops waiting. One that has its turn already is left alone.
    private func leave(_ id: UUID) {
        guard let place = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: place).turn.resume(throwing: CancellationError())
    }
}
