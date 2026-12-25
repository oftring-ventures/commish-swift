import CommishKit
import RevenueCat
import SwiftUI

struct PaywallView: View {
    @Environment(Store.self) private var store

    var body: some View {
        @Bindable var store = store
        NavigationStack {
            if Keys.missing {
                ContentUnavailableView(
                    "Add your keys", systemImage: "key",
                    description: Text("Put your Commish app key and your RevenueCat key in Keys.swift."))
            } else {
                List {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Image(systemName: "leaf.fill").font(.largeTitle).foregroundStyle(.tint)
                            Text("Learn a language on your walk").font(.title2.bold())
                            Text("A new story every day, read aloud.").foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 8)
                    }
                    if store.isMember {
                        Section { Label("You’re a member", systemImage: "checkmark.seal.fill") }
                    } else {
                        Section("Membership") { plans }
                        Section {
                            CommishCodeField()
                        } header: {
                            // As it is written, and not in capitals.
                            Text("Have a partner code?").textCase(nil)
                        } footer: {
                            Text("Did somebody recommend Fernway? Their code tells us who. It doesn’t change the price.")
                        }
                    }
                }
                .navigationTitle("Fernway")
            }
        }
        .tint(.accent)
        .alert("That didn’t work", isPresented: .init(get: { store.problem != nil }, set: { if !$0 { store.problem = nil } })) {
        } message: {
            Text(store.problem ?? "")
        }
    }

    @ViewBuilder private var plans: some View {
        switch store.plans {
        case .loading:
            ProgressView().frame(maxWidth: .infinity)
        case .unavailable:
            VStack(alignment: .leading, spacing: 8) {
                Text("The plans couldn’t be loaded.")
                Button("Try again") { Task { await store.load() } }
            }
        case let .ready(packages):
            ForEach(packages) { package in
                Button {
                    Task { await store.buy(package) }
                } label: {
                    LabeledContent(package.storeProduct.localizedTitle, value: package.storeProduct.localizedPriceString)
                }
                .disabled(store.isBuying)
            }
        }
    }
}

extension Color {
    /// Fernway's green, dark enough to read on white.
    static let accent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? .systemGreen : UIColor(red: 0.09, green: 0.45, blue: 0.25, alpha: 1)
    })
}

#Preview {
    PaywallView().environment(Store())
}
