import Foundation

/// Talks to Commish's API with one app key, and reads what every route answers the same way.
struct API: Sendable {
    let appKey: String
    let url: URL
    let transport: any Transport
    /// Waits before another try.
    let pause: @Sendable (TimeInterval) async throws -> Void
    /// When the send this is for must have ended.
    let deadline: Deadline
    /// Called when Commish may have got a code although no answer came.
    var codeLost: @Sendable () -> Void = {}

    /// How long to wait before the second and the third try.
    static let pauses: [TimeInterval] = [0.5, 2]

    /// A refusal a caller can act on, by the code Commish gives it.
    enum Refusal: String {
        /// The key was not put on record.
        case attestationRefused = "attestation_refused"
        /// Commish has no such key on record.
        case attestationRequired = "attestation_required"
        /// The one-time number was used or ran out, or the key's count did not go up.
        case staleSignature = "stale_signature"
        /// The signature is not that key's, or the key is another app's.
        case signatureRefused = "signature_refused"

        var status: Int {
            switch self {
            case .attestationRefused, .signatureRefused: return 422
            case .attestationRequired, .staleSignature: return 409
            }
        }
    }

    enum Reply {
        case ok(Data)
        case refused(Refusal)
        /// Commish is busy or the connection failed. The request may have arrived.
        case lost
    }

    /// Throws when the task is cancelled or the send has no time left. Asked before every
    /// request and every call to Apple.
    func checkMayGoOn() throws {
        try Task.checkCancellation()
        guard deadline.left > 0 else { throw CommishError.unavailable }
    }

    /// Sends one request once. `expecting` names the refusals the caller handles; every
    /// other one is thrown as a ``CommishError``.
    func post(_ path: String, body: Data?, expecting: Set<Refusal> = []) async throws -> Reply {
        try checkMayGoOn()
        var request = URLRequest(url: url.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("Bearer \(appKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData

        do {
            let (data, response) = try await withLimit(deadline.left, stopping: true) { [transport, request] in
                try await transport.send(request)
            }
            return try Self.read(data, response, expecting)
        } catch let error as CommishError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError where Self.passing.contains(error.code) {
            return .lost
        } catch {
            throw CommishError.unavailable
        }
    }

    /// Runs `once` until it has an answer, with a pause before each new try. `nil` from
    /// `once` means "worth another try"; `nil` from here means that every try was lost.
    func trying<T>(
        pauses: [TimeInterval] = API.pauses, _ once: (_ attempt: Int) async throws -> T?
    ) async throws -> T? {
        var attempt = 0
        while true {
            try checkMayGoOn()
            if let answer = try await once(attempt) { return answer }
            guard attempt < pauses.count else { return nil }
            // Nothing could start after a pause that outlasts the send.
            guard pauses[attempt] < deadline.left else { throw CommishError.unavailable }
            try await pause(pauses[attempt])
            attempt += 1
        }
    }

    /// What Commish says about a code, from either body `app/codes` takes.
    static func codeResult(_ data: Data) throws -> CodeResult {
        switch status(data) {
        case "saved": return .saved
        case "unknown_code": return .unknownCode
        default: throw CommishError.unavailable
        }
    }

    /// The `status` of an answer of the shape `{"data":{"status":"…"}}`.
    static func status(_ data: Data) -> String? {
        struct Answer: Decodable {
            struct Body: Decodable { let status: String }
            let data: Body
        }
        return (try? JSONDecoder().decode(Answer.self, from: data))?.data.status
    }

    private static func read(
        _ data: Data, _ response: HTTPURLResponse, _ expecting: Set<Refusal>
    ) throws -> Reply {
        switch response.statusCode {
        case 200:
            return .ok(data)
        case 401:
            throw CommishError.invalidAppKey
        case 403:
            throw errorCode(data) == "signature_required" ? CommishError.deviceNotSupported : CommishError.unavailable
        case 409, 422:
            if let refusal = errorCode(data).flatMap(Refusal.init), refusal.status == response.statusCode, expecting.contains(refusal) {
                return .refused(refusal)
            }
            throw response.statusCode == 422 ? CommishError.invalidRequest : CommishError.unavailable
        case 429:
            if errorCode(data) == "device_limit" { throw CommishError.deviceLimit }
            let seconds = response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
            throw CommishError.rateLimited(retryAfter: seconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil })
        case 502, 503, 504:
            return .lost
        default:
            throw CommishError.unavailable
        }
    }

    /// The `code` of a refusal of the shape `{"error":{"code":"…"}}`.
    private static func errorCode(_ data: Data) -> String? {
        struct Answer: Decodable {
            struct Body: Decodable { let code: String }
            let error: Body
        }
        return (try? JSONDecoder().decode(Answer.self, from: data))?.error.code
    }

    /// Failures of the connection that often pass within seconds.
    private static let passing: Set<URLError.Code> = [
        .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
        .dnsLookupFailed, .notConnectedToInternet,
    ]
}
