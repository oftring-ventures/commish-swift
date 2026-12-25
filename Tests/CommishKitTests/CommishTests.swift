import XCTest

@testable import CommishKit

final class CommishTests: XCTestCase {
    override func setUp() { Commish.state.reset() }
    override func tearDown() { Commish.state.reset() }

    private func configure(_ recorder: Recorder, key: String = appKey) {
        Commish.state.configure(
            appKey: key, apiURL: Commish.productionAPI, transport: recorder, service: UnsupportedDevice(),
            keys: MemoryKeyStore(), note: { _ in })
    }

    func testAnUnsignedCodeIsNotedOncePerProcess() async throws {
        let notes = Notes()
        let recorder = Recorder(saved, saved, saved)
        func configure() {
            Commish.state.configure(
                appKey: appKey, apiURL: Commish.productionAPI, transport: recorder, service: UnsupportedDevice(),
                keys: MemoryKeyStore(), note: { notes.add($0) })
        }
        configure()
        Commish.setCustomerID("customer_1")
        try await Commish.sendCode("  ")
        XCTAssertTrue(notes.all.isEmpty)

        try await Commish.sendCode("TEST-7Q2KD")
        try await Commish.sendCode("TEST-7Q2KD")
        configure()
        try await Commish.sendCode("TEST-7Q2KD")

        XCTAssertEqual(notes.all, [State.unsignedNote])
        XCTAssertEqual(recorder.requests.count, 3)
        for request in recorder.requests {
            XCTAssertEqual(
                try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String],
                ["code": "TEST-7Q2KD", "customerId": "customer_1"])
        }
    }

    func testADeviceThatCanSignSignsAndNotesNothing() async throws {
        let notes = Notes()
        let recorder = Recorder(challenge(1), registered, challenge(2), saved, challenge(3), saved)
        let apple = FakeApple()
        let keys = MemoryKeyStore()
        Commish.setCustomerID("customer_1")
        // Configuring again keeps the key.
        for _ in 1...2 {
            Commish.state.configure(
                appKey: appKey, apiURL: Commish.productionAPI, transport: recorder, service: apple, keys: keys,
                note: { notes.add($0) })
            try await Commish.sendCode("TEST-7Q2KD")
        }
        XCTAssertEqual(recorder.requests.count, 6)
        XCTAssertEqual(apple.keysMade, 1)
        XCTAssertTrue(notes.all.isEmpty)
    }

    func testACodeNeedsTheKeyFirst() async {
        Commish.setCustomerID("customer_1")
        let error = await thrown { try await Commish.sendCode("TEST-7Q2KD") }
        XCTAssertEqual(error as? CommishError, .notConfigured)
    }

    func testACodeNeedsACustomer() async {
        let recorder = Recorder(saved)
        configure(recorder)
        for customerID in [nil, "", "   "] as [String?] {
            Commish.setCustomerID(customerID)
            let error = await thrown { try await Commish.sendCode("TEST-7Q2KD") }
            XCTAssertEqual(error as? CommishError, .customerIDMissing)
        }
        XCTAssertTrue(recorder.requests.isEmpty)
    }

    func testSendsTheCodeForTheCustomerNamedLast() async throws {
        let recorder = Recorder(saved, unknown)
        configure(recorder)
        Commish.setCustomerID("customer_1")
        let first = try await Commish.sendCode("TEST-7Q2KD")
        Commish.setCustomerID("customer_2")
        let second = try await Commish.sendCode("MAYA")

        XCTAssertEqual(first, .saved)
        XCTAssertEqual(second, .unknownCode)
        let customers = try recorder.requests.map { request in
            try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String])
        }
        XCTAssertEqual(customers, [
            ["code": "TEST-7Q2KD", "customerId": "customer_1"], ["code": "MAYA", "customerId": "customer_2"],
        ])
    }

    func testAnAppExtensionSendsUnsignedAndNotesItOnce() async throws {
        let notes = Notes()
        let recorder = Recorder(saved, saved)
        let apple = FakeApple()
        Commish.state.configure(
            appKey: appKey, apiURL: Commish.productionAPI, transport: recorder, service: apple,
            keys: MemoryKeyStore(), bundleURL: URL(fileURLWithPath: "/Shop.app/PlugIns/Share.appex"),
            note: { notes.add($0) })
        Commish.setCustomerID("customer_1")
        try await Commish.sendCode("TEST-7Q2KD")
        try await Commish.sendCode("TEST-7Q2KD")

        XCTAssertEqual(notes.all, [State.unsignedNote])
        XCTAssertTrue(apple.all.isEmpty)
        XCTAssertEqual(
            try JSONSerialization.jsonObject(with: XCTUnwrap(recorder.requests.first?.httpBody)) as? [String: String],
            ["code": "TEST-7Q2KD", "customerId": "customer_1"])
    }

    func testConfiguringAgainKeepsTheLineAndTheStartedRegistration() throws {
        configure(Recorder())
        Commish.setCustomerID("customer_1")
        let before = try Commish.state.ready(for: "customer_1").0
        configure(Recorder())
        let after = try Commish.state.ready(for: "customer_1").0
        XCTAssertTrue(before.turns === after.turns)
        XCTAssertTrue(before.started === after.started)
    }

    func testSigningOutClearsTheCustomer() async {
        configure(Recorder(saved))
        Commish.setCustomerID("customer_1")
        Commish.setCustomerID(nil)
        let error = await thrown { try await Commish.sendCode("TEST-7Q2KD") }
        XCTAssertEqual(error as? CommishError, .customerIDMissing)
    }

    func testConfiguringAgainReplacesTheKeyAndKeepsTheCustomer() async throws {
        let other = "cm_app_" + String(repeating: "Z", count: 43)
        Commish.setCustomerID("customer_1")
        configure(Recorder(saved))
        let recorder = Recorder(saved)
        configure(recorder, key: other)
        try await Commish.sendCode("TEST-7Q2KD")
        XCTAssertEqual(recorder.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer \(other)")
    }

    func testAnAppTalksToCommish() {
        XCTAssertEqual(Commish.productionAPI.absoluteString, "https://app.commish.sh/api/v1")
        Commish.configure(appKey: appKey)
        Commish.setCustomerID("customer_1")
        let ready = try? Commish.state.ready(for: "customer_1")
        XCTAssertEqual(ready?.0.apiURL, Commish.productionAPI)
        XCTAssertTrue(ready?.0.transport is URLSessionTransport)
        XCTAssertTrue(ready?.0.service is AppleAttestService)
        XCTAssertTrue(ready?.0.keys is DefaultsKeyStore)
    }

    func testEveryErrorSaysWhatToDo() {
        let errors: [CommishError] = [
            .notConfigured, .customerIDMissing, .invalidAppKey, .invalidRequest, .rateLimited(retryAfter: 600),
            .deviceLimit, .deviceNotSupported, .unavailable, .attestationRefused,
        ]
        let words = errors.map(\.localizedDescription)
        XCTAssertEqual(Set(words).count, errors.count)
        // Commish's limits run from ten minutes to an hour.
        XCTAssertEqual(words[4], "Too many tries. Try again later.")
        XCTAssertTrue(words.allSatisfy { !$0.isEmpty && !$0.contains("CommishKit.CommishError") })
    }
}
