import CommishKit
import RevenueCat
import SwiftUI

@main
struct FernwayApp: App {
    @State private var store = Store()

    init() {
        guard !Keys.missing else { return }
        // 1. RevenueCat first: it gives this customer an ID.
        Purchases.configure(withAPIKey: Keys.revenueCat)
        // 2. Then Commish, with the same ID. A purchase will carry it.
        Commish.configure(appKey: Keys.commish)
        Commish.setCustomerID(Purchases.shared.appUserID)
    }

    var body: some Scene {
        WindowGroup {
            PaywallView()
                .environment(store)
                .task { await store.load() }
        }
    }
}
