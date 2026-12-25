import CryptoKit
import Foundation

/// Sends a code signed by the device's key, and puts a key on record first when there is
/// none. Run one at a time, through ``Turns``.
struct SignedSender: Sendable {
    let api: API
    let service: any AttestService
    let keys: any KeyStore
    let started: StartedRegistrations
    /// How many seconds one call to Apple's service may take.
    let appleLimit: TimeInterval
    let now: @Sendable () -> Date

    /// How long to wait before asking Apple's busy service again.
    static let applePauses: [TimeInterval] = [1, 3]
    /// How many more times a code is signed after Commish calls a signature stale.
    static let staleRounds = 2
    /// How many sends in a row may end because of one key before it is left behind.
    static let failuresPerKey = 3
    /// How many keys may be made in `keyWindow` seconds.
    static let keysPerWindow = 3
    static let keyWindow: TimeInterval = 60 * 60
    /// How old a one-time number may be for a later send to go on with it. Commish takes
    /// it for five minutes; the rest is for the request itself.
    static let numberAge: TimeInterval = 4 * 60

    /// The key can't be used any more. A new one may take its place.
    private enum KeyFailure: Error {
        /// The device or Commish no longer has it, or Apple's service failed on it. That
        /// can pass.
        case gone
        /// Commish refused what the key made.
        case refused
    }

    /// `code` and `customerID` have been checked by ``CodeSender``.
    func send(code: String, customerID: String) async throws -> CodeResult {
        var earlier: KeyFailure?
        while true {
            do {
                let keyID = try await usableKey()
                return try await sign(code: code, customerID: customerID, keyID: keyID)
            } catch let failure as KeyFailure {
                forgetKey()
                if let earlier {
                    // Only two refusals by Commish are final. Anything else can pass.
                    throw earlier == .refused && failure == .refused
                        ? CommishError.attestationRefused : CommishError.unavailable
                }
                earlier = failure
            }
        }
    }

    // MARK: The key

    /// The ID of a key to sign with. Commish has it on record, or nobody can tell whether
    /// it does: then the answer to the signed code says so.
    private func usableKey() async throws -> String {
        let key: DeviceKey
        if let kept = keys.key(for: api.appKey) { key = kept } else { key = try await newKey() }
        if key.stage == .registered { return key.id }

        var registration: StartedRegistration
        if let begun = started[api.appKey], begun.keyID == key.id, isRecent(begun.numberCameAt, Self.numberAge) {
            // Apple asks for the same key and the same hash when it is asked again.
            registration = begun
        } else if key.stage == .attested {
            return key.id
        } else {
            registration = StartedRegistration(keyID: key.id, number: try await challenge(), numberCameAt: now())
            started[api.appKey] = registration
        }
        if registration.attestation == nil {
            registration.attestation = try await attest(key.id, number: registration.number)
            started[api.appKey] = registration
            keys.keep(DeviceKey(id: key.id, stage: .attested), for: api.appKey)
        }
        try await register(registration)
        return key.id
    }

    private func newKey() async throws -> DeviceKey {
        let recent = keys.timesMade(for: api.appKey).filter { isRecent($0, Self.keyWindow) }
        guard recent.count < Self.keysPerWindow else { throw CommishError.unavailable }
        try api.checkMayGoOn()
        let id: String
        do {
            id = try await withLimit(appleTime.seconds) { [service] in try await service.generateKey() }
        } catch {
            // One that came too late was made all the same.
            if case AttestFailure.timedOut = error { keys.keep(timesMade: recent + [now()], for: api.appKey) }
            throw CommishError.unavailable
        }
        let key = DeviceKey(id: id, stage: .made)
        keys.keep(key, for: api.appKey)
        keys.keep(timesMade: recent + [now()], for: api.appKey)
        return key
    }

    /// How long a call to Apple may take now, and whether that is the whole limit or only
    /// what is left of the send.
    private var appleTime: (seconds: TimeInterval, isWhole: Bool) {
        let left = api.deadline.left
        return left < appleLimit ? (left, false) : (appleLimit, true)
    }

    private func forgetKey() {
        keys.keep(nil, for: api.appKey)
        started[api.appKey] = nil
    }

    /// A time in the future means that the clock was set back. It says nothing.
    private func isRecent(_ time: Date, _ age: TimeInterval) -> Bool {
        (0..<age).contains(now().timeIntervalSince(time))
    }

    /// Asks Apple to vouch for the key. While Apple is busy the same key is tried again:
    /// a new one would count against the device.
    private func attest(_ id: String, number: String) async throws -> Data {
        let hash = Self.sha256(Data(number.utf8))
        let attestation: Data? = try await api.trying(pauses: Self.applePauses) { _ in
            do {
                return try await withLimit(appleTime.seconds) { [service] in
                    try await service.attestKey(id, clientDataHash: hash)
                }
            } catch AttestFailure.busy {
                return nil
            } catch AttestFailure.timedOut {
                // Apple may still vouch for the key, and then would not do it again. The
                // next send signs with it and learns from the answer.
                started[api.appKey] = nil
                keys.keep(DeviceKey(id: id, stage: .attested), for: api.appKey)
                throw CommishError.unavailable
            } catch {
                // Apple attests a key once, so one that was attested just before the app
                // was closed fails here too. Nothing says which failure will pass.
                throw KeyFailure.gone
            }
        }
        guard let attestation else { throw CommishError.unavailable }
        return attestation
    }

    private struct Registration: Encodable {
        let keyId: String
        let attestation: String
        let challenge: String
    }

    /// Puts the key on record. Returns also when nobody can tell whether it is there.
    /// What throws leaves the registration for the next send to go on with.
    private func register(_ registration: StartedRegistration) async throws {
        var registration = registration
        let body = try JSONEncoder().encode(
            Registration(
                keyId: registration.keyID, attestation: (registration.attestation ?? Data()).base64EncodedString(),
                challenge: registration.number))
        _ = try await api.trying { _ -> Bool? in
            let wasSent = registration.wasSent
            registration.wasSent = true
            started[api.appKey] = registration
            switch try await api.post("app/keys", body: body, expecting: [.attestationRefused]) {
            case let .ok(data):
                guard API.status(data) == "registered" else { throw CommishError.unavailable }
                isOnRecord(registration.keyID)
                return true
            case .refused:
                // After a lost answer, the first send may have put the key on record and
                // used the number up.
                guard wasSent else { throw KeyFailure.refused }
                started[api.appKey] = nil
                return true
            case .lost:
                return nil
            }
        }
    }

    /// Commish answered in a way that shows it has the key.
    private func isOnRecord(_ id: String) {
        started[api.appKey] = nil
        let failures = keys.key(for: api.appKey)?.failures ?? 0
        keys.keep(DeviceKey(id: id, stage: .registered, failures: failures), for: api.appKey)
    }

    // MARK: The code

    /// The app key is signed with the rest, so that nobody can pass a request on as
    /// another app's.
    private struct ClientData: Encodable {
        let appKey: String
        let challenge: String
        let code: String
        let customerId: String
    }

    private struct SignedBody: Encodable {
        let keyId: String
        let assertion: String
        let clientData: String
    }

    /// Signs the code and sends it. The same signed bytes are never sent twice: each try
    /// has a fresh number and a new signature.
    private func sign(code: String, customerID: String, keyID: String) async throws -> CodeResult {
        var staleRoundsLeft = Self.staleRounds
        let result: CodeResult? = try await api.trying { _ in
            while true {
                let clientData = try JSONEncoder().encode(
                    ClientData(
                        appKey: api.appKey, challenge: try await challenge(), code: code, customerId: customerID))
                let body = try JSONEncoder().encode(
                    SignedBody(
                        keyId: keyID, assertion: try await assertion(keyID, over: clientData).base64EncodedString(),
                        clientData: clientData.base64EncodedString()))
                let reply = try await api.post(
                    "app/codes", body: body, expecting: [.attestationRequired, .staleSignature, .signatureRefused])
                switch reply {
                case let .ok(data):
                    let result = try API.codeResult(data)
                    started[api.appKey] = nil
                    keys.keep(DeviceKey(id: keyID, stage: .registered), for: api.appKey)
                    return result
                case .refused(.staleSignature):
                    guard staleRoundsLeft > 0 else { throw failure(of: keyID) }
                    staleRoundsLeft -= 1
                case .refused(.attestationRequired):
                    throw KeyFailure.gone
                case .refused:
                    throw KeyFailure.refused
                case .lost:
                    api.codeLost()
                    return nil
                }
            }
        }
        guard let result else { throw CommishError.unavailable }
        return result
    }

    private func assertion(_ keyID: String, over clientData: Data) async throws -> Data {
        try api.checkMayGoOn()
        let time = appleTime
        do {
            return try await withLimit(time.seconds) { [service] in
                try await service.generateAssertion(keyID, clientDataHash: Self.sha256(clientData))
            }
        } catch AttestFailure.keyGone {
            throw KeyFailure.gone
        } catch AttestFailure.timedOut {
            // This send has waited long enough. A key left behind here is replaced by the
            // next. A call that the send's own end cut short says nothing about the key.
            if time.isWhole, failure(of: keyID) is KeyFailure { forgetKey() }
            throw CommishError.unavailable
        } catch {
            throw failure(of: keyID)
        }
    }

    /// Counts a send that ends because of the key, and says how it ends: a key that failed
    /// too many sends in a row is left behind.
    private func failure(of keyID: String) -> any Error {
        var key = keys.key(for: api.appKey) ?? DeviceKey(id: keyID, stage: .attested)
        key.failures += 1
        keys.keep(key, for: api.appKey)
        return key.failures < Self.failuresPerKey ? CommishError.unavailable : KeyFailure.gone
    }

    // MARK: The one-time number

    /// A fresh one-time number. It is good for five minutes and one use.
    private func challenge() async throws -> String {
        struct Answer: Decodable {
            struct Body: Decodable { let challenge: String }
            let data: Body
        }
        let number: String? = try await api.trying { _ in
            guard case let .ok(data) = try await api.post("app/challenges", body: nil) else { return nil }
            guard let number = (try? JSONDecoder().decode(Answer.self, from: data))?.data.challenge,
                Self.isChallenge(number)
            else { throw CommishError.unavailable }
            return number
        }
        guard let number else { throw CommishError.unavailable }
        return number
    }

    static func isChallenge(_ text: String) -> Bool {
        text.utf8.count == 43
            && text.utf8.allSatisfy { byte in
                switch byte {
                case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                    UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "_"), UInt8(ascii: "-"):
                    return true
                default:
                    return false
                }
            }
    }

    static func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }
}
