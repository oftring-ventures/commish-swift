import Foundation

/// Sends one typed code to `POST {api}/app/codes`: signed by the device's key where the
/// device can sign, unsigned where it can't.
struct CodeSender: Sendable {
    let appKey: String
    let apiURL: URL
    let transport: any Transport
    /// Apple's service that makes and uses the device's key.
    var service: any AttestService = AppleAttestService()
    /// Where the key's ID is kept between launches.
    var keys: any KeyStore = DefaultsKeyStore()
    /// Lets one signed code through at a time.
    var turns = Turns()
    /// Registrations an earlier send began and could not finish.
    var started = StartedRegistrations()
    /// What the code runs in: an app, or an extension of one.
    var bundleURL = Bundle.main.bundleURL
    /// Called when a code goes out unsigned.
    var unsigned: @Sendable () -> Void = {}
    /// Waits before another try. Tests put their own in its place.
    var pause: @Sendable (TimeInterval) async throws -> Void = { seconds in
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
    /// How many seconds one call to Apple's service may take.
    var appleLimit: TimeInterval = 30
    /// How many seconds one send may take in all, once it has its turn.
    var sendLimit: TimeInterval = 60
    var now: @Sendable () -> Date = { Date() }

    /// `lost` is called for each try that Commish may have got although no answer came. A
    /// refusal of a later try says nothing about that one.
    func send(
        code: String, customerID: String, lost: @escaping @Sendable () -> Void = {}
    ) async throws -> CodeResult {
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

        // In an app extension Apple's service can say that it is supported, and then fails.
        guard service.isSupported, bundleURL.pathExtension != "appex" else {
            unsigned()
            return try await sendUnsigned(code: typed, customerID: customerID, api: api(lost))
        }
        return try await turns.take {
            // The send's time starts here, and not while it waited for its turn.
            let signed = SignedSender(
                api: api(lost), service: service, keys: keys, started: started, appleLimit: appleLimit, now: now)
            return try await signed.send(code: typed, customerID: customerID)
        }
    }

    /// The API for one send, whose time starts now.
    private func api(_ lost: @escaping @Sendable () -> Void) -> API {
        API(
            appKey: appKey, url: apiURL, transport: transport, pause: pause, deadline: Deadline(in: sendLimit),
            codeLost: lost)
    }

    private struct Body: Encodable {
        let code: String
        let customerId: String
    }

    /// Commish changes nothing when the same customer's code arrives twice, so an
    /// unsigned one is sent again as it was.
    private func sendUnsigned(code: String, customerID: String, api: API) async throws -> CodeResult {
        let body = try JSONEncoder().encode(Body(code: code, customerId: customerID))
        let result: CodeResult? = try await api.trying { _ in
            guard case let .ok(data) = try await api.post("app/codes", body: body) else {
                api.codeLost()
                return nil
            }
            return try API.codeResult(data)
        }
        guard let result else { throw CommishError.unavailable }
        return result
    }

    static func isAppKey(_ key: String) -> Bool {
        key.range(of: "^cm_app_[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil
    }

    /// Text Commish can keep: no NUL character. (A Swift string never holds half of a
    /// surrogate pair, the other thing Commish refuses.)
    static func storable(_ text: String) -> Bool {
        !text.unicodeScalars.contains("\u{0}")
    }
}
