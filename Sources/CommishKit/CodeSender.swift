import Foundation

/// Sends one typed code to `POST {api}/app/codes` and reads the answer.
struct CodeSender: Sendable {
    let appKey: String
    let apiURL: URL
    let transport: any Transport
    /// Waits before another try. Tests put their own in its place.
    var pause: @Sendable (TimeInterval) async throws -> Void = { seconds in
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    /// How long to wait before the second and the third try. Commish changes nothing
    /// when the same customer's code arrives twice, so trying again is safe.
    static let pauses: [TimeInterval] = [0.5, 2]

    func send(code: String, customerID: String) async throws -> CodeResult {
        // A key of another shape is never sent anywhere.
        guard Self.isAppKey(appKey) else { throw CommishError.invalidAppKey }
        guard !customerID.allSatisfy(\.isWhitespace) else { throw CommishError.customerIDMissing }
        guard customerID.utf16.count <= 255, Self.storable(customerID) else {
            throw CommishError.invalidRequest
        }
        // Commish reads a code without the spaces around it. One that is empty, longer
        // than any code or not storable is a code nobody has, and no request says more.
        let typed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty, typed.utf16.count <= 64, Self.storable(typed) else { return .unknownCode }

        let request = try request(code: typed, customerID: customerID)
        var tries = 0
        while true {
            try Task.checkCancellation()
            let answer: CodeResult?
            do {
                let (data, response) = try await transport.send(request)
                answer = try Self.read(data, response)
            } catch let error as CommishError {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch let error as URLError where Self.passing.contains(error.code) {
                answer = nil
            } catch {
                throw CommishError.unavailable
            }
            if let answer { return answer }
            guard tries < Self.pauses.count else { throw CommishError.unavailable }
            try await pause(Self.pauses[tries])
            tries += 1
        }
    }

    private struct Body: Encodable {
        let code: String
        let customerId: String
    }

    private struct Answer: Decodable {
        struct Saved: Decodable { let status: String }
        let data: Saved
    }

    private func request(code: String, customerID: String) throws -> URLRequest {
        var request = URLRequest(url: apiURL.appendingPathComponent("app/codes"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(appKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpBody = try JSONEncoder().encode(Body(code: code, customerId: customerID))
        return request
    }

    /// The answer, or `nil` when Commish is busy and the request is worth another try.
    private static func read(_ data: Data, _ response: HTTPURLResponse) throws -> CodeResult? {
        switch response.statusCode {
        case 200:
            switch (try? JSONDecoder().decode(Answer.self, from: data))?.data.status {
            case "saved": return .saved
            case "unknown_code": return .unknownCode
            default: throw CommishError.unavailable
            }
        case 401:
            throw CommishError.invalidAppKey
        case 422:
            throw CommishError.invalidRequest
        case 429:
            let seconds = response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
            throw CommishError.rateLimited(retryAfter: seconds.flatMap { $0 >= 0 ? $0 : nil })
        case 502, 503, 504:
            return nil
        default:
            throw CommishError.unavailable
        }
    }

    /// Failures of the connection that often pass within seconds.
    private static let passing: Set<URLError.Code> = [
        .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
        .dnsLookupFailed, .notConnectedToInternet,
    ]

    static func isAppKey(_ key: String) -> Bool {
        key.range(of: "^cm_app_[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil
    }

    /// Text Commish can keep: no NUL character. (A Swift string never holds half of a
    /// surrogate pair, the other thing Commish refuses.)
    static func storable(_ text: String) -> Bool {
        !text.unicodeScalars.contains("\u{0}")
    }
}
