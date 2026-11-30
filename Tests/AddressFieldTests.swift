import AppKit
import SwiftUI

@MainActor private final class FieldState {
    var text = ""
    var focusEvents: [Bool] = []
    var edits = 0
    var commandEvents: [String] = []
}

private struct FieldFailure: Error, CustomStringConvertible {
    let description: String
}

@MainActor private final class FocusBlocker: NSResponder {
    var allowsResign = false
    override var acceptsFirstResponder: Bool { true }
    override func resignFirstResponder() -> Bool { allowsResign }
}

@main struct AddressFieldTests {
    @MainActor static func main() async {
        do { try await run() }
        catch { reportTestFailure(error) }
    }

    @MainActor static func run() async throws {
        _ = NSApplication.shared
        let originalLanguage = AerL10n.language
        AerL10n.language = "en"
        defer { AerL10n.language = originalLanguage }
        let state = FieldState()
        let host = NSHostingView(rootView: address(state, wantsFocus: false, token: "initial"))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 70),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        await settle()
        guard let field = findField(in: host) else { throw FieldFailure(description: "Field did not join hidden test window") }
        try check(field.placeholderAttributedString?.string == "Search or enter a website", "Empty unfocused field should show the English address hint")
        try check(window.makeFirstResponder(field), "Native focus should succeed")
        await settle()
        try check(field.currentEditor() != nil, "Native field editor should be present")
        try check(state.focusEvents.last == true, "Focus must be published before typing")
        try check(field.placeholderAttributedString == nil && (field.placeholderString ?? "").isEmpty,
                  "Focused empty field must hide placeholder")
        try check((field.currentEditor() as? NSTextView)?.insertionPointColor == NSColor.labelColor,
                  "Insertion caret should use the address ink color")
        try check(state.edits == 0, "Focusing must not count as a user edit")

        _ = window.makeFirstResponder(nil)
        await settle()
        try check(state.focusEvents.last == false, "Blur must be published even without typing")
        try check(field.placeholderAttributedString?.string == "Search or enter a website", "Placeholder must return after blur")

        state.text = "https://example.net"
        host.rootView = address(state, wantsFocus: true, token: "cmd-l")
        await settle()
        try check(field.stringValue == "https://example.net", "Programmatic address updates must reach native field")
        try check(state.edits == 0, "Programmatic addresses must not count as user edits")
        try check(field.currentEditor()?.selectedRange == NSRange(location: 0, length: 19), "Cmd+L token must select address")
        let editor = field.currentEditor()
        host.rootView = address(state, wantsFocus: true, token: "cmd-l", placeholderHidden: true)
        await settle()
        try check(findField(in: host) === field && field.currentEditor() === editor && field.currentEditor()?.selectedRange == NSRange(location: 0, length: 19),
                  "Changing prompt visibility must preserve native field, editor and selection")

        (field.currentEditor() as? NSTextView)?.insertText("aer", replacementRange: NSRange(location: NSNotFound, length: 0))
        await settle()
        try check(state.text == "aer" && state.edits > 0, "Native typing must update the user-edit binding")

        host.rootView = address(state, wantsFocus: false, token: "cancelled")
        _ = window.makeFirstResponder(nil)
        await settle()
        try check(field.currentEditor() == nil, "Cancelled request must not steal focus")
        state.text = ""
        host.rootView = address(state, wantsFocus: false, token: "cancelled", placeholderHidden: true)
        await settle()
        try check(field.placeholderAttributedString == nil && (field.placeholderString ?? "").isEmpty,
                  "Home overlay mode must suppress the second native prompt even when unfocused")
        host.rootView = address(state, wantsFocus: false, token: "cancelled")
        await settle()
        try check(field.placeholderAttributedString?.string == "Search or enter a website",
                  "Leaving overlay mode must restore the normal English prompt")

        let blocker = FocusBlocker()
        try check(window.makeFirstResponder(blocker), "Blocking responder should take native focus")
        host.rootView = address(state, wantsFocus: true, token: "blocked")
        await settle()
        try check(window.firstResponder === blocker && field.currentEditor() == nil, "Rejected focus request must leave responder in place")
        blocker.allowsResign = true
        _ = window.makeFirstResponder(nil)
        host.rootView = address(state, wantsFocus: true, token: "blocked")
        await settle()
        try check(field.currentEditor() != nil, "A failed focus request must remain retryable with the same token")
        try await verifyHomeCaretBehavior()
        try await verifyLanguageRefresh(initialLanguage: "ru", initialPrompt: "Найдите или введите адрес сайта",
                                        updatedLanguage: "en", updatedPrompt: "Search or enter a website")
        try await verifyLanguageRefresh(initialLanguage: "en", initialPrompt: "Search or enter a website",
                                        updatedLanguage: "ru", updatedPrompt: "Найдите или введите адрес сайта")
        print("PASS: native focus, placeholder/caret, empty home caret suppression, blur, Cmd+L selection, editing, focus guards, hosted RU/EN label refresh and current callbacks")
    }

    @MainActor private static func verifyHomeCaretBehavior() async throws {
        let state = FieldState()
        let host = NSHostingView(rootView: address(state, wantsFocus: true, token: "home", placeholderHidden: true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 70),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        await settle()
        guard let field = findField(in: host), let editor = field.currentEditor() as? NSTextView else {
            throw FieldFailure(description: "Home field must focus its native editor before typing")
        }
        try check(window.firstResponder === editor && state.focusEvents.last == true && state.edits == 0,
                  "Empty home field must keep native focus without publishing a user edit")
        try check(editor.insertionPointColor.alphaComponent == 0,
                  "Empty home field must hide its insertion caret while the custom prompt is visible")

        editor.insertText("aer", replacementRange: NSRange(location: NSNotFound, length: 0))
        await settle()
        try check(state.text == "aer" && field.stringValue == "aer" && state.edits > 0,
                  "Home field must accept immediate native typing")
        try check(editor.insertionPointColor == NSColor.labelColor,
                  "Typing into the home field must restore the normal insertion caret")
        let selection = NSRange(location: 1, length: 1)
        editor.setSelectedRange(selection)
        let focusEvents = state.focusEvents
        let edits = state.edits
        host.rootView = address(state, wantsFocus: true, token: "home", placeholderHidden: true)
        await settle()
        try check(findField(in: host) === field && field.currentEditor() === editor && window.firstResponder === editor &&
                  editor.selectedRange() == selection && state.focusEvents == focusEvents && state.edits == edits,
                  "Updating the home caret appearance must preserve the field, editor, focus and selection")

        editor.selectAll(nil)
        editor.insertText("", replacementRange: NSRange(location: NSNotFound, length: 0))
        await settle()
        try check(state.text.isEmpty && field.stringValue.isEmpty && editor.insertionPointColor.alphaComponent == 0,
                  "Deleting all home input must hide the insertion caret again")
        try check(field.currentEditor() === editor && window.firstResponder === editor &&
                  editor.selectedRange() == NSRange(location: 0, length: 0) && state.focusEvents == focusEvents,
                  "Clearing home input must keep the same focused editor and native deletion selection")

        host.rootView = address(state, wantsFocus: true, token: "home")
        await settle()
        try check(editor.insertionPointColor == NSColor.labelColor && field.currentEditor() === editor &&
                  editor.selectedRange() == NSRange(location: 0, length: 0),
                  "Leaving home mode must restore the empty address caret without resetting the editor")
    }

    @MainActor private static func verifyLanguageRefresh(initialLanguage: String, initialPrompt: String,
                                                         updatedLanguage: String, updatedPrompt: String) async throws {
        AerL10n.language = initialLanguage
        let state = FieldState()
        let host = NSHostingView(rootView: address(state, wantsFocus: false, token: "language"))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 70),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        await settle()
        guard let field = findField(in: host) else { throw FieldFailure(description: "Language fixture did not create its native field") }
        try check(field.accessibilityLabel() == initialPrompt, "Initial native label must use the selected language")
        try check(field.placeholderAttributedString?.string == initialPrompt, "Initial native hint must use the selected language")

        host.rootView = address(state, wantsFocus: true, token: "language")
        await settle()
        guard let editor = field.currentEditor() as? NSTextView else { throw FieldFailure(description: "Language fixture did not focus its native editor") }
        editor.insertText("draft.example/keep", replacementRange: NSRange(location: NSNotFound, length: 0))
        await settle()
        let selection = NSRange(location: 6, length: 7)
        editor.setSelectedRange(selection)
        try check(state.text == "draft.example/keep" && state.edits > 0, "Language fixture must preserve a real user draft")
        try dispatchCommands(to: field, editor: editor)
        try check(state.commandEvents == ["initial:submit", "initial:escape", "initial:move:1", "initial:move:-1"],
                  "Native commands must reach the initial callbacks")
        let edits = state.edits
        let focusEvents = state.focusEvents

        AerL10n.language = updatedLanguage
        host.rootView = address(state, wantsFocus: true, token: "language", callbackToken: "updated")
        await settle()
        try check(field.accessibilityLabel() == updatedPrompt,
                  "Hosted \(initialLanguage)→\(updatedLanguage) update must refresh the native accessibility label")
        try check(findField(in: host) === field && field.currentEditor() === editor && window.firstResponder === editor,
                  "Language changes must preserve the native field, editor and focus")
        try check(editor.selectedRange() == selection, "Language changes must preserve the editing selection")
        try check(state.text == "draft.example/keep" && field.stringValue == "draft.example/keep" && editor.string == "draft.example/keep",
                  "Language changes must preserve the user draft in the binding, field and editor")
        try check(state.edits == edits && state.focusEvents == focusEvents,
                  "Language changes must not publish extra edit or focus callbacks")
        try check(field.placeholderAttributedString == nil && (field.placeholderString ?? "").isEmpty,
                  "Language changes must keep the hint hidden while editing")
        try dispatchCommands(to: field, editor: editor)
        try check(Array(state.commandEvents.suffix(4)) == ["updated:submit", "updated:escape", "updated:move:1", "updated:move:-1"],
                  "Native commands must reach the latest callbacks after a language update")

        try check(window.makeFirstResponder(nil), "Language fixture must allow native blur")
        await settle()
        try check(findField(in: host) === field && field.placeholderAttributedString?.string == updatedPrompt,
                  "Blur must show the updated language hint on the same native field")
        AerL10n.language = initialLanguage
        host.rootView = address(state, wantsFocus: false, token: "language", callbackToken: "updated")
        await settle()
        try check(findField(in: host) === field && field.accessibilityLabel() == initialPrompt &&
                  field.placeholderAttributedString?.string == initialPrompt,
                  "Unfocused language updates must refresh the visible hint and accessibility label together")
    }

    @MainActor private static func dispatchCommands(to field: AerTextField, editor: NSTextView) throws {
        for selector in [#selector(NSResponder.insertNewline(_:)), #selector(NSResponder.cancelOperation(_:)),
                         #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:))] {
            try check(field.delegate?.control?(field, textView: editor, doCommandBy: selector) == true,
                      "Address field must consume its native command callbacks")
        }
    }

    @MainActor private static func address(_ state: FieldState, wantsFocus: Bool, token: String, placeholderHidden: Bool = false,
                                           callbackToken: String = "initial") -> AddressTextField {
        AddressTextField(text: Binding(get: { state.text }, set: { state.text = $0; state.edits += 1 }),
                         focusToken: token, wantsFocus: wantsFocus, textColor: .labelColor,
                         placeholderColor: .secondaryLabelColor, placeholderHidden: placeholderHidden,
                         submit: { state.commandEvents.append("\(callbackToken):submit") },
                         escape: { state.commandEvents.append("\(callbackToken):escape") },
                         moveSelection: { state.commandEvents.append("\(callbackToken):move:\($0)") },
                         focusChanged: { state.focusEvents.append($0) })
    }

    @MainActor private static func findField(in view: NSView) -> AerTextField? {
        if let field = view as? AerTextField { return field }
        return view.subviews.lazy.compactMap { findField(in: $0) }.first
    }

    @MainActor private static func settle() async {
        for _ in 0..<8 { await Task.yield(); try? await Task.sleep(for: .milliseconds(5)) }
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw FieldFailure(description: message) }
    }
}
