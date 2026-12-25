import XCTest

@testable import CommishKit

/// Stands in for Commish: each code waits until the test answers it.
final class Answers: @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [String] = []
    private var ids: [String?] = []
    private var waiting: [CheckedContinuation<CodeResult, any Error>] = []
    private var stopped: [String] = []
    private var losesATry = false

    var codes: [String] { locked { sent } }
    /// Whom each code was sent for.
    var customers: [String?] { locked { ids } }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// The codes whose send was cancelled. They still wait for their answer.
    var cancelled: [String] { locked { stopped } }

    /// Every send from now on loses a try before its answer.
    func loseATry() { locked { losesATry = true } }

    func send(
        _ code: String, for customerID: String?, lost: @Sendable () -> Void
    ) async throws -> CodeResult {
        if locked({ losesATry }) { lost() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter in
                locked {
                    sent.append(code)
                    ids.append(customerID)
                    waiting.append(waiter)
                }
            }
        } onCancel: {
            locked { stopped.append(code) }
        }
    }

    func answer(_ result: Result<CodeResult, any Error>, file: StaticString = #filePath, line: UInt = #line) {
        guard let waiter = locked({ waiting.isEmpty ? nil : waiting.removeFirst() }) else {
            return XCTFail("No code waits for an answer.", file: file, line: line)
        }
        waiter.resume(with: result)
    }

    func fail(_ error: CommishError = .unavailable, file: StaticString = #filePath, line: UInt = #line) {
        answer(.failure(error), file: file, line: line)
    }
}

/// A connection that changes only when a test says so.
final class FakeConnection: ConnectionWatcher, @unchecked Sendable {
    private let lock = NSLock()
    private var isOn: Bool
    private var listeners: [Int: AsyncStream<Bool>.Continuation] = [:]
    private var count = 0

    init(isOn: Bool) { self.isOn = isOn }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    var isWatched: Bool { locked { !listeners.isEmpty } }

    func changes() -> AsyncStream<Bool> {
        AsyncStream { listener in
            let id = locked {
                count += 1
                listeners[count] = listener
                listener.yield(isOn)
                return count
            }
            listener.onTermination = { [weak self] _ in self?.drop(id) }
        }
    }

    private func drop(_ id: Int) { _ = locked { listeners.removeValue(forKey: id) } }

    func set(_ isOn: Bool) {
        let all = locked {
            self.isOn = isOn
            return Array(listeners.values)
        }
        for listener in all { listener.yield(isOn) }
    }
}

/// Pauses that end when the test says so.
final class Waits: @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [TimeInterval] = []
    private var ended = 0

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    var all: [TimeInterval] { locked { asked } }

    func wait(_ seconds: TimeInterval) async throws {
        let number = locked {
            asked.append(seconds)
            return asked.count
        }
        while locked({ ended }) < number { try await Task.sleep(nanoseconds: 1_000_000) }
    }

    /// Ends every pause asked for so far.
    func end() { locked { ended = asked.count } }
}

/// The codes the fields of one app share, with everything around them in a test's hands.
@MainActor
struct FakeApp {
    let state = State()
    let answers = Answers()
    let waits = Waits()
    /// How often a field waited for an answer. Ending them is ten seconds passing.
    let patience = Waits()
    let notes = Notes()
    let connection: FakeConnection
    let codes: CustomerCodes
    let said = Said()
    private let wake = Notification.Name("back in the app \(UUID())")

    @MainActor final class Said { var phases: [CodeEntry.Phase] = [] }

    init(isOnline: Bool = true, customerID: String? = "customer_1") {
        state.setCustomerID(customerID)
        connection = FakeConnection(isOn: isOnline)
        codes = CustomerCodes(
            state: state,
            tools: .init(
                send: { [answers] in try await answers.send($0, for: $1, lost: $2) }, watcher: connection, wake: wake,
                pause: { [waits] in try await waits.wait($0) }, patience: { [patience] in try await patience.wait(10) },
                log: { [notes] in notes.add($0) }),
            say: { [said] in said.phases.append($0) })
    }

    /// The customer comes back to the app.
    func comeBack() { NotificationCenter.default.post(name: wake, object: nil) }

    /// A field on the screen.
    func field(_ text: String = "") -> CodeEntry {
        let field = CodeEntry(codes: codes)
        field.appeared()
        if !text.isEmpty { field.type(text) }
        return field
    }
}

/// Waits until something is so.
@MainActor
func until(
    _ what: String, file: StaticString = #filePath, line: UInt = #line, _ isSo: @MainActor () -> Bool
) async {
    for _ in 0..<2_000 {
        if isSo() { return }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTFail("Never: \(what)", file: file, line: line)
}

/// Lets everything that is about to happen happen.
func settle() async { try? await Task.sleep(nanoseconds: 30_000_000) }
