import AppKit
import Foundation
import WebKit

@main enum AuthSessionTests {
    @MainActor static func main() async {
        setbuf(stdout, nil)
        do { try await run() }
        catch { reportTestFailure(error) }
    }

    @MainActor private static func run() async throws {
        _ = NSApplication.shared
        guard CommandLine.arguments.count == 2, let port = Int(CommandLine.arguments[1]), (1...65535).contains(port) else {
            throw TestFailure(description: "Loopback authentication port required")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-auth-session-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = folder.appendingPathComponent("profile.sqlite3")
        let websiteStore = WKWebsiteDataStore.nonPersistent()
        let store = CoreStore(databaseURL: database)
        var clock: TimeInterval = 0
        let model = BrowserModel(store: store, websiteDataStore: websiteStore, tabSleepClock: { clock })
        await model.restore()
        defer { model.shutdown() }
        let base = "http://127.0.0.1:\(port)"
        model.navigate(URL(string: base + "/login")!)
        try await ready(model, title: "Auth seeded")
        let firstID = model.activeID
        model.navigate(URL(string: base + "/account")!)
        try await ready(model, title: "Signed in")
        try await verifyAccount(model, websiteStore: websiteStore)
        try require(try await value(model, "sessionStorage.getItem('aer-auth-tab')") == "tab-fixture", "Same-tab navigation must retain per-tab sign-in state")
        model.newPage()
        model.navigate(URL(string: base + "/account")!)
        try await ready(model, title: "Signed in")
        try await verifyAccount(model, websiteStore: websiteStore)
        try require(try await value(model, "sessionStorage.getItem('aer-auth-tab')") == nil, "A new tab must not inherit another tab's sessionStorage")
        model.closePage(model.activeID)
        try await ready(model, title: "Signed in")
        try require(model.activeID == firstID, "Closing the other tab should return to the signed-in tab")
        print("PASS: HTTP-only cookie sign-in and local data survive navigation/new tabs; per-tab state stays isolated")

        weak var oldView: WKWebView?
        autoreleasepool { oldView = model.webView(for: firstID) }
        model.newPage()
        model.navigate(URL(string: base + "/blank")!)
        try await ready(model, title: "Idle page")
        clock = 901
        await model.sleepInactivePages()
        if model.isPageSleeping(firstID) {
            try await wait("Sleeping document must release its native view") { oldView == nil }
        }
        model.activatePage(firstID)
        try await ready(model, title: "Signed in")
        try await verifyAccount(model, websiteStore: websiteStore)
        try require(try await value(model, "sessionStorage.getItem('aer-auth-tab')") == "tab-fixture",
            "Automatic tab sleep must not erase per-tab sign-in tokens")
        print("PASS: automatic sleep preserves site sign-in cookies, localStorage and per-tab sign-in tokens")

        // A cookie-only page can still be safely discarded and woken.
        _ = try await model.webView(for: firstID)!.evaluateJavaScript("sessionStorage.clear()")
        autoreleasepool { oldView = model.webView(for: firstID) }
        model.newPage()
        model.navigate(URL(string: base + "/blank")!)
        try await ready(model, title: "Idle page")
        clock = 1802
        await model.sleepInactivePages()
        try require(model.isPageSleeping(firstID), "Cookie/localStorage-only sign-in must still allow automatic sleep")
        try await wait("Cookie-only discard must release its native view") { oldView == nil }
        model.activatePage(firstID)
        try await ready(model, title: "Signed in")
        try await verifyAccount(model, websiteStore: websiteStore)
        print("PASS: real discard/wake retains HTTP-only sign-in and site localStorage")

        let historical = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: websiteStore, tabSleepClock: { clock })
        await historical.restore()
        defer { historical.shutdown() }
        historical.navigate(URL(string: base + "/account")!)
        try await ready(historical, title: "Signed in")
        let historicalID = historical.activeID
        _ = try await historical.webView(for: historicalID)!.evaluateJavaScript("sessionStorage.setItem('aer-auth-history', 'historical-fixture')")
        historical.webView(for: historicalID)!.load(URLRequest(url: URL(string: "about:blank")!))
        try await wait("Intermediate blank document must commit") {
            historical.webView(for: historicalID)?.url?.absoluteString == "about:blank" && !historical.loading
        }
        historical.navigate(URL(string: "http://localhost:\(port)/blank")!)
        try await ready(historical, title: "Idle page")
        historical.newPage()
        historical.navigate(URL(string: base + "/blank")!)
        try await ready(historical, title: "Idle page")
        clock += 901
        await historical.sleepInactivePages()
        historical.activatePage(historicalID)
        try await ready(historical, title: "Idle page")
        historical.navigate(URL(string: base + "/account")!)
        try await ready(historical, title: "Signed in")
        try require(try await value(historical, "sessionStorage.getItem('aer-auth-history')") == "historical-fixture",
            "Sleep must not erase sign-in state of a previous origin across an intermediate blank document")
        historical.shutdown()
        print("PASS: sign-in state from a previous origin survives sleep checks and an intermediate blank document")

        model.shutdown()
        _ = try await store.execute(["op": "snapshot"])
        let reopened = BrowserModel(store: CoreStore(databaseURL: database), websiteDataStore: websiteStore)
        await reopened.restore()
        defer { reopened.shutdown() }
        try await ready(reopened, title: "Signed in")
        try await verifyAccount(reopened, websiteStore: websiteStore)
        let privateModel = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent(), isPrivate: true)
        await privateModel.restore()
        privateModel.navigate(URL(string: base + "/account")!)
        try await ready(privateModel, title: "Signed out")
        try require(try await value(privateModel, "localStorage.getItem('aer-auth-local')") == nil, "Private windows must not inherit sign-in storage")
        privateModel.shutdown()
        try await verifyAccount(reopened, websiteStore: websiteStore)
        print("PASS: model/window recreation retains its store; closing private browsing leaves regular sign-in intact")

        reopened.navigate(URL(string: base + "/logout")!)
        try await ready(reopened, title: "Signed out")
        reopened.navigate(URL(string: base + "/account")!)
        try await ready(reopened, title: "Signed out")
        try require(try await value(reopened, "localStorage.getItem('aer-auth-local')") == nil, "Explicit logout must not resurrect local sign-in data")
        print("PASS: server logout expires authentication cookies without resurrection")
    }

    @MainActor private static func verifyAccount(_ model: BrowserModel, websiteStore: WKWebsiteDataStore) async throws {
        guard let view = model.webView(for: model.activeID) else { throw TestFailure(description: "Signed-in view missing") }
        try require(view.configuration.websiteDataStore === websiteStore, "Recreated pages must reuse their model's WebKit store")
        let result = try await view.evaluateJavaScript("JSON.stringify({durable: authRequest.durable, session: authRequest.session, restricted: authRequest.restricted, readable: document.cookie, local: localStorage.getItem('aer-auth-local')})") as? String
        guard let result, let bytes = result.data(using: .utf8), let state = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            throw TestFailure(description: "Authentication fixture state missing")
        }
        try require(state["durable"] as? Bool == true && state["session"] as? Bool == true, "Real requests must send both durable and session HTTP-only cookies")
        try require(state["restricted"] as? Bool == false, "Cookies must retain their path boundaries")
        try require(state["readable"] as? String == "", "Page JavaScript must never gain access to HTTP-only tokens")
        try require(state["local"] as? String == "local-fixture", "Local sign-in storage must survive view changes")
    }
    @MainActor private static func value(_ model: BrowserModel, _ script: String) async throws -> String? {
        guard let view = model.webView(for: model.activeID) else { throw TestFailure(description: "Active view missing") }
        return try await view.evaluateJavaScript(script) as? String
    }
    @MainActor private static func ready(_ model: BrowserModel, title: String) async throws {
        try await wait("Page must be ready: " + title) {
            guard let view = model.webView(for: model.activeID) else { return false }
            return !view.isLoading && !model.loading && view.title == title
        }
    }
    @MainActor private static func wait(_ message: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try require(condition(), message)
    }
}
