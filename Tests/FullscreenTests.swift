import AppKit
import Foundation
import WebKit
import Darwin

/// Removing aer's fullscreen opt-in must make the DOM report unsupported;
/// opting in only for newly created configurations must fail the supplied-config case.
@main struct FullscreenTests {
    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    guard CommandLine.arguments.count == 2,
                          let url = URL(string: "http://127.0.0.1:\(CommandLine.arguments[1])/fixture") else {
                        throw TestFailure(description: "Loopback fullscreen fixture port required")
                    }
                    try await exerciseModel(isPrivate: false, url: url)
                    try await exerciseModel(isPrivate: true, url: url)
                    print("PASS: regular/private and website-created tabs expose DOM fullscreen and enter/exit the native fullscreen window without recreating the document")
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private static func exerciseModel(isPrivate: Bool, url: URL) async throws {
        var clock: TimeInterval = 0
        let model = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent(),
                                 tabSleepClock: { clock }, isPrivate: isPrivate)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 760, height: 540),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "aer isolated fullscreen checks"
        window.isReleasedWhenClosed = false
        defer {
            window.orderOut(nil)
            window.contentView = nil
            model.shutdown()
        }
        await model.restore()
        model.navigate(url)
        guard let initialView = model.webView(for: model.activeID) else {
            throw TestFailure(description: "Navigating creates a native view")
        }
        window.contentView = initialView
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        try await ready(initialView)
        let initialEnabled = try await initialView.evaluateJavaScript("document.fullscreenEnabled") as? Bool
        try require(initialEnabled == true,
                    "A regular or private document must expose DOM fullscreen to video websites")

        // Create the actual related view before either view is moved through a
        // fullscreen window. A separate ordinary tab below tests idle sleep.
        let originalID = model.activeID
        try await click("popup", in: initialView)
        do {
            try await wait("An actual target=_blank click must create a website-related tab") {
                model.pages.count == 2 && model.activeID != originalID
            }
        } catch {
            let clicked = try? await initialView.evaluateJavaScript("window.popupClickCount || 0")
            throw TestFailure(description: "Website-created tab missing after native link click: pages=\(model.pages.count), clickCount=\(String(describing: clicked)), frame=\(initialView.frame), key=\(window.isKeyWindow)")
        }
        guard let relatedView = model.webView(for: model.activeID) else {
            throw TestFailure(description: "Website-created native view required")
        }
        window.contentView = relatedView
        window.makeKeyAndOrderFront(nil)
        try await ready(relatedView)
        try require(!relatedView.configuration.websiteDataStore.isPersistent,
                    "The fullscreen fixture must remain in isolated nonpersistent storage")
        try await exerciseFullscreen(relatedView, originalWindow: window,
                                     label: isPrivate ? "private website-created tab" : "regular website-created tab")

        // The opener and its related tab are deliberately protected from sleep.
        // Use a fresh ordinary page so that only fullscreen protects this view.
        model.newPage()
        model.navigate(url)
        guard let ordinaryView = model.webView(for: model.activeID) else {
            throw TestFailure(description: "A fresh ordinary tab must create a native view")
        }
        window.contentView = ordinaryView
        window.makeKeyAndOrderFront(nil)
        try await ready(ordinaryView)
        try await exerciseFullscreen(ordinaryView, originalWindow: window,
                                     label: isPrivate ? "private tab" : "regular tab") {
            let fullscreenID = model.activeID
            model.newPage()
            let temporaryID = model.activeID
            clock += 901
            await model.sleepInactivePages()
            try require(!model.isPageSleeping(fullscreenID) && model.webView(for: fullscreenID) === ordinaryView,
                        "An inactive fullscreen document must stay alive even after the sleep deadline")
            model.activatePage(fullscreenID)
            model.closePage(temporaryID)
        }
        let ordinaryID = model.activeID
        model.newPage()
        clock += 901
        await model.sleepInactivePages()
        try require(model.isPageSleeping(ordinaryID),
                    "The same idle document must become sleep-eligible after it leaves fullscreen")

        // A WebKit-supplied configuration must be normalized too, including a
        // configuration that did not inherit fullscreen-enabled preferences.
        let supplied = WKWebViewConfiguration()
        supplied.websiteDataStore = .nonPersistent()
        supplied.preferences.isElementFullscreenEnabled = false
        guard let suppliedView = model.openFromWebsite(configuration: supplied, request: URLRequest(url: url)) else {
            throw TestFailure(description: "A supplied website configuration must create a tab")
        }
        window.contentView = suppliedView
        suppliedView.load(URLRequest(url: url))
        try await ready(suppliedView)
        let suppliedEnabled = try await suppliedView.evaluateJavaScript("document.fullscreenEnabled") as? Bool
        try require(suppliedEnabled == true,
                    "A website-supplied configuration must receive the same fullscreen support as a normal tab")
    }

    @MainActor private static func exerciseFullscreen(_ view: WKWebView, originalWindow: NSWindow,
                                                      label: String,
                                                      whileFullscreen: (() async throws -> Void)? = nil) async throws {
        let supported = try await view.evaluateJavaScript("document.fullscreenEnabled") as? Bool
        try require(supported == true, "\(label): DOM fullscreen must be enabled; video sites otherwise report that this browser does not support fullscreen")
        let token = try await view.evaluateJavaScript("window.fixtureToken") as? String
        let playback = await withCheckedContinuation { continuation in
            view.requestMediaPlaybackState { continuation.resume(returning: $0) }
        }
        try require(playback == .none,
                    "The fullscreen-sleep fixture must not be protected independently by media playback")
        try await click("enter", in: view)
        try await wait("\(label): a user click must enter actual native element fullscreen") {
            view.fullscreenState == .inFullscreen
        }
        let element = try await view.evaluateJavaScript("document.fullscreenElement && document.fullscreenElement.id") as? String
        try require(element == "player" && view.window !== originalWindow,
                    "\(label): WebKit must move the requested player into its own fullscreen window")
        try await whileFullscreen?()
        _ = try await view.evaluateJavaScript("void document.exitFullscreen()")
        try await wait("\(label): exitFullscreen must restore the same web view to its original window") {
            view.fullscreenState == .notInFullscreen && view.window === originalWindow
        }
        let noElement = try await view.evaluateJavaScript("document.fullscreenElement === null") as? Bool
        let restoredToken = try await view.evaluateJavaScript("window.fixtureToken") as? String
        try require(noElement == true && token != nil && token == restoredToken,
                    "\(label): leaving fullscreen must preserve the live JavaScript document")
        print("PASS: \(label) DOM requestFullscreen/exitFullscreen and native window restoration")
    }

    @MainActor private static func click(_ id: String, in view: WKWebView) async throws {
        guard let window = view.window,
              let rect = try await view.evaluateJavaScript("(()=>{const r=document.getElementById('\(id)').getBoundingClientRect();return {x:r.x+r.width/2,y:r.y+r.height/2};})()") as? [String: Double],
              let x = rect["x"], let y = rect["y"] else {
            throw TestFailure(description: "Native button click requires a mounted fixture element")
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeFirstResponder(view)
        try await wait("The restored fixture window must receive the next native click") { window.isKeyWindow }
        let local = NSPoint(x: x, y: view.isFlipped ? y : view.bounds.height - y)
        let location = view.convert(local, to: nil)
        let timestamp = ProcessInfo.processInfo.systemUptime
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [],
                                            timestamp: timestamp, windowNumber: window.windowNumber,
                                            context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [],
                                          timestamp: timestamp + 0.001, windowNumber: window.windowNumber,
                                          context: nil, eventNumber: 2, clickCount: 1, pressure: 0) else {
            throw TestFailure(description: "Could not create an isolated native mouse event")
        }
        NSApp.sendEvent(down)
        NSApp.sendEvent(up)
    }

    @MainActor private static func ready(_ view: WKWebView) async throws {
        try await wait("Loopback fullscreen document must finish loading") {
            view.title == "aer fullscreen fixture" && !view.isLoading
        }
    }

    @MainActor private static func wait(_ description: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TestFailure(description: description)
    }
}
