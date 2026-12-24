import Foundation

/// The device's key, as remembered between launches. The ID is not a secret: the key
/// itself never leaves the secure hardware.
struct DeviceKey: Sendable, Equatable {
    let id: String
    /// Whether Commish has the key on record, as far as this device knows.
    let isRegistered: Bool
}

/// Remembers one key for each app key. Tests put their own in its place.
protocol KeyStore: Sendable {
    func key(for appKey: String) -> DeviceKey?
    /// Keeps the key in place of any earlier one. `nil` forgets it.
    func keep(_ key: DeviceKey?, for appKey: String)
}

/// The store an app uses: its own `UserDefaults`.
struct DefaultsKeyStore: KeyStore {
    static func name(for appKey: String) -> String { "sh.commish.device-key.\(appKey)" }

    func key(for appKey: String) -> DeviceKey? {
        guard let kept = UserDefaults.standard.dictionary(forKey: Self.name(for: appKey)),
            let id = kept["id"] as? String, let isRegistered = kept["registered"] as? Bool
        else { return nil }
        return DeviceKey(id: id, isRegistered: isRegistered)
    }

    func keep(_ key: DeviceKey?, for appKey: String) {
        let name = Self.name(for: appKey)
        if let key {
            UserDefaults.standard.set(["id": key.id, "registered": key.isRegistered], forKey: name)
        } else {
            UserDefaults.standard.removeObject(forKey: name)
        }
    }
}
