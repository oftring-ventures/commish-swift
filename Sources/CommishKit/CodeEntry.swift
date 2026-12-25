import Combine
import Foundation

/// What one ``CommishCodeField`` shows, without how it looks: the text and what became of it.
/// The codes themselves are in ``CustomerCodes``, which every field shares.
@MainActor
final class CodeEntry: ObservableObject {
    enum Phase: Equatable, CaseIterable {
        /// Nothing was sent since the text last changed.
        case typing
        case sending
        /// Commish has the code.
        case saved
        /// Nobody has this code.
        case unknown
        /// The code did not arrive, or nobody can tell whether it did.
        case notSent
        case tooManyTries
        case deviceLimit
        case deviceNotSupported
    }

    @Published private(set) var text = ""
    @Published private(set) var phase = Phase.typing
    /// What somebody typed over a code on its way. The text field shows it already, and takes
    /// the old text back only after its own text was this for a moment.
    @Published private(set) var typedOver: String?

    /// Where the text in the field comes from.
    private enum Source {
        /// The customer typed it here and didn't send it. Nothing but the customer changes it.
        case typed
        /// It is the code every field shares.
        case shared
        /// It was refused, or it was meant for the customer before this one. It stays until
        /// the fields share a code again.
        case left
    }

    private let codes: CustomerCodes
    private var source = Source.shared
    /// The customer the field was last shown for.
    private(set) var customerID: String?
    private var isShown = false

    init(codes: CustomerCodes? = nil) {
        self.codes = codes ?? .shared
        customerID = self.codes.customerID
        self.codes.add(self)
        update()
    }

    /// Whether there is something to send that Commish doesn't have yet.
    var canApply: Bool {
        phase != .sending && phase != .saved && !isBlank
    }

    private var isBlank: Bool { text.allSatisfy(\.isWhitespace) }

    /// Whether the customer sees here what became of the code they applied.
    var isSeenWithSharedCode: Bool { isShown && source != .typed }

    /// The customer changed the text. What was said about the old one goes away. While a
    /// code is on its way the text stays as it was sent.
    func type(_ new: String) {
        guard new != text else { return }
        guard phase != .sending else {
            typedOver = new
            return
        }
        text = new
        phase = .typing
        source = .typed
        update()
    }

    /// The text field has what was typed over the code. Now it can show the code again.
    func undoTypedOver() { typedOver = nil }

    /// Sends the code for the customer of this moment, unless it is on its way or saved.
    /// `onSaved` is called once Commish has it.
    func apply(onSaved: (@MainActor () -> Void)? = nil) {
        if codes.customerID != customerID {
            let seen = text
            update()
            // The other customer's own code may have come up. Nobody pressed for that one.
            guard text == seen else { return }
        }
        guard canApply else { return }
        source = .shared
        codes.apply(text, for: customerID, onSaved: onSaved)
    }

    /// The field is on the screen.
    func appeared() {
        isShown = true
        // One that was left empty has nothing to lose.
        if isBlank { source = .shared }
        update()
    }

    /// The field left the screen. Its code is sent all the same, because the customer asked
    /// for it.
    func left() { isShown = false }

    /// Shows the shared code, unless the customer typed another one here.
    func update() {
        if codes.customerID != customerID {
            customerID = codes.customerID
            // What was said here was for the other customer. The text stays, and is sent for
            // this one only if they press Apply.
            if source != .typed { show(text, .typing, .left) }
        }
        guard let code = codes.code(for: customerID), source != .typed || text == code.text else { return }
        show(code.text, code.phase, .shared)
    }

    /// The shared code was refused. The fields that showed it say why.
    func refused(_ code: AppliedCode) {
        guard source == .shared, customerID == codes.customerID else { return update() }
        show(code.text, code.phase, .left)
    }

    private func show(_ text: String, _ phase: Phase, _ source: Source) {
        self.source = source
        if self.text != text { self.text = text }
        if self.phase != phase { self.phase = phase }
    }
}

// MARK: The words

extension CodeEntry {
    /// What the field is called, in it while it is empty and by VoiceOver always.
    static let label = "Partner code"
}

extension CodeEntry.Phase {
    /// What the button says. While a code is on its way the button shows a wheel, and
    /// VoiceOver reads this.
    var button: String {
        switch self {
        case .typing, .unknown, .deviceLimit, .deviceNotSupported: return "Apply"
        case .sending: return "Saving"
        case .saved: return "Saved"
        case .notSent, .tooManyTries: return "Try again"
        }
    }

    /// The line under the field.
    var message: String? {
        switch self {
        case .typing: return nil
        case .sending: return "Saving…"
        case .saved: return "Code saved"
        case .unknown: return "We don’t know that code. Check it and try again."
        case .notSent: return "Couldn’t save the code. Try again."
        case .tooManyTries: return "Too many tries. Try again later."
        case .deviceLimit: return "This device can’t save more codes right now."
        case .deviceNotSupported: return "Codes can’t be saved on this device."
        }
    }

    /// What VoiceOver reads out by itself when this begins.
    var announcement: String? { self == .sending ? "Saving" : message }

    var isProblem: Bool {
        switch self {
        case .typing, .sending, .saved: return false
        case .unknown, .notSent, .tooManyTries, .deviceLimit, .deviceNotSupported: return true
        }
    }
}

// MARK: The colours

/// The field's own colours, as 0xRRGGBB. Each is readable as small text on white and on the
/// grey behind Apple's grouped lists, or on black.
enum CodeColor {
    static let saved = (light: 0x1E7B34, dark: 0x30D158)
    /// For people who switched on Increase Contrast.
    static let savedHighContrast = (light: 0x0F5C25, dark: 0x30D158)
    static let unknown = (light: 0xD70015, dark: 0xFF6961)
    static let problem = (light: 0xB25000, dark: 0xFFB340)
}
