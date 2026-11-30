import SwiftUI

/// Copy feedback stays within the button, without moving the search field.
struct CopyLinkButton: View {
    let link: String
    let presented: Bool
    let palette: AerPalette
    let copy: () -> Bool
    // Parent updates must expose localized copy as a changed view value;
    // reading only the shared language inside body can leave it unrefreshed.
    private let copyTitle = AerText.copyLink
    private let copiedTitle = AerText.copiedLink
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copied = false
    @State private var feedbackTask: Task<Void, Never>?

    var body: some View {
        Button(action: copyLink) {
            HStack(spacing: 6) {
                AerIcon(copied ? .check : .copy).frame(width: 14, height: 14)
                // Both labels reserve their one-line width so feedback cannot
                // resize the capsule, including with longer Russian copy.
                ZStack {
                    Text(copyTitle).hidden().accessibilityHidden(true)
                    Text(copiedTitle).hidden().accessibilityHidden(true)
                    Text(copied ? copiedTitle : copyTitle)
                }
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(copied ? palette.success : palette.subtle)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 12)
            .frame(minWidth: 94, minHeight: 28, maxHeight: 28)
            .background {
                Capsule().fill(palette.floating)
                    .overlay(Capsule().fill(copied ? palette.success.opacity(0.10) : .clear))
            }
            .overlay(Capsule().strokeBorder(copied ? palette.success.opacity(0.55) : palette.rule, lineWidth: 1))
            .offset(y: copied && !reduceMotion ? -5 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: copied)
            .frame(minWidth: 94, minHeight: 28, maxHeight: 28)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(AerL10n.string("Copy the current page link"))
        .accessibilityLabel(AerL10n.string(copied ? "Link copied" : "Copy the current page link"))
        .onChange(of: link) { _, _ in resetFeedback() }
        .onChange(of: presented) { _, visible in if !visible { resetFeedback() } }
        .onDisappear(perform: resetFeedback)
    }

    private func copyLink() {
        guard copy() else { return }
        feedbackTask?.cancel()
        copied = true
        feedbackTask = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(850)) }
            catch { return }
            guard !Task.isCancelled else { return }
            copied = false
            feedbackTask = nil
        }
    }

    private func resetFeedback() {
        feedbackTask?.cancel()
        feedbackTask = nil
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { copied = false }
    }
}
