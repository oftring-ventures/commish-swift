import Combine
import XCTest

@testable import CommishKit

@MainActor
final class CodeEntryTests: XCTestCase {
    private lazy var app = FakeApp()
    private var answers: Answers { app.answers }
    private var waits: Waits { app.waits }
    private var notes: Notes { app.notes }
    private var savedCount = 0

    private func entry(_ text: String = "MAYA") -> CodeEntry { app.field(text) }

    private func apply(_ entry: CodeEntry) { entry.apply { self.savedCount += 1 } }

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
        app = FakeApp(isOnline: false)
        let entry = entry()
        apply(entry)
        await arrived(1)
        await settle()
        answers.fail()
        await becomes(.notSent, entry)
        return (entry, app.connection)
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
        let connection = app.connection
        let entry = entry("MAYAA")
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
        for (error, phase) in refusals {
            app = FakeApp(isOnline: false)
            let connection = app.connection
            let entry = entry()
            apply(entry)
            await arrived(1)
            await settle()
            answers.fail(error)
            await becomes(phase, entry)
            XCTAssertEqual(entry.text, "MAYA")
            XCTAssertTrue(entry.canApply)
            XCTAssertFalse(connection.isWatched, "\(error)")
            XCTAssertEqual(notes.all.count, 1)
            XCTAssertTrue(notes.all.last?.contains(error.localizedDescription) == true)
            connection.set(true)
            await settle()
            XCTAssertEqual(answers.codes.count, 1, "\(error)")
            XCTAssertTrue(waits.all.isEmpty)
        }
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
                "Try again", "Too many tries. Try again later.",
                "Too many tries. Try again later."
            ),
            .deviceLimit: (
                "Apply", "This device can’t save more codes right now.", "This device can’t save more codes right now."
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
        app = FakeApp(isOnline: false)
        let connection = app.connection
        let entry = entry()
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
        let connection = app.connection
        let entry = entry()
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

    /// Only Apply takes a code back that the customer applied before.
    func testAnotherCodeTakesTheWaitingOnesPlaceOnceItIsApplied() async {
        let (entry, connection) = await failedOffline()
        entry.type("LEO")
        XCTAssertEqual(entry.phase, .typing)
        connection.set(true)
        await until("a pause") { waits.all.count == 1 }
        apply(entry)
        await arrived(2)
        waits.end()
        connection.set(false)
        connection.set(true)
        await settle()
        XCTAssertEqual(answers.codes, ["MAYA", "LEO"])
        answers.answer(.success(.saved))
        await becomes(.saved, entry)
        XCTAssertEqual(entry.text, "LEO")
        XCTAssertFalse(connection.isWatched)
    }

    func testARetryLeavesTheTextTheCustomerIsTypingAlone() async {
        let (entry, connection) = await failedOffline()
        for text in ["MAY", ""] {
            entry.type(text)
            connection.set(false)
            connection.set(true)
            await until("a pause") { !waits.all.isEmpty }
            XCTAssertEqual(entry.text, text)
        }
        // The connection has to be back again when the pause ends.
        await settle()
        waits.end()
        await arrived(2)
        XCTAssertEqual(entry.text, "")
        answers.answer(.success(.saved))
        await until("saved") { savedCount == 1 }
        XCTAssertEqual(entry.text, "")
        XCTAssertEqual(entry.phase, .typing)
        // The field doesn't show that code, so nothing is read out about it either.
        XCTAssertEqual(app.said.phases, [.sending, .notSent])
    }

    func testAReturnIsGoodForThreeTries() async {
        let (entry, connection) = await failedOffline()
        connection.set(true)
        for round in 1...3 {
            await until("pause \(round)") { waits.all.count == round }
            waits.end()
            await arrived(round + 1)
            answers.fail()
            await becomes(.notSent, entry)
        }
        await settle()
        XCTAssertEqual(waits.all, [1, 5, 30])
        XCTAssertEqual(answers.codes.count, 4)

        connection.set(false)
        connection.set(true)
        await until("another pause") { waits.all.count == 4 }
        XCTAssertEqual(waits.all.last, 120)
    }

    func testComingBackToTheAppCountsAsAReturn() async {
        let entry = entry()
        apply(entry)
        await arrived(1)
        await settle()
        answers.fail()
        await becomes(.notSent, entry)
        app.comeBack()
        await until("a pause") { waits.all == [1] }
        waits.end()
        await arrived(2)
        answers.answer(.success(.saved))
        await becomes(.saved, entry)
        app.comeBack()
        await settle()
        XCTAssertEqual(answers.codes.count, 2)
    }

    /// iOS may report the send it cut off only after the app is active.
    func testComingBackBeforeTheFailureIsReportedCountsToo() async {
        let entry = entry()
        apply(entry)
        await arrived(1)
        await settle()
        app.comeBack()
        await settle()
        XCTAssertEqual(answers.codes.count, 1)
        XCTAssertTrue(waits.all.isEmpty)
        answers.fail()
        await until("a pause") { waits.all == [1] }
    }

    func testComingBackWithoutAConnectionSendsNothing() async {
        _ = await failedOffline()
        app.comeBack()
        await settle()
        XCTAssertTrue(waits.all.isEmpty)
        XCTAssertEqual(answers.codes.count, 1)
    }

    // MARK: Leaving the screen

    func testACodeOnItsWayArrivesAfterTheFieldIsGone() async {
        var entry: CodeEntry? = entry()
        apply(entry!)
        entry?.left()
        let isKept = { [weak entry] in entry != nil }
        entry = nil
        await until("the field is gone") { !isKept() }
        await arrived(1)
        answers.answer(.success(.saved))
        await until("saved") { savedCount == 1 }
        await until("nobody watches") { !app.connection.isWatched }
        XCTAssertEqual(app.said.phases, [.sending])
    }

    func testAWaitingCodeIsSentAfterTheFieldIsGone() async {
        var (entry, connection): (CodeEntry?, FakeConnection) = await failedOffline()
        entry?.left()
        entry = nil
        connection.set(true)
        await until("a pause") { waits.all.count == 1 }
        waits.end()
        await arrived(2)
        answers.answer(.success(.saved))
        await until("saved") { savedCount == 1 }
        XCTAssertEqual(answers.codes, ["MAYA", "MAYA"])
        XCTAssertEqual(self.entry("").phase, .saved)
    }

    // MARK: Fields that share a code

    func testAFieldOpensWithTheSavedOrTheWaitingCode() async {
        let (first, _) = await failedOffline()
        let second = entry("")
        XCTAssertEqual(second.text, "MAYA")
        XCTAssertEqual(second.phase, .notSent)

        apply(second)
        XCTAssertEqual(first.phase, .sending)
        await arrived(2)
        answers.answer(.success(.saved))
        await becomes(.saved, first)
        XCTAssertEqual(second.phase, .saved)
        let third = entry("")
        XCTAssertEqual(third.text, "MAYA")
        XCTAssertEqual(third.phase, .saved)
        // Two fields on the screen, and it is read out once.
        XCTAssertEqual(app.said.phases, [.sending, .notSent, .sending, .saved])
        XCTAssertEqual(savedCount, 1)
    }

    func testAFieldKeepsWhatWasTypedInItWhileAnotherSaves() async {
        let other = entry("LEO")
        let entry = entry()
        apply(entry)
        await arrived(1)
        answers.answer(.success(.saved))
        await becomes(.saved, entry)
        XCTAssertEqual(other.text, "LEO")
        XCTAssertEqual(other.phase, .typing)
        XCTAssertTrue(other.canApply)
    }

    func testARefusedCodeIsNotSharedAndTheSavedOneStays() async {
        let entry = entry()
        apply(entry)
        await arrived(1)
        answers.answer(.success(.saved))
        await becomes(.saved, entry)
        entry.type("MAYAA")
        apply(entry)
        await arrived(2)
        answers.answer(.success(.unknownCode))
        await becomes(.unknown, entry)
        XCTAssertEqual(entry.text, "MAYAA")
        let later = self.entry("")
        XCTAssertEqual(later.text, "MAYA")
        XCTAssertEqual(later.phase, .saved)
    }

    /// A code nobody heard back about may have taken the saved one's place at Commish.
    func testNothingIsCalledSavedAfterACodeThatMayHaveArrived() async {
        let entry = entry()
        apply(entry)
        await arrived(1)
        answers.answer(.success(.saved))
        await becomes(.saved, entry)
        entry.type("LEO")
        apply(entry)
        await arrived(2)
        answers.fail()
        await becomes(.notSent, entry)
        entry.type("NOBODY")
        apply(entry)
        await arrived(3)
        answers.answer(.success(.unknownCode))
        await becomes(.unknown, entry)
        XCTAssertEqual(self.entry("").text, "")
    }

    private func save(_ entry: CodeEntry, _ text: String = "MAYA") async {
        entry.type(text)
        let count = answers.codes.count
        apply(entry)
        await arrived(count + 1)
        answers.answer(.success(.saved))
        await becomes(.saved, entry)
    }

    func testARefusedCodeCanBeTriedAgainAfterASavedOne() async {
        let refusals: [(Result<CodeResult, any Error>, CodeEntry.Phase)] = [
            (.success(.unknownCode), .unknown), (.failure(CommishError.rateLimited(retryAfter: 600)), .tooManyTries),
            (.failure(CommishError.deviceLimit), .deviceLimit), (.failure(CommishError.invalidAppKey), .notSent),
        ]
        for (refusal, phase) in refusals {
            app = FakeApp()
            let entry = entry()
            await save(entry)
            entry.type("LEO")
            apply(entry)
            await arrived(2)
            answers.answer(refusal)
            await becomes(phase, entry)
            // Nothing of it was lost, so the saved one still counts.
            XCTAssertEqual(self.entry("").text, "MAYA", "\(phase)")

            apply(entry)
            XCTAssertEqual(entry.text, "LEO", "\(phase)")
            XCTAssertEqual(entry.phase, .sending, "\(phase)")
            await arrived(3)
            XCTAssertEqual(answers.codes, ["MAYA", "LEO", "LEO"])
            answers.answer(.success(.saved))
            await becomes(.saved, entry)
        }
    }

    func testNothingIsCalledSavedAfterALostTryOfARefusedCode() async {
        enum Loss: CaseIterable { case answer, wait, insideTheSend }
        for loss in Loss.allCases {
            app = FakeApp()
            let entry = entry()
            await save(entry)
            if loss == .insideTheSend { answers.loseATry() }
            entry.type("LEO")
            apply(entry)
            await arrived(2)
            switch loss {
            case .answer:
                answers.fail()
                await becomes(.notSent, entry)
                apply(entry)
                await arrived(3)
            case .wait:
                await until("a wait") { app.patience.all.count == 2 }
                app.patience.end()
                await becomes(.notSent, entry)
            case .insideTheSend:
                break
            }
            answers.fail(.rateLimited(retryAfter: 600))
            await becomes(.tooManyTries, entry)
            XCTAssertEqual(entry.text, "LEO")
            XCTAssertEqual(self.entry("").text, "", "\(loss)")
        }
    }

    /// No field sends a saved code again, so this asks the shared codes themselves.
    func testASavedCodeCommishNoLongerKnowsIsNotCalledSaved() async {
        await save(entry())
        app.codes.apply("MAYA", for: "customer_1", onSaved: nil)
        await arrived(2)
        answers.answer(.success(.unknownCode))
        await until("answered") { app.codes.code(for: "customer_1")?.phase != .sending }
        XCTAssertNil(app.codes.code(for: "customer_1"))
    }

    func testAReplacedCodeIsNoLongerSent() async {
        let entry = entry()
        apply(entry)
        await arrived(1)
        await until("a wait") { app.patience.all.count == 1 }
        app.patience.end()
        await becomes(.notSent, entry)
        XCTAssertTrue(answers.cancelled.isEmpty)
        entry.type("LEO")
        apply(entry)
        await arrived(2)
        XCTAssertEqual(answers.cancelled, ["MAYA"])
        answers.fail()
        answers.answer(.success(.saved))
        await becomes(.saved, entry)
    }

    func testAnEmptiedFieldShowsTheSharedCodeWhenItOpensAgain() async {
        let entry = entry()
        await save(entry)
        entry.type("")
        XCTAssertEqual(entry.phase, .typing)
        entry.left()
        entry.appeared()
        XCTAssertEqual(entry.text, "MAYA")
        XCTAssertEqual(entry.phase, .saved)
    }

    func testAnotherFieldsPressKeepsTheClosureOfTheFirst() async {
        let (first, _) = await failedOffline()
        entry("").apply()
        await arrived(2)
        answers.answer(.success(.saved))
        await becomes(.saved, first)
        XCTAssertEqual(savedCount, 1)
    }

    // MARK: Another customer

    func testACodeOfTheCustomerBeforeLeavesTheFieldAlone() async {
        app = FakeApp(isOnline: false)
        app.state.setCustomerID("customer_2")
        let entry = entry()
        await save(entry)
        app.state.setCustomerID("customer_1")
        await becomes(.typing, entry)
        entry.type("ANNA")
        apply(entry)
        await arrived(2)
        await settle()
        answers.fail()
        await becomes(.notSent, entry)

        // Customer 2 is back, and their next code is refused.
        app.state.setCustomerID("customer_2")
        await becomes(.saved, entry)
        entry.type("LEO")
        apply(entry)
        await arrived(3)
        answers.answer(.success(.unknownCode))
        await becomes(.unknown, entry)

        // Then customer 1's code sends itself, and is refused too.
        app.connection.set(true)
        await until("a pause") { waits.all.count == 1 }
        waits.end()
        await arrived(4)
        XCTAssertEqual(answers.customers.last, "customer_1")
        XCTAssertEqual(entry.text, "LEO")
        XCTAssertEqual(entry.phase, .unknown)
        answers.fail(.deviceLimit)
        await settle()
        XCTAssertEqual(entry.text, "LEO")
        XCTAssertEqual(entry.phase, .unknown)
    }

    func testARefusalForTheCustomerBeforeIsNeverShown() async {
        let (state, answers) = (app.state, answers)
        // The reason is logged right before the fields hear of it. The other customer is named
        // at that moment, so the field doesn't know them yet.
        let entry = CodeEntry(
            codes: CustomerCodes(
                state: state,
                tools: .init(
                    send: { try await answers.send($0, for: $1, lost: $2) }, watcher: app.connection,
                    log: { _ in state.setCustomerID("customer_2") }),
                say: { _ in }))
        entry.type("MAYA")
        entry.apply()
        await arrived(1)
        var shown: [CodeEntry.Phase] = []
        let watching = entry.$phase.sink { shown.append($0) }
        answers.fail(.deviceLimit)
        await becomes(.typing, entry)
        await settle()
        XCTAssertEqual(shown, [.sending, .typing])
        watching.cancel()
    }

    func testARefusalLeavesWhatWasTypedElsewhereAlone() async {
        let other = entry("LEO")
        let entry = entry()
        apply(entry)
        await arrived(1)
        answers.answer(.success(.unknownCode))
        await becomes(.unknown, entry)
        XCTAssertEqual(other.text, "LEO")
        XCTAssertEqual(other.phase, .typing)
    }

    func testASavedCodeIsNotCalledSavedForTheNextCustomer() async {
        let entry = entry()
        apply(entry)
        await arrived(1)
        answers.answer(.success(.saved))
        await becomes(.saved, entry)
        app.state.setCustomerID("customer_1")
        await settle()
        XCTAssertEqual(entry.phase, .saved)

        app.state.setCustomerID("customer_2")
        await becomes(.typing, entry)
        XCTAssertEqual(entry.text, "MAYA")
        XCTAssertEqual(self.entry("").text, "")
        await settle()
        XCTAssertEqual(answers.codes.count, 1)

        // It goes to the new customer only when they press.
        apply(entry)
        await arrived(2)
        XCTAssertEqual(answers.customers, ["customer_1", "customer_2"])
        answers.answer(.success(.unknownCode))
        await becomes(.unknown, entry)
        app.state.setCustomerID("customer_1")
        await becomes(.saved, entry)
    }

    func testAWaitingCodeGoesOnlyToTheCustomerWhoAppliedIt() async {
        let (entry, connection) = await failedOffline()
        app.state.setCustomerID("customer_2")
        await becomes(.typing, entry)
        connection.set(true)
        await until("a pause") { waits.all.count == 1 }
        waits.end()
        await arrived(2)
        XCTAssertEqual(answers.customers, ["customer_1", "customer_1"])
        XCTAssertEqual(entry.phase, .typing)
        answers.answer(.success(.saved))
        await settle()
        XCTAssertEqual(entry.phase, .typing)
        XCTAssertEqual(savedCount, 0)
        XCTAssertEqual(app.said.phases, [.sending, .notSent])
    }

    func testAnAnswerForTheCustomerBeforeSaysNothing() async {
        for answer in [CodeResult.saved, .unknownCode] {
            app = FakeApp()
            let entry = entry()
            apply(entry)
            await arrived(1)
            app.state.setCustomerID("customer_2")
            // Also when the answer comes before the field heard of the new customer.
            answers.answer(.success(answer))
            await becomes(.typing, entry)
            await settle()
            XCTAssertEqual(entry.phase, .typing)
            XCTAssertTrue(entry.canApply)
            XCTAssertEqual(savedCount, 0)
            XCTAssertEqual(app.said.phases, [.sending])
        }
    }

    func testAPressGoesToTheCustomerOfThatMoment() async {
        let entry = entry()
        // The field hasn't heard of it yet.
        app.state.setCustomerID("customer_2")
        apply(entry)
        app.state.setCustomerID("customer_3")
        await arrived(1)
        XCTAssertEqual(answers.customers, ["customer_2"])
    }

    func testAPressNeverSendsACodeTheCustomerDidNotSee() async {
        app = FakeApp(isOnline: false)
        for (customerID, text) in [("customer_1", "MAYA"), ("customer_2", "LEO")] {
            app.state.setCustomerID(customerID)
            let entry = app.field(text)
            apply(entry)
            await until("sent") { answers.codes.last == text }
            answers.fail()
            await becomes(.notSent, entry)
        }
        let entry = entry("")
        XCTAssertEqual(entry.text, "LEO")
        app.state.setCustomerID("customer_1")
        apply(entry)
        XCTAssertEqual(entry.text, "MAYA")
        await settle()
        XCTAssertEqual(answers.codes, ["MAYA", "LEO"])
    }

    // MARK: No long wait

    func testAFieldStopsWaitingAndTheCodeStays() async {
        XCTAssertEqual(AppliedCode.patience, 10)
        let entry = entry()
        apply(entry)
        await arrived(1)
        await until("a wait") { app.patience.all.count == 1 }
        app.patience.end()
        await becomes(.notSent, entry)
        XCTAssertTrue(entry.canApply)
        XCTAssertEqual(self.entry("").phase, .notSent)

        // Pressing again waits for the send that is still on its way.
        apply(entry)
        XCTAssertEqual(entry.phase, .sending)
        await until("another wait") { app.patience.all.count == 2 }
        app.patience.end()
        await becomes(.notSent, entry)
        XCTAssertEqual(answers.codes.count, 1)

        answers.answer(.success(.saved))
        await becomes(.saved, entry)
        XCTAssertEqual(savedCount, 1)
        XCTAssertEqual(app.said.phases, [.sending, .notSent, .sending, .notSent, .saved])
    }

    func testALateAnswerIsNotTakenForAnotherCode() async {
        let entry = entry()
        apply(entry)
        await arrived(1)
        await until("a wait") { app.patience.all.count == 1 }
        app.patience.end()
        await becomes(.notSent, entry)
        entry.type("LEO")
        apply(entry)
        await arrived(2)
        // MAYA's answer.
        answers.answer(.success(.saved))
        await settle()
        XCTAssertEqual(entry.phase, .sending)
        XCTAssertEqual(savedCount, 0)
        answers.answer(.success(.unknownCode))
        await becomes(.unknown, entry)
        XCTAssertEqual(entry.text, "LEO")
    }

    func testALateAnswerIsNotTakenForAnotherCustomer() async {
        let entry = entry()
        apply(entry)
        await arrived(1)
        await until("a wait") { app.patience.all.count == 1 }
        app.patience.end()
        await becomes(.notSent, entry)
        app.state.setCustomerID("customer_2")
        answers.answer(.success(.saved))
        await settle()
        XCTAssertEqual(entry.phase, .typing)
        XCTAssertEqual(savedCount, 0)
    }

    // MARK: VoiceOver

    func testTriesNobodyPressedForAreQuietUntilTheyChangeSomething() async {
        let (entry, connection) = await failedOffline()
        for round in 1...2 {
            connection.set(false)
            connection.set(true)
            await until("pause \(round)") { waits.all.count == round }
            waits.end()
            await arrived(round + 1)
            connection.set(false)
            await settle()
            answers.fail()
            await becomes(.notSent, entry)
        }
        XCTAssertEqual(app.said.phases, [.sending, .notSent])
        connection.set(true)
        await until("a pause") { waits.all.count == 3 }
        waits.end()
        await arrived(4)
        answers.answer(.success(.saved))
        await becomes(.saved, entry)
        XCTAssertEqual(app.said.phases, [.sending, .notSent, .saved])
    }

    // MARK: The colours

    func testTheColoursAreReadableAsSmallText() {
        func light(_ hex: Int) -> Double {
            let parts = [16, 8, 0].map { shift -> Double in
                let part = Double(hex >> shift & 0xFF) / 255
                return part <= 0.04045 ? part / 12.92 : pow((part + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * parts[0] + 0.7152 * parts[1] + 0.0722 * parts[2]
        }
        func contrast(_ one: Int, _ other: Int) -> Double {
            let both = [light(one), light(other)].sorted()
            return (both[1] + 0.05) / (both[0] + 0.05)
        }
        XCTAssertEqual(contrast(0, 0xFFFFFF), 21, accuracy: 0.001)
        for color in [CodeColor.saved, CodeColor.savedHighContrast, CodeColor.unknown, CodeColor.problem] {
            for background in [0xFFFFFF, 0xF2F2F7] {
                XCTAssertGreaterThanOrEqual(contrast(color.light, background), 4.5, String(color.light, radix: 16))
            }
            for background in [0x000000, 0x1C1C1E] {
                XCTAssertGreaterThanOrEqual(contrast(color.dark, background), 4.5, String(color.dark, radix: 16))
            }
        }
        // Increase Contrast asks for 7 to 1.
        XCTAssertGreaterThanOrEqual(contrast(CodeColor.savedHighContrast.light, 0xF2F2F7), 7)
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
        let entry = CodeEntry(
            codes: CustomerCodes(tools: .init(watcher: FakeConnection(isOn: true), log: { _ in }), say: { _ in }))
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

    func testThePackageSendsForTheCustomerWhoPressed() async throws {
        Commish.state.reset()
        defer { Commish.state.reset() }
        let recorder = Recorder(saved)
        Commish.state.configure(
            appKey: appKey, apiURL: Commish.productionAPI, transport: recorder, service: UnsupportedDevice(),
            keys: MemoryKeyStore(), note: { _ in })
        Commish.setCustomerID("customer_1")
        let entry = CodeEntry(
            codes: CustomerCodes(tools: .init(watcher: FakeConnection(isOn: true), log: { _ in }), say: { _ in }))
        entry.type("MAYA")
        entry.apply()
        Commish.setCustomerID("customer_2")
        await until("sent") { recorder.requests.count == 1 }
        await becomes(.typing, entry)
        XCTAssertEqual(
            try JSONSerialization.jsonObject(with: XCTUnwrap(recorder.requests.last?.httpBody)) as? [String: String],
            ["code": "MAYA", "customerId": "customer_1"])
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
