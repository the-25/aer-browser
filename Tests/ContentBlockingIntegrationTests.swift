import AppKit
import WebKit

@main struct ContentBlockingIntegrationTests {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = BlockingIntegrationDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor private final class BlockingIntegrationDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) { Task { await run() } }
    func run() async {
        do {
            guard CommandLine.arguments.count == 2, let port = Int(CommandLine.arguments[1]) else {
                throw TestFailure(description: "Loopback port required")
            }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-blocking-integration-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            try await checkRelatedContentBlocking(port: port, folder: folder)
            try await failOpenAndRetry(port: port, folder: folder)
            try await closeDuringPreparation(port: port, folder: folder)
            try await coldRedirect(port: port, folder: folder)
            try await globalBlockingChanges(port: port, folder: folder)
            let engine = ContentBlocker(storeURL: folder.appendingPathComponent("rules"), identifier: "integration-v1") {
                try ContentBlocker.ruleJSON(blockedDomains: ["localhost"])
            }
            let store = CoreStore(databaseURL: folder.appendingPathComponent("profile.sqlite3"))
            let model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), contentBlocker: engine)
            await model.restore()
            defer { model.shutdown() }
            let origin = "http://127.0.0.1:\(port)"
            let token = UUID().uuidString
            let url = URL(string: origin + "/fixture?token=" + token)!
            model.navigate(url)
            guard let view = model.webView(for: model.activeID) else { throw TestFailure(description: "Fixture page missing") }
            let window = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 700, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            window.orderFront(nil)
            defer { window.contentView = nil; window.close() }
            try await ready(view, tracker: false)
            try require(model.contentBlockingError == nil, "Rules must be ready before the initial page's tracker request")
            try require(try await trackerRequests(port: port, token: token) == 0, "First navigation must block before the tracker reaches the server")
            try require(model.isContentBlockingEnabled(forOrigin: origin))
            _ = try await view.evaluateJavaScript("window.keepDocument = 'preserved'; window.scrollTo(0, 100)")
            model.setContentBlockingEnabled(false, forOrigin: origin)
            try require(try await view.evaluateJavaScript("window.keepDocument") as? String == "preserved",
                        "Changing protection must not reload forms or media")
            model.reloadOrStop()
            try await ready(view, tracker: true)
            try require(try await trackerRequests(port: port, token: token) == 1, "Exempt origin must allow the real tracker request after reload")
            model.setContentBlockingEnabled(false)
            model.setContentBlockingEnabled(true)
            try require(!model.isContentBlockingEnabled(forOrigin: origin), "Global re-enable must preserve site exceptions")
            model.setContentBlockingEnabled(true, forOrigin: origin)
            model.reloadOrStop()
            try await ready(view, tracker: false)
            try require(try await trackerRequests(port: port, token: token) == 1, "Re-enabling this origin must resume network blocking")
            let snapshot = try await store.execute(["op":"snapshot"])
            try require(snapshot.preferences.blockAds && snapshot.preferences.adBlockExceptions.isEmpty, "The current policy must reach SQLite")
            model.setContentBlockingEnabled(false, forOrigin: origin)
            let saved = try await store.execute(["op":"snapshot"])
            try require(saved.preferences.adBlockExceptions == [origin], "Origin exceptions must persist")
            try await privateBlockingChanges(port: port, origin: origin, engine: engine, regularModel: model,
                                             regularView: view, regularToken: token)
            let afterPrivate = try await store.execute(["op":"snapshot"])
            try require(afterPrivate.preferences == saved.preferences, "Private choices must not enter regular SQLite")
            let restored = BrowserModel(store: store, websiteDataStore: .nonPersistent(), contentBlocker: engine)
            await restored.restore()
            try require(!restored.isContentBlockingEnabled(forOrigin: origin), "Origin exception must survive a new model")
            restored.shutdown()
            let compatibleIPv6 = "http://[::192.0.2.1]"
            try require(SiteOrigin.key(URL(string: compatibleIPv6)) == compatibleIPv6)
            model.setContentBlockingEnabled(false, forOrigin: compatibleIPv6)
            let ipv6Snapshot = try await store.execute(["op":"snapshot"])
            try require(ipv6Snapshot.preferences.adBlockExceptions.contains(compatibleIPv6),
                        "Rust preference persistence must roundtrip Darwin-compatible IPv6 into Swift")
            model.setContentBlockingEnabled(true, forOrigin: compatibleIPv6)
            model.setContentBlockingEnabled(true, forOrigin: origin)
            model.setContentBlockingEnabled(false, forOrigin: "http://localhost:\(port)")
            model.navigate(URL(string: "http://localhost:\(port)/abort")!)
            let failureDeadline = ContinuousClock.now + .seconds(12)
            while model.pageError == nil && ContinuousClock.now < failureDeadline {
                try await Task.sleep(for: .milliseconds(15))
            }
            try require(model.pageError != nil, "Aborted exempt navigation must fail provisionally")
            let requestToken = UUID().uuidString
            _ = try await view.evaluateJavaScript("const s=document.createElement('script');s.src='http://localhost:\(port)/tracker.js?token=\(requestToken)';document.body.append(s)")
            try await Task.sleep(for: .milliseconds(150))
            try require(try await trackerRequests(port: port, token: requestToken) == 0,
                        "A failed exempt navigation must leave the protected previous document protected")
            model.setContentBlockingEnabled(true, forOrigin: "http://localhost:\(port)")
            model.setContentBlockingEnabled(false, forOrigin: origin)
            let thirdURL = URL(string: "http://localhost:\(port)/fixture?token=" + UUID().uuidString)!
            model.navigate(thirdURL)
            try await ready(view, tracker: true)
            try require(model.isContentBlockingEnabled(forOrigin: "http://localhost:\(port)"), "Exceptions must not leak across different origins")
            try require(model.preferences.adBlockExceptions == [origin])
            print("PASS: native blocking, redirect/abort origin policy, fail-open/retry, close during compile, global form preservation, global/site controls, IPv6 SQLite roundtrip and private live policy/lifetime isolation")
            model.shutdown()
            await withCheckedContinuation { continuation in store.flush { continuation.resume() } }
            NSApp.terminate(nil)
        } catch { reportTestFailure(error) }
    }

    private func globalBlockingChanges(port: Int, folder: URL) async throws {
        let engine = ContentBlocker(storeURL: folder.appendingPathComponent("global-rules"), identifier: "global-v1") {
            try ContentBlocker.ruleJSON(blockedDomains: ["localhost"])
        }
        let model = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent(), contentBlocker: engine)
        await model.restore()
        defer { model.shutdown() }
        let token = UUID().uuidString
        guard let url = URL(string: "http://127.0.0.1:\(port)/fixture?token=" + token) else {
            throw TestFailure(description: "Global blocking fixture URL must be valid")
        }
        model.navigate(url)
        guard let view = model.webView(for: model.activeID) else {
            throw TestFailure(description: "Global blocking fixture must have a native view")
        }
        let window = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 700, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFront(nil)
        defer { window.contentView = nil; window.close() }
        try await ready(view, tracker: false)
        try require(try await trackerRequests(port: port, token: token) == 0,
                    "The global fixture must initially block the real tracker request")
        _ = try await view.evaluateJavaScript("""
            window.globalDocumentMarker = 'QA53 original document';
            const form = document.createElement('form');
            const draft = document.createElement('input');
            draft.id = 'qa53-draft';
            draft.type = 'text';
            form.append(draft);
            document.body.append(form);
            draft.value = 'aer QA53 typed draft';
            draft.dispatchEvent(new InputEvent('input', {bubbles: true, inputType: 'insertText', data: draft.value}));
            true;
            """)
        for enabled in [false, true] {
            model.setContentBlockingEnabled(enabled)
            try await Task.sleep(for: .milliseconds(150))
            let preserved = try await view.evaluateJavaScript("""
                window.globalDocumentMarker === 'QA53 original document' &&
                document.getElementById('qa53-draft')?.value === 'aer QA53 typed draft'
                """) as? Bool
            try require(model.preferences.blockAds == enabled && !view.isLoading && preserved == true,
                        "Turning global blocking \(enabled ? "on" : "off") must preserve the loaded document and unsaved form text without reloading")
        }
        try require(try await trackerRequests(port: port, token: token) == 0,
                    "Global off/on without a manual reload must not request the document's tracker again")
        model.setContentBlockingEnabled(false)
        model.reloadOrStop()
        try await ready(view, tracker: true)
        try require(try await trackerRequests(port: port, token: token) == 1,
                    "Disabling global blocking must allow the real tracker after a manual reload")
        model.setContentBlockingEnabled(true)
        model.reloadOrStop()
        try await ready(view, tracker: false)
        try require(try await trackerRequests(port: port, token: token) == 1,
                    "Re-enabling global blocking must stop the real tracker after a manual reload")
        print("PASS: global off/on preserves unsaved form text and the document; manual reload applies real network blocking")
    }

    private func privateBlockingChanges(port: Int, origin: String, engine: ContentBlocker,
                                        regularModel: BrowserModel, regularView: WKWebView, regularToken: String) async throws {
        let inherited = regularModel.preferences
        try require(inherited.blockAds && inherited.adBlockExceptions == [origin],
                    "The private fixture must inherit an enabled global policy and the regular exact-origin exception")
        let privateModel = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent(), isPrivate: true,
                                        initialPreferences: inherited, contentBlocker: engine)
        await privateModel.restore()
        defer { privateModel.shutdown() }
        let token = UUID().uuidString
        guard let url = URL(string: origin + "/fixture?token=" + token) else {
            throw TestFailure(description: "Private blocking fixture URL must be valid")
        }
        privateModel.navigate(url)
        guard let view = privateModel.webView(for: privateModel.activeID) else {
            throw TestFailure(description: "Private blocking fixture must have a native view")
        }
        let window = NSWindow(contentRect: CGRect(x: 120, y: 120, width: 700, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFront(nil)
        defer { window.contentView = nil; window.close() }
        try await ready(view, tracker: true)
        try require(!view.configuration.websiteDataStore.isPersistent,
                    "Private blocking checks must use a nonpersistent WebKit store")
        try require(try await trackerRequests(port: port, token: token) == 1,
                    "A private window must initially allow the real tracker for its inherited regular exception")
        privateModel.setContentBlockingEnabled(true, forOrigin: origin)
        privateModel.reloadOrStop()
        try await ready(view, tracker: false)
        try require(try await trackerRequests(port: port, token: token) == 1,
                    "Removing an exception in the private window must block its real tracker after manual reload")
        try require(regularModel.preferences == inherited && !regularModel.isContentBlockingEnabled(forOrigin: origin),
                    "Protecting a private origin must leave the regular window's exception unchanged")
        let regularRequestsBeforeReload = try await trackerRequests(port: port, token: regularToken)
        regularModel.reloadOrStop()
        try await ready(regularView, tracker: true)
        try require(try await trackerRequests(port: port, token: regularToken) == regularRequestsBeforeReload + 1,
                    "The regular window must still allow its real tracker while the private window blocks the same origin")
        privateModel.setContentBlockingEnabled(false, forOrigin: origin)
        privateModel.reloadOrStop()
        try await ready(view, tracker: true)
        try require(try await trackerRequests(port: port, token: token) == 2,
                    "Adding a private exception must allow its real tracker after manual reload")
        privateModel.setContentBlockingEnabled(true, forOrigin: origin)
        privateModel.reloadOrStop()
        try await ready(view, tracker: false)
        try require(try await trackerRequests(port: port, token: token) == 2,
                    "Re-enabling private origin protection must stop further real tracker requests")
        privateModel.setContentBlockingEnabled(false)
        try require(!privateModel.preferences.blockAds && privateModel.preferences.adBlockExceptions.isEmpty &&
                    regularModel.preferences == inherited,
                    "Private global and origin changes must stay separate from regular preferences")
        window.contentView = nil
        privateModel.shutdown()

        let freshPrivateModel = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent(), isPrivate: true,
                                             initialPreferences: regularModel.preferences, contentBlocker: engine)
        await freshPrivateModel.restore()
        defer { freshPrivateModel.shutdown() }
        try require(freshPrivateModel.preferences.blockAds && freshPrivateModel.preferences.adBlockExceptions == [origin],
                    "A new private window must inherit regular blocking choices and discard the closed private window's changes")
        let freshToken = UUID().uuidString
        guard let freshURL = URL(string: origin + "/fixture?token=" + freshToken) else {
            throw TestFailure(description: "Fresh private blocking fixture URL must be valid")
        }
        freshPrivateModel.navigate(freshURL)
        guard let freshView = freshPrivateModel.webView(for: freshPrivateModel.activeID) else {
            throw TestFailure(description: "Fresh private blocking fixture must have a native view")
        }
        window.contentView = freshView
        try await ready(freshView, tracker: true)
        try require(try await trackerRequests(port: port, token: freshToken) == 1 && regularModel.preferences == inherited,
                    "The fresh private window must apply the inherited exception to real traffic without changing the regular policy")
        print("PASS: private live exceptions block and allow real requests independently; closing the window discards private choices")
    }

    private func failOpenAndRetry(port: Int, folder: URL) async throws {
        var attempts = 0
        let engine = ContentBlocker(storeURL: folder.appendingPathComponent("retry-rules"), identifier: "retry-v1") {
            attempts += 1
            return attempts == 1 ? "invalid JSON" : try ContentBlocker.ruleJSON(blockedDomains: ["localhost"])
        }
        let model = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent(), contentBlocker: engine)
        await model.restore()
        defer { model.shutdown() }
        let token = UUID().uuidString
        model.navigate(URL(string: "http://127.0.0.1:\(port)/fixture?token=" + token)!)
        guard let view = model.webView(for: model.activeID) else { throw TestFailure(description: "Retry fixture missing") }
        try await ready(view, tracker: true)
        try require(model.contentBlockingError != nil, "Failed rules must permit browsing with visible settings feedback")
        _ = try await view.evaluateJavaScript("window.keepRetryDocument = 'preserved'")
        model.retryContentBlocking()
        let deadline = ContinuousClock.now + .seconds(12)
        while engine.preparedList == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(15)) }
        try require(engine.preparedList != nil && model.contentBlockingError == nil, "Retry must recover native rules and clear its error")
        try require(try await view.evaluateJavaScript("window.keepRetryDocument") as? String == "preserved", "Retry must not reload the current document")
        model.reloadOrStop()
        try await ready(view, tracker: false)
        try require(try await trackerRequests(port: port, token: token) == 1, "Recovered rules must block subsequent real requests")
    }

    private func closeDuringPreparation(port: Int, folder: URL) async throws {
        var onPrepare: (() -> Void)?
        let engine = ContentBlocker(storeURL: folder.appendingPathComponent("closing-rules"), identifier: "closing-v1") {
            onPrepare?()
            return try ContentBlocker.ruleJSON(blockedDomains: ["localhost"])
        }
        let model = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent(), contentBlocker: engine)
        await model.restore()
        defer { model.shutdown() }
        let id = model.activeID
        onPrepare = { [weak model] in model?.closePage(id) }
        model.navigate(URL(string: "http://127.0.0.1:\(port)/fixture?token=closing")!)
        let reference = autoreleasepool { BlockingViewReference(model.webView(for: id)) }
        let deadline = ContinuousClock.now + .seconds(12)
        while (engine.preparedList == nil || reference.value != nil) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        try require(engine.preparedList != nil, "Shared compilation must finish after closing its first awaiting page")
        try require(reference.value == nil && !model.pages.contains(where: { $0.id == id }),
                    "Pending content policy and compilation must not retain or resurrect a closed WebView")
    }

    private func coldRedirect(port: Int, folder: URL) async throws {
        let engine = ContentBlocker(storeURL: folder.appendingPathComponent("redirect-rules"), identifier: "redirect-v1") {
            try ContentBlocker.ruleJSON(blockedDomains: ["localhost"])
        }
        var preferences = Preferences()
        preferences.adBlockExceptions = ["http://localhost:\(port)"]
        let model = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent(), isPrivate: true,
                                 initialPreferences: preferences, contentBlocker: engine)
        await model.restore()
        defer { model.shutdown() }
        let token = UUID().uuidString
        model.navigate(URL(string: "http://localhost:\(port)/redirect?token=" + token)!)
        guard let view = model.webView(for: model.activeID) else { throw TestFailure(description: "Redirect page missing") }
        let deadline = ContinuousClock.now + .seconds(12)
        while ContinuousClock.now < deadline {
            if !view.isLoading, (try? await view.evaluateJavaScript("window.fixtureComplete === true")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        try require(SiteOrigin.key(view.url) == "http://127.0.0.1:\(port)", "Redirect must reach the protected final origin")
        try require(try await trackerRequests(port: port, token: token) == 0,
                    "A cold exempt-to-protected redirect must compile before final-document resources")
    }
    private func ready(_ view: WKWebView, tracker: Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(12)
        while ContinuousClock.now < deadline {
            if !view.isLoading, let state = try? await view.evaluateJavaScript("window.fixtureComplete === true && (window.trackerLoaded === true) === \(tracker)"), state as? Bool == true { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        throw TestFailure(description: "Expected loaded fixture tracker=\(tracker)")
    }
    private func trackerRequests(port: Int, token: String) async throws -> Int {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, _) = try await session.data(from: URL(string: "http://127.0.0.1:\(port)/requests?token=" + token)!)
        return try JSONDecoder().decode([String:Int].self, from: data)["tracker"] ?? -1
    }
}

@MainActor private final class BlockingViewReference {
    weak var value: WKWebView?
    init(_ value: WKWebView?) { self.value = value }
}
