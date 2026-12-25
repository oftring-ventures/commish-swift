import Foundation

/// The two keys this app needs. Neither is a secret: both ship inside an app.
enum Keys {
    /// Commish: Products & integrations shows it for a product that sells in an app.
    static let commish = setting("COMMISH_APP_KEY") ?? "cm_app_YOUR_KEY"

    /// RevenueCat: the public key of your App Store app, under API keys.
    static let revenueCat = setting("REVENUECAT_KEY") ?? "appl_YOUR_KEY"

    static var missing: Bool {
        commish.hasSuffix("YOUR_KEY") || revenueCat.hasSuffix("YOUR_KEY")
    }

    /// A value from the scheme's environment, so that a key can stay out of the code.
    private static func setting(_ name: String) -> String? {
        ProcessInfo.processInfo.environment[name].flatMap { $0.isEmpty ? nil : $0 }
    }
}
