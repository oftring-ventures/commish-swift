import XCTest

@testable import CommishKit

final class CommishTests: XCTestCase {
    override func setUp() { Commish.state.reset() }
    override func tearDown() { Commish.state.reset() }

    private func configure(_ recorder: Recorder, key: String = appKey) {
        Commish.state.configure(appKey: key, apiURL: Commish.productionAPI, transport: recorder)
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
        let ready = try? Commish.state.ready()
        XCTAssertEqual(ready?.0.apiURL, Commish.productionAPI)
        XCTAssertTrue(ready?.0.transport is URLSessionTransport)
    }

    func testEveryErrorSaysWhatToDo() {
        let errors: [CommishError] = [
            .notConfigured, .customerIDMissing, .invalidAppKey, .invalidRequest, .rateLimited(retryAfter: 600),
            .unavailable,
        ]
        let words = errors.map(\.localizedDescription)
        XCTAssertEqual(Set(words).count, errors.count)
        XCTAssertTrue(words.allSatisfy { !$0.isEmpty && !$0.contains("CommishKit.CommishError") })
    }
}
