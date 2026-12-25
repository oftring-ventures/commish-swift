import Foundation
import os

/// One code a customer pressed Apply for, and the customer it was pressed for. It is sent for
/// that customer and never for another. When the connection was the problem, it sends itself
/// again once that returns.
@MainActor
final class AppliedCode {
    /// What sending needs. Tests put their own in its place.
    struct Tools: Sendable {
        var send: @Sendable (_ code: String, _ customerID: String?) async throws -> CodeResult = {
            try await Commish.state.send($0, for: $1)
        }
        var watcher: any ConnectionWatcher = PathWatcher()
        var pause: @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
        /// Ends when a field has shown "Saving…" for long enough.
        var patience: @Sendable () async throws -> Void = {
            try await Task.sleep(nanoseconds: AppliedCode.patience * 1_000_000_000)
        }
        var log: @Sendable (String) -> Void = { text in
            Logger(subsystem: "sh.commish.CommishKit", category: "codes").error("\(text, privacy: .public)")
        }
    }

    let text: String
    let customerID: String?
    private(set) var phase = CodeEntry.Phase.sending
    /// Commish answered, no later try can go better by itself, or another code took its place.
    private(set) var isOver = false
    /// Nobody pressed for the latest try.
    var isByItself: Bool { ownTries > 0 }
    private(set) var onSaved: (@MainActor () -> Void)?

    private let tools: Tools
    private let changed: @MainActor (AppliedCode) -> Void

    /// The send that is on its way. It can outlast the wait a field shows.
    private var request: Task<Void, Never>?
    private var waiting: Task<Void, Never>?
    private var watching: Task<Void, Never>?
    private var nextTry: Task<Void, Never>?
    /// What the watcher said last.
    private var isConnected: Bool?
    /// The connection returned since the code was last sent, and is still there.
    private var cameBack = false
    /// How many tries in a row nobody pressed for.
    private var ownTries = 0

    /// How long to wait after the connection returned. A new connection needs a moment, and
    /// one that comes and goes must not have the code sent over and over.
    static let pauses: [TimeInterval] = [1, 5, 30, 120]
    /// How many seconds a field waits for an answer. The send itself may take longer.
    nonisolated static let patience: UInt64 = 10

    init(
        _ text: String, for customerID: String?, tools: Tools, changed: @escaping @MainActor (AppliedCode) -> Void
    ) {
        self.text = text
        self.customerID = customerID
        self.tools = tools
        self.changed = changed
    }

    deinit {
        waiting?.cancel()
        watching?.cancel()
        nextTry?.cancel()
    }

    /// The customer pressed the button. `onSaved` is called once Commish has the code.
    func press(onSaved: (@MainActor () -> Void)?) {
        self.onSaved = onSaved
        ownTries = 0
        send()
    }

    /// Another code took this one's place. What still comes of it no longer matters.
    func stop() {
        request?.cancel()
        end()
    }

    private func send() {
        nextTry?.cancel()
        nextTry = nil
        phase = .sending
        // From here on, so that a connection that returns before the answer isn't missed.
        watch()
        waitForAnswer()
        // One that is still on its way is waited for again. A second one could only queue
        // behind it.
        if request == nil {
            cameBack = false
            request = Task {
                let answer: Result<CodeResult, any Error>
                do { answer = .success(try await tools.send(text, customerID)) } catch { answer = .failure(error) }
                take(answer)
            }
        }
        changed(self)
    }

    private func waitForAnswer() {
        waiting?.cancel()
        waiting = Task { [weak self, tools] in
            do { try await tools.patience() } catch { return }
            guard !Task.isCancelled else { return }
            self?.notSent()
        }
    }

    private func take(_ answer: Result<CodeResult, any Error>) {
        request = nil
        guard !isOver else { return }
        switch answer {
        case .success(.saved): finish(.saved)
        case .success(.unknownCode): finish(.unknown)
        case let .failure(error):
            // The customer can't act on the reason. The developer can.
            tools.log("Commish: the code was not saved. \(error.localizedDescription)")
            switch error as? CommishError {
            case .rateLimited: finish(.tooManyTries)
            case .deviceLimit: finish(.deviceLimit)
            // Both are final for this device.
            case .deviceNotSupported, .attestationRefused: finish(.deviceNotSupported)
            // The app has to change something first, so the connection makes no difference.
            case .notConfigured, .customerIDMissing, .invalidAppKey, .invalidRequest: finish(.notSent)
            case .unavailable, nil:
                notSent()
                if cameBack { trySoon() }
            }
        }
    }

    /// No answer, or none in time. The code stays, to be sent again.
    private func notSent() {
        waiting?.cancel()
        guard phase == .sending else { return }
        phase = .notSent
        changed(self)
    }

    private func finish(_ result: CodeEntry.Phase) {
        phase = result
        end()
        changed(self)
        onSaved = nil
    }

    private func end() {
        isOver = true
        waiting?.cancel()
        watching?.cancel()
        nextTry?.cancel()
    }

    // MARK: The connection

    private func watch() {
        guard watching == nil else { return }
        let changes = tools.watcher.changes()
        watching = Task { [weak self] in
            for await isConnected in changes {
                guard !Task.isCancelled else { return }
                self?.connection(isConnected)
            }
        }
    }

    private func connection(_ isConnected: Bool) {
        let before = self.isConnected
        self.isConnected = isConnected
        guard isConnected else {
            cameBack = false
            return
        }
        // A connection that was there all along didn't return: then Commish or Apple is
        // what can't be reached, and only the customer tries again.
        guard before == false else { return }
        cameBack = true
        if request == nil { trySoon() }
    }

    private func trySoon() {
        guard nextTry == nil else { return }
        let seconds = Self.pauses[min(ownTries, Self.pauses.count - 1)]
        nextTry = Task { [weak self, tools] in
            do { try await tools.pause(seconds) } catch { return }
            guard !Task.isCancelled else { return }
            self?.tryAgain()
        }
    }

    private func tryAgain() {
        nextTry = nil
        // The connection may be gone again. Its next return starts another wait.
        guard cameBack else { return }
        ownTries += 1
        send()
    }
}
