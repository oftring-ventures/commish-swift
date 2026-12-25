import Observation
import RevenueCat

/// What Fernway sells, and whether this customer has it. Ordinary RevenueCat: nothing in
/// this file knows about Commish.
@MainActor @Observable
final class Store {
    enum Plans {
        case loading, unavailable
        case ready([Package])
    }

    private(set) var plans = Plans.loading
    private(set) var isMember = false
    private(set) var isBuying = false
    var problem: String?

    func load() async {
        guard !Keys.missing else { return }
        plans = .loading
        do {
            let packages = try await Purchases.shared.offerings().current?.availablePackages ?? []
            plans = packages.isEmpty ? .unavailable : .ready(packages)
        } catch {
            plans = .unavailable
        }
        if let customer = try? await Purchases.shared.customerInfo() {
            isMember = !customer.activeSubscriptions.isEmpty
        }
    }

    func buy(_ package: Package) async {
        isBuying = true
        defer { isBuying = false }
        do {
            let result = try await Purchases.shared.purchase(package: package)
            isMember = !result.customerInfo.activeSubscriptions.isEmpty
        } catch {
            problem = error.localizedDescription
        }
    }
}
