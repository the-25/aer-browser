import AppKit
import Foundation
import WebKit
import Darwin

/// Removing origin/document/element checks must expose a password to the wrong
/// fixture. Removing trusted edit/submit checks must create an unwanted prompt.
@main struct PasswordAutofillTests {
    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    guard CommandLine.arguments.count == 2, let port = Int(CommandLine.arguments[1]),
                          (1...65535).contains(port) else { throw TestFailure(description: "A loopback fixture port is required") }
                    try await run(port: port)
                    print("PASS: isolated password forms, trusted intent and stale-document protection")
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private static func run(port: Int) async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let frames = PasswordFixtureFrames()
        configuration.userContentController.add(frames, contentWorld: .defaultClient, name: "fixtureFrame")
        configuration.userContentController.addUserScript(WKUserScript(
            source: "window.webkit.messageHandlers.fixtureFrame.postMessage('ready');",
            injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: .defaultClient))
        let view = WKWebView(frame: .zero, configuration: configuration)
        let window = NSWindow(contentRect: CGRect(x: 120, y: 120, width: 850, height: 650),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "aer isolated password checks"
        window.contentView = view
        view.autoresizingMask = [.width, .height]
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeFirstResponder(view)
        var active = true
        let bridge = PasswordDOMBridge(pageID: "password-fixture", webView: view, isActive: { active && window.isKeyWindow })
        let navigation = PasswordFixtureNavigation(bridge: bridge)
        view.navigationDelegate = navigation
        var submissions: [PasswordSubmission] = []
        var focusTargets: [PasswordFillTarget] = []
        bridge.onSubmission = { submissions.append($0) }
        bridge.onFocus = { focusTargets.append($0) }
        defer {
            bridge.stop()
            view.navigationDelegate = nil
            view.stopLoading()
            configuration.userContentController.removeScriptMessageHandler(forName: "fixtureFrame", contentWorld: .defaultClient)
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }

        try await wait("The initial password fixture must become the active key window") { window.isKeyWindow }
        try await load("standard", view: view, port: port)
        guard let target = try await bridge.inspectFillTarget() else {
            let diagnostics = try await view.callAsyncJavaScript("""
                return {installed:typeof window.__aerPasswordBridge, target:window.__aerPasswordBridge?.inspect() ?? null,
                    forms:document.forms.length, inputs:Array.from(document.querySelectorAll('input')).map(input => ({
                        type:input.type, connected:input.isConnected, disabled:input.disabled, readOnly:input.readOnly,
                        rects:input.getClientRects().length, width:input.getBoundingClientRect().width,
                        height:input.getBoundingClientRect().height,
                        styles:Array.from((function*(element){while(element){yield element;element=element.parentElement;}})(input))
                            .map(element => {const style=getComputedStyle(element);return [style.display,style.visibility,style.opacity];})
                    }))};
                """, arguments: [:], in: nil, contentWorld: .world(name: "dev.aer.passwords"))
            throw TestFailure(description: "An ordinary username/current-password form must offer a fill target; key=\(window.isKeyWindow), loading=\(view.isLoading), bounds=\(view.bounds), diagnostics=\(String(describing: diagnostics))")
        }
        try require(target.context.origin.value == "http://127.0.0.1:\(port)", "Fill scope must include the exact scheme, host and port")
        let isolated = try await view.evaluateJavaScript("typeof window.__aerPasswordBridge === 'undefined' && !window.webkit?.messageHandlers?.aerPasswordBridge") as? Bool
        try require(isolated == true, "Website JavaScript must not reach the password bridge")
        bridge.permitsFilling = { false }
        try require(try await bridge.inspectFillTarget() == nil, "Disabled autofill must not inspect the current form")
        try require(!(try await bridge.fill(target, username: "disabled", password: "disabled")),
                    "Disabled autofill must reject even a previously valid target")
        bridge.permitsFilling = { true }
        let filled = try await bridge.fill(target, username: "chosen-account", password: "chosen-secret")
        try require(filled, "A selected account must fill the current ordinary form")
        try await requireValues(view, username: "chosen-account", password: "chosen-secret")
        try require((try await view.evaluateJavaScript("window.submissions")) as? Int == 0, "Filling must never submit the form")
        let maximumUsername = String(repeating: "é", count: 512)
        let maximumPassword = String(repeating: "p", count: 16384)
        try require(try await bridge.fill(target, username: maximumUsername, password: maximumPassword), "Fill must support the credential contract's UTF-8 byte limits")
        try require(!(try await bridge.fill(target, username: maximumUsername + "é", password: "too-wide")), "Fill must reject a username exceeding 1024 UTF-8 bytes")
        try require(!(try await bridge.fill(target, username: "too-long", password: maximumPassword + "p")), "Fill must reject a password exceeding 16384 UTF-8 bytes")
        try await requireValues(view, username: maximumUsername, password: maximumPassword)

        _ = try await view.evaluateJavaScript("document.getElementById('password').replaceWith(document.getElementById('password').cloneNode())")
        try require(!(try await bridge.fill(target, username: "wrong", password: "wrong")), "Replaced elements with the same ID must invalidate a chosen fill target")
        try await load("standard", view: view, port: port)
        try require(!(try await bridge.fill(target, username: "stale", password: "stale")), "A same-URL reload must reject an earlier document target")
        try await requireValues(view, username: "", password: "")

        for path in ["new-password", "multiple", "hidden", "readonly", "ambiguous", "cross-origin"] {
            try await load(path, view: view, port: port)
            try require(try await bridge.inspectFillTarget() == nil, "Unsupported form must not expose a fill target: \(path)")
        }
        try await load("unannotated", view: view, port: port)
        try require(try await bridge.inspectFillTarget() != nil, "A legacy single-password login form remains supported")

        try await load("standard", view: view, port: port)
        try await editPassword(view, value: "typed-secret")
        _ = try await view.evaluateJavaScript("document.getElementById('username').value = 'typed-account'; document.getElementById('login').requestSubmit(); document.getElementById('submit').click(); document.getElementById('login').dispatchEvent(new Event('submit', {bubbles:true,cancelable:true}));")
        try await settle()
        try require(submissions.isEmpty, "Programmatic submission and synthetic clicks must not offer Save")
        try await click("unrelated", view: view)
        _ = try await view.evaluateJavaScript("document.getElementById('login').requestSubmit()")
        try await settle()
        try require(submissions.isEmpty, "An unrelated trusted click must not authorize a programmatic submission")
        bridge.permitsSaving = { _ in false }
        try await click("submit", view: view)
        try await settle()
        try require(submissions.isEmpty, "Disabled saving must discard a trusted submission before creating a candidate")
        bridge.permitsSaving = { _ in true }
        try await load("standard", view: view, port: port)
        _ = try await view.evaluateJavaScript("document.getElementById('username').value = 'typed-account'")
        try await editPassword(view, value: "typed-secret")
        try await click("submit", view: view)
        try await wait("A trusted submit click after password editing must offer Save") { submissions.count == 1 }
        try require(submissions[0].username == "typed-account" && submissions[0].password == "typed-secret", "Save must capture only the submitted form's current values")
        try require(submissions[0].context.origin.value == "http://127.0.0.1:\(port)", "Save must retain the trusted native source origin")
        _ = try await view.evaluateJavaScript("document.getElementById('login').requestSubmit()")
        try await settle()
        try require(submissions.count == 1, "A trusted submission intent can be used only once")

        try await load("standard", view: view, port: port)
        _ = try await view.evaluateJavaScript("document.getElementById('username').value = 'enter-account'")
        try await editPassword(view, value: "enter-secret")
        try await sendKey("\r", code: 36, view: view)
        try await wait("Trusted Enter in the password field must offer Save") { submissions.count == 2 }

        try await load("navigate", view: view, port: port)
        _ = try await view.evaluateJavaScript("document.getElementById('username').value = 'navigation-account'")
        try await editPassword(view, value: "navigation-secret")
        try await click("submit", view: view)
        try await wait("A real form navigation must retain its accepted submission candidate") { submissions.count == 3 && view.title == "password-done" }
        try require(submissions[2].context.origin.value == "http://127.0.0.1:\(port)", "Post-navigation Save must remain scoped to the submitting origin")

        try await load("standard", view: view, port: port)
        _ = try await view.evaluateJavaScript("document.getElementById('username').value = 'scripted'; document.getElementById('password').value = 'scripted'")
        try await click("submit", view: view)
        try await settle()
        try require(submissions.count == 3, "A password with no trusted edit must not be captured")

        let focusCountBeforeInvalidation = focusTargets.count
        bridge.invalidateNavigation()
        try await click("password", view: view)
        try await wait("A surviving document must regain a verified target after a failed or cancelled navigation") {
            focusTargets.count == focusCountBeforeInvalidation + 1
        }
        _ = try await view.evaluateJavaScript("document.getElementById('password').value = ''; document.getElementById('username').value = 'surviving-account'")
        try await editPassword(view, value: "surviving-secret")
        try await click("submit", view: view)
        try await wait("A surviving document must still capture a trusted submission after navigation invalidation") { submissions.count == 4 }

        try await load("standard", view: view, port: port)
        _ = try await view.callAsyncJavaScript("document.getElementById('username').value=username; document.getElementById('password').value=password;",
                                             arguments: ["username": maximumUsername, "password": String(maximumPassword.dropLast())],
                                             in: nil, contentWorld: .page)
        try await click("password", view: view)
        _ = try await view.evaluateJavaScript("const password=document.getElementById('password'); password.setSelectionRange(password.value.length,password.value.length)")
        try await sendKey("p", code: 0, view: view)
        try await click("submit", view: view)
        try await wait("Trusted editing must support a password of 16384 UTF-8 bytes and a username of 1024 UTF-8 bytes") { submissions.count == 5 }
        try require(submissions[4].username == maximumUsername && submissions[4].password == maximumPassword,
                    "Submitted credentials must retain the full supported UTF-8 values")

        active = false
        try await load("standard", view: view, port: port)
        active = true
        let focusCountBeforeActivation = focusTargets.count
        try await click("password", view: view)
        try await wait("A form loaded while inactive must offer accounts after a trusted focus when reactivated") {
            focusTargets.count == focusCountBeforeActivation + 1
        }

        frames.frames.removeAll()
        try await load("iframe", view: view, port: port)
        guard let mainTarget = try await bridge.inspectFillTarget() else { throw TestFailure(description: "The main fixture form must remain fillable") }
        try await wait("Same-origin and cross-origin iframes must report their native frames") { frames.frames.filter { !$0.isMainFrame }.count == 2 }
        for (index, frame) in frames.frames.filter({ !$0.isMainFrame }).enumerated() {
            _ = try await view.callAsyncJavaScript("window.webkit.messageHandlers.aerPasswordBridge.postMessage({version:1,kind:'submit',documentToken:token,submissionToken:sequence,origin:origin,actionOrigin:origin,formToken:'forged',username:'frame',password:'frame-secret'});",
                                                 arguments: ["token": mainTarget.context.documentToken, "origin": mainTarget.context.origin.value, "sequence": "forged-\(index)"],
                                                 in: frame, contentWorld: .world(name: "dev.aer.passwords"))
        }
        try await settle()
        try require(submissions.count == 5, "Child-frame submissions must be rejected even with a copied document token")
        active = false
        try require(try await bridge.inspectFillTarget() == nil, "Inactive pages must not offer password filling")
        try require(!(try await bridge.fill(mainTarget, username: "inactive", password: "inactive")), "Losing the active page must cancel a selected fill")
        active = true
        let focusCountBeforeClick = focusTargets.count
        try await click("password", view: view)
        try await wait("Trusted password focus must identify a native chooser target") { focusTargets.count == focusCountBeforeClick + 1 }
        bridge.stop()
        try require(!(try await bridge.fill(mainTarget, username: "closed", password: "closed")), "A stopped bridge must reject fill work")
    }

    @MainActor private static func load(_ path: String, view: WKWebView, port: Int) async throws {
        guard let url = URL(string: "http://127.0.0.1:\(port)/\(path)") else { throw TestFailure(description: "Invalid fixture URL") }
        view.load(URLRequest(url: url))
        try await wait("Password fixture must load: \(path)") { view.title == "password-\(path)" && !view.isLoading }
        try await settle()
    }

    @MainActor private static func requireValues(_ view: WKWebView, username: String, password: String) async throws {
        let values = try await view.evaluateJavaScript("[document.getElementById('username').value,document.getElementById('password').value]") as? [String]
        try require(values == [username, password], "Only the selected form fields may receive the selected credential")
    }

    @MainActor private static func editPassword(_ view: WKWebView, value: String) async throws {
        try await click("password", view: view)
        for character in value { try await sendKey(String(character), code: 0, view: view) }
        let typed = try await view.evaluateJavaScript("document.getElementById('password').value") as? String
        try require(typed == value, "Native key events must type the isolated fixture password")
    }

    @MainActor private static func sendKey(_ characters: String, code: UInt16, view: WKWebView) async throws {
        guard let window = view.window else { throw TestFailure(description: "Native keyboard input requires a mounted fixture") }
        let timestamp = ProcessInfo.processInfo.systemUptime
        guard let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: timestamp,
                                          windowNumber: window.windowNumber, context: nil, characters: characters,
                                          charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code),
              let up = NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: [], timestamp: timestamp + 0.001,
                                        windowNumber: window.windowNumber, context: nil, characters: characters,
                                        charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else {
            throw TestFailure(description: "Could not create isolated native keyboard events")
        }
        NSApp.sendEvent(down)
        NSApp.sendEvent(up)
        try await Task.sleep(nanoseconds: 15_000_000)
    }

    @MainActor private static func click(_ id: String, view: WKWebView) async throws {
        guard let window = view.window,
              let rect = try await view.callAsyncJavaScript("const r=document.getElementById(id).getBoundingClientRect(); return {x:r.x+r.width/2,y:r.y+r.height/2};", arguments: ["id": id], in: nil, contentWorld: .page) as? [String: Double],
              let x = rect["x"], let y = rect["y"] else { throw TestFailure(description: "Native fixture click has no visible target: \(id)") }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        try await wait("The password fixture must receive keyboard and mouse input") { window.isKeyWindow }
        let location = view.convert(NSPoint(x: x, y: view.isFlipped ? y : view.bounds.height - y), to: nil)
        let timestamp = ProcessInfo.processInfo.systemUptime
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [], timestamp: timestamp,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [], timestamp: timestamp + 0.001,
                                          windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0) else {
            throw TestFailure(description: "Could not create isolated native mouse events")
        }
        NSApp.sendEvent(down)
        NSApp.sendEvent(up)
        try await settle()
    }

    @MainActor private static func settle() async throws { try await Task.sleep(nanoseconds: 120_000_000) }

    @MainActor private static func wait(_ description: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw TestFailure(description: description)
    }
}

@MainActor private final class PasswordFixtureNavigation: NSObject, WKNavigationDelegate {
    weak var bridge: PasswordDOMBridge?
    init(bridge: PasswordDOMBridge) { self.bridge = bridge }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { bridge?.invalidateNavigation() }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        bridge?.recordNavigation(navigationAction)
        decisionHandler(.allow)
    }
}

@MainActor private final class PasswordFixtureFrames: NSObject, WKScriptMessageHandler {
    var frames: [WKFrameInfo] = []
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) { frames.append(message.frameInfo) }
}
