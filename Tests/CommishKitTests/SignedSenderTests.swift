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
        pauses: Pauses = Pauses()
    ) -> CodeSender {
        CodeSender(
            appKey: appKey, apiURL: Commish.productionAPI, transport: recorder, service: apple, keys: keys,
            unsigned: { XCTFail("A code went unsigned.") }, pause: { pauses.add($0) })
    }

    /// A store that holds a key from an earlier launch, on record.
    private func registeredStore() -> MemoryKeyStore {
        MemoryKeyStore(DeviceKey(id: "kept", isRegistered: true))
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
            ["challenge": number(2), "code": "TEST-7Q2KD", "customerId": " customer_1"])
        XCTAssertEqual(
            apple.all,
            [.generate(first), .attest(first, hash(Data(number(1).utf8))), .assert(first, hash(bytes))])
        XCTAssertEqual(keys.key(for: appKey), DeviceKey(id: first, isRegistered: true))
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
        let recorder = Recorder(challenge(1), challenge(2), registered, challenge(3), saved)
        let apple = FakeApple(attest: [.busy, .busy, .busy])
        let keys = MemoryKeyStore()
        let pauses = Pauses()
        let sender = signer(recorder, apple, keys, pauses: pauses)
        let error = await thrown { try await self.send(sender) }

        XCTAssertEqual(error as? CommishError, .unavailable)
        XCTAssertEqual(pauses.all, [1, 3])
        XCTAssertEqual(keys.key(for: appKey), DeviceKey(id: first, isRegistered: false))

        let result = try await send(sender)
        XCTAssertEqual(result, .saved)
        XCTAssertEqual(apple.keysMade, 1)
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
        XCTAssertEqual(keys.key(for: appKey), DeviceKey(id: first, isRegistered: true))
    }

    func testAKeyThatIsGoneTwiceIsUnavailable() async {
        let recorder = Recorder(challenge(1), challenge(2), registered, challenge(3))
        let apple = FakeApple(assert: [.keyGone, .keyGone])
        let error = await thrown { try await self.send(self.signer(recorder, apple, self.registeredStore())) }
        XCTAssertEqual(error as? CommishError, .unavailable)
        XCTAssertEqual(apple.keysMade, 1)
    }

    func testAnotherSigningFailureKeepsTheKey() async {
        let keys = registeredStore()
        let apple = FakeApple(assert: [.other])
        let error = await thrown { try await self.send(self.signer(Recorder(challenge(1)), apple, keys)) }
        XCTAssertEqual(error as? CommishError, .unavailable)
        XCTAssertEqual(keys.key(for: appKey), DeviceKey(id: "kept", isRegistered: true))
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
        XCTAssertEqual(keys.key(for: appKey), DeviceKey(id: first, isRegistered: true))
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
        await Task.yield()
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
        defer { store.keep(nil, for: app) }
        XCTAssertNil(store.key(for: app))
        for isRegistered in [false, true] {
            let key = DeviceKey(id: first, isRegistered: isRegistered)
            store.keep(key, for: app)
            XCTAssertEqual(DefaultsKeyStore().key(for: app), key)
        }
        XCTAssertNil(store.key(for: app + "2"))
        store.keep(nil, for: app)
        XCTAssertNil(store.key(for: app))
    }
}
