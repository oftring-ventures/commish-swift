import XCTest

@testable import CommishKit

/// Answers every request of a session it is installed in, and keeps the last one.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var seen: (URLRequest, Data)?

    static var last: (URLRequest, Data)? {
        lock.lock()
        defer { lock.unlock() }
        return seen
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                body.append(buffer, count: read)
            }
            stream.close()
        }
        Self.lock.lock()
        Self.seen = (request, body)
        Self.lock.unlock()
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json", "Set-Cookie": "session=1; Path=/"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"data":{"status":"saved"}}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class TransportTests: XCTestCase {
    func testKeepsNothingBetweenRequests() {
        let configuration = URLSessionTransport.configuration()
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertFalse(configuration.httpShouldSetCookies)
        XCTAssertNil(configuration.urlCache)
        XCTAssertNil(configuration.urlCredentialStorage)
        XCTAssertEqual(configuration.requestCachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(configuration.timeoutIntervalForRequest, 15)
    }

    func testACodeGoesThroughARealSession() async throws {
        let configuration = URLSessionTransport.configuration()
        configuration.protocolClasses = [StubProtocol.self]
        let sender = CodeSender(
            appKey: appKey, apiURL: URL(string: "https://app.commish.test/api/v1")!,
            transport: URLSessionTransport(configuration: configuration), service: UnsupportedDevice())

        let result = try await sender.send(code: "TEST-7Q2KD", customerID: "customer_1")

        XCTAssertEqual(result, .saved)
        let (request, body) = try XCTUnwrap(StubProtocol.last)
        XCTAssertEqual(request.url?.absoluteString, "https://app.commish.test/api/v1/app/codes")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(appKey)")
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        XCTAssertEqual(
            try JSONSerialization.jsonObject(with: body) as? [String: String],
            ["code": "TEST-7Q2KD", "customerId": "customer_1"])
    }
}
