import XCTest

@testable import CommishKit

/// Stands in for Commish: each code waits until the test answers it.
private final class Answers: @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [String] = []
    private var waiting: [CheckedContinuation<CodeResult, any Error>] = []

    var codes: [String] { locked { sent } }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    func send(_ code: String) async throws -> CodeResult {
        try await withCheckedThrowingContinuation { waiter in
            locked {
                sent.append(code)
                waiting.append(waiter)
            }
        }
    }

    func answer(_ result: Result<CodeResult, any Error>) {
        locked { waiting.removeFirst() }.resume(with: result)
    }

    func fail(_ error: CommishError = .unavailable) { answer(.failure(error)) }
}

/// A connection that changes only when a test says so.
private final class FakeConnection: ConnectionWatcher, @unchecked Sendable {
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
private final class Waits: @unchecked Sendable {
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

@MainActor
final class CodeEntryTests: XCTestCase {
    private let answers = Answers()
    private let waits = Waits()
    private let notes = Notes()
    private var savedCount = 0

    private func entry(_ text: String = "MAYA", _ connection: FakeConnection = FakeConnection(isOn: true)) -> CodeEntry {
        let entry = CodeEntry(
            send: { [answers] in try await answers.send($0) }, watcher: connection,
            pause: { [waits] in try await waits.wait($0) }, log: { [notes] in notes.add($0) })
        entry.type(text)
        return entry
    }

    private func apply(_ entry: CodeEntry) { entry.apply { self.savedCount += 1 } }

    /// Waits until something is so.
    private func until(
        _ what: String, file: StaticString = #filePath, line: UInt = #line, _ isSo: () -> Bool
    ) async {
        for _ in 0..<2_000 {
            if isSo() { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTFail("Never: \(what)", file: file, line: line)
    }

    /// Lets everything that is about to happen happen.
    private func settle() async { try? await Task.sleep(nanoseconds: 30_000_000) }

    private func arrived(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async {
        await until("\(count) codes sent", file: file, line: line) { answers.codes.count == count }
    }

    private func becomes(
        _ phase: CodeEntry.Phase, _ entry: CodeEntry, file: StaticString = #filePath, line: UInt = #line
    ) async {
        await until("\(phase)", file: file, line: line) { entry.phase == phase }
    }

    /// An entry whose code failed without a connection, and that connection.
    private func failedOffline() async -> (CodeEntry, FakeConnection) {
        let connection = FakeConnection(isOn: false)
        let entry = entry("MAYA", connection)
        apply(entry)
        await arrived(1)
        await settle()
        answers.fail()
        await becomes(.notSent, entry)
        return (entry, connection)
    }

    // MARK: Typing and sending

    func testTheButtonIsOffUntilSomethingIsTyped() async {
        let entry = entry("")
        for text in ["", " ", " \n\t"] {
            entry.type(text)
            XCTAssertFalse(entry.canApply, text.debugDescription)
            apply(entry)
            XCTAssertEqual(entry.phase, .typing)
        }
        entry.type("m")
        XCTAssertTrue(entry.canApply)
        await settle()
        XCTAssertTrue(answers.codes.isEmpty)
    }

    func testACodeIsSentAsTypedAndSavedOnlyOnceCommishSaysSo() async {
        let entry = entry(" maya ")
        apply(entry)
        XCTAssertEqual(entry.phase, .sending)
        await arrived(1)
        await settle()
        XCTAssertEqual(entry.phase, .sending)
        XCTAssertEqual(savedCount, 0)

        answers.answer(.success(.saved))
        await becomes(.saved, entry)
        XCTAssertEqual(answers.codes, [" maya "])
        XCTAssertEqual(entry.text, " maya ")
        XCTAssertEqual(savedCount, 1)
        XCTAssertTrue(notes.all.isEmpty)
    }

    func testPressingTwiceSendsOnce() async {
        let entry = entry()
        apply(entry)
        XCTAssertFalse(entry.canApply)
        apply(entry)
        await arrived(1)
        apply(entry)
        answers.answer(.success(.saved))
        await becomes(.saved, entry)
        // A saved code has nothing left to send.
        apply(entry)
        await settle()
        XCTAssertEqual(answers.codes, ["MAYA"])
        XCTAssertEqual(savedCount, 1)
    }

    func testTheTextStaysWhileItIsSent() async {
        let entry = entry()
        apply(entry)
        entry.type("OTHER")
        XCTAssertEqual(entry.text, "MAYA")
        XCTAssertEqual(entry.phase, .sending)
        await arrived(1)
        answers.answer(.success(.saved))
        await becomes(.saved, entry)
        XCTAssertEqual(entry.text, "MAYA")
        XCTAssertEqual(answers.codes, ["MAYA"])
    }

    func testAnotherTextAfterSavedBringsApplyBack() async {
        let entry = entry()
        apply(entry)
        await arrived(1)
        answers.answer(.success(.saved))
        await becomes(.saved, entry)
        // A field also hands over the same text again, for example when it is left.
        entry.type("MAYA")
        XCTAssertEqual(entry.phase, .saved)

        entry.type("MAY")
        XCTAssertEqual(entry.phase, .typing)
        XCTAssertTrue(entry.canApply)
        apply(entry)
        await arrived(2)
        answers.answer(.success(.saved))
        await becomes(.saved, entry)
        XCTAssertEqual(answers.codes, ["MAYA", "MAY"])
        XCTAssertEqual(savedCount, 2)
    }

    func testAnUnknownCodeStaysAndCanBeSentAgain() async {
        let connection = FakeConnection(isOn: true)
        let entry = entry("MAYAA", connection)
        apply(entry)
        await arrived(1)
        answers.answer(.success(.unknownCode))
        await becomes(.unknown, entry)
        XCTAssertEqual(entry.text, "MAYAA")
        XCTAssertTrue(entry.canApply)
        XCTAssertEqual(savedCount, 0)
        XCTAssertFalse(connection.isWatched)

        entry.type("MAYA")
        XCTAssertEqual(entry.phase, .typing)
        apply(entry)
        await arrived(2)
        answers.answer(.success(.saved))
        await becomes(.saved, entry)
    }

    // MARK: Refusals

    func testEachRefusalHasItsLineAndIsNotTriedAgainByItself() async {
        let refusals: [(CommishError, CodeEntry.Phase)] = [
            (.rateLimited(retryAfter: 600), .tooManyTries), (.rateLimited(retryAfter: nil), .tooManyTries),
            (.deviceLimit, .deviceLimit), (.deviceNotSupported, .deviceNotSupported),
            (.attestationRefused, .deviceNotSupported), (.notConfigured, .notSent), (.customerIDMissing, .notSent),
            (.invalidAppKey, .notSent), (.invalidRequest, .notSent),
        ]
        for (count, (error, phase)) in refusals.enumerated() {
            let connection = FakeConnection(isOn: false)
            let entry = entry("MAYA", connection)
            apply(entry)
            await arrived(count + 1)
            await settle()
            answers.fail(error)
            await becomes(phase, entry)
            XCTAssertEqual(entry.text, "MAYA")
            XCTAssertTrue(entry.canApply)
            XCTAssertFalse(connection.isWatched, "\(error)")
            XCTAssertEqual(notes.all.count, count + 1)
            XCTAssertTrue(notes.all.last?.contains(error.localizedDescription) == true)
            connection.set(true)
            await settle()
            XCTAssertEqual(answers.codes.count, count + 1, "\(error)")
        }
        XCTAssertTrue(waits.all.isEmpty)
        XCTAssertEqual(savedCount, 0)
    }

    func testTheWordsAreTheApprovedOnes() {
        XCTAssertEqual(CodeEntry.label, "Partner code")
        let words: [CodeEntry.Phase: (button: String, message: String?, announcement: String?)] = [
            .typing: ("Apply", nil, nil),
            .sending: ("Saving", "Saving…", "Saving"),
            .saved: ("Saved", "Code saved", "Code saved"),
            .unknown: (
                "Apply", "We don’t know that code. Check it and try again.",
                "We don’t know that code. Check it and try again."
            ),
            .notSent: ("Try again", "Couldn’t save the code. Try again.", "Couldn’t save the code. Try again."),
            .tooManyTries: (
                "Try again", "Too many tries. Wait a minute, then try again.",
                "Too many tries. Wait a minute, then try again."
            ),
            .deviceLimit: (
                "Apply", "This iPhone can’t save more codes right now.", "This iPhone can’t save more codes right now."
            ),
            .deviceNotSupported: (
                "Apply", "Codes can’t be saved on this device.", "Codes can’t be saved on this device."
            ),
        ]
        for phase in CodeEntry.Phase.allCases {
            XCTAssertEqual(phase.button, words[phase]?.button, "\(phase)")
            XCTAssertEqual(phase.message, words[phase]?.message, "\(phase)")
            XCTAssertEqual(phase.announcement, words[phase]?.announcement, "\(phase)")
        }
    }

    // MARK: The connection

    func testTheButtonTriesAgainAtOnce() async {
        let (entry, _) = await failedOffline()
        XCTAssertTrue(entry.canApply)
        apply(entry)
        await arrived(2)
        XCTAssertEqual(entry.phase, .sending)
        XCTAssertTrue(waits.all.isEmpty)
        answers.answer(.success(.saved))
        await becomes(.saved, entry)
        XCTAssertEqual(savedCount, 1)
    }

    func testItTriesAgainByItselfWhenTheConnectionReturns() async {
        let (entry, connection) = await failedOffline()
        await settle()
        XCTAssertEqual(answers.codes.count, 1)
        connection.set(true)
        await until("a pause") { waits.all.count == 1 }
        XCTAssertEqual(entry.phase, .notSent)
        waits.end()
        await arrived(2)
        XCTAssertEqual(entry.phase, .sending)
        answers.answer(.success(.saved))
        await becomes(.saved, entry)
        XCTAssertEqual(answers.codes, ["MAYA", "MAYA"])
        XCTAssertEqual(savedCount, 1)

        // Then it is done with the connection.
        await until("nobody watches") { !connection.isWatched }
        connection.set(false)
        connection.set(true)
        await settle()
        XCTAssertEqual(answers.codes.count, 2)
    }

    func testAConnectionThatReturnsBeforeTheAnswerIsNotMissed() async {
        let connection = FakeConnection(isOn: false)
        let entry = entry("MAYA", connection)
        apply(entry)
        await arrived(1)
        await settle()
        connection.set(true)
        await settle()
        XCTAssertEqual(entry.phase, .sending)
        XCTAssertTrue(waits.all.isEmpty)
        answers.fail()
        await until("a pause") { waits.all.count == 1 }
        waits.end()
        await arrived(2)
        answers.answer(.success(.saved))
        await becomes(.saved, entry)
    }

    func testACommishThatIsBusyIsNotAskedAgainByItself() async {
        let connection = FakeConnection(isOn: true)
        let entry = entry("MAYA", connection)
        apply(entry)
        await arrived(1)
        answers.fail()
        await becomes(.notSent, entry)
        connection.set(true)
        await settle()
        XCTAssertEqual(answers.codes.count, 1)
        XCTAssertTrue(waits.all.isEmpty)
    }

    func testAConnectionThatComesAndGoesIsAskedLessAndLessOften() async {
        let (entry, connection) = await failedOffline()
        for round in 1...5 {
            connection.set(true)
            await until("pause \(round)") { waits.all.count == round }
            // Coming and going during the pause starts no second one.
            connection.set(false)
            connection.set(true)
            await settle()
            XCTAssertEqual(waits.all.count, round)
            waits.end()
            await arrived(round + 1)
            connection.set(false)
            await settle()
            answers.fail()
            await becomes(.notSent, entry)
        }
        XCTAssertEqual(waits.all, [1, 5, 30, 120, 120])

        // Somebody who presses starts from the beginning.
        apply(entry)
        await arrived(7)
        answers.fail()
        await becomes(.notSent, entry)
        connection.set(true)
        await until("a pause") { waits.all.count == 6 }
        XCTAssertEqual(waits.all.last, 1)
    }

    func testAConnectionGoneAgainAfterThePauseSendsNothing() async {
        let (entry, connection) = await failedOffline()
        connection.set(true)
        await until("a pause") { waits.all.count == 1 }
        connection.set(false)
        await settle()
        waits.end()
        await settle()
        XCTAssertEqual(answers.codes.count, 1)
        XCTAssertEqual(entry.phase, .notSent)
        connection.set(true)
        await until("another pause") { waits.all.count == 2 }
        waits.end()
        await arrived(2)
    }

    func testPressingDuringThePauseSendsOnce() async {
        let (entry, connection) = await failedOffline()
        connection.set(true)
        await until("a pause") { waits.all.count == 1 }
        apply(entry)
        waits.end()
        await arrived(2)
        await settle()
        XCTAssertEqual(answers.codes.count, 2)
        answers.answer(.success(.saved))
        await becomes(.saved, entry)
    }

    func testAnotherTextStopsTheTrying() async {
        let (entry, connection) = await failedOffline()
        connection.set(true)
        await until("a pause") { waits.all.count == 1 }
        entry.type("MAY")
        XCTAssertEqual(entry.phase, .typing)
        waits.end()
        connection.set(false)
        connection.set(true)
        await settle()
        XCTAssertEqual(answers.codes, ["MAYA"])
        XCTAssertFalse(connection.isWatched)
    }

    // MARK: Leaving the screen

    func testACodeOnItsWayArrivesAfterTheFieldIsGone() async {
        let connection = FakeConnection(isOn: true)
        var entry: CodeEntry? = entry("MAYA", connection)
        apply(entry!)
        entry?.left()
        let isKept = { [weak entry] in entry != nil }
        entry = nil
        await arrived(1)
        answers.answer(.success(.saved))
        await until("saved") { savedCount == 1 }
        await until("nothing is kept") { !isKept() }
        XCTAssertFalse(connection.isWatched)
    }

    func testAFieldThatIsGoneDoesNotTryAgain() async {
        let connection = FakeConnection(isOn: false)
        let entry = entry("MAYA", connection)
        apply(entry)
        await arrived(1)
        await settle()
        entry.left()
        answers.fail()
        await becomes(.notSent, entry)
        connection.set(true)
        await settle()
        XCTAssertEqual(answers.codes.count, 1)
        XCTAssertFalse(connection.isWatched)

        // Back on the screen, it finds the connection there again.
        entry.appeared()
        await until("a pause") { waits.all.count == 1 }
        waits.end()
        await arrived(2)
    }

    func testLeavingDuringThePauseStopsIt() async {
        let (entry, connection) = await failedOffline()
        connection.set(true)
        await until("a pause") { waits.all.count == 1 }
        entry.left()
        waits.end()
        await settle()
        XCTAssertEqual(answers.codes.count, 1)

        entry.appeared()
        await until("another pause") { waits.all.count == 2 }
        waits.end()
        await arrived(2)
    }

    func testComingBackWhileACodeIsOnItsWayWatchesAgain() async {
        let connection = FakeConnection(isOn: false)
        let entry = entry("MAYA", connection)
        apply(entry)
        await arrived(1)
        await settle()
        entry.left()
        entry.appeared()
        answers.fail()
        await becomes(.notSent, entry)
        await settle()
        connection.set(true)
        await until("a pause") { waits.all.count == 1 }
    }

    func testAnEntryNobodyHoldsStopsWatching() async {
        let connection = FakeConnection(isOn: false)
        var entry: CodeEntry? = entry("MAYA", connection)
        apply(entry!)
        await arrived(1)
        answers.fail()
        await becomes(.notSent, entry!)
        XCTAssertTrue(connection.isWatched)
        entry = nil
        await until("nobody watches") { !connection.isWatched }
    }

    // MARK: With the rest of the package

    /// The entry an app gets sends through ``Commish/sendCode(_:)``.
    func testTheFieldSendsThroughThePackage() async throws {
        Commish.state.reset()
        defer { Commish.state.reset() }
        let recorder = Recorder(refusal(403, "signature_required"), refusal(429, "device_limit"), saved)
        Commish.state.configure(
            appKey: appKey, apiURL: Commish.productionAPI, transport: recorder, service: UnsupportedDevice(),
            keys: MemoryKeyStore(), note: { _ in })
        Commish.setCustomerID("customer_1")
        let entry = CodeEntry(watcher: FakeConnection(isOn: true), log: { _ in })
        entry.type(" maya ")
        for phase in [CodeEntry.Phase.deviceNotSupported, .deviceLimit, .saved] {
            entry.apply()
            await becomes(phase, entry)
        }
        XCTAssertEqual(recorder.requests.count, 3)
        XCTAssertEqual(
            try JSONSerialization.jsonObject(with: XCTUnwrap(recorder.requests.last?.httpBody)) as? [String: String],
            ["code": "maya", "customerId": "customer_1"])
    }

    func testApplesWatcherSaysHowItIsNow() async {
        var first: Bool?
        for await isConnected in PathWatcher().changes() {
            first = isConnected
            break
        }
        XCTAssertNotNil(first)
    }
}
