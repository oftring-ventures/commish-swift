import Combine
import Foundation

/// What every ``CommishCodeField`` in the app shares, for each customer: the code Commish
/// saved last, and the one that is still to be sent. It lasts as long as the process, and
/// the code isn't written to the device.
@MainActor
final class CustomerCodes {
    static let shared = CustomerCodes()

    private let state: State
    private let tools: AppliedCode.Tools
    private let say: @MainActor (CodeEntry.Phase) -> Void

    /// The code each customer pressed Apply for, until it is answered.
    private var applied: [String?: AppliedCode] = [:]
    private var saved: [String?: String] = [:]
    private let fields = NSHashTable<CodeEntry>.weakObjects()
    private var customerChanges: AnyCancellable?

    init(
        state: State = Commish.state, tools: AppliedCode.Tools = .init(),
        say: (@MainActor (CodeEntry.Phase) -> Void)? = nil
    ) {
        self.state = state
        self.tools = tools
        #if os(iOS)
        self.say = say ?? announce
        #else
        self.say = say ?? { _ in }
        #endif
        customerChanges = state.customerChanges.receive(on: DispatchQueue.main).sink { [weak self] in
            self?.fields.allObjects.forEach { $0.update() }
        }
    }

    /// The customer now. Read at every decision, because the app may name another one from
    /// any thread, and the fields hear of it a moment later.
    var customerID: String? { state.customer }

    func add(_ field: CodeEntry) { fields.add(field) }

    /// What a field shows for this customer when nothing else was typed in it.
    func code(for customerID: String?) -> (text: String, phase: CodeEntry.Phase)? {
        if let code = applied[customerID] { return (code.text, code.phase) }
        return saved[customerID].map { ($0, .saved) }
    }

    func apply(_ text: String, for customerID: String?, onSaved: (@MainActor () -> Void)?) {
        if let code = applied[customerID] {
            if code.text == text { return code.press(onSaved: onSaved) }
            code.stop()
            // The replaced code may have arrived, and Commish then no longer goes by the one
            // before it. Nobody can tell, so nothing is called saved.
            saved[customerID] = nil
        }
        let code = AppliedCode(text, for: customerID, tools: tools) { [weak self] in self?.changed($0) }
        applied[customerID] = code
        code.press(onSaved: onSaved)
    }

    private func changed(_ code: AppliedCode) {
        if code.isOver {
            applied[code.customerID] = nil
            if code.phase == .saved {
                saved[code.customerID] = code.text
            } else if code.phase == .unknown {
                if saved[code.customerID] == code.text { saved[code.customerID] = nil }
            } else if code.mayHaveArrived {
                // Commish may go by this one now, whatever it said to the last try.
                saved[code.customerID] = nil
            }
        }
        let isRefused = code.isOver && code.phase != .saved
        for field in fields.allObjects where field.customerID == code.customerID {
            if isRefused { field.refused(code) } else { field.update() }
        }
        // An app would take either for the customer it has now.
        guard code.customerID == customerID else { return }
        if isNews(code), fields.allObjects.contains(where: \.isSeenWithSharedCode) { say(code.phase) }
        if code.phase == .saved { code.onSaved?() }
    }

    /// A try nobody pressed for is news only when it changes what the customer was told.
    private func isNews(_ code: AppliedCode) -> Bool {
        !code.isByItself || (code.phase != .sending && code.phase != .notSent)
    }
}
