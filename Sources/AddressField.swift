import AppKit
import SwiftUI

private struct SearchClickTargets: PreferenceKey {
    static var defaultValue: [Anchor<CGRect>] { [] }

    static func reduce(value: inout [Anchor<CGRect>], nextValue: () -> [Anchor<CGRect>]) {
        value.append(contentsOf: nextValue())
    }
}

extension View {
    func searchClickTarget(_ enabled: Bool = true) -> some View {
        anchorPreference(key: SearchClickTargets.self, value: .bounds) { enabled ? [$0] : [] }
    }

    func dismissSearchOnOutsideClick(when active: Bool, dismiss: @escaping (NSWindow) -> Void) -> some View {
        overlayPreferenceValue(SearchClickTargets.self) { targets in
            if active {
                GeometryReader { geometry in
                    SearchOutsideClickMonitor(targets: targets.map { geometry[$0] }, dismiss: dismiss)
                }
                .accessibilityHidden(true)
            }
        }
    }
}

@MainActor
private struct SearchOutsideClickMonitor: NSViewRepresentable {
    let targets: [CGRect]
    let dismiss: (NSWindow) -> Void

    func makeNSView(context: Context) -> MonitorView { MonitorView() }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.targets = targets
        view.dismiss = dismiss
    }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        view.stopMonitoring()
    }

    final class MonitorView: NSView {
        var targets: [CGRect] = []
        var dismiss: ((NSWindow) -> Void)?
        private var monitor: Any?

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                if let self, let window = self.window, event.window === window {
                    let point = self.convert(event.locationInWindow, from: nil)
                    if self.bounds.contains(point), !self.targets.contains(where: { $0.contains(point) }) {
                        self.dismiss?(window)
                    }
                }
                return event
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

/// AppKit's field editor gives immediate typing, selection, and standard macOS
/// editing commands, independently of SwiftUI's interruptible surface animation.
@MainActor
struct AddressTextField: NSViewRepresentable {
    @Binding var text: String
    let focusToken: String
    let wantsFocus: Bool
    let textColor: NSColor
    let placeholderColor: NSColor
    var placeholderHidden = false
    let submit: () -> Void
    let escape: () -> Void
    let moveSelection: (Int) -> Void
    let focusChanged: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> AerTextField {
        let field = AerTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = NSFont.systemFont(ofSize: 19, weight: .regular)
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.isEditable = true
        field.isSelectable = true
        field.setAccessibilityLabel(AerText.address)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.focusChanged = { [weak coordinator = context.coordinator] focused in
            coordinator?.parent.focusChanged(focused)
        }
        field.didJoinWindow = { [weak coordinator = context.coordinator, weak field] in
            guard let field else { return }
            coordinator?.updateFocus(field)
        }
        return field
    }

    func updateNSView(_ field: AerTextField, context: Context) {
        context.coordinator.parent = self
        if field.isEnabled != context.environment.isEnabled {
            field.isEnabled = context.environment.isEnabled
        }
        field.setAccessibilityLabel(AerText.address)
        if field.stringValue != text { field.stringValue = text }
        field.placeholderSuppressed = placeholderHidden
        field.applyColors(text: textColor, placeholder: placeholderColor)
        context.coordinator.updateFocus(field)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: AddressTextField
        private var focusedToken: String?
        private var focusWanted = false
        private var pendingToken: String?
        init(_ parent: AddressTextField) { self.parent = parent }

        func updateFocus(_ field: AerTextField) {
            guard parent.wantsFocus else {
                focusWanted = false
                pendingToken = nil
                return
            }
            guard field.window != nil else { return }
            guard !focusWanted || focusedToken != parent.focusToken else { return }
            let token = parent.focusToken
            guard pendingToken != token else { return }
            pendingToken = token
            // Defer one run-loop turn, never the animation duration. The guard
            // prevents a previous request from stealing focus after dismissal.
            DispatchQueue.main.async { [weak self, weak field] in
                guard let self, let field, self.parent.wantsFocus,
                      self.parent.focusToken == token, self.pendingToken == token,
                      let window = field.window else { return }
                self.pendingToken = nil
                guard window.makeFirstResponder(field) else {
                    self.focusWanted = false
                    return
                }
                field.currentEditor()?.selectAll(nil)
                self.focusedToken = token
                self.focusWanted = true
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)):
                parent.submit()
            case #selector(NSResponder.cancelOperation(_:)):
                parent.escape()
            case #selector(NSResponder.moveDown(_:)):
                parent.moveSelection(1)
            case #selector(NSResponder.moveUp(_:)):
                parent.moveSelection(-1)
            default:
                return false
            }
            return true
        }
    }
}

@MainActor
final class AerTextField: NSTextField {
    var didJoinWindow: (() -> Void)?
    var focusChanged: ((Bool) -> Void)?
    private var responderObservation: NSKeyValueObservation?
    private var hasFieldFocus = false
    private var appearanceUpdatePending = false
    private var ink = NSColor.labelColor
    private var hint = NSColor.secondaryLabelColor
    var placeholderSuppressed = false

    func applyColors(text: NSColor, placeholder: NSColor) {
        ink = text
        hint = placeholder
        textColor = text
        updateFocusAppearance()
    }

    override func textDidChange(_ notification: Notification) {
        super.textDidChange(notification)
        updateFocusAppearance()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        responderObservation = nil
        if let window {
            // NSWindow declares firstResponder KVO compliant. Editing-begin
            // notifications arrive only after typing, so they cannot signal
            // that an empty field is ready to receive input.
            responderObservation = window.observe(\.firstResponder, options: [.initial, .new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.scheduleFocusAppearanceUpdate() }
            }
        } else {
            updateFocusAppearance()
        }
        didJoinWindow?()
    }

    private func scheduleFocusAppearanceUpdate() {
        guard !appearanceUpdatePending else { return }
        appearanceUpdatePending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.appearanceUpdatePending = false
            self.updateFocusAppearance()
        }
    }

    private func updateFocusAppearance() {
        let editor = currentEditor() as? NSTextView
        let responder = window?.firstResponder
        let focused = responder === self || (editor != nil && responder === editor)
        // Setting the placeholder restarts AppKit's field editor. Do it only
        // when necessary, after a responder change has fully completed.
        if focused || placeholderSuppressed {
            if placeholderAttributedString != nil { placeholderAttributedString = nil }
        } else {
            let placeholder = NSAttributedString(string: AerText.address, attributes: [
                .foregroundColor: hint, .font: font ?? NSFont.systemFont(ofSize: 19)])
            if placeholderAttributedString?.isEqual(to: placeholder) != true {
                placeholderAttributedString = placeholder
            }
        }
        if focused { editor?.insertionPointColor = placeholderSuppressed && stringValue.isEmpty ? .clear : ink }
        guard focused != hasFieldFocus else { return }
        hasFieldFocus = focused
        // Hosting can change first responder while updating an NSView. Publish
        // SwiftUI state on the next turn to avoid nested render transactions.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.hasFieldFocus == focused else { return }
            self.focusChanged?(focused)
        }
    }
}
