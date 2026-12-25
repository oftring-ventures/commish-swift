import XCTest

@testable import CommishKit

final class CodeSenderTests: XCTestCase {
    func testSendsTheKeyTheCodeAndTheCustomer() async throws {
        let recorder = Recorder(saved)
        let result = try await sender(recorder).send(code: " test-7q2kd\n", customerID: " $RCAnonymousID:1a2B ")

        XCTAssertEqual(result, .saved)
        XCTAssertEqual(recorder.requests.count, 1)
        let request = try XCTUnwrap(recorder.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://app.commish.sh/api/v1/app/codes")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(appKey)")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertFalse(request.httpShouldHandleCookies)
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String]
        // The code goes without the spaces around it and as it was typed. The customer's
        // ID goes exactly as given, because a purchase is found by the same ID.
        XCTAssertEqual(body, ["code": "test-7q2kd", "customerId": " $RCAnonymousID:1a2B "])
    }

    func testTellsAnUnknownCodeFromASavedOne() async throws {
        let result = try await sender(Recorder(unknown)).send(code: "NOBODY", customerID: "customer_1")
        XCTAssertEqual(result, .unknownCode)
    }

    /// A refusal after a lost try says nothing about that try.
    func testSaysWhenATryWasLostBeforeARefusal() async {
        let refused = Recorder.Reply.answer(429, "{}")
        for signs in [false, true] {
            for (isLost, isBusy) in [(false, false), (true, false), (true, true)] {
                let lost = Notes()
                var replies: [Recorder.Reply] = signs ? [challenge(1), registered, challenge(2)] : []
                if isLost {
                    replies.append(isBusy ? .answer(503, "{}") : .failure(.networkConnectionLost))
                    if signs { replies.append(challenge(3)) }
                }
                var sender = CodeSender(
                    appKey: appKey, apiURL: Commish.productionAPI, transport: Recorder(list: replies + [refused]),
                    service: signs ? FakeApple() : UnsupportedDevice(), keys: MemoryKeyStore())
                sender.pause = { _ in }
                let error = await thrown {
                    try await sender.send(code: "MAYA", customerID: "customer_1", lost: { lost.add("lost") })
                }
                XCTAssertEqual(error as? CommishError, .rateLimited(retryAfter: nil))
                XCTAssertEqual(lost.all.count, isLost ? 1 : 0, "signs \(signs)")
            }
        }
    }

    func testACodeNobodyCanHaveIsUnknownWithoutARequest() async throws {
        for code in ["", "   \n", String(repeating: "T", count: 65), "TEST\u{0}"] {
            let recorder = Recorder(saved)
            let result = try await sender(recorder).send(code: code, customerID: "customer_1")
            XCTAssertEqual(result, .unknownCode, "\(code.debugDescription)")
            XCTAssertTrue(recorder.requests.isEmpty, "\(code.debugDescription)")
        }
    }

    func testTheLongestCodeAndCustomerIDAreSent() async throws {
        let recorder = Recorder(saved)
        let result = try await sender(recorder).send(
            code: String(repeating: "T", count: 64), customerID: String(repeating: "c", count: 255))
        XCTAssertEqual(result, .saved)
        XCTAssertEqual(recorder.requests.count, 1)
    }

    func testAKeyOfAnotherShapeIsNeverSent() async {
        let keys = [
            "", "cm_app_short", appKey + "K", "cm_test_" + String(repeating: "s", count: 43),
            "cm_app_" + String(repeating: "K", count: 42) + "!", " " + appKey,
        ]
        for key in keys {
            let recorder = Recorder(saved)
            let error = await thrown { try await sender(recorder, key: key).send(code: "TEST-7Q2KD", customerID: "c") }
            XCTAssertEqual(error as? CommishError, .invalidAppKey, key)
            XCTAssertTrue(recorder.requests.isEmpty, key)
        }
    }

    func testACustomerIDCommishWouldRefuseIsNotSent() async {
        let refused: [(String, CommishError)] = [
            ("", .customerIDMissing), ("  \t", .customerIDMissing),
            (String(repeating: "c", count: 256), .invalidRequest), ("c\u{0}", .invalidRequest),
        ]
        for (customerID, expected) in refused {
            let recorder = Recorder(saved)
            let error = await thrown { try await sender(recorder).send(code: "TEST-7Q2KD", customerID: customerID) }
            XCTAssertEqual(error as? CommishError, expected, customerID.debugDescription)
            XCTAssertTrue(recorder.requests.isEmpty, customerID.debugDescription)
        }
    }

    func testRefusalsAreNotTriedAgain() async {
        let refusals: [(Recorder.Reply, CommishError)] = [
            (.answer(401, #"{"error":{"code":"invalid_app_key"}}"#), .invalidAppKey),
            (.answer(422, #"{"error":{"code":"invalid_request"}}"#), .invalidRequest),
            (.answer(429, "{}", ["Retry-After": "600"]), .rateLimited(retryAfter: 600)),
            (.answer(429, "{}"), .rateLimited(retryAfter: nil)),
            (.answer(429, "{}", ["Retry-After": "soon"]), .rateLimited(retryAfter: nil)),
            (.answer(429, "{}", ["Retry-After": "-5"]), .rateLimited(retryAfter: nil)),
            (.answer(429, "{}", ["Retry-After": "0"]), .rateLimited(retryAfter: nil)),
            (.answer(429, "{}", ["Retry-After": "inf"]), .rateLimited(retryAfter: nil)),
            (.answer(429, "{}", ["Retry-After": "nan"]), .rateLimited(retryAfter: nil)),
            (refusal(429, "rate_limited"), .rateLimited(retryAfter: nil)),
            (refusal(429, "device_limit"), .deviceLimit),
            (refusal(403, "signature_required"), .deviceNotSupported),
            (refusal(403, "forbidden"), .unavailable),
            (.answer(403, "<html>"), .unavailable),
            (.answer(500, "{}"), .unavailable),
            (.answer(404, "Not found"), .unavailable),
            (.answer(200, #"{"data":{"status":"paused"}}"#), .unavailable),
            (.answer(200, "<html>"), .unavailable),
            (.answer(200, #"{"status":"saved"}"#), .unavailable),
            (.failure(.badServerResponse), .unavailable),
            (.failure(.serverCertificateUntrusted), .unavailable),
            (.other(NSError(domain: "test", code: 1)), .unavailable),
        ]
        for (reply, expected) in refusals {
            let recorder = Recorder(reply, saved)
            let pauses = Pauses()
            let error = await thrown {
                try await sender(recorder, pauses: pauses).send(code: "TEST-7Q2KD", customerID: "c")
            }
            XCTAssertEqual(error as? CommishError, expected, "\(reply)")
            XCTAssertEqual(recorder.requests.count, 1, "\(reply)")
            XCTAssertTrue(pauses.all.isEmpty, "\(reply)")
        }
    }

    func testABusyServerOrALostConnectionIsTriedAgain() async throws {
        let passing: [Recorder.Reply] = [
            .answer(503, "{}"), .answer(502, ""), .answer(504, ""), .failure(.notConnectedToInternet),
            .failure(.networkConnectionLost), .failure(.timedOut), .failure(.cannotConnectToHost),
            .failure(.cannotFindHost), .failure(.dnsLookupFailed),
        ]
        for reply in passing {
            let recorder = Recorder(reply, saved)
            let pauses = Pauses()
            let result = try await sender(recorder, pauses: pauses).send(code: "TEST-7Q2KD", customerID: "c")
            XCTAssertEqual(result, .saved, "\(reply)")
            XCTAssertEqual(recorder.requests.count, 2, "\(reply)")
            XCTAssertEqual(pauses.all, [0.5], "\(reply)")
            XCTAssertEqual(recorder.requests[0], recorder.requests[1], "\(reply)")
        }
    }

    func testThreeTriesAreTheMost() async {
        let recorder = Recorder(.answer(503, "{}"), .failure(.timedOut), .answer(503, "{}"), saved)
        let pauses = Pauses()
        let error = await thrown {
            try await sender(recorder, pauses: pauses).send(code: "TEST-7Q2KD", customerID: "c")
        }
        XCTAssertEqual(error as? CommishError, .unavailable)
        XCTAssertEqual(recorder.requests.count, 3)
        XCTAssertEqual(pauses.all, [0.5, 2])
    }

    func testTheThirdTryCanStillSave() async throws {
        let recorder = Recorder(.answer(503, "{}"), .answer(503, "{}"), unknown)
        let result = try await sender(recorder).send(code: "TEST-7Q2KD", customerID: "c")
        XCTAssertEqual(result, .unknownCode)
        XCTAssertEqual(recorder.requests.count, 3)
    }

    func testACancelledTaskDoesNotTryAgain() async {
        let recorder = Recorder(.answer(503, "{}"), saved)
        var sender = sender(recorder)
        // The pause ends as usual, so only a look at the task itself can stop it.
        sender.pause = { _ in cancelThisTask() }
        let task = Task { [sender] in try await sender.send(code: "TEST-7Q2KD", customerID: "c") }
        let error = await thrown { try await task.value }
        XCTAssertTrue(error is CancellationError)
        XCTAssertEqual(recorder.requests.count, 1)
    }

    func testCancellingStopsIt() async {
        let stopped = Recorder(.failure(.cancelled), saved)
        let first = await thrown { try await sender(stopped).send(code: "TEST-7Q2KD", customerID: "c") }
        XCTAssertTrue(first is CancellationError)
        XCTAssertEqual(stopped.requests.count, 1)

        // A task cancelled while the sender waits to try again.
        let waiting = Recorder(.answer(503, "{}"), saved)
        var sender = sender(waiting)
        sender.pause = { _ in throw CancellationError() }
        let second = await thrown { [sender] in try await sender.send(code: "TEST-7Q2KD", customerID: "c") }
        XCTAssertTrue(second is CancellationError)
        XCTAssertEqual(waiting.requests.count, 1)
    }
}
