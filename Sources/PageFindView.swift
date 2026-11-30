import AppKit
import SwiftUI

@MainActor
struct PageFindView: View {
    @ObservedObject var controller: PageFindController
    let palette: AerPalette

    var body: some View {
        if controller.presented {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12)).foregroundStyle(palette.subtle)
                    .accessibilityHidden(true)
                PageFindField(controller: controller, palette: palette)
                    .frame(minWidth: 100, maxWidth: .infinity)
                if controller.hasMatch == false {
                    Text(AerL10n.string("No matches"))
                        .font(.system(size: 11)).foregroundStyle(palette.subtle)
                        .fixedSize().accessibilityIdentifier("aer-page-find-empty")
                }
                Rectangle().fill(palette.rule).frame(width: 1, height: 18).accessibilityHidden(true)
                control("chevron.up", label: "Previous match", id: "previous") { controller.next(backwards: true) }
                    .disabled(controller.query.isEmpty)
                control("chevron.down", label: "Next match", id: "next") { controller.next() }
                    .disabled(controller.query.isEmpty)
                control("xmark", label: "Close find", id: "close", action: controller.close)
            }
            .padding(.horizontal, 11).padding(.vertical, 8)
            .frame(width: 390, height: 44)
            .foregroundStyle(palette.ink)
            .background(palette.floating, in: RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(palette.rule, lineWidth: 1) }
            .shadow(color: palette.shadow, radius: 14, y: 4)
            .onExitCommand(perform: controller.close)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(AerL10n.string("Find on Page"))
            .accessibilityIdentifier("aer-page-find")
        }
    }

    private func control(_ image: String, label: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: image).font(.system(size: 11, weight: .medium))
                .frame(width: 23, height: 26).contentShape(Rectangle())
        }
        .buttonStyle(AerControlButtonStyle(palette: palette, cornerRadius: 6))
        .accessibilityLabel(AerL10n.string(label))
        .accessibilityIdentifier("aer-page-find-\(id)")
        .help(AerL10n.string(label))
    }
}

/// The native field editor keeps standard text editing intact while Return and
/// Escape act on Find. A token makes repeated Cmd+F focus and select the query.
@MainActor
private struct PageFindField: NSViewRepresentable {
    @ObservedObject var controller: PageFindController
    let palette: AerPalette

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> FindTextField {
        let field = FindTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.font = .systemFont(ofSize: 13)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setAccessibilityIdentifier("aer-page-find-field")
        field.didJoinWindow = { [weak coordinator = context.coordinator, weak field] in
            guard let field else { return }
            coordinator?.focus(field)
        }
        return field
    }

    func updateNSView(_ field: FindTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != controller.query { field.stringValue = controller.query }
        field.textColor = NSColor(palette.ink)
        field.placeholderAttributedString = NSAttributedString(string: AerL10n.string("Find on Page"), attributes: [
            .foregroundColor: NSColor(palette.subtle), .font: NSFont.systemFont(ofSize: 13)])
        field.setAccessibilityLabel(AerL10n.string("Find on Page"))
        if let editor = field.currentEditor() as? NSTextView { editor.insertionPointColor = NSColor(palette.ink) }
        context.coordinator.focus(field)
    }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PageFindField
        private var focusedToken: Int?
        private var pendingToken: Int?

        init(_ parent: PageFindField) { self.parent = parent }

        func focus(_ field: FindTextField) {
            let controller = parent.controller
            guard controller.presented, field.window != nil,
                  focusedToken != controller.focusToken, pendingToken != controller.focusToken else { return }
            let token = controller.focusToken
            pendingToken = token
            DispatchQueue.main.async { [weak self, weak field, weak controller] in
                guard let self, let field, let controller, controller.presented,
                      controller.focusToken == token, self.pendingToken == token,
                      let window = field.window else { return }
                self.pendingToken = nil
                guard window.makeFirstResponder(field) else { return }
                // Ask the control to establish/select its field editor;
                // currentEditor may still be joining after makeFirstResponder.
                field.selectText(nil)
                self.focusedToken = token
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.controller.setQuery(field.stringValue)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                parent.controller.next(backwards: NSApp.currentEvent?.modifierFlags.contains(.shift) == true)
            case #selector(NSResponder.cancelOperation(_:)):
                parent.controller.close()
            default: return false
            }
            return true
        }
    }
}

@MainActor
private final class FindTextField: NSTextField {
    var didJoinWindow: (() -> Void)?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        didJoinWindow?()
    }
}
