import CryptoKit
import XCTest

#if canImport(DeviceCheck)
import DeviceCheck
#endif

@testable import CommishKit

final class SignedSenderTests: XCTestCase {
    private let first = FakeApple.keyID(1)
    private let second = FakeApple.keyID(2)

    private func signer(
        _ recorder: Recorder, _ apple: FakeApple = FakeApple(), _ keys: MemoryKeyStore = MemoryKeyStore(),
        pauses: Pauses = Pauses(), clock: Clock = Clock()
    ) -> CodeSender {
        CodeSender(
            appKey: appKey, apiURL: Commish.productionAPI, transport: recorder, service: apple, keys: keys,
            unsigned: { XCTFail("A code went unsigned.") }, pause: { pauses.add($0) }, now: { clock.now })
    }

    /// A store that holds a key from an earlier launch, on record.
    private func registeredStore() -> MemoryKeyStore {
        MemoryKeyStore(DeviceKey(id: "kept", stage: .registered))
    }

    private func send(_ sender: CodeSender) async throws -> CodeResult {
        try await sender.send(code: " TEST-7Q2KD ", customerID: " customer_1")
    }

    private func paths(_ recorder: Recorder) -> [String] {
        recorder.requests.map { $0.url!.absoluteString.replacingOccurrences(of: "https://app.commish.sh/api/v1/app/", with: "") }
    }

    private func body(_ request: URLRequest) throws -> [String: String] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String])
    }

    private func signedBytes(_ request: URLRequest) throws -> Data {
        try XCTUnwrap(Data(base64Encoded: XCTUnwrap(body(request)["clientData"])))
    }

    /// The one-time number inside each signed code, in order.
    private func signedNumbers(_ recorder: Recorder) throws -> [String] {
        try recorder.requests.filter { $0.url!.path.hasSuffix("/codes") }.map { request in
            try XCTUnwrap(
                (JSONSerialization.jsonObject(with: signedBytes(request)) as? [String: String])?["challenge"])
        }
    }

    private func hash(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    // MARK: The key and the signature

    func testTheFirstSendPutsAKeyOnRecordAndSigns() async throws {
        let recorder = Recorder(challenge(1), registered, challenge(2), saved)
        let apple = FakeApple()
        let keys = MemoryKeyStore()
        let result = try await send(signer(recorder, apple, keys))

        XCTAssertEqual(result, .saved)
        XCTAssertEqual(paths(recorder), ["challenges", "keys", "challenges", "codes"])
        for request in recorder.requests {
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(appKey)")
            XCTAssertFalse(request.httpShouldHandleCookies)
        }
        XCTAssertNil(recorder.requests[0].httpBody)
        XCTAssertEqual(recorder.requests[1].value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(recorder.requests[3].value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(
            try body(recorder.requests[1]),
            [
                "keyId": first, "attestation": Data("attestation of \(first)".utf8).base64EncodedString(),
                "challenge": number(1),
            ])

        let signed = try body(recorder.requests[3])
        XCTAssertEqual(Set(signed.keys), ["keyId", "assertion", "clientData"])
        XCTAssertEqual(signed["keyId"], first)
        XCTAssertEqual(signed["assertion"], Data("assertion 3".utf8).base64EncodedString())
        let bytes = try signedBytes(recorder.requests[3])
        XCTAssertEqual(
            try JSONSerialization.jsonObject(with: bytes) as? [String: String],
            ["appKey": appKey, "challenge": number(2), "code": "TEST-7Q2KD", "customerId": " customer_1"])
        XCTAssertEqual(
            apple.all,
            [.generate(first), .attest(first, hash(Data(number(1).utf8))), .assert(first, hash(bytes))])
        XCTAssertEqual(keys.key(for: appKey), DeviceKey(id: first, stage: .registered))
    }

    func testTheNextSendUsesTheSameKey() async throws {
        let recorder = Recorder(challenge(1), registered, challenge(2), saved, challenge(3), unknown)
        let apple = FakeApple()
        let sender = signer(recorder, apple)
        _ = try await send(sender)
        let result = try await send(sender)

        XCTAssertEqual(result, .unknownCode)
        XCTAssertEqual(Array(paths(recorder).dropFirst(4)), ["challenges", "codes"])
        XCTAssertEqual(apple.keysMade, 1)
        XCTAssertEqual(apple.signed, [first, first])
    }

    func testTwoSendsAtOnceMakeOneKey() async throws {
        let recorder = Recorder(challenge(1), registered, challenge(2), saved, challenge(3), saved)
        let apple = FakeApple()
        let sender = signer(recorder, apple)
        async let one = sender.send(code: "TEST-7Q2KD", customerID: "customer_1")
        async let two = sender.send(code: "TEST-7Q2KD", customerID: "customer_1")
        let results = try await [one, two]

        XCTAssertEqual(results, [.saved, .saved])
        XCTAssertEqual(apple.keysMade, 1)
        XCTAssertEqual(paths(recorder), ["challenges", "keys", "challenges", "codes", "challenges", "codes"])
        XCTAssertEqual(try signedNumbers(recorder), [number(2), number(3)])
    }

    func testAnImpossibleInputMakesNoRequestAndNoKey() async throws {
        let recorder = Recorder()
        let apple = FakeApple()
        let sender = signer(recorder, apple)
        for code in ["", "  \n", String(repeating: "T", count: 65), "TEST\u{0}"] {
            let result = try await sender.send(code: code, customerID: "c")
            XCTAssertEqual(result, .unknownCode)
        }
        let blank = await thrown { try await sender.send(code: "TEST", customerID: " ") }
        XCTAssertEqual(blank as? CommishError, .customerIDMissing)
        let long = await thrown {
            try await sender.send(code: "TEST", customerID: String(repeating: "c", count: 256))
        }
        XCTAssertEqual(long as? CommishError, .invalidRequest)
        let badKey = CodeSender(appKey: "cm_app_short", apiURL: Commish.productionAPI, transport: recorder, service: apple)
        let error = await thrown { try await badKey.send(code: "TEST", customerID: "c") }
        XCTAssertEqual(error as? CommishError, .invalidAppKey)
        XCTAssertTrue(recorder.requests.isEmpty)
        XCTAssertTrue(apple.all.isEmpty)
    }

    // MARK: Apple's answers

    func testABusyAppleIsAskedAgainAboutTheSameKey() async throws {
        let recorder = Recorder(challenge(1), registered, challenge(2), saved)
        let apple = FakeApple(attest: [.busy, .busy])
        let pauses = Pauses()
        let result = try await send(signer(recorder, apple, pauses: pauses))

        XCTAssertEqual(result, .saved)
        XCTAssertEqual(pauses.all, [1, 3])
        XCTAssertEqual(apple.attested, [first, first, first])
        XCTAssertEqual(apple.keysMade, 1)
    }

    func testAKeyAppleWasTooBusyForIsAttestedByTheNextSend() async throws {
        let recorder = Recorder(challenge(1), registered, challenge(2), saved)
        let apple = FakeApple(attest: [.busy, .busy, .busy])
        let keys = MemoryKeyStore()
        let pauses = Pauses()
        let clock = Clock()
        let sender = signer(recorder, apple, keys, pauses: pauses, clock: clock)
        let error = await thrown { try await self.send(sender) }

        XCTAssertEqual(error as? CommishError, .unavailable)
        XCTAssertEqual(pauses.all, [1, 3])
        XCTAssertEqual(keys.key(for: appKey), DeviceKey(id: first, stage: .made))

        // The same number, so the same hash: Apple asks for both.
        clock.pass(239)
        let result = try await send(sender)
        XCTAssertEqual(result, .saved)
        XCTAssertEqual(apple.keysMade, 1)
        let asked = apple.all.filter { if case .attest = $0 { return true } else { return false } }
        XCTAssertEqual(asked, Array(repeating: .attest(first, hash(Data(number(1).utf8))), count: 4))
        XCTAssertEqual(try body(recorder.requests[1])["challenge"], number(1))
    }

    func testAnOldNumberIsNotUsedForALaterAttestation() async throws {
        let recorder = Recorder(challenge(1), challenge(2), registered, challenge(3), saved)
        let apple = FakeApple(attest: [.busy, .busy, .busy])
        let clock = Clock()
        let sender = signer(recorder, apple, clock: clock)
        _ = await thrown { try await self.send(sender) }
        clock.pass(240)
        let result = try await send(sender)
        XCTAssertEqual(result, .saved)
        XCTAssertEqual(apple.attested, [first, first, first, first])
        XCTAssertEqual(try body(recorder.requests[2])["challenge"], number(2))
    }

    func testAKeyAppleWontAttestIsReplacedOnce() async throws {
        let recorder = Recorder(challenge(1), challenge(2), registered, challenge(3), saved)
        let result = try await send(signer(recorder, FakeApple(attest: [.other])))
        XCTAssertEqual(result, .saved)

        let keys = MemoryKeyStore()
        let apple = FakeApple(attest: [.keyGone, .other])
        let error = await thrown { try await self.send(self.signer(Recorder(challenge(1), challenge(2)), apple, keys)) }
        // Apple's own failure can pass, so it never says "trying again will not help".
        XCTAssertEqual(error as? CommishError, .unavailable)
        XCTAssertEqual(apple.keysMade, 2)
        XCTAssertNil(keys.key(for: appKey))
    }

    func testAKeyThatIsGoneIsReplaced() async throws {
        let recorder = Recorder(challenge(1), challenge(2), registered, challenge(3), saved)
        let apple = FakeApple(assert: [.keyGone])
        let keys = registeredStore()
        let result = try await send(signer(recorder, apple, keys))

        XCTAssertEqual(result, .saved)
        XCTAssertEqual(paths(recorder), ["challenges", "challenges", "keys", "challenges", "codes"])
        XCTAssertEqual(apple.signed, ["kept", first])
        XCTAssertEqual(keys.key(for: appKey), DeviceKey(id: first, stage: .registered))
    }

    func testAKeyThatIsGoneTwiceIsUnavailable() async {
        let recorder = Recorder(challenge(1), challenge(2), registered, challenge(3))
        let apple = FakeApple(assert: [.keyGone, .keyGone])
        let error = await thrown { try await self.send(self.signer(recorder, apple, self.registeredStore())) }
        XCTAssertEqual(error as? CommishError, .unavailable)
        XCTAssertEqual(apple.keysMade, 1)
    }

    func testAKeyThatFailsToSignThreeSendsInARowIsReplaced() async throws {
        // Busy is a failure of the device here: signing asks no service of Apple's.
        for failure in [AttestFailure.other, .busy] {
            let keys = registeredStore()
            let apple = FakeApple(assert: [failure, failure, failure])
            let recorder = Recorder(
                challenge(1), challenge(2), challenge(3), challenge(4), registered, challenge(5), saved)
            let sender = signer(recorder, apple, keys)
            for failures in 1...2 {
                let error = await thrown { try await self.send(sender) }
                XCTAssertEqual(error as? CommishError, .unavailable)
                XCTAssertEqual(
                    keys.key(for: appKey), DeviceKey(id: "kept", stage: .registered, failures: failures))
            }
            let result = try await send(sender)
            XCTAssertEqual(result, .saved)
            XCTAssertEqual(apple.signed, ["kept", "kept", "kept", first])
            XCTAssertEqual(keys.key(for: appKey), DeviceKey(id: first, stage: .registered))
        }
    }

    func testAnAnswerBetweenFailuresStartsTheCountAgain() async throws {
        for answer in [saved, unknown] {
            let keys = registeredStore()
            let apple = FakeApple(assert: [.other, .other, nil, .other, .other])
            let recorder = Recorder(
                challenge(1), challenge(2), challenge(3), answer, challenge(4), challenge(5))
            let sender = signer(recorder, apple, keys)
            for _ in 1...2 { _ = await thrown { try await self.send(sender) } }
            _ = try await send(sender)
            XCTAssertEqual(keys.key(for: appKey), DeviceKey(id: "kept", stage: .registered))
            for _ in 1...2 { _ = await thrown { try await self.send(sender) } }
            XCTAssertEqual(apple.keysMade, 0)
            XCTAssertEqual(keys.key(for: appKey)?.failures, 2)
        }
    }

    func testAKeyWhoseSignaturesAreAlwaysStaleIsReplacedByTheThirdSend() async throws {
        let keys = registeredStore()
        let apple = FakeApple()
        for _ in 1...2 {
            let recorder = Recorder(
                challenge(1), staleSignature, challenge(2), staleSignature, challenge(3), staleSignature)
            let error = await thrown { try await self.send(self.signer(recorder, apple, keys)) }
            XCTAssertEqual(error as? CommishError, .unavailable)
        }
        XCTAssertEqual(apple.keysMade, 0)
        let recorder = Recorder(
            challenge(1), staleSignature, challenge(2), staleSignature, challenge(3), staleSignature,
            challenge(4), registered, challenge(5), saved)
        let result = try await send(signer(recorder, apple, keys))
        XCTAssertEqual(result, .saved)
        XCTAssertEqual(apple.keysMade, 1)
    }

    func testBeingOfflineOrRefusedForNowNeverCostsAKey() async {
        let keys = registeredStore()
        let apple = FakeApple()
        let replies: [Recorder.Reply] = [
            .failure(.notConnectedToInternet), .answer(503, "{}"), .answer(500, "{}"), .answer(429, "{}"),
        ]
        for reply in replies {
            for _ in 1...4 {
                let onCode = Recorder(challenge(1), reply, challenge(2), reply, challenge(3), reply)
                _ = await thrown { try await self.send(self.signer(onCode, apple, keys)) }
                _ = await thrown { try await self.send(self.signer(Recorder(reply, reply, reply), apple, keys)) }
            }
        }
        XCTAssertEqual(keys.key(for: appKey), DeviceKey(id: "kept", stage: .registered))
        XCTAssertEqual(apple.keysMade, 0)
    }

    func testOnlyTwoRefusalsByCommishAreFinal() async {
        // Gone, then refused.
        let gone = Recorder(challenge(1), attestationRequired, challenge(2), attestationRefused)
        let first = await thrown { try await self.send(self.signer(gone, FakeApple(), self.registeredStore())) }
        XCTAssertEqual(first as? CommishError, .unavailable)
        XCTAssertEqual(gone.requests.count, 4)

        // Refused, then gone.
        let refused = Recorder(challenge(1), signatureRefused, challenge(2))
        let apple = FakeApple(attest: [.other])
        let second = await thrown { try await self.send(self.signer(refused, apple, self.registeredStore())) }
        XCTAssertEqual(second as? CommishError, .unavailable)
        XCTAssertEqual(refused.requests.count, 3)
    }

    func testThreeKeysAnHourAreTheMost() async throws {
        let keys = MemoryKeyStore()
        let clock = Clock()
        let apple = FakeApple()
        let refused = Recorder(challenge(1), attestationRefused, challenge(2), attestationRefused)
        _ = await thrown { try await self.send(self.signer(refused, apple, keys, clock: clock)) }
        XCTAssertEqual(apple.keysMade, 2)

        clock.pass(60)
        let third = Recorder(challenge(3), attestationRefused)
        let error = await thrown { try await self.send(self.signer(third, apple, keys, clock: clock)) }
        XCTAssertEqual(error as? CommishError, .unavailable)
        XCTAssertEqual(apple.keysMade, 3)

        let calls = apple.all.count
        let bounded = Recorder()
        clock.pass(3539)
        let again = await thrown { try await self.send(self.signer(bounded, apple, keys, clock: clock)) }
        XCTAssertEqual(again as? CommishError, .unavailable)
        XCTAssertEqual(apple.all.count, calls)
        XCTAssertTrue(bounded.requests.isEmpty)

        // The first two are an hour old now.
        clock.pass(1)
        let later = Recorder(challenge(4), registered, challenge(5), saved)
        let result = try await send(signer(later, apple, keys, clock: clock))
        XCTAssertEqual(result, .saved)
        XCTAssertEqual(apple.keysMade, 4)
    }

    // MARK: Interrupted registrations

    func testAnInterruptedRegistrationIsSentAgain() async throws {
        let interruptions: [Recorder.Reply] = [.answer(429, "{}"), .answer(500, "{}"), .failure(.cancelled)]
        for interruption in interruptions {
            let recorder = Recorder(challenge(1), interruption, registered, challenge(2), saved)
            let apple = FakeApple()
            let keys = MemoryKeyStore()
            let clock = Clock()
            let sender = signer(recorder, apple, keys, clock: clock)
            _ = await thrown { try await self.send(sender) }
            XCTAssertEqual(keys.key(for: appKey), DeviceKey(id: first, stage: .attested))

            clock.pass(239)
            let result = try await send(sender)
            XCTAssertEqual(result, .saved)
            XCTAssertEqual(paths(recorder), ["challenges", "keys", "keys", "challenges", "codes"])
            XCTAssertEqual(recorder.requests[1], recorder.requests[2])
            XCTAssertEqual(apple.keysMade, 1)
            XCTAssertEqual(apple.attested, [first])
        }
    }

    func testARegistrationThatArrivedAfterAllIsNotARefusal() async throws {
        // The first send's answer was lost to a cancelled task. The number is used up.
        let recorder = Recorder(challenge(1), .failure(.cancelled), attestationRefused, challenge(2), saved)
        let apple = FakeApple()
        let sender = signer(recorder, apple)
        _ = await thrown { try await self.send(sender) }
        let result = try await send(sender)
        XCTAssertEqual(result, .saved)
        XCTAssertEqual(apple.keysMade, 1)
    }

    func testAServerThatWasDownGetsTheSameRegistration() async throws {
        let down = Recorder.Reply.answer(503, "{}")
        let recorder = Recorder(
            challenge(1), down, down, down, down, down, down, registered, challenge(2), saved)
        let apple = FakeApple()
        let sender = signer(recorder, apple)
        let error = await thrown { try await self.send(sender) }
        XCTAssertEqual(error as? CommishError, .unavailable)
        let result = try await send(sender)
        XCTAssertEqual(result, .saved)
        XCTAssertEqual(recorder.requests[1], recorder.requests[7])
        XCTAssertEqual(apple.attested, [first])
    }

    func testAnAttestedKeyIsNeverAttestedAgain() async throws {
        // Too late for the same registration, or after the app was closed: the code says
        // whether Commish has the key.
        for wasClosed in [false, true] {
            let recorder = Recorder(challenge(1), .answer(500, "{}"), challenge(2), saved)
            let apple = FakeApple()
            let keys = MemoryKeyStore()
            let clock = Clock()
            let sender = signer(recorder, apple, keys, clock: clock)
            _ = await thrown { try await self.send(sender) }
            if !wasClosed { clock.pass(240) }
            let result = try await send(wasClosed ? signer(recorder, apple, keys, clock: clock) : sender)
            XCTAssertEqual(result, .saved)
            XCTAssertEqual(apple.attested, [first])
            XCTAssertEqual(keys.key(for: appKey), DeviceKey(id: first, stage: .registered))
        }
    }

    func testAnAttestedKeyCommishDoesNotHaveIsReplaced() async throws {
        let recorder = Recorder(
            challenge(1), attestationRequired, challenge(2), registered, challenge(3), saved)
        let apple = FakeApple()
        let keys = MemoryKeyStore(DeviceKey(id: "kept", stage: .attested))
        let result = try await send(signer(recorder, apple, keys))
        XCTAssertEqual(result, .saved)
        XCTAssertEqual(apple.attested, [first])
        XCTAssertEqual(apple.signed, ["kept", first])
    }

    // MARK: A service that hangs

    func testAnAttestationThatHangsIsLeftBehind() async throws {
        let recorder = Recorder(challenge(1), challenge(2), saved)
        let apple = FakeApple()
        let keys = MemoryKeyStore()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let (ended, end) = AsyncStream<Void>.makeStream()
        apple.hold = { call in
            guard case .attest = call else { return }
            for await _ in gate {}
            end.finish()
        }
        var sender = signer(recorder, apple, keys)
        sender.appleLimit = 0.05
        let error = await thrown { [sender] in try await self.send(sender) }
        XCTAssertEqual(error as? CommishError, .unavailable)
        XCTAssertEqual(keys.key(for: appKey), DeviceKey(id: first, stage: .attested))

        // Apple's late answer changes nothing.
        open.finish()
        for await _ in ended {}
        for _ in 1...20 { await Task.yield() }
        XCTAssertEqual(keys.key(for: appKey), DeviceKey(id: first, stage: .attested))
        XCTAssertEqual(recorder.requests.count, 1)

        sender.appleLimit = 30
        let result = try await send(sender)
        XCTAssertEqual(result, .saved)
        XCTAssertEqual(apple.attested, [first])
        XCTAssertEqual(paths(recorder), ["challenges", "challenges", "codes"])
    }

    func testAKeyThatHangsInTheMakingCounts() async {
        let apple = FakeApple()
        let keys = MemoryKeyStore()
        let (gate, open) = AsyncStream<Void>.makeStream()
        apple.hold = { _ in for await _ in gate {} }
        var sender = signer(Recorder(), apple, keys)
        sender.appleLimit = 0.05
        let error = await thrown { [sender] in try await self.send(sender) }
        XCTAssertEqual(error as? CommishError, .unavailable)
        XCTAssertNil(keys.key(for: appKey))
        XCTAssertEqual(keys.timesMade(for: appKey).count, 1)
        open.finish()
    }

    func testASignatureThatHangsEndsTheSendAndLetsTheNextOneIn() async throws {
        let recorder = Recorder(challenge(1), challenge(2), challenge(3), challenge(4), registered, challenge(5), saved)
        let apple = FakeApple()
        let keys = registeredStore()
        let (gate, open) = AsyncStream<Void>.makeStream()
        apple.hold = { call in
            if case .assert("kept", _) = call { for await _ in gate {} }
        }
        var sender = signer(recorder, apple, keys)
        sender.appleLimit = 0.05
        for sends in 1...3 {
            let error = await thrown { [sender] in try await self.send(sender) }
            XCTAssertEqual(error as? CommishError, .unavailable)
            XCTAssertEqual(recorder.requests.count, sends)
            XCTAssertEqual(keys.key(for: appKey)?.failures, sends < 3 ? sends : nil)
        }
        sender.appleLimit = 30
        let result = try await send(sender)
        XCTAssertEqual(result, .saved)
        XCTAssertEqual(apple.signed.last, first)
        open.finish()
    }

    func testAppleGetsThirtySecondsAndASendSixty() {
        XCTAssertEqual(signer(Recorder()).appleLimit, 30)
        XCTAssertEqual(signer(Recorder()).sendLimit, 60)
    }

    // MARK: The limit of one send

    func testASendThatTakesTooLongEndsAndTheNextOneRuns() async throws {
        let recorder = Recorder(challenge(1), saved, challenge(2), saved)
        let (gate, open) = AsyncStream<Void>.makeStream()
        // The first code's answer comes too late, and the request can't be stopped.
        recorder.hold = { if $0 == 2 { for await _ in gate {} } }
        let keys = registeredStore()
        var sender = signer(recorder, FakeApple(), keys)
        sender.sendLimit = 0.3
        let first = Task { [sender] in try await sender.send(code: "TEST-7Q2KD", customerID: "c") }
        while recorder.requests.count < 2 { await Task.yield() }
        let second = Task { [sender] in try await sender.send(code: "TEST-7Q2KD", customerID: "c") }

        let error = await thrown { try await first.value }
        XCTAssertEqual(error as? CommishError, .unavailable)
        let result = try await second.value
        XCTAssertEqual(result, .saved)
        XCTAssertEqual(recorder.requests.count, 4)
        XCTAssertEqual(keys.key(for: appKey), DeviceKey(id: "kept", stage: .registered))
        open.finish()
    }

    func testTheLimitDoesNotStartInTheLine() async throws {
        let recorder = Recorder(challenge(1), saved)
        var sender = signer(recorder, FakeApple(), registeredStore())
        sender.sendLimit = 0.3
        let (gate, open) = AsyncStream<Void>.makeStream()
        let (started, start) = AsyncStream<Void>.makeStream()
        let turns = sender.turns
        let holder = Task {
            try await turns.take {
                start.finish()
                for await _ in gate {}
            }
        }
        for await _ in started {}
        let waiter = Task { [sender] in try await sender.send(code: "TEST-7Q2KD", customerID: "c") }
        while await turns.line < 1 { await Task.yield() }
        try await Task.sleep(nanoseconds: 400_000_000)
        open.finish()
        try await holder.value
        let result = try await waiter.value
        XCTAssertEqual(result, .saved)
    }

    func testNothingStartsWithoutTimeLeft() async {
        for keys in [MemoryKeyStore(), registeredStore()] {
            let recorder = Recorder()
            let apple = FakeApple()
            var sender = signer(recorder, apple, keys)
            sender.sendLimit = 0
            let error = await thrown { [sender] in try await self.send(sender) }
            XCTAssertEqual(error as? CommishError, .unavailable)
            XCTAssertTrue(recorder.requests.isEmpty)
            XCTAssertTrue(apple.all.isEmpty)
        }
    }

    func testAPauseThatOutlastsTheSendEndsIt() async {
        let recorder = Recorder(.answer(503, "{}"), challenge(1), saved)
        let pauses = Pauses()
        var sender = signer(recorder, FakeApple(), registeredStore(), pauses: pauses)
        sender.sendLimit = 0.4
        let error = await thrown { [sender] in try await self.send(sender) }
        XCTAssertEqual(error as? CommishError, .unavailable)
        XCTAssertEqual(recorder.requests.count, 1)
        XCTAssertTrue(pauses.all.isEmpty)
    }

    func testAnAttestationCutShortByTheLimitIsNotAskedForAgain() async throws {
        let recorder = Recorder(challenge(1), challenge(2), saved)
        let apple = FakeApple()
        let keys = MemoryKeyStore()
        let (gate, open) = AsyncStream<Void>.makeStream()
        apple.hold = { if case .attest = $0 { for await _ in gate {} } }
        var sender = signer(recorder, apple, keys)
        sender.sendLimit = 0.2
        let error = await thrown { [sender] in try await self.send(sender) }
        XCTAssertEqual(error as? CommishError, .unavailable)
        XCTAssertEqual(keys.key(for: appKey), DeviceKey(id: first, stage: .attested))
        open.finish()

        sender.sendLimit = 60
        let result = try await send(sender)
        XCTAssertEqual(result, .saved)
        XCTAssertEqual(apple.attested, [first])
    }

    func testARegistrationCutShortByTheLimitMayHaveArrived() async throws {
        let recorder = Recorder(challenge(1), registered, attestationRefused, challenge(2), saved)
        let (gate, open) = AsyncStream<Void>.makeStream()
        recorder.hold = { if $0 == 2 { for await _ in gate {} } }
        let apple = FakeApple()
        let keys = MemoryKeyStore()
        var sender = signer(recorder, apple, keys)
        sender.sendLimit = 0.2
        let error = await thrown { [sender] in try await self.send(sender) }
        XCTAssertEqual(error as? CommishError, .unavailable)
        XCTAssertEqual(keys.key(for: appKey), DeviceKey(id: first, stage: .attested))
        open.finish()

        sender.sendLimit = 60
        let result = try await send(sender)
        XCTAssertEqual(result, .saved)
        XCTAssertEqual(apple.keysMade, 1)
        XCTAssertEqual(paths(recorder), ["challenges", "keys", "keys", "challenges", "codes"])
    }

    func testASignatureCutShortByTheLimitDoesNotCountAgainstTheKey() async {
        let apple = FakeApple()
        let keys = registeredStore()
        let (gate, open) = AsyncStream<Void>.makeStream()
        apple.hold = { _ in for await _ in gate {} }
        var sender = signer(Recorder(challenge(1)), apple, keys)
        sender.sendLimit = 0.2
        let error = await thrown { [sender] in try await self.send(sender) }
        XCTAssertEqual(error as? CommishError, .unavailable)
        XCTAssertEqual(apple.signed, ["kept"])
        XCTAssertEqual(keys.key(for: appKey), DeviceKey(id: "kept", stage: .registered))
        open.finish()
    }

    func testCancellingStopsARequestInFlight() async {
        let transport = SlowTransport()
        let sender = CodeSender(
            appKey: appKey, apiURL: Commish.productionAPI, transport: transport, service: UnsupportedDevice())
        let task = Task { [sender] in try await sender.send(code: "TEST-7Q2KD", customerID: "c") }
        while !transport.isAsked { await Task.yield() }
        task.cancel()
        let error = await thrown { try await task.value }
        XCTAssertTrue(error is CancellationError)
        XCTAssertTrue(transport.wasStopped)
    }

    #if canImport(DeviceCheck)
    func testReadsApplesErrors() {
        XCTAssertEqual(AppleAttestService.failure(DCError(.serverUnavailable)), .busy)
        XCTAssertEqual(AppleAttestService.failure(DCError(.invalidKey)), .keyGone)
        XCTAssertEqual(AppleAttestService.failure(DCError(.invalidInput)), .keyGone)
        XCTAssertEqual(AppleAttestService.failure(DCError(.unknownSystemFailure)), .other)
        XCTAssertEqual(AppleAttestService.failure(DCError(.featureUnsupported)), .other)
        XCTAssertEqual(AppleAttestService.failure(URLError(.timedOut)), .other)
    }
    #endif

    // MARK: Commish's refusals

    func testAKeyCommishDoesNotHaveIsReplaced() async throws {
        let recorder = Recorder(
            challenge(1), attestationRequired, challenge(2), registered, challenge(3), saved)
        let apple = FakeApple()
        let result = try await send(signer(recorder, apple, registeredStore()))
        XCTAssertEqual(result, .saved)
        XCTAssertEqual(apple.signed, ["kept", first])

        let again = Recorder(
            challenge(1), attestationRequired, challenge(2), registered, challenge(3), attestationRequired)
        let keys = registeredStore()
        let other = FakeApple()
        let error = await thrown { try await self.send(self.signer(again, other, keys)) }
        XCTAssertEqual(error as? CommishError, .unavailable)
        XCTAssertEqual(again.requests.count, 6)
        XCTAssertEqual(other.keysMade, 1)
        XCTAssertNil(keys.key(for: appKey))
    }

    func testAStaleSignatureIsMadeAgainWithAFreshNumber() async throws {
        let recorder = Recorder(challenge(1), staleSignature, challenge(2), staleSignature, challenge(3), saved)
        let apple = FakeApple()
        let result = try await send(signer(recorder, apple, registeredStore()))
        XCTAssertEqual(result, .saved)
        XCTAssertEqual(try signedNumbers(recorder), [number(1), number(2), number(3)])
        XCTAssertEqual(apple.signed, ["kept", "kept", "kept"])

        let always = Recorder(
            challenge(1), staleSignature, challenge(2), staleSignature, challenge(3), staleSignature,
            challenge(4), saved)
        let keys = registeredStore()
        let error = await thrown { try await self.send(self.signer(always, FakeApple(), keys)) }
        XCTAssertEqual(error as? CommishError, .unavailable)
        XCTAssertEqual(always.requests.count, 6)
        XCTAssertNotNil(keys.key(for: appKey))
    }

    func testALostAnswerDoesNotAllowMoreStaleSignatures() async {
        let recorder = Recorder(
            challenge(1), staleSignature, challenge(2), staleSignature, challenge(3), .answer(503, "{}"),
            challenge(4), staleSignature, challenge(5), saved)
        let error = await thrown { try await self.send(self.signer(recorder, FakeApple(), self.registeredStore())) }
        XCTAssertEqual(error as? CommishError, .unavailable)
        XCTAssertEqual(recorder.requests.count, 8)
    }

    func testARefusedSignatureGetsANewKeyOnce() async throws {
        let recorder = Recorder(challenge(1), signatureRefused, challenge(2), registered, challenge(3), saved)
        let result = try await send(signer(recorder, FakeApple(), registeredStore()))
        XCTAssertEqual(result, .saved)

        let again = Recorder(
            challenge(1), signatureRefused, challenge(2), registered, challenge(3), signatureRefused)
        let apple = FakeApple()
        let error = await thrown { try await self.send(self.signer(again, apple, self.registeredStore())) }
        XCTAssertEqual(error as? CommishError, .attestationRefused)
        XCTAssertEqual(again.requests.count, 6)
        XCTAssertEqual(apple.keysMade, 1)
    }

    func testARefusedAttestationGetsANewKeyOnce() async throws {
        let recorder = Recorder(
            challenge(1), attestationRefused, challenge(2), registered, challenge(3), saved)
        let apple = FakeApple()
        let result = try await send(signer(recorder, apple))
        XCTAssertEqual(result, .saved)
        XCTAssertEqual(apple.attested, [first, second])
        XCTAssertEqual(apple.signed, [second])

        let again = Recorder(challenge(1), attestationRefused, challenge(2), attestationRefused)
        let keys = MemoryKeyStore()
        let other = FakeApple()
        let error = await thrown { try await self.send(self.signer(again, other, keys)) }
        XCTAssertEqual(error as? CommishError, .attestationRefused)
        XCTAssertEqual(other.keysMade, 2)
        XCTAssertNil(keys.key(for: appKey))
    }

    func testRefusalsOfTheNumberAreThrownAsTheyAre() async {
        let refusals: [(Recorder.Reply, CommishError)] = [
            (refusal(401, "invalid_app_key"), .invalidAppKey),
            (.answer(429, "{}", ["Retry-After": "600"]), .rateLimited(retryAfter: 600)),
            (refusal(422, "invalid_request"), .invalidRequest),
            (refusal(409, "attestation_required"), .unavailable),
        ]
        for (reply, expected) in refusals {
            let recorder = Recorder(reply)
            let error = await thrown { try await self.send(self.signer(recorder)) }
            XCTAssertEqual(error as? CommishError, expected, "\(reply)")
            XCTAssertEqual(recorder.requests.count, 1, "\(reply)")
        }
    }

    func testANumberOfAnotherShapeIsNotUsed() async {
        let shapes = [
            "", String(repeating: "a", count: 42), String(repeating: "a", count: 44),
            String(repeating: "a", count: 42) + "+", String(repeating: "a", count: 42) + "é",
            String(repeating: "a", count: 42) + "\\n",
        ]
        let answers = shapes.map { #"{"data":{"challenge":"\#($0)"}}"# } + ["{}", "<html>", #"{"data":{"challenge":7}}"#]
        for answer in answers {
            let recorder = Recorder(.answer(200, answer))
            let apple = FakeApple()
            let error = await thrown { try await self.send(self.signer(recorder, apple)) }
            XCTAssertEqual(error as? CommishError, .unavailable, answer)
            XCTAssertEqual(recorder.requests.count, 1, answer)
            XCTAssertTrue(apple.attested.isEmpty, answer)
        }
    }

    // MARK: Lost answers

    func testALostAnswerIsNeverFollowedByTheSameBytes() async throws {
        for lost in [Recorder.Reply.failure(.networkConnectionLost), .answer(503, "{}")] {
            let recorder = Recorder(challenge(1), lost, challenge(2), lost, challenge(3), saved)
            let pauses = Pauses()
            let result = try await send(signer(recorder, FakeApple(), registeredStore(), pauses: pauses))
            XCTAssertEqual(result, .saved)
            XCTAssertEqual(pauses.all, [0.5, 2])
            XCTAssertEqual(try signedNumbers(recorder), [number(1), number(2), number(3)])
            let codes = [recorder.requests[1], recorder.requests[3], recorder.requests[5]]
            XCTAssertEqual(try Set(codes.map { try body($0)["clientData"] }).count, 3)
            XCTAssertEqual(try Set(codes.map { try body($0)["assertion"] }).count, 3)
        }
    }

    func testThreeLostAnswersAreTheMost() async {
        let lost = Recorder.Reply.failure(.timedOut)
        let recorder = Recorder(challenge(1), lost, challenge(2), lost, challenge(3), lost, challenge(4), saved)
        let error = await thrown { try await self.send(self.signer(recorder, FakeApple(), self.registeredStore())) }
        XCTAssertEqual(error as? CommishError, .unavailable)
        XCTAssertEqual(recorder.requests.count, 6)
    }

    func testARefusalAfterALostRegistrationGoesOnToSign() async throws {
        let recorder = Recorder(
            challenge(1), .failure(.networkConnectionLost), attestationRefused, challenge(2), saved)
        let apple = FakeApple()
        let keys = MemoryKeyStore()
        let result = try await send(signer(recorder, apple, keys))
        XCTAssertEqual(result, .saved)
        XCTAssertEqual(paths(recorder), ["challenges", "keys", "keys", "challenges", "codes"])
        XCTAssertEqual(apple.keysMade, 1)
        XCTAssertEqual(keys.key(for: appKey), DeviceKey(id: first, stage: .registered))
    }

    func testARegistrationLostOnEveryTryGoesOnToSign() async throws {
        // It never arrived, so Commish asks for a key and gets a new one.
        let lost = Recorder.Reply.answer(503, "{}")
        let recorder = Recorder(
            challenge(1), lost, lost, lost, challenge(2), attestationRequired, challenge(3), registered,
            challenge(4), saved)
        let apple = FakeApple()
        let result = try await send(signer(recorder, apple))
        XCTAssertEqual(result, .saved)
        XCTAssertEqual(apple.signed, [first, second])
    }

    // MARK: Cancelling

    func testCancellingStopsIt() async {
        let recorder = Recorder(challenge(1), .failure(.cancelled), saved)
        let error = await thrown { try await self.send(self.signer(recorder, FakeApple(), self.registeredStore())) }
        XCTAssertTrue(error is CancellationError)
        XCTAssertEqual(recorder.requests.count, 2)

        // A task cancelled while it waits for Apple.
        var waiting = signer(Recorder(challenge(1)), FakeApple(attest: [.busy]))
        waiting.pause = { _ in throw CancellationError() }
        let second = await thrown { [waiting] in try await self.send(waiting) }
        XCTAssertTrue(second is CancellationError)
    }

    func testACancelledTaskSignsNothing() async {
        let recorder = Recorder(challenge(1), saved)
        let task = Cancellable<CodeResult>()
        recorder.arrived = { _ in task.cancel() }
        let apple = FakeApple()
        let keys = registeredStore()
        let sender = signer(recorder, apple, keys)
        let error = await thrown { try await task.run { try await sender.send(code: "TEST-7Q2KD", customerID: "c") } }
        XCTAssertTrue(error is CancellationError)
        XCTAssertTrue(apple.all.isEmpty)
    }

    func testACancelledTaskMakesNoKey() async {
        // Cancelled when Commish says it doesn't have the key, just before a new one.
        let recorder = Recorder(challenge(1), attestationRequired)
        let task = Cancellable<CodeResult>()
        recorder.arrived = { if $0 == 2 { task.cancel() } }
        let apple = FakeApple()
        let sender = signer(recorder, apple, registeredStore())
        let error = await thrown { try await task.run { try await sender.send(code: "TEST-7Q2KD", customerID: "c") } }
        XCTAssertTrue(error is CancellationError)
        XCTAssertEqual(apple.keysMade, 0)
    }

    func testACancelledCallTakesNoTurn() async throws {
        let turns = Turns()
        let task = Task {
            cancelThisTask()
            try await turns.take { XCTFail("It was cancelled.") }
        }
        let error = await thrown { try await task.value }
        XCTAssertTrue(error is CancellationError)
        let next = try await turns.take { true }
        XCTAssertTrue(next)
    }

    func testTheLineKeepsItsOrder() async throws {
        let turns = Turns()
        let order = Notes()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let (started, start) = AsyncStream<Void>.makeStream()
        let holder = Task {
            try await turns.take {
                start.finish()
                for await _ in gate {}
            }
        }
        for await _ in started {}
        var waiters: [Task<Void, any Error>] = []
        for place in 1...4 {
            waiters.append(Task { try await turns.take { order.add("\(place)") } })
            while await turns.line < place { await Task.yield() }
        }
        open.finish()
        try await holder.value
        for waiter in waiters { try await waiter.value }
        XCTAssertEqual(order.all, ["1", "2", "3", "4"])
    }

    func testACancelledCallLeavesTheLine() async throws {
        let turns = Turns()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let (started, start) = AsyncStream<Void>.makeStream()
        let holder = Task {
            try await turns.take {
                start.finish()
                for await _ in gate {}
            }
        }
        for await _ in started {}
        let waiter = Task { try await turns.take { XCTFail("It was cancelled.") } }
        while await turns.line < 1 { await Task.yield() }
        waiter.cancel()
        let error = await thrown { try await waiter.value }
        XCTAssertTrue(error is CancellationError)

        open.finish()
        try await holder.value
        let next = try await turns.take { true }
        XCTAssertTrue(next)
    }

    // MARK: The store

    func testTheKeyIsKeptForItsAppKey() {
        let app = "cm_app_test_\(UUID().uuidString)"
        let store = DefaultsKeyStore()
        defer {
            store.keep(nil, for: app)
            UserDefaults.standard.removeObject(forKey: DefaultsKeyStore.timesName(for: app))
        }
        XCTAssertNil(store.key(for: app))
        for stage in [DeviceKey.Stage.made, .attested, .registered] {
            let key = DeviceKey(id: first, stage: stage, failures: 2)
            store.keep(key, for: app)
            XCTAssertEqual(DefaultsKeyStore().key(for: app), key)
        }
        XCTAssertNil(store.key(for: app + "2"))
        XCTAssertEqual(store.timesMade(for: app), [])
        let times = [Date(timeIntervalSince1970: 1_800_000_000), Date(timeIntervalSince1970: 1_800_000_060)]
        store.keep(timesMade: times, for: app)
        XCTAssertEqual(DefaultsKeyStore().timesMade(for: app), times)
        store.keep(nil, for: app)
        XCTAssertNil(store.key(for: app))
    }
}
