import Foundation

/// Lets one piece of work run at a time, in the order asked. An actor alone does not do
/// this: it takes the next call whenever the current one waits for something.
actor Turns {
    private var isTaken = false
    private var waiting: [(id: UUID, turn: CheckedContinuation<Void, any Error>)] = []

    /// How many calls wait for their turn.
    var line: Int { waiting.count }

    func take<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
        try await wait()
        defer { pass() }
        return try await work()
    }

    private func wait() async throws {
        // A call cancelled later is taken out of the line by `leave`, which can only run
        // once this function has put it there.
        try Task.checkCancellation()
        guard isTaken else {
            isTaken = true
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (turn: CheckedContinuation<Void, any Error>) in
                waiting.append((id: id, turn: turn))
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
