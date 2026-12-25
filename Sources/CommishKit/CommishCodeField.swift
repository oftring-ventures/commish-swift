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
/// around it, as Apple's own controls do.
///
/// A code belongs to the customer it was entered for. If customers sign in to your app, add
/// `.id(customerID)`, so that the field starts afresh for the next one.
public struct CommishCodeField: View {
    @StateObject private var entry: CodeEntry
    private let onSaved: (@MainActor () -> Void)?

    @FocusState private var isTyping: Bool
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.font) private var font

    /// - Parameter onSaved: Called each time Commish has saved a code. That can be after the
    ///   field left the screen, when the customer moved on before the answer came.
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
        .onChange(of: entry.phase, perform: announce)
    }

    /// At the largest text sizes the button goes under the field.
    private var isLarge: Bool { textSize.isAccessibilitySize }

    @ViewBuilder private var line: some View {
        TextField(text: Binding(get: { entry.text }, set: entry.type), prompt: Text(verbatim: CodeEntry.label)) {
            Text(verbatim: CodeEntry.label)
        }
            .textInputAutocapitalization(.characters)
            .autocorrectionDisabled()
            .focused($isTyping)
            .submitLabel(.done)
            .onSubmit(apply)
            // The return key is the field's own here, and not also the app's form's.
            .submitScope()
            .foregroundStyle(entry.phase == .sending ? .secondary : .primary)
            .disabled(entry.phase == .sending)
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
            .buttonStyle(ApplyButton(phase: entry.phase, isOn: entry.canApply, isLarge: isLarge))
            .disabled(!entry.canApply && entry.phase != .saved)
            .allowsHitTesting(entry.canApply)
            .accessibilityLabel(Text(verbatim: entry.phase.button))
            .accessibilityRemoveTraits(entry.phase == .saved ? .isButton : [])
            .accessibilitySortPriority(1)
    }

    static var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 10, style: .continuous) }

    private func apply() { entry.apply(onSaved: onSaved) }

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

    /// Has VoiceOver read what happened without moving the person's place.
    private func announce(_ phase: CodeEntry.Phase) {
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
}

/// The button, the wait and "Saved": three looks of one place.
private struct ApplyButton: ButtonStyle {
    let phase: CodeEntry.Phase
    let isOn: Bool
    let isLarge: Bool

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
                    label.foregroundStyle(Color(white: 0.11)).mask { LightAccent() }
                }
            } else {
                label.foregroundStyle(Color(uiColor: .tertiaryLabel))
            }
        }
    }

    private var label: some View {
        Text(verbatim: phase.button).fontWeight(.semibold).lineLimit(1).fixedSize()
    }

    @ViewBuilder private var background: some View {
        if isOn {
            CommishCodeField.shape.fill(.tint)
        } else if phase != .saved {
            CommishCodeField.shape.fill(Color(uiColor: .tertiarySystemFill))
        }
    }
}

/// Opaque where the app's accent colour is too light for white text, and clear where it isn't.
/// SwiftUI doesn't tell a view what the accent colour is, but it can draw it: in grey, then
/// split at the brightness where white has a contrast of 3 to 1.
private struct LightAccent: View {
    var body: some View {
        Rectangle().fill(.tint)
            .grayscale(1)
            .brightness(-0.08)
            .contrast(100)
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
    fileprivate static let savedCode = adaptive(light: 0x248A3D, dark: 0x30D158)
    fileprivate static let unknownCode = adaptive(light: 0xD70015, dark: 0xFF6961)
    fileprivate static let codeProblem = adaptive(light: 0xB25000, dark: 0xFFB340)

    /// Each is readable as small text on its background.
    private static func adaptive(light: Int, dark: Int) -> Color {
        Color(
            uiColor: UIColor { traits in
                let hex = traits.userInterfaceStyle == .dark ? dark : light
                return UIColor(
                    red: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                    blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
            })
    }
}
#endif
