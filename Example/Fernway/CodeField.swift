import CommishKit
import os
import SwiftUI

/// A field for a partner's code, drawn by the app itself.
///
/// It says "Code saved" only once Commish has the code, and it never stands in the way of a
/// purchase. If your customers sign in, add `.id(customerID)` where you use it: a code belongs
/// to the customer it was entered for.
///
/// `onChange` without arguments and `AccessibilityNotification` need iOS 17. Before it, use
/// `onChange(of:perform:)` and `UIAccessibility.post(notification:argument:)`.
struct CodeField: View {
    private enum Phase: Equatable {
        case typing, sending, saved, unknown, failed
    }

    @State private var typed = ""
    @State private var phase = Phase.typing

    private var code: String { typed.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                TextField("Partner’s code", text: $typed)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit(send)
                    .disabled(phase == .sending)
                    .onChange(of: typed) { if phase != .sending { phase = .typing } }
                if phase == .sending {
                    ProgressView().accessibilityLabel("Saving the code")
                } else if phase != .saved {
                    Button("Save", action: send).buttonStyle(.borderless).disabled(code.isEmpty)
                }
            }
            if let message {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: message.symbol)
                        .foregroundStyle(phase == .saved ? Color.accent : .red)
                        .accessibilityHidden(true)
                    Text(message.text)
                }
                .font(.footnote)
            }
        }
        .onChange(of: phase) {
            if let message { AccessibilityNotification.Announcement(message.text).post() }
        }
    }

    private var message: (text: String, symbol: String)? {
        switch phase {
        case .typing, .sending: nil
        case .saved: ("Code saved", "checkmark.circle.fill")
        case .unknown: ("We don’t know that code", "exclamationmark.circle.fill")
        case .failed: ("Couldn’t save the code. Try again.", "arrow.clockwise.circle.fill")
        }
    }

    private func send() {
        let sent = code
        guard !sent.isEmpty, phase != .sending else { return }
        phase = .sending
        Task {
            var answer = Phase.failed
            do {
                answer = try await Commish.sendCode(sent) == .saved ? .saved : .unknown
            } catch {
                // Not confirmed. Sending again is safe. The reason is for you, not for the customer.
                Logger().error("Commish: \(error.localizedDescription, privacy: .public)")
            }
            // The answer is about what was sent, not about what stands there now.
            phase = code == sent ? answer : .typing
        }
    }
}
