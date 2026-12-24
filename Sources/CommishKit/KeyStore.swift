import Foundation

/// The device's key, as remembered between launches. The ID is not a secret: the key
/// itself never leaves the secure hardware.
struct DeviceKey: Sendable, Equatable {
    /// How far the key has come.
    enum Stage: String, Sendable {
        /// Apple has not vouched for it yet.
        case made
        /// Apple has vouched for it, or may have. Apple does so once, so it is not asked
        /// again. Commish may have the key on record or not.
        case attested
        /// Commish said that it has the key on record.
        case registered
    }

    let id: String
    var stage: Stage
    /// How many sends in a row ended because of this key.
    var failures = 0
}

/// Remembers one key for each app key. Tests put their own in its place.
protocol KeyStore: Sendable {
    func key(for appKey: String) -> DeviceKey?
    /// Keeps the key in place of any earlier one. `nil` forgets it.
    func keep(_ key: DeviceKey?, for appKey: String)
    /// When the last keys were made. Forgetting a key leaves this as it is.
    func timesMade(for appKey: String) -> [Date]
    func keep(timesMade: [Date], for appKey: String)
}

/// The store an app uses: its own `UserDefaults`.
struct DefaultsKeyStore: KeyStore {
    static func name(for appKey: String) -> String { "sh.commish.device-key.\(appKey)" }
    static func timesName(for appKey: String) -> String { "sh.commish.device-key-times.\(appKey)" }

    func key(for appKey: String) -> DeviceKey? {
        guard let kept = UserDefaults.standard.dictionary(forKey: Self.name(for: appKey)),
            let id = kept["id"] as? String,
            let stage = (kept["stage"] as? String).flatMap(DeviceKey.Stage.init)
        else { return nil }
        return DeviceKey(id: id, stage: stage, failures: kept["failures"] as? Int ?? 0)
    }

    func keep(_ key: DeviceKey?, for appKey: String) {
        let name = Self.name(for: appKey)
        if let key {
            UserDefaults.standard.set(
                ["id": key.id, "stage": key.stage.rawValue, "failures": key.failures] as [String: Any], forKey: name)
        } else {
            UserDefaults.standard.removeObject(forKey: name)
        }
    }

    func timesMade(for appKey: String) -> [Date] {
        UserDefaults.standard.array(forKey: Self.timesName(for: appKey)) as? [Date] ?? []
    }

    func keep(timesMade: [Date], for appKey: String) {
        UserDefaults.standard.set(timesMade, forKey: Self.timesName(for: appKey))
    }
}

/// A registration that has begun and is not finished. The next send goes on with it.
struct StartedRegistration: Sendable {
    let keyID: String
    /// The one-time number Apple is asked to vouch for the key over.
    let number: String
    let numberCameAt: Date
    /// Apple's answer, once there is one.
    var attestation: Data?
    /// Whether it was sent to Commish. It may have arrived even when no answer came.
    var wasSent = false
}

/// Holds one started registration for each app key while the process runs.
final class StartedRegistrations: @unchecked Sendable {
    private let lock = NSLock()
    private var started: [String: StartedRegistration] = [:]

    subscript(appKey: String) -> StartedRegistration? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return started[appKey]
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            started[appKey] = newValue
        }
    }
}
