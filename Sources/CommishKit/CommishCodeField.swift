#if os(iOS)
import SwiftUI
import UIKit

/// A field where a customer types a partner's code.
///
/// ```swift
/// CommishCodeField()
/// ```
///
/// Call ``Commish/configure(appKey:)`` and ``Commish/setCustomerID(_:)`` before it is used.
/// The field sends the code, says what became of it, and says that it is saved only when
/// Commish has it. When the connection was the problem, it tries again once that returns.
///
/// It takes its accent colour, typeface, text size and light or dark look from the views
/// around it, as Apple's own controls do. Before iOS 26 a `.font` you set around it also sizes
/// the message under the field. From iOS 26 on the message is a little smaller than that font.
///
/// Every field in your app shows the same code. One that is still to be sent is sent when the
/// connection returns or the customer comes back to the app, also after they left the screen.
/// The code isn't written to the device: quitting the app loses one that is still to be sent,
/// and after a relaunch the field starts empty.
///
/// Use the field or ``Commish/sendCode(_:)`` for a customer, not both, because fields don't
/// learn of codes sent with `sendCode`.
///
/// A code belongs to the customer who was named when they pressed Apply. When you name another
/// one, the field stops saying that the code is saved. It keeps the text, and sends it for the
/// new customer only if they press Apply.
public struct CommishCodeField: View {
    @StateObject private var entry: CodeEntry
    private let onSaved: (@MainActor () -> Void)?

    @FocusState private var isTyping: Bool
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.font) private var font
    /// Off when the app disabled the views around it.
    @Environment(\.isEnabled) private var isEnabled

    /// - Parameter onSaved: Called each time Commish has saved a code that was entered in this
    ///   field. That can be after the field left the screen, when the customer moved on before
    ///   the answer came. When they try the code again in a field without a closure, the one of
    ///   the field before it is still called. It isn't called once you have named another
    ///   customer.
    public init(onSaved: (@MainActor () -> Void)? = nil) {
        self.init(entry: CodeEntry(), onSaved: onSaved)
    }

    init(entry: @autoclosure @escaping () -> CodeEntry, onSaved: (@MainActor () -> Void)? = nil) {
        _entry = StateObject(wrappedValue: entry())
        self.onSaved = onSaved
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: isLarge ? 12 : 8) {
            if isLarge {
                VStack(spacing: 8) { line }
            } else {
                HStack(spacing: 8) { line }
            }
            if let message = entry.phase.message { says(message) }
        }
        .accessibilityElement(children: .contain)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: entry.phase)
        .onAppear(perform: entry.appeared)
        .onDisappear(perform: entry.left)
        .onChange(of: entry.typedOver) { if $0 != nil { entry.undoTypedOver() } }
    }

    /// At the largest text sizes the button goes under the field.
    private var isLarge: Bool { textSize.isAccessibilitySize }

    @ViewBuilder private var line: some View {
        TextField(text: Binding(get: { entry.typedOver ?? entry.text }, set: { entry.type($0) }), prompt: Text(verbatim: CodeEntry.label)) {
            Text(verbatim: CodeEntry.label)
        }
            .textInputAutocapitalization(.characters)
            .autocorrectionDisabled()
            .focused($isTyping)
            .submitLabel(.done)
            .onSubmit(apply)
            // The return key is the field's own here, and not also the app's form's.
            .submitScope()
            // Not disabled while a code is on its way: that would close the keyboard. The entry
            // ignores what is typed then.
            .foregroundStyle(entry.phase == .sending || !isEnabled ? .secondary : .primary)
            .accessibilityLabel(Text(verbatim: CodeEntry.label))
            // The field, then its button, then what happened: by their edges alone VoiceOver
            // would begin with the button, which is taller than the text.
            .accessibilitySortPriority(2)
            .padding(.horizontal, 12)
            .padding(.vertical, isLarge ? 14 : 10)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background {
                // Only the text itself takes a tap. The room around it takes one too.
                Self.shape.fill(Color(uiColor: .tertiarySystemFill)).onTapGesture { isTyping = true }
            }
        // One button in every state, so that VoiceOver keeps its place on it.
        Button(action: apply) { EmptyView() }
            .buttonStyle(ApplyButton(phase: entry.phase, isOn: entry.canApply && isEnabled, isLarge: isLarge))
            .disabled(!entry.canApply && entry.phase != .saved)
            .allowsHitTesting(entry.canApply)
            .accessibilityLabel(Text(verbatim: entry.phase.button))
            .accessibilityRemoveTraits(entry.phase == .saved ? .isButton : [])
            .accessibilitySortPriority(1)
    }

    static var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 10, style: .continuous) }

    private func apply() {
        guard isEnabled else { return }
        entry.apply(onSaved: onSaved)
    }

    private func says(_ message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            // A mark beside every problem, so that its colour is never all that tells it apart.
            if entry.phase.isProblem {
                Image(systemName: "exclamationmark.circle.fill").accessibilityHidden(true)
            }
            Text(verbatim: message).fixedSize(horizontal: false, vertical: true)
        }
        .font(small)
        .foregroundStyle(entry.phase.color)
        .accessibilityElement(children: .combine)
    }

    /// The app's own typeface, a little smaller. Before iOS 26 a font can't be made smaller
    /// without losing its typeface, so there it keeps its size.
    private var small: Font {
        guard let font else { return .footnote }
        #if compiler(>=6.2)
        if #available(iOS 26, *) { return font.scaled(by: 13 / 17) }
        #endif
        return font
    }
}

/// Has VoiceOver read what happened without moving the person's place.
@MainActor
func announce(_ phase: CodeEntry.Phase) {
    guard let words = phase.announcement else { return }
    let said = NSMutableAttributedString(string: words)
    if #available(iOS 17, *), phase != .sending {
        // An answer is not lost behind whatever is being read.
        said.addAttribute(
            .accessibilitySpeechAnnouncementPriority, value: UIAccessibilityPriority.high,
            range: NSRange(location: 0, length: said.length))
    }
    UIAccessibility.post(notification: .announcement, argument: said)
}

/// The button, the wait and "Saved": three looks of one place.
struct ApplyButton: ButtonStyle {
    let phase: CodeEntry.Phase
    let isOn: Bool
    let isLarge: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    func makeBody(configuration: Configuration) -> some View {
        content
            .padding(.horizontal, phase == .saved ? 6 : 16)
            .padding(.vertical, isLarge ? 14 : 10)
            .frame(maxWidth: isLarge ? .infinity : nil, minHeight: 44)
            .background { background }
            .contentShape(CommishCodeField.shape)
            .opacity(configuration.isPressed ? 0.7 : 1)
    }

    @ViewBuilder private var content: some View {
        switch phase {
        case .sending:
            // Grey, as everything else that can't be pressed.
            ProgressView().tint(Color(uiColor: .secondaryLabel)).accessibilityHidden(true)
        case .saved:
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill").accessibilityHidden(true)
                label
            }
            .foregroundStyle(Color.savedCode)
        default:
            if isOn {
                label.foregroundStyle(.white).overlay {
                    label.foregroundStyle(Color(white: 0.11)).mask { AccentSplit(at: 0.58) }
                }
            } else {
                label.foregroundStyle(Color(uiColor: .tertiaryLabel))
            }
        }
    }

    private var label: some View {
        // Under the field it takes a second line rather than run out of a narrow row.
        Text(verbatim: phase.button).fontWeight(.semibold)
            .multilineTextAlignment(.center)
            .lineLimit(isLarge ? 2 : 1)
            .fixedSize(horizontal: !isLarge, vertical: true)
    }

    @ViewBuilder private var background: some View {
        if isOn {
            CommishCodeField.shape.fill(.tint).overlay { border }
        } else if phase != .saved {
            CommishCodeField.shape.fill(Color(uiColor: .tertiarySystemFill))
        }
    }

    /// A hairline where the accent colour is almost the background's, so that the button
    /// keeps its shape.
    private var border: some View {
        CommishCodeField.shape.strokeBorder(Color(uiColor: .systemGray), lineWidth: 1 / displayScale)
            .mask {
                if colorScheme == .dark {
                    AccentSplit(at: 0.2, keepsDark: true)
                } else {
                    AccentSplit(at: 0.88)
                }
            }
    }
}

/// Opaque where the app's accent colour is lighter than a grey, or darker than it, and clear
/// elsewhere. SwiftUI doesn't tell a view what the accent colour is, but it can draw it: in
/// grey, then split at that brightness. White text has a contrast of 3 to 1 on a grey of 0.58.
private struct AccentSplit: View {
    let grey: Double
    let keepsDark: Bool

    init(at grey: Double, keepsDark: Bool = false) {
        self.grey = grey
        self.keepsDark = keepsDark
    }

    var body: some View {
        Rectangle().fill(.tint)
            .grayscale(1)
            .brightness(0.5 - grey)
            .contrast(keepsDark ? -100 : 100)
            .luminanceToAlpha()
    }
}

extension CodeEntry.Phase {
    /// The colour of the line under the field.
    fileprivate var color: Color {
        switch self {
        case .typing, .sending: return .secondary
        case .saved: return .savedCode
        case .unknown: return .unknownCode
        case .notSent, .tooManyTries, .deviceLimit, .deviceNotSupported: return .codeProblem
        }
    }
}

extension Color {
    static let savedCode = adaptive(CodeColor.saved, highContrast: CodeColor.savedHighContrast)
    fileprivate static let unknownCode = adaptive(CodeColor.unknown)
    fileprivate static let codeProblem = adaptive(CodeColor.problem)

    private static func adaptive(
        _ normal: (light: Int, dark: Int), highContrast: (light: Int, dark: Int)? = nil
    ) -> Color {
        Color(
            uiColor: UIColor { traits in
                let pair = traits.accessibilityContrast == .high ? highContrast ?? normal : normal
                let hex = traits.userInterfaceStyle == .dark ? pair.dark : pair.light
                return UIColor(
                    red: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                    blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
            })
    }
}
#endif
