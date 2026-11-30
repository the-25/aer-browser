import AppKit
import SwiftUI
import WebKit
import PDFKit

/// Missing command routing, cross-pane lookup or stale find/print ownership
/// must fail in actual browser windows rather than a fake view/controller.
@main enum PageToolsIntegrationTests {
    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        let delegate = AerAppDelegate(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent(), automaticallyShowWelcome: false)
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    guard CommandLine.arguments.count >= 2, let port = Int(CommandLine.arguments[1]),
                          let base = URL(string: "http://127.0.0.1:\(port)") else { throw TestFailure(description: "Expected loopback fixture port") }
                    if CommandLine.arguments.contains("--manual") { try await manual(delegate, base: base) }
                    else {
                        try await run(delegate, base: base)
                        print("PASS: page find/print keyboard routing, split target, private isolation, modal guards and teardown")
                    }
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime((delegate, observer)) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor static func manual(_ delegate: AerAppDelegate, base: URL) async throws {
        try await wait("Disposable browser restore") { delegate.model?.needsStorageRecovery == false }
        guard let model = delegate.model else { throw TestFailure(description: "Expected disposable model") }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("aer-page-tools-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: output) }
        model.navigate(base.appendingPathComponent("first"))
        guard let view = model.webView(for: model.activeID) else { throw TestFailure(description: "Expected local manual page") }
        try await ready(view)
        print("READY: use Cmd-F, type alpha, then close Find with Escape")
        try await manualWait("Native Find matching") { model.pageFind.hasMatch == true }
        print("PASS: native Find field produced a match")
        try await manualWait("Native Find dismissal") { !model.pageFind.presented && model.pageFind.query.isEmpty }
        print("READY: use Cmd-P, choose Save as PDF and save to \(output.path)")
        try await manualWait("System Save as PDF result") { FileManager.default.fileExists(atPath: output.path) && !model.pagePrint.busy }
        guard let document = PDFDocument(url: output), let text = document.string else { throw TestFailure(description: "System PDF must be readable") }
        try require(text.contains("Page tools fixture") && text.contains("Print stylesheet sentinel"), "System PDF must contain the whole local document and print-only content")
        print("PASS: system PDF save produced readable page content with print CSS")
        model.shutdown()
    }

    @MainActor static func manualWait(_ message: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(240)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw TestFailure(description: message)
    }

    @MainActor static func run(_ delegate: AerAppDelegate, base: URL) async throws {
        try await wait("Browser model restore") { delegate.model?.needsStorageRecovery == false }
        guard let model = delegate.model, let window = browserWindow(model) else { throw TestFailure(description: "Expected regular browser window") }
        let find = try menu("findInPage")
        let printItem = try menu("printPage")
        let next = try menu("findNext")
        let previous = try menu("findPrevious")
        try require(!delegate.validateMenuItem(find) && !delegate.validateMenuItem(printItem), "New tabs must disable page-only commands")
        model.navigate(base.appendingPathComponent("first"))
        guard let first = model.webView(for: model.activeID) else { throw TestFailure(description: "Expected first live page") }
        let firstID = model.activeID
        try await ready(first)
        try await focus(window)
        _ = try await first.evaluateJavaScript("document.getElementById('draft').focus()")
        try await key(window, code: 3, text: "f", flags: .command)
        try await wait("Command-F from website input opens the find panel") { model.pageFind.presented }
        model.pageFind.setQuery("alpha")
        try await wait("Find must search the current document") { model.pageFind.hasMatch == true }
        try require((try await first.evaluateJavaScript("document.getElementById('draft').value")) as? String == "untouched", "Find must preserve website draft input")
        try require(delegate.validateMenuItem(next) && delegate.validateMenuItem(previous), "Matching query enables both navigation commands")
        try await key(window, code: 5, text: "g", flags: .command)
        try await key(window, code: 5, text: "g", flags: [.command, .shift])
        try await key(window, code: 53, text: "\u{1b}", flags: [])
        try await wait("Escape closes find") { !model.pageFind.presented }
        try require(model.pageFind.query.isEmpty, "Dismissed query must not survive in browser state")
        _ = NSApp.sendAction(find.action!, to: delegate, from: find)
        try await wait("Menu Find reopens its panel") { model.pageFind.presented }
        model.openSearch()
        try require(!model.pageFind.presented, "Address Search must dismiss page find")
        model.dismissSearch()
        model.newPage()
        model.navigate(base.appendingPathComponent("second"))
        let secondID = model.activeID
        guard let second = model.webView(for: secondID) else { throw TestFailure(description: "Expected second live page") }
        try await ready(second)
        try require(model.placePage(firstID, on: .left, fraction: 0.5, relativeTo: secondID), "Expected two real split panes")
        model.focusSplitPage(firstID)
        try await focus(window)
        _ = NSApp.sendAction(find.action!, to: delegate, from: find)
        model.pageFind.setQuery("SecondTarget")
        try await wait("First split pane must not search its neighbour") { model.pageFind.hasMatch == false }
        model.focusSplitPage(secondID)
        try require(!model.pageFind.presented && model.pageFind.query.isEmpty, "Changing active pane clears the previous page's query")
        _ = NSApp.sendAction(find.action!, to: delegate, from: find)
        model.pageFind.setQuery("SecondTarget")
        try await wait("Find follows the selected split pane") { model.pageFind.hasMatch == true }
        second.reload()
        try await wait("Document navigation invalidates find") { !model.pageFind.presented }
        try await ready(second)
        try await focus(window)
        try await key(window, code: 35, text: "p", flags: .command)
        try await wait("Command-P opens a document-modal print sheet") { window.attachedSheet != nil && model.pagePrint.busy }
        try require(!delegate.validateMenuItem(find) && !delegate.validateMenuItem(printItem), "Modal print sheet disables duplicate print and find")
        model.closePage(secondID)
        try await wait("Closing print source cancels its operation and sheet") { !model.pagePrint.busy && window.attachedSheet == nil }
        try await focus(window)
        _ = NSApp.sendAction(NSSelectorFromString("settings"), to: delegate, from: nil)
        try await wait("Settings window opens") { NSApp.keyWindow?.title == "Settings" }
        try require(!delegate.validateMenuItem(find) && !delegate.validateMenuItem(printItem), "Settings cannot route commands to a hidden browser")
        NSApp.keyWindow?.performClose(nil)

        delegate.newPrivateWindow()
        guard let privateWindow = NSApp.windows.first(where: { ($0.contentView as? NSHostingView<BrowserRootView>)?.rootView.model.isPrivate == true }),
              let privateModel = (privateWindow.contentView as? NSHostingView<BrowserRootView>)?.rootView.model else { throw TestFailure(description: "Expected private window") }
        try await wait("Private restore") { !privateModel.needsStorageRecovery }
        privateModel.navigate(base.appendingPathComponent("first"))
        guard let privateView = privateModel.webView(for: privateModel.activeID) else { throw TestFailure(description: "Expected private live page") }
        try await ready(privateView)
        try await focus(privateWindow)
        try await key(privateWindow, code: 3, text: "f", flags: .command)
        privateModel.pageFind.setQuery("Привет")
        try await wait("Private document search works independently") { privateModel.pageFind.hasMatch == true }
        try require(!model.pageFind.presented && model.pageFind.query.isEmpty, "Private find query never enters the ordinary controller")
        privateModel.shutdown()
        try require(!privateModel.pageFind.presented && privateModel.pageFind.query.isEmpty, "Private shutdown clears find data")
        privateWindow.close()
        model.shutdown()
    }

    @MainActor static func menu(_ selector: String) throws -> NSMenuItem {
        func visit(_ menu: NSMenu?) -> NSMenuItem? {
            for item in menu?.items ?? [] {
                if item.action == NSSelectorFromString(selector) { return item }
                if let result = visit(item.submenu) { return result }
            }
            return nil
        }
        guard let result = visit(NSApp.mainMenu) else { throw TestFailure(description: "Browser must register the \(selector) menu command") }
        return result
    }
    @MainActor static func browserWindow(_ model: BrowserModel) -> NSWindow? {
        NSApp.windows.first { ($0.contentView as? NSHostingView<BrowserRootView>)?.rootView.model === model }
    }
    @MainActor static func focus(_ window: NSWindow) async throws {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        try await wait("Fixture window must receive keyboard focus") { window.isKeyWindow }
    }
    @MainActor static func ready(_ view: WKWebView) async throws {
        try await wait("Local page must finish loading") { !view.isLoading && view.title?.contains("tools") == true }
    }
    @MainActor static func key(_ window: NSWindow, code: UInt16, text: String, flags: NSEvent.ModifierFlags) async throws {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) else {
            throw TestFailure(description: "Expected native key event")
        }
        NSApp.sendEvent(event)
        try await Task.sleep(for: .milliseconds(30))
    }
    @MainActor static func wait(_ message: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TestFailure(description: message)
    }
}
