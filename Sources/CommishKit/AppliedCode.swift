import Combine
import Foundation
import os

#if os(iOS)
import UIKit
#endif

/// One code a customer pressed Apply for, and the customer it was pressed for. It is sent for
/// that customer and never for another. When the connection was the problem, it sends itself
/// again once that returns.
@MainActor
final class AppliedCode {
    /// What sending needs. Tests put their own in its place.
    struct Tools: Sendable {
        /// `lost` is called for each try inside the send that Commish may have got although
        /// no answer came.
        var send:
            @Sendable (_ code: String, _ customerID: String?, _ lost: @escaping @Sendable () -> Void) async throws
                -> CodeResult = { try await Commish.state.send($0, for: $1, lost: $2) }
        var watcher: any ConnectionWatcher = PathWatcher()
        /// Posted when the customer is back in the app.
        var wake: Notification.Name? = AppliedCode.appIsActive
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
    /// A try got no answer, or none in time. Commish may have the code all the same.
    private(set) var mayHaveArrived = false
    /// Nobody pressed for the latest try.
    var isByItself: Bool { ownTries > 0 }
    private(set) var onSaved: (@MainActor () -> Void)?

    private let tools: Tools
    private let changed: @MainActor (AppliedCode) -> Void

    /// The send that is on its way. It can outlast the wait a field shows.
    private var request: Task<Void, Never>?
    private var waiting: Task<Void, Never>?
    private var watching: Task<Void, Never>?
    private var waking: AnyCancellable?
    private var nextTry: Task<Void, Never>?
    /// What the watcher said last.
    private var isConnected: Bool?
    /// How many more times the code may send itself, because the connection returned and is
    /// still there.
    private var triesLeft = 0
    /// How many tries in a row nobody pressed for.
    private var ownTries = 0

    /// How long to wait after the connection returned. A new connection needs a moment, and
    /// one that comes and goes must not have the code sent over and over.
    static let pauses: [TimeInterval] = [1, 5, 30, 120]
    /// How often the code sends itself each time the connection returns.
    static let triesPerReturn = 3
    #if os(iOS)
    nonisolated static let appIsActive: Notification.Name? = UIApplication.didBecomeActiveNotification
    #else
    nonisolated static let appIsActive: Notification.Name? = nil
    #endif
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

    /// The customer pressed the button. `onSaved` is called once Commish has the code. A
    /// press without one, from another field, keeps the one before it.
    func press(onSaved: (@MainActor () -> Void)?) {
        if let onSaved { self.onSaved = onSaved }
        ownTries = 0
        // From here on only a new return counts.
        if request == nil { triesLeft = 0 }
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
            request = Task {
                let lost = Mark()
                let answer: Result<CodeResult, any Error>
                do {
                    answer = .success(try await tools.send(text, customerID) { lost.set() })
                } catch { answer = .failure(error) }
                if lost.isSet { mayHaveArrived = true }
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
            self?.noAnswer()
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
                noAnswer()
                trySoon()
            }
        }
    }

    /// No answer, or none in time. The code stays, to be sent again.
    private func noAnswer() {
        waiting?.cancel()
        mayHaveArrived = true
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
        waking = nil
        nextTry?.cancel()
    }

    // MARK: The connection

    private func watch() {
        guard watching == nil else { return }
        if let wake = tools.wake {
            waking = NotificationCenter.default.publisher(for: wake).receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.isBack() }
        }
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
            triesLeft = 0
            return
        }
        // A connection that was there all along didn't return: then Commish or Apple is
        // what can't be reached, and only the customer tries again.
        guard before == false else { return }
        returned()
    }

    /// The customer is back in the app. A send can be cut off while the app sleeps, and the
    /// watcher sleeps too, so this counts as a return unless the connection is known to be
    /// gone. The failure may be reported only after this.
    private func isBack() {
        if isConnected != false { returned() }
    }

    private func returned() {
        triesLeft = Self.triesPerReturn
        trySoon()
    }

    /// Starts the pause before the next try, if there is one to come.
    private func trySoon() {
        guard triesLeft > 0, request == nil, nextTry == nil, !isOver else { return }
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
        guard triesLeft > 0 else { return }
        triesLeft -= 1
        ownTries += 1
        send()
    }
}

/// Something that happened on another thread.
private final class Mark: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        defer { lock.unlock() }
        value = true
    }
}
