import AppKit
import Foundation
import SwiftUI
import WebKit
import Darwin

/// These fixtures catch missing case-insensitive/wrapping options, delayed
/// query submission, retained private queries, and completions applied after a
/// target/document/lifetime change. Matching always runs in real WebKit.
@main struct PageFindTests {
    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    try await run()
                    print("PASS: native page find, wrapping, clearing, debounce and stale-work protection")
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private static func run() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        let window = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 800, height: 600),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "aer isolated page find checks"
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        view.frame = content.bounds
        view.autoresizingMask = [.width, .height]
        content.addSubview(view)
        window.contentView = content
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        let controller = PageFindController()
        let navigation = FindFixtureNavigation(controller: controller)
        view.navigationDelegate = navigation
        defer {
            controller.shutdown()
            view.navigationDelegate = nil
            view.stopLoading()
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        try await load(fixture, title: "Find fixture", view: view)

        controller.open(view)
        try require(controller.presented, "Find must open for the supplied live page")
        try require(controller.query.isEmpty && controller.hasMatch == nil, "A newly opened find bar must have no old query or result")
        let focusToken = controller.focusToken
        controller.open(view)
        try require(controller.focusToken != focusToken, "Repeated Find must refocus its field")
        controller.setQuery("aurora")
        try await wait("A case-insensitive find must select the first native match") { controller.hasMatch == true }
        try require(try await selectedText(view) == "Aurora", "Initial find must search without case sensitivity")
        controller.next()
        try await waitForSelection("aurora", controller: controller, view: view)
        controller.next()
        try await waitForSelection("AURORA", controller: controller, view: view)
        controller.next()
        try await waitForSelection("Aurora", controller: controller, view: view)
        controller.next(backwards: true)
        try await waitForSelection("AURORA", controller: controller, view: view)
        print("PASS: native matches move forwards and backwards and wrap at both ends")

        controller.setQuery("not-in-this-fixture")
        try await wait("An absent query must report no matches") { controller.hasMatch == false }
        controller.next()
        try await wait("Find Next must preserve the no-match result") { controller.hasMatch == false }
        controller.setQuery("a+b [c]?")
        try await waitForSelection("a+b [c]?", controller: controller, view: view)
        controller.setQuery("привет")
        try await waitForSelection("Привет", controller: controller, view: view)
        print("PASS: literal punctuation and Unicode use the native find engine")

        controller.setQuery("")
        try require(controller.query.isEmpty && controller.hasMatch == nil, "Clearing the field must immediately clear result feedback")
        try await settle()
        try require(try await selectedText(view) == "", "Clearing the field must clear the native find selection")
        controller.setQuery("aurora")
        try await wait("The caret-preservation fixture must first select a native find match") { controller.hasMatch == true }
        _ = try await view.evaluateJavaScript("const draft = document.getElementById('draft'); draft.focus(); draft.setSelectionRange(2, 5)")
        let beforeCloseDraftState = try await view.evaluateJavaScript("[document.activeElement?.id, document.getElementById('draft').value, document.getElementById('draft').selectionStart, document.getElementById('draft').selectionEnd, window.getSelection().toString()]")
        controller.close()
        try await settle()
        let draftState = try await view.evaluateJavaScript("[document.getElementById('draft').value, document.getElementById('draft').selectionStart, document.getElementById('draft').selectionEnd]") as? [Any]
        guard let draftState, draftState.count == 3 else { throw TestFailure(description: "The input caret fixture must return its complete state") }
        try require(draftState[0] as? String == "untouched" && draftState[1] as? Int == 2 && draftState[2] as? Int == 5,
                    "Clearing a find selection must preserve a website input's text and selected caret range; before=\(beforeCloseDraftState), after=\(draftState)")
        controller.open(view)
        controller.setQuery("not-in-this-fixture")
        try await Task.sleep(for: .milliseconds(35))
        controller.setQuery("aurora")
        try await Task.sleep(for: .milliseconds(35))
        try require(controller.hasMatch == nil, "Rapid typing must not publish the previous debounced query's result")
        try await wait("The final typed query must finish after debounce") { controller.hasMatch == true }
        controller.setQuery("a+b [c]?")
        controller.next()
        try await waitForSelection("a+b [c]?", controller: controller, view: view)
        print("PASS: clearing removes native selection and Enter submits the latest typed query")

        let otherConfiguration = WKWebViewConfiguration()
        otherConfiguration.websiteDataStore = .nonPersistent()
        let other = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: otherConfiguration)
        try await load("<title>Other fixture</title><p>Elsewhere</p>", title: "Other fixture", view: other)
        controller.setQuery("Aurora")
        controller.next()
        controller.open(other)
        try require(controller.presented && controller.query.isEmpty && controller.hasMatch == nil,
                    "Switching the find target must erase the previous page's query")
        try await settle()
        try require(controller.query.isEmpty && controller.hasMatch == nil,
                    "An old target's completion must never update the new find target")
        controller.setQuery("Elsewhere")
        try await wait("The replacement target must remain searchable") { controller.hasMatch == true }
        controller.invalidate(view)
        try require(controller.presented && controller.query == "Elsewhere", "An unrelated page navigation must not dismiss the active find bar")
        controller.invalidate(other)
        try require(!controller.presented && controller.query.isEmpty && controller.hasMatch == nil,
                    "Invalidating the target must dismiss Find and erase the page query")
        print("PASS: target replacement isolates queries and rejects stale results")

        controller.open(view)
        controller.setQuery("Aurora")
        controller.next()
        try await load("<title>Replaced fixture</title><p>New document</p>", title: "Replaced fixture", view: view)
        try await settle()
        try require(!controller.presented && controller.query.isEmpty && controller.hasMatch == nil,
                    "A real navigation must erase the query and reject an earlier document's completion")
        controller.open(view)
        controller.setQuery("New document")
        try await wait("A navigated page must support a fresh search") { controller.hasMatch == true }
        let field = NSTextField(string: "temporary find field")
        view.addSubview(field)
        window.makeFirstResponder(field)
        controller.close()
        try require(!controller.presented && controller.query.isEmpty && controller.hasMatch == nil,
                    "Closing Find must erase its query and result")
        try require(isPageResponder(window.firstResponder, view: view), "Closing Find must return keyboard focus to its own page")
        field.removeFromSuperview()
        try await settle()
        try require(try await selectedText(view) == "", "Closing Find must clear the native find selection")

        try await checkNativeField(controller, view: view, window: window, content: content)

        controller.open(view)
        controller.setQuery("Aurora")
        controller.next()
        controller.shutdown()
        controller.open(view)
        controller.setQuery("private query")
        controller.next()
        try await settle()
        try require(!controller.presented && controller.query.isEmpty && controller.hasMatch == nil,
                    "Window shutdown must cancel pending work and prevent Find from retaining further queries")
        try require(try await selectedText(view) == "", "Shutdown must clear even a native find selection whose completion was still pending")
        print("PASS: navigation, close and shutdown clear transient state and page focus returns")
    }

    @MainActor private static func checkNativeField(_ controller: PageFindController, view: WKWebView,
                                                    window: NSWindow, content: NSView) async throws {
        try await load(fixture, title: "Find fixture", view: view)
        let host = NSHostingView(rootView: PageFindView(controller: controller, palette: AerPalette(.light)))
        host.frame = CGRect(x: 398, y: 546, width: 390, height: 44)
        content.addSubview(host)
        defer { host.removeFromSuperview() }
        window.makeFirstResponder(view)
        controller.open(view)
        try await wait("Opening Find must focus its real native field editor") {
            guard let field = findField(host), let editor = field.currentEditor() else { return false }
            return window.firstResponder === editor
        }
        guard let field = findField(host) else { throw TestFailure(description: "Find must host an accessible native text field") }
        for character in "aurora" {
            try await key(window, code: 0, text: String(character))
        }
        try await wait("Native field must find the completed query") { controller.hasMatch == true }
        let initialMatch = try await selectedText(view)
        let matchOrder = ["Aurora", "aurora", "AURORA"]
        guard let initialIndex = matchOrder.firstIndex(of: initialMatch) else {
            throw TestFailure(description: "Native field must select an aurora match, got \(initialMatch)")
        }
        try require(controller.query == "aurora" && field.stringValue == "aurora", "Native field typing must reach the search controller without losing characters")
        try await key(window, code: 36, text: "\r")
        try await waitForSelection(matchOrder[(initialIndex + 1) % 3], controller: controller, view: view)
        try await key(window, code: 36, text: "\r", flags: .shift)
        try await waitForSelection(initialMatch, controller: controller, view: view)
        try require(controller.query == "aurora" && field.stringValue == "aurora", "Return and Shift-Return must move matches without inserting line breaks")
        controller.open(view)
        do {
            try await wait("Repeated Find must select its existing query") {
                field.currentEditor()?.selectedRange == NSRange(location: 0, length: 6)
            }
        } catch {
            throw TestFailure(description: "Repeated Find selection: editor=\(String(describing: field.currentEditor()?.selectedRange)), value=\(field.stringValue), query=\(controller.query), sameField=\(findField(host) === field), responder=\(String(describing: window.firstResponder))")
        }
        for character in "missing" {
            try await key(window, code: 0, text: String(character))
        }
        try await wait("Replacing the selected query must publish No matches") { controller.hasMatch == false }
        try require(controller.query == "missing" && field.stringValue == "missing", "Repeated Find selection must allow replacing the whole query")
        try await key(window, code: 53, text: "\u{1b}")
        try await wait("Escape in the native find field must dismiss Find") { !controller.presented }
        try require(controller.query.isEmpty && isPageResponder(window.firstResponder, view: view),
                    "Escape must erase the query and restore page keyboard focus")
        print("PASS: native field typing, Return, Shift-Return, repeated Find selection and Escape")
    }

    @MainActor private static func findField(_ root: NSView) -> NSTextField? {
        if let field = root as? NSTextField, field.accessibilityIdentifier() == "aer-page-find-field" { return field }
        for child in root.subviews {
            if let field = findField(child) { return field }
        }
        return nil
    }

    @MainActor private static func key(_ window: NSWindow, code: UInt16, text: String,
                                      flags: NSEvent.ModifierFlags = []) async throws {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                           timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil,
                                           characters: text, charactersIgnoringModifiers: text,
                                           isARepeat: false, keyCode: code) else {
            throw TestFailure(description: "The find fixture must create a native key event")
        }
        // Run through NSApplication's real event loop so currentEvent carries
        // Shift when the field editor invokes its command delegate.
        NSApp.postEvent(event, atStart: false)
        try await Task.sleep(for: .milliseconds(20))
    }

    private static let fixture = """
        <!doctype html><html><head><meta charset="utf-8"><title>Find fixture</title>
        <style>body{font:24px sans-serif;margin:24px}section{height:1200px}</style></head>
        <body><input id="draft" value="untouched"><section>Aurora</section><section>aurora</section><section>AURORA</section>
        <p>a+b [c]?</p><p>Привет</p></body></html>
        """

    @MainActor private static func load(_ html: String, title: String, view: WKWebView) async throws {
        view.loadHTMLString(html, baseURL: URL(string: "https://find-fixture.invalid/"))
        try await wait("The isolated page fixture must finish loading: \(title)") { view.title == title && !view.isLoading }
    }

    @MainActor private static func selectedText(_ view: WKWebView) async throws -> String {
        try await view.evaluateJavaScript("window.getSelection().toString()") as? String ?? ""
    }

    @MainActor private static func waitForSelection(_ expected: String, controller: PageFindController, view: WKWebView) async throws {
        for _ in 0..<150 {
            if controller.hasMatch == true, try await selectedText(view) == expected { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TestFailure(description: "Native find must select '\(expected)'; result=\(String(describing: controller.hasMatch)), selection='\(try await selectedText(view))'")
    }

    @MainActor private static func wait(_ message: String, condition: () -> Bool) async throws {
        for _ in 0..<150 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TestFailure(description: message)
    }

    private static func settle() async throws { try await Task.sleep(for: .milliseconds(250)) }

    @MainActor private static func isPageResponder(_ responder: NSResponder?, view: WKWebView) -> Bool {
        guard let responderView = responder as? NSView else { return false }
        return responderView === view || responderView.isDescendant(of: view)
    }
}

@MainActor private final class FindFixtureNavigation: NSObject, WKNavigationDelegate {
    weak var controller: PageFindController?
    init(controller: PageFindController) { self.controller = controller }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        controller?.invalidate(webView)
    }
}
