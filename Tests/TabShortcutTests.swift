import AppKit
import SwiftUI
import WebKit
import Darwin

@main struct TabShortcutTests {
    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AerAppDelegate(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent(), automaticallyShowWelcome: false)
        app.delegate = delegate
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    try await run(delegate)
                    print("PASS: native Ctrl-Tab/Shift-Ctrl-Tab and Command-number shortcuts route to the focused regular/private window, preserve same-tab drafts and respect settings")
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime((delegate, observer)) { app.run() }
    }

    @MainActor private static func run(_ delegate: AerAppDelegate) async throws {
        guard CommandLine.arguments.count == 2, let port = Int(CommandLine.arguments[1]) else {
            throw TestFailure(description: "Isolated loopback fixture port required")
        }
        try await wait("Regular window restore") { delegate.model?.needsStorageRecovery == false }
        guard let regular = delegate.model, let regularWindow = window(for: regular) else {
            throw TestFailure(description: "Regular browser window required")
        }
        delegate.newPrivateWindow()
        guard let privateWindow = NSApp.windows.first(where: { model(in: $0)?.isPrivate == true }), let model = model(in: privateWindow) else {
            throw TestFailure(description: "Private browser window required")
        }
        try await wait("Private window restore") { !model.needsStorageRecovery }
        let next = try menuAction("nextPage").unwrap("Navigate must expose Next Tab")
        let previous = try menuAction("previousPage").unwrap("Navigate must expose Previous Tab")
        try require(next.keyEquivalent == "\t" && next.keyEquivalentModifierMask == .control,
                    "Next Tab must use native Control-Tab")
        try require(previous.keyEquivalent == "\u{19}" && previous.keyEquivalentModifierMask == [.control, .shift],
                    "Previous Tab must use native Shift-Control-Tab")
        model.newPage(); model.newPage()
        let ids = model.pages.map(\.id)
        privateWindow.makeKeyAndOrderFront(nil)
        try await wait("Private search receives native key events") { NSApp.keyWindow === privateWindow && privateWindow.firstResponder is NSTextView }
        try await key(privateWindow, code: 48, text: "\t", flags: .control)
        try require(model.activeID == ids[0] && regular.pages.count == 1, "Control-Tab must wrap inside the focused private window")
        try await key(privateWindow, code: 48, text: "\u{19}", flags: [.control, .shift])
        try require(model.activeID == ids[2], "Shift-Control-Tab must reverse and wrap")
        try await key(privateWindow, code: 18, text: "1", flags: .command)
        try require(model.activeID == ids[0], "Command-1 must select the first tab while the native search field is focused")
        model.openSearch(); model.searchText = "keep current draft"; model.searchEdited = true
        try await key(privateWindow, code: 18, text: "1", flags: .command)
        try require(model.searchText == "keep current draft" && model.searchEdited,
                    "Selecting the already active tab must preserve its draft")
        try await key(privateWindow, code: 25, text: "9", flags: .command)
        try require(model.activeID == ids[2], "Command-9 must select the last tab")
        try await key(privateWindow, code: 19, text: "2", flags: .command)
        try require(model.activeID == ids[1], "Command-2 must select the second tab")
        model.panel = .settings
        try require(!delegate.validateMenuItem(next), "Tab cycling must be disabled while settings are presented")
        model.panel = nil
        let privateActive = model.activeID
        regular.newPage()
        let firstRegular = regular.pages[0].id
        regularWindow.makeKeyAndOrderFront(nil)
        try await wait("Regular window is key") { NSApp.keyWindow === regularWindow }
        try await key(regularWindow, code: 18, text: "1", flags: .command)
        try require(regular.activeID == firstRegular && model.activeID == privateActive,
                    "Native shortcuts must follow the focused window without changing another context")
        try await webFocusedCycling(regular, in: regularWindow, other: model, port: port)
        try await webFocusedCycling(model, in: privateWindow, other: regular, port: port)

        regular.onOpenSettings?()
        try await wait("Separate settings window becomes key") {
            NSApp.keyWindow !== regularWindow && NSApp.keyWindow !== privateWindow
                && NSApp.keyWindow?.title.contains("Settings") == true
        }
        guard let settingsWindow = NSApp.keyWindow else { throw TestFailure(description: "Settings window missing") }
        let beforeSettings = regular.activeID
        try await key(settingsWindow, code: 48, text: "\t", flags: .control)
        try await key(settingsWindow, code: 48, text: "\u{19}", flags: [.control, .shift])
        try require(regular.activeID == beforeSettings, "Control-Tab in separate settings must not cycle browser pages")
        settingsWindow.close()
    }

    /// A menu declaration/search-editor check misses WebKit consuming Tab before
    /// the browser menu sees it. Keep focus in real document controls here.
    @MainActor private static func webFocusedCycling(_ model: BrowserModel, in window: NSWindow,
                                                      other: BrowserModel, port: Int) async throws {
        let ids = (model.pinnedPages + model.pages.filter { !$0.pinned }).map(\.id)
        guard ids.count >= 2, let url = URL(string: "http://127.0.0.1:\(port)/same-document") else {
            throw TestFailure(description: "Two pages and a loopback URL required")
        }
        model.activatePage(ids[0])
        model.navigate(url)
        guard let view = model.webView(for: ids[0]) else { throw TestFailure(description: "Native document view missing") }
        try await wait("Real document finishes loading") { view.title == "Same document result" && !model.loading && view.window === window }
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        _ = try await view.evaluateJavaScript("""
            document.body.innerHTML = '<input id="first"><input id="second"><button id="third">Test</button>';
            document.getElementById('first').value = 'unsaved document text';
            document.getElementById('first').focus();
            """)
        try await wait("WebKit document owns first responder") {
            guard NSApp.keyWindow === window, let responder = window.firstResponder as? NSView else { return false }
            return responder === view || responder.isDescendant(of: view)
        }
        let otherID = other.activeID
        try await key(window, code: 48, text: "\t", flags: [])
        let focusedElement = try await view.evaluateJavaScript("document.activeElement.id") as? String
        try require(model.activeID == ids[0] && focusedElement == "second",
                    "Plain Tab must still traverse controls inside the website")
        try await key(window, code: 48, text: "\t", flags: .control)
        try require(model.activeID == ids[1] && other.activeID == otherID,
                    "Control-Tab from a focused website must switch the owning browser window, not traverse website controls")
        try await key(window, code: 48, text: "\u{19}", flags: [.control, .shift])
        try require(model.activeID == ids[0], "Control-Shift-Tab must return to the retained website")
        let savedInput = try await view.evaluateJavaScript("document.getElementById('first').value") as? String
        try require(model.webView(for: ids[0]) === view && savedInput == "unsaved document text",
                    "Cycling must preserve the same live document and its unsaved input")
        window.makeFirstResponder(view)
        _ = try await view.evaluateJavaScript("document.getElementById('first').focus()")
        try await key(window, code: 48, text: "\u{19}", flags: [.control, .shift])
        try require(model.activeID == ids.last, "Control-Shift-Tab must wrap backwards from a focused website")
        model.panel = .settings
        let beforePanel = model.activeID
        try await key(window, code: 48, text: "\t", flags: .control)
        try require(model.activeID == beforePanel, "A presented browser panel must block window-level tab cycling")
        model.panel = nil
        model.activatePage(ids[0])
        window.makeFirstResponder(view)
        _ = try await view.evaluateJavaScript("document.getElementById('first').focus()")
        try await key(window, code: 48, text: "\t", flags: [.control, .option])
        try require(model.activeID == ids[0], "Additional shortcut modifiers must not match Control-Tab")
        if !model.isPrivate {
            model.showWelcome()
            try await key(window, code: 48, text: "\t", flags: .control)
            try require(model.activeID == ids[0], "Welcome setup must block window-level tab cycling")
            model.dismissWelcome()
        }
        print("PASS: \(model.isPrivate ? "private" : "regular") focused WebKit controls retain ordinary Tab and route browser cycling")
    }

    @MainActor private static func menuAction(_ selector: String) -> NSMenuItem? {
        func find(_ menu: NSMenu) -> NSMenuItem? {
            for item in menu.items {
                if item.action == NSSelectorFromString(selector) { return item }
                if let submenu = item.submenu, let result = find(submenu) { return result }
            }
            return nil
        }
        return NSApp.mainMenu.flatMap(find)
    }
    @MainActor private static func model(in window: NSWindow) -> BrowserModel? {
        (window.contentView as? NSHostingView<BrowserRootView>)?.rootView.model
    }
    @MainActor private static func window(for model: BrowserModel) -> NSWindow? {
        NSApp.windows.first { self.model(in: $0) === model }
    }
    @MainActor private static func key(_ window: NSWindow, code: UInt16, text: String,
                                       flags: NSEvent.ModifierFlags) async throws {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, characters: text, charactersIgnoringModifiers: text,
                                           isARepeat: false, keyCode: code) else {
            throw TestFailure(description: "Native fixture key event required")
        }
        NSApp.sendEvent(event)
        try await Task.sleep(for: .milliseconds(25))
    }
    @MainActor private static func wait(_ description: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TestFailure(description: description)
    }
}

private extension Optional {
    func unwrap(_ description: String) throws -> Wrapped {
        guard let self else { throw TestFailure(description: description) }
        return self
    }
}
