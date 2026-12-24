import Foundation

#if canImport(DeviceCheck)
import DeviceCheck
#endif

/// Makes a key in the device's secure hardware, has Apple vouch for it, and signs with
/// it. Tests put their own in its place. Every method throws an ``AttestFailure``.
protocol AttestService: Sendable {
    /// False in a simulator and on a Mac.
    var isSupported: Bool { get }
    /// Makes a key and returns its ID.
    func generateKey() async throws -> String
    /// Asks Apple to vouch for the key. Apple does this once for each key.
    func attestKey(_ id: String, clientDataHash: Data) async throws -> Data
    /// Signs with a key Apple has vouched for.
    func generateAssertion(_ id: String, clientDataHash: Data) async throws -> Data
}

enum AttestFailure: Error {
    /// Apple's service can't answer now. The same key can be tried again.
    case busy
    /// The device doesn't have the key or can't use it.
    case keyGone
    /// The service did not answer within the limit. What it did is not known.
    case timedOut
    case other
}

/// The service an app uses: Apple's App Attest.
struct AppleAttestService: AttestService {
    #if canImport(DeviceCheck)
    var isSupported: Bool { DCAppAttestService.shared.isSupported }

    func generateKey() async throws -> String {
        do { return try await DCAppAttestService.shared.generateKey() } catch { throw Self.failure(error) }
    }

    func attestKey(_ id: String, clientDataHash: Data) async throws -> Data {
        do {
            return try await DCAppAttestService.shared.attestKey(id, clientDataHash: clientDataHash)
        } catch { throw Self.failure(error) }
    }

    func generateAssertion(_ id: String, clientDataHash: Data) async throws -> Data {
        do {
            return try await DCAppAttestService.shared.generateAssertion(id, clientDataHash: clientDataHash)
        } catch { throw Self.failure(error) }
    }

    /// The hash is always a good one, so input that Apple calls invalid is the key's ID.
    static func failure(_ error: any Error) -> AttestFailure {
        switch (error as? DCError)?.code {
        case .serverUnavailable: return .busy
        case .invalidKey, .invalidInput: return .keyGone
        default: return .other
        }
    }
    #else
    var isSupported: Bool { false }
    func generateKey() async throws -> String { throw AttestFailure.other }
    func attestKey(_ id: String, clientDataHash: Data) async throws -> Data { throw AttestFailure.other }
    func generateAssertion(_ id: String, clientDataHash: Data) async throws -> Data { throw AttestFailure.other }
    #endif
}
