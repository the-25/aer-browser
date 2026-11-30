import AppKit
import Foundation
import WebKit
import Darwin

/// Uses the real WKUIDelegate panels and a disposable profile.
/// Run each group separately when diagnosing a failure so one modal cannot
/// conceal a regression in a later group.
@main struct WebsiteDialogsTests {
    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    let group = CommandLine.arguments.dropFirst().first ?? "--all"
                    try require(["--all", "--uploads", "--dialogs", "--lifecycle", "--directory-options"].contains(group),
                                "Expected --uploads, --dialogs, --lifecycle, or --directory-options")
                    if group == "--directory-options" { try await directoryOptions() }
                    if group == "--all" || group == "--uploads" { try await uploads() }
                    if group == "--all" || group == "--dialogs" { try await dialogs() }
                    if group == "--all" || group == "--lifecycle" { try await lifecycle() }
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private static func directoryOptions() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let panel = try await openPanel("directory", fixture)
        try require(panel.canChooseDirectories && !panel.canChooseFiles,
                    "A webkitdirectory attachment must choose folders, not accept an ordinary file")
        panel.cancel(nil)
        try await wait("Cancelling a directory chooser must dismiss its sheet") { fixture.window.attachedSheet == nil }
        print("PASS: directory attachments offer folders and reject ordinary files")
    }

    @MainActor private static func uploads() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        for (id, multiple, directories) in [("file", false, false), ("multiple", true, false), ("directory", false, true)] {
            let panel = try await openPanel(id, fixture)
            try require(panel.allowsMultipleSelection == multiple && panel.canChooseDirectories == directories &&
                        panel.canChooseFiles == !directories,
                        "\(id): the chooser must honor the website's file, directory, and multiple-selection mode")
            panel.cancel(nil)
            try await wait("\(id): cancelling a chooser must dismiss its sheet") { fixture.window.attachedSheet == nil }
            try await javaScript("document.getElementById('\(id)').files.length === 0 && !('\(id)' in results)", in: fixture.view)
            // A second real request proves the previous WebKit completion ran.
            let retry = try await openPanel(id, fixture)
            retry.cancel(nil)
            try await wait("\(id): the chooser must reopen after cancellation") { fixture.window.attachedSheet == nil }
        }
        print("PASS: single, multiple, and directory attachment modes cancel and reopen without changing the document's file inputs")
    }

    @MainActor private static func dialogs() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        try await click("alert", in: fixture.view)
        let alert = try await alertSheet(fixture.window)
        try await pressButton("OK", in: alert, parent: fixture.window)
        try await javaScript("results.alert === 'finished'", in: fixture.view)

        for (button, expected) in [("OK", "true"), ("Cancel", "false")] {
            _ = try await fixture.view.evaluateJavaScript("delete results.confirm")
            try await click("confirm", in: fixture.view)
            let sheet = try await alertSheet(fixture.window)
            try await pressButton(button, in: sheet, parent: fixture.window)
            try await javaScript("results.confirm === \(expected)", in: fixture.view)
        }

        try await click("prompt", in: fixture.view)
        let prompt = try await alertSheet(fixture.window)
        guard let input = descendants(prompt.contentView).compactMap({ $0 as? NSTextField }).first(where: { $0.isEditable }) else {
            throw TestFailure(description: "A JavaScript prompt must have an editable field")
        }
        try require(input.stringValue == "default text", "A prompt must preserve the site's default value")
        input.stringValue = "typed response"
        try await pressButton("OK", in: prompt, parent: fixture.window)
        try await javaScript("results.prompt === 'typed response'", in: fixture.view)
        _ = try await fixture.view.evaluateJavaScript("delete results.prompt")
        try await click("prompt", in: fixture.view)
        let cancelled = try await alertSheet(fixture.window)
        try await pressButton("Cancel", in: cancelled, parent: fixture.window)
        try await javaScript("results.prompt === null", in: fixture.view)
        let suppressed = try await Fixture()
        defer { suppressed.close() }
        try await click("alert", in: suppressed.view)
        let last = try await alertSheet(suppressed.window)
        try await pressButton("Stop Website Dialogs", in: last, parent: suppressed.window)
        try await click("confirm", in: suppressed.view)
        try await javaScript("results.confirm === false", in: suppressed.view)
        try require(suppressed.window.attachedSheet == nil, "A suppressed website dialog must not block the window")
        print("PASS: JavaScript alert, both confirm responses, and prompt input/cancel complete in the document")
    }

    @MainActor private static func lifecycle() async throws {
        for isPrivate in [false, true] { try await lifecycle(isPrivate: isPrivate) }
    }

    @MainActor private static func lifecycle(isPrivate: Bool) async throws {
        guard CommandLine.arguments.count == 3, let replacementURL = URL(string: CommandLine.arguments[2]),
              replacementURL.scheme == "http", replacementURL.host == "127.0.0.1" else {
            throw TestFailure(description: "Lifecycle checks require the runner's loopback replacement URL")
        }
        let fixture = try await Fixture(isPrivate: isPrivate)
        defer { fixture.close() }
        // No parent-window teardown: the next tab must remain usable in the
        // same browser window when the originating tab is closed.
        _ = try await openPanel("file", fixture)
        let closingID = fixture.model.activeID
        fixture.model.newPage()
        fixture.model.closePage(closingID)
        fixture.window.contentView = nil
        try await wait("Closing an uploading tab must cancel its outstanding file sheet") {
            fixture.window.attachedSheet == nil
        }

        try await fixture.loadDocument()
        try await click("confirm", in: fixture.view)
        _ = try await alertSheet(fixture.window)
        // Navigate through aer's public browser action. Calling WKWebView.load
        // directly bypasses WebPage.load, where aer dismisses its own dialogs.
        fixture.model.navigate(replacementURL)
        try await wait("Navigating away must dismiss the old document's JavaScript dialog") {
            fixture.window.attachedSheet == nil
        }
        try await wait("The replacement navigation must settle after the old dialog is dismissed") {
            fixture.view.title == "Aer replacement fixture" && !fixture.view.isLoading
        }
        try await fixture.loadDocument()
        try await click("alert", in: fixture.view)
        let alert = try await alertSheet(fixture.window)
        try await pressButton("OK", in: alert, parent: fixture.window)
        try await javaScript("results.alert === 'finished'", in: fixture.view)
        print("PASS: \(isPrivate ? "private" : "regular") tab close and replacement navigation dismiss old sheets and leave the window usable")
    }

    @MainActor private final class Fixture {
        let model: BrowserModel
        let window = NSWindow(contentRect: NSRect(x: 120, y: 120, width: 760, height: 520),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        private(set) var view: WKWebView!

        init(isPrivate: Bool = false) async throws {
            model = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent(), isPrivate: isPrivate)
            window.title = "aer isolated website dialog checks"
            window.isReleasedWhenClosed = false
            await model.restore()
            do { try await loadDocument() }
            catch { close(); throw error }
        }

        func loadDocument() async throws {
            let existing = model.webView(for: model.activeID)
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            guard let webView = existing ?? model.openFromWebsite(configuration: configuration,
                request: URLRequest(url: URL(string: "about:blank")!)) else {
                throw TestFailure(description: "An isolated dialog document requires a WebView")
            }
            view = webView
            window.contentView = view
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            view.loadHTMLString(WebsiteDialogsTests.html, baseURL: nil)
            try await WebsiteDialogsTests.wait("The isolated website dialog document must finish loading") {
                webView.title == "aer website dialog fixture" && !webView.isLoading
            }
        }

        func close() {
            if let sheet = window.attachedSheet {
                if let panel = sheet as? NSOpenPanel { panel.cancel(nil) }
                else { window.endSheet(sheet, returnCode: .cancel) }
            }
            model.shutdown()
            window.orderOut(nil)
            window.contentView = nil
        }
    }

    private static let html = """
        <!doctype html><title>aer website dialog fixture</title>
        <style>body{font:18px system-ui}input,button{display:block;margin:16px;width:320px;height:30px}</style>
        <input id="file" type="file" onchange="record(this)">
        <input id="multiple" type="file" multiple onchange="record(this)">
        <input id="directory" type="file" webkitdirectory onchange="record(this)">
        <button id="alert" onclick="alert('Fixture alert'); results.alert='finished'">Alert</button>
        <button id="confirm" onclick="results.confirm=confirm('Fixture confirm')">Confirm</button>
        <button id="prompt" onclick="results.prompt=prompt('Fixture prompt','default text')">Prompt</button>
        <script>
        window.results={};
        function record(input) { results[input.id]=input.files.length; }
        </script>
        """

    @MainActor private static func openPanel(_ id: String, _ fixture: Fixture) async throws -> NSOpenPanel {
        try await click(id, in: fixture.view)
        try await wait("\(id): an actual attachment click must open the native file chooser") {
            fixture.window.attachedSheet is NSOpenPanel
        }
        guard let panel = fixture.window.attachedSheet as? NSOpenPanel else {
            throw TestFailure(description: "Expected the real NSOpenPanel")
        }
        return panel
    }

    @MainActor private static func alertSheet(_ window: NSWindow) async throws -> NSWindow {
        try await wait("A JavaScript dialog must present a native sheet") { window.attachedSheet != nil }
        guard let sheet = window.attachedSheet, !(sheet is NSOpenPanel) else {
            throw TestFailure(description: "Expected a JavaScript alert sheet")
        }
        return sheet
    }

    @MainActor private static func pressButton(_ title: String, in sheet: NSWindow, parent: NSWindow) async throws {
        guard let button = descendants(sheet.contentView).compactMap({ $0 as? NSButton }).first(where: { $0.title == title }) else {
            throw TestFailure(description: "The native dialog requires a \(title) button")
        }
        button.performClick(nil)
        try await wait("Responding to a JavaScript dialog must dismiss it") { parent.attachedSheet == nil }
    }

    @MainActor private static func descendants(_ root: NSView?) -> [NSView] {
        guard let root else { return [] }
        return [root] + root.subviews.flatMap { descendants($0) }
    }

    @MainActor private static func javaScript(_ expression: String, in view: WKWebView) async throws {
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if (try await view.evaluateJavaScript(expression)) as? Bool == true { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        let observed = try? await view.evaluateJavaScript("JSON.stringify(window.results)")
        throw TestFailure(description: "Website state did not satisfy \(expression); results=\(String(describing: observed))")
    }

    @MainActor private static func click(_ id: String, in view: WKWebView) async throws {
        guard let window = view.window,
              let point = try await view.evaluateJavaScript("(() => { const r=document.getElementById('\(id)').getBoundingClientRect(); return {x:r.x+r.width/2,y:r.y+r.height/2}; })()") as? [String: Double],
              let x = point["x"], let y = point["y"] else {
            throw TestFailure(description: "The fixture control must be visible in its native WebView")
        }
        let location = view.convert(NSPoint(x: x, y: view.isFlipped ? y : view.bounds.height - y), to: nil)
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [],
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                         context: nil, eventNumber: 2, clickCount: 1, pressure: 0) else {
            throw TestFailure(description: "Could not create a native fixture click")
        }
        NSApp.sendEvent(down)
        NSApp.sendEvent(up)
    }

    @MainActor private static func wait(_ description: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TestFailure(description: description)
    }
}
