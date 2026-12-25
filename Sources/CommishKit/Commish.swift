import Combine
import Foundation
import os

/// Commish in an iPhone app: saves the partner's code a customer typed.
///
/// ```swift
/// Commish.configure(appKey: "cm_app_…")              // once, when the app starts
/// Commish.setCustomerID(Purchases.shared.appUserID)  // the ID a purchase will carry
/// let result = try await Commish.sendCode(typed)     // .saved or .unknownCode
/// ```
public enum Commish {
    /// Sets the app key. Call it once when the app starts.
    ///
    /// The key is the one your Commish dashboard shows for this app. It is not a secret:
    /// it ships inside the app.
    public static func configure(appKey: String) {
        configure(appKey: appKey, apiURL: productionAPI)
    }

    /// Sets the app key and the address of Commish's API.
    ///
    /// Use ``configure(appKey:)`` in your app. This one is for Commish's own tests.
    public static func configure(appKey: String, apiURL: URL) {
        state.configure(appKey: appKey, apiURL: apiURL, transport: URLSessionTransport())
    }

    /// Names the customer: the ID a purchase will carry, which is the app user ID you
    /// give RevenueCat (`Purchases.shared.appUserID`).
    ///
    /// Set it before a code is sent, and again when somebody signs in or out. `nil`
    /// clears it. The ID is sent exactly as given. A code goes to Commish for the customer who
    /// was named when it was entered, also when it is sent later.
    public static func setCustomerID(_ id: String?) {
        state.setCustomerID(id)
    }

    /// Sends a code a customer typed, for the customer named with ``setCustomerID(_:)``.
    ///
    /// Capitals and spaces around the code don't matter. The answer is ``CodeResult/saved``
    /// only when Commish has the code for that customer. Anything that kept the code from
    /// being sent or saved is thrown as a ``CommishError``.
    ///
    /// Codes are sent one at a time, so a call can wait for earlier ones. Each takes at most
    /// a minute, and then throws ``CommishError/unavailable``.
    ///
    /// Cancelling the task throws `CancellationError`. The code may already have been saved
    /// by then. Sending it again is safe.
    ///
    /// An app on an iPhone or iPad signs the code with a key Apple vouches for. A simulator,
    /// a Mac (also one that runs your iPad app) and an app extension can't: from there the
    /// code goes unsigned and counts in Test only.
    @discardableResult
    public static func sendCode(_ code: String) async throws -> CodeResult {
        try await state.send(code, for: state.customer)
    }

    static let productionAPI = URL(string: "https://app.commish.sh/api/v1")!
    static let state = State()
}

/// What Commish answered about a code.
public enum CodeResult: Sendable, Equatable {
    /// Commish has the code for this customer.
    case saved
    /// Nobody has this code, or it can't be used.
    case unknownCode
}

/// Why a code could not be sent or saved.
public enum CommishError: Error, Sendable, Equatable {
    /// ``Commish/configure(appKey:)`` has not been called.
    case notConfigured
    /// No customer is named: call ``Commish/setCustomerID(_:)`` first.
    case customerIDMissing
    /// The app key is not one Commish knows. Copy it again from your dashboard.
    case invalidAppKey
    /// Commish refused the request: the customer ID is longer than 255 characters or
    /// holds text that can't be stored.
    case invalidRequest
    /// Too many codes were sent. `retryAfter` is how many seconds to wait, when Commish
    /// says so.
    case rateLimited(retryAfter: TimeInterval?)
    /// This device entered partners' codes for five customers in 30 days, which is the most
    /// Commish takes.
    case deviceLimit
    /// A partner's Live code came from something that can't sign it: a simulator, a Mac or
    /// an app extension. Only the app itself on an iPhone or iPad can send it.
    case deviceNotSupported
    /// Commish or Apple's service could not be reached, or Commish could not save the code.
    /// Sending it again is safe.
    case unavailable
    /// Commish could not accept this device's proof, also after a second key.
    case attestationRefused
}

extension CommishError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "Commish.configure(appKey:) has not been called."
        case .customerIDMissing:
            return "No customer is named. Call Commish.setCustomerID(_:) first."
        case .invalidAppKey:
            return "The app key is not one Commish knows."
        case .invalidRequest:
            return "Commish refused the request. Check the customer ID."
        case .rateLimited:
            return "Too many tries. Try again later."
        case .deviceLimit:
            return "This device entered partners' codes for five customers in 30 days, the most Commish takes."
        case .deviceNotSupported:
            return "A partner's Live code can only be sent by the app itself on a real iPhone or iPad."
        case .unavailable:
            return "Commish or Apple's service could not be reached. Try again."
        case .attestationRefused:
            return "Commish could not accept this device's proof, also after a second key."
        }
    }
}

/// What ``Commish`` was told so far. One per process, safe from any thread.
final class State: @unchecked Sendable {
    private let lock = NSLock()
    private var sender: CodeSender?
    private var customerID: String?
    private var unsignedNoteSent = false
    /// Says that another customer was named, on the thread the app named them from.
    let customerChanges = PassthroughSubject<Void, Never>()
    /// Shared by every sender, so configuring again never lets two codes sign at once.
    private let turns = Turns()
    /// Shared for the same reason: configuring again goes on with a registration.
    private let started = StartedRegistrations()

    static let unsignedNote =
        "Commish: a code can't be signed here (a simulator, a Mac and an app extension can't). "
        + "The code was sent unsigned and counts in Test only. Use the app itself on an iPhone to finish."

    func configure(
        appKey: String, apiURL: URL, transport: any Transport,
        service: any AttestService = AppleAttestService(), keys: any KeyStore = DefaultsKeyStore(),
        bundleURL: URL = Bundle.main.bundleURL,
        note: @escaping @Sendable (String) -> Void = { text in
            Logger(subsystem: "sh.commish.CommishKit", category: "codes").notice("\(text, privacy: .public)")
        }
    ) {
        let sender = CodeSender(
            appKey: appKey, apiURL: apiURL, transport: transport, service: service, keys: keys, turns: turns,
            started: started, bundleURL: bundleURL,
            unsigned: { [weak self] in
                if self?.isFirstUnsigned() == true { note(Self.unsignedNote) }
            })
        lock.lock()
        defer { lock.unlock() }
        self.sender = sender
    }

    /// True once per process: the note about unsigned codes is said once.
    private func isFirstUnsigned() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        defer { unsignedNoteSent = true }
        return !unsignedNoteSent
    }

    func setCustomerID(_ id: String?) {
        lock.lock()
        let isAnother = customerID != id
        customerID = id
        lock.unlock()
        if isAnother { customerChanges.send() }
    }

    var customer: String? {
        lock.lock()
        defer { lock.unlock() }
        return customerID
    }

    func send(
        _ code: String, for customerID: String?, lost: @escaping @Sendable () -> Void = {}
    ) async throws -> CodeResult {
        let (sender, customerID) = try ready(for: customerID)
        return try await sender.send(code: code, customerID: customerID, lost: lost)
    }

    func ready(for customerID: String?) throws -> (CodeSender, String) {
        lock.lock()
        defer { lock.unlock() }
        guard let sender else { throw CommishError.notConfigured }
        guard let customerID, !customerID.allSatisfy(\.isWhitespace) else {
            throw CommishError.customerIDMissing
        }
        return (sender, customerID)
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        sender = nil
        customerID = nil
        unsignedNoteSent = false
    }
}
