import CryptoKit
import Foundation

/// Sends a code signed by the device's key, and puts a key on record first when there is
/// none. Run one at a time, through ``Turns``.
struct SignedSender: Sendable {
    let api: API
    let service: any AttestService
    let keys: any KeyStore

    /// How long to wait before asking Apple's busy service again.
    static let applePauses: [TimeInterval] = [1, 3]
    /// How many more times a code is signed after Commish calls a signature stale.
    static let staleRounds = 2

    /// The key can't be used any more. A new one may take its place.
    private enum KeyFailure: Error {
        /// The device or Commish no longer has it, or Apple's service failed on it. That
        /// can pass, so a second failure is "try again".
        case gone
        /// Commish refused what the key made. A second refusal is final.
        case refused

        var error: CommishError {
            switch self {
            case .gone: return .unavailable
            case .refused: return .attestationRefused
            }
        }
    }

    /// `code` and `customerID` have been checked by ``CodeSender``.
    func send(code: String, customerID: String) async throws -> CodeResult {
        var mayReplaceKey = true
        while true {
            do {
                let keyID = try await registeredKey()
                return try await sign(code: code, customerID: customerID, keyID: keyID)
            } catch let failure as KeyFailure {
                keys.keep(nil, for: api.appKey)
                guard mayReplaceKey else { throw failure.error }
                mayReplaceKey = false
            }
        }
    }

    // MARK: The key

    /// The ID of a key that Commish has on record, as far as this device knows.
    private func registeredKey() async throws -> String {
        let kept = keys.key(for: api.appKey)
        if let kept, kept.isRegistered { return kept.id }

        let id: String
        if let kept {
            id = kept.id
        } else {
            try Task.checkCancellation()
            do { id = try await service.generateKey() } catch { throw CommishError.unavailable }
            keys.keep(DeviceKey(id: id, isRegistered: false), for: api.appKey)
        }
        let number = try await challenge()
        let attestation = try await attest(id, number: number)
        try await register(id, attestation: attestation, number: number)
        keys.keep(DeviceKey(id: id, isRegistered: true), for: api.appKey)
        return id
    }

    /// Asks Apple to vouch for the key. While Apple is busy the same key is tried again:
    /// a new one would count against the device.
    private func attest(_ id: String, number: String) async throws -> Data {
        let hash = Self.sha256(Data(number.utf8))
        let attestation: Data? = try await api.trying(pauses: Self.applePauses) { _ in
            do {
                return try await service.attestKey(id, clientDataHash: hash)
            } catch AttestFailure.busy {
                return nil
            } catch {
                // Apple attests a key once, so one that was attested before its answer
                // reached Commish fails here too. Nothing says which failure will pass.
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

    /// Puts the key on record. Returns also when nobody can tell whether it is there: the
    /// answer to the signed code says so.
    private func register(_ id: String, attestation: Data, number: String) async throws {
        let body = try JSONEncoder().encode(
            Registration(keyId: id, attestation: attestation.base64EncodedString(), challenge: number))
        _ = try await api.trying { attempt -> Bool? in
            switch try await api.post("app/keys", body: body, expecting: [.attestationRefused]) {
            case let .ok(data):
                guard API.status(data) == "registered" else { throw CommishError.unavailable }
                return true
            case .refused:
                // After a lost answer, the first send may have put the key on record and
                // used the number up.
                guard attempt > 0 else { throw KeyFailure.refused }
                return true
            case .lost:
                return nil
            }
        }
    }

    // MARK: The code

    private struct ClientData: Encodable {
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
                    ClientData(challenge: try await challenge(), code: code, customerId: customerID))
                let body = try JSONEncoder().encode(
                    SignedBody(
                        keyId: keyID, assertion: try await assertion(keyID, over: clientData).base64EncodedString(),
                        clientData: clientData.base64EncodedString()))
                let reply = try await api.post(
                    "app/codes", body: body, expecting: [.attestationRequired, .staleSignature, .signatureRefused])
                switch reply {
                case let .ok(data):
                    return try API.codeResult(data)
                case .refused(.staleSignature):
                    guard staleRoundsLeft > 0 else { throw CommishError.unavailable }
                    staleRoundsLeft -= 1
                case .refused(.attestationRequired):
                    throw KeyFailure.gone
                case .refused:
                    throw KeyFailure.refused
                case .lost:
                    return nil
                }
            }
        }
        guard let result else { throw CommishError.unavailable }
        return result
    }

    private func assertion(_ keyID: String, over clientData: Data) async throws -> Data {
        try Task.checkCancellation()
        do {
            return try await service.generateAssertion(keyID, clientDataHash: Self.sha256(clientData))
        } catch AttestFailure.keyGone {
            throw KeyFailure.gone
        } catch {
            throw CommishError.unavailable
        }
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
