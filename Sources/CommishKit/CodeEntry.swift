import Foundation
import os

/// What ``CommishCodeField`` knows and does, without how it looks: the text, what became of
/// it, and when it is sent.
@MainActor
final class CodeEntry: ObservableObject {
    enum Phase: Equatable, CaseIterable {
        /// Nothing was sent since the text last changed.
        case typing
        case sending
        /// Commish has the code.
        case saved
        /// Nobody has this code.
        case unknown
        /// The code did not arrive, or nobody can tell whether it did.
        case notSent
        case tooManyTries
        case deviceLimit
        case deviceNotSupported
    }

    @Published private(set) var text = ""
    @Published private(set) var phase = Phase.typing

    private let send: @Sendable (String) async throws -> CodeResult
    private let watcher: any ConnectionWatcher
    private let pause: @Sendable (TimeInterval) async throws -> Void
    private let log: @Sendable (String) -> Void

    private var onSaved: (@MainActor () -> Void)?
    private var isShown = true
    /// The code may still arrive: it is sent again when the connection returns.
    private var isWaiting = false
    /// What the watcher said last.
    private var isConnected: Bool?
    /// The connection returned since the code was last sent, and is still there.
    private var cameBack = false
    /// How many tries in a row nobody pressed for.
    private var ownTries = 0
    private var watching: Task<Void, Never>?
    private var nextTry: Task<Void, Never>?

    /// How long to wait after the connection returned. A new connection needs a moment, and
    /// one that comes and goes must not have the code sent over and over.
    static let pauses: [TimeInterval] = [1, 5, 30, 120]

    init(
        send: @escaping @Sendable (String) async throws -> CodeResult = { try await Commish.sendCode($0) },
        watcher: any ConnectionWatcher = PathWatcher(),
        pause: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        },
        log: @escaping @Sendable (String) -> Void = { text in
            Logger(subsystem: "sh.commish.CommishKit", category: "codes").error("\(text, privacy: .public)")
        }
    ) {
        self.send = send
        self.watcher = watcher
        self.pause = pause
        self.log = log
    }

    deinit {
        watching?.cancel()
        nextTry?.cancel()
    }

    /// Whether there is something to send that Commish doesn't have yet.
    var canApply: Bool {
        phase != .sending && phase != .saved && !text.allSatisfy(\.isWhitespace)
    }

    /// The customer changed the text. What was said about the old one goes away. While a
    /// code is on its way the text stays as it was sent.
    func type(_ new: String) {
        guard phase != .sending, new != text else { return }
        text = new
        phase = .typing
        stopWaiting()
    }

    /// Sends the code, unless one is on its way or this one is saved. `onSaved` is called
    /// once Commish has it.
    func apply(onSaved: (@MainActor () -> Void)? = nil) {
        guard canApply else { return }
        self.onSaved = onSaved
        ownTries = 0
        sendNow()
    }

    /// The field is on the screen.
    func appeared() {
        isShown = true
        guard isWaiting || phase == .sending else { return }
        watch()
        if isWaiting, cameBack { trySoon() }
    }

    /// The field left the screen. A code on its way still arrives, because the customer
    /// asked for it. Nothing new is sent until the field is back.
    func left() {
        isShown = false
        stopWatching()
    }

    private func sendNow() {
        nextTry?.cancel()
        nextTry = nil
        isWaiting = false
        cameBack = false
        phase = .sending
        // From here on, so that a connection that returns before the answer isn't missed.
        if isShown { watch() }
        Task {
            do {
                switch try await send(text) {
                case .saved: finish(.saved)
                case .unknownCode: finish(.unknown)
                }
            } catch {
                // The customer can't act on the reason. The developer can.
                log("Commish: the code was not saved. \(error.localizedDescription)")
                fail(error)
            }
        }
    }

    private func fail(_ error: any Error) {
        switch error as? CommishError {
        case .rateLimited: finish(.tooManyTries)
        case .deviceLimit: finish(.deviceLimit)
        // Both are final for this device.
        case .deviceNotSupported, .attestationRefused: finish(.deviceNotSupported)
        // The app has to change something first, so the connection makes no difference.
        case .notConfigured, .customerIDMissing, .invalidAppKey, .invalidRequest: finish(.notSent)
        case .unavailable, nil:
            phase = .notSent
            isWaiting = true
            if isShown, cameBack { trySoon() }
        }
    }

    /// Commish answered, or no later try can go better by itself.
    private func finish(_ result: Phase) {
        phase = result
        stopWaiting()
        let onSaved = self.onSaved
        self.onSaved = nil
        if result == .saved { onSaved?() }
    }

    // MARK: The connection

    private func watch() {
        guard watching == nil else { return }
        let changes = watcher.changes()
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
        if isWaiting { trySoon() }
    }

    private func trySoon() {
        guard nextTry == nil else { return }
        let seconds = Self.pauses[min(ownTries, Self.pauses.count - 1)]
        nextTry = Task { [weak self, pause] in
            do { try await pause(seconds) } catch { return }
            guard !Task.isCancelled else { return }
            self?.tryAgain()
        }
    }

    private func tryAgain() {
        nextTry = nil
        // The connection may be gone again. Its next return starts another wait.
        guard isWaiting, cameBack else { return }
        ownTries += 1
        sendNow()
    }

    private func stopWaiting() {
        isWaiting = false
        cameBack = false
        isConnected = nil
        stopWatching()
    }

    private func stopWatching() {
        watching?.cancel()
        watching = nil
        nextTry?.cancel()
        nextTry = nil
    }
}

// MARK: The words

extension CodeEntry {
    /// What the field is called, in it while it is empty and by VoiceOver always.
    static let label = "Partner code"
}

extension CodeEntry.Phase {
    /// What the button says. While a code is on its way the button shows a wheel, and
    /// VoiceOver reads this.
    var button: String {
        switch self {
        case .typing, .unknown, .deviceLimit, .deviceNotSupported: return "Apply"
        case .sending: return "Saving"
        case .saved: return "Saved"
        case .notSent, .tooManyTries: return "Try again"
        }
    }

    /// The line under the field.
    var message: String? {
        switch self {
        case .typing: return nil
        case .sending: return "Saving…"
        case .saved: return "Code saved"
        case .unknown: return "We don’t know that code. Check it and try again."
        case .notSent: return "Couldn’t save the code. Try again."
        case .tooManyTries: return "Too many tries. Wait a minute, then try again."
        case .deviceLimit: return "This device can’t save more codes right now."
        case .deviceNotSupported: return "Codes can’t be saved on this device."
        }
    }

    /// What VoiceOver reads out by itself when this begins.
    var announcement: String? { self == .sending ? "Saving" : message }

    var isProblem: Bool {
        switch self {
        case .typing, .sending, .saved: return false
        case .unknown, .notSent, .tooManyTries, .deviceLimit, .deviceNotSupported: return true
        }
    }
}
