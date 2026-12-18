import AppKit
import Foundation
import WebKit
import Darwin

/// Removing the private-mode guard must expose a bridge or touch the supplied
/// vault. Omitting page teardown must leave a handler or retain its WebView.
@main struct PasswordPrivateLifecycleTests {
    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    guard CommandLine.arguments.count == 2, let port = Int(CommandLine.arguments[1]),
                          (1...65535).contains(port),
                          let url = URL(string: "http://127.0.0.1:\(port)/standard"),
                          let origin = PasswordOrigin(url: url) else {
                        throw TestFailure(description: "A loopback password fixture port is required")
                    }
                    try await preserveConfirmation()
                    try await privateModel(url: url, origin: origin)
                    for shutdown in [false, true] { try await ordinaryTeardown(url: url, origin: origin, shutdown: shutdown) }
                    print("PASS: private password isolation and enabled WebPage close/shutdown release")
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private static func preserveConfirmation() async throws {
        let store = CoreStore(inMemory: ())
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), passwordStore: InMemoryPasswordStore())
        await model.restore()
        var preferences = model.preferences
        preferences.appearance.passwordOptions.requireFillConfirmation = true
        model.updatePreferences(preferences)
        preferences.appearance.passwordOptions.requireFillConfirmation = false
        preferences.appearance.passwordOptions.offerFilling = false
        model.updatePreferences(preferences)
        let snapshot = try await store.execute(["op": "snapshot"])
        try require(model.preferences.appearance.passwordOptions.requireFillConfirmation &&
                    snapshot.preferences.appearance.passwordOptions.requireFillConfirmation,
                    "An unrelated preferences write cannot remove the device confirmation requirement")
        model.shutdown()

        let next = BrowserModel(store: store, websiteDataStore: .nonPersistent(), passwordStore: InMemoryPasswordStore())
        defer { next.shutdown() }
        var early = next.preferences
        early.appearance.showTabNumbers.toggle()
        next.updatePreferences(early)
        await next.restore()
        let reloaded = try await store.execute(["op": "snapshot"])
        try require(next.preferences.appearance.passwordOptions.requireFillConfirmation &&
                    reloaded.preferences.appearance.passwordOptions.requireFillConfirmation,
                    "Startup appearance changes cannot erase saved fill protection")
    }

    @MainActor private static func privateModel(url: URL, origin: PasswordOrigin) async throws {
        let vault = CountingPasswordVault(origin: origin)
        let model = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent(),
                                 isPrivate: true, passwordStore: vault)
        defer { model.shutdown() }
        try require(!model.passwords.enabled, "A private BrowserModel must disable even an explicitly supplied password vault")
        await model.restore()
        try require(await vault.operations().isEmpty, "Private restore must never access the supplied password vault")
        model.navigate(url)
        guard let view = model.webView(for: model.activeID) else { throw TestFailure(description: "Private WebPage must load") }
        try require(!view.configuration.websiteDataStore.isPersistent, "Private fixture must use a disposable WebKit store")
        try await ready(view)
        try require(try await isolated(view, "return typeof window.__aerPasswordBridge === 'undefined';") == true,
                    "A loaded private WebPage must not install the password script in its isolated world")
        try require(try await handlerAbsent(view), "A private WebPage must not register a password message handler")

        let target = PasswordFillTarget(context: PasswordDocumentContext(pageID: model.activeID, navigationEpoch: 0,
                                        documentToken: "private-document", origin: origin), formToken: "private-form")
        let client = DisabledFillClient()
        let account = SavedPasswordMetadata(id: SavedPasswordID(origin: origin, username: "fixture-account"))
        model.passwords.offerFill(target, bridge: client)
        model.passwords.offerSave(PasswordSubmission(id: UUID(), context: target.context, username: account.username,
                                                    password: "fixture-secret", actionOrigin: origin))
        await model.passwords.save()
        await model.passwords.reloadAccounts()
        await model.passwords.choose(account)
        await model.passwords.delete(account)
        try await settle()
        try require(model.passwords.fillOffer == nil && model.passwords.savePrompt == nil && model.passwords.accounts.isEmpty,
                    "Private manager actions must expose no credential presentation or account metadata")
        try require(await vault.operations().isEmpty, "Private offer, save, fill, list and delete actions must make zero vault calls")
    }

    @MainActor private static func ordinaryTeardown(url: URL, origin: PasswordOrigin, shutdown: Bool) async throws {
        let vault = CountingPasswordVault(origin: origin)
        let model = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent(), passwordStore: vault)
        let window = NSWindow(contentRect: CGRect(x: 120, y: 120, width: 850, height: 650),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        var retainedView: WKWebView?
        defer {
            model.shutdown()
            window.orderOut(nil)
            window.contentView = nil
            retainedView = nil
            window.close()
        }
        try require(model.passwords.enabled, "The ordinary control must enable the injected password vault")
        await model.restore()
        model.navigate(url)
        let pageID = model.activeID
        retainedView = model.webView(for: pageID)
        guard retainedView != nil else { throw TestFailure(description: "Ordinary password WebPage must load") }
        let references = try References(retainedView!)
        window.contentView = retainedView
        retainedView!.autoresizingMask = [.width, .height]
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        try await ready(retainedView!)
        try require(!retainedView!.configuration.websiteDataStore.isPersistent, "Ordinary fixture must use a disposable WebKit store")
        try require(try await isolated(retainedView!, "return typeof window.__aerPasswordBridge === 'object' && typeof window.webkit?.messageHandlers?.aerPasswordBridge?.postMessage === 'function';") == true,
                    "The ordinary control must install a live password bridge and handler")
        // Retain the real WebKit message object before teardown. Calling this
        // afterward models script work that was queued by the outgoing document.
        try require(try await isolated(retainedView!, """
            const handler = window.webkit.messageHandlers.aerPasswordBridge;
            const token = window.__aerPasswordBridge.documentToken;
            window.__latePasswordFixture = () => {
                try { handler.postMessage({version:1,kind:'submit',documentToken:token,
                    submissionToken:'late-fixture',origin:location.origin,actionOrigin:location.origin,
                    username:'late-account',password:'late-secret'}); } catch (_) {}
            };
            return true;
            """) == true, "The enabled fixture must retain its outgoing message callback")
        let context = PasswordDocumentContext(pageID: pageID, navigationEpoch: 0, documentToken: "pending-document", origin: origin)
        model.passwords.offerSave(PasswordSubmission(id: UUID(), context: context, username: "pending-account",
                                                    password: "pending-secret", actionOrigin: origin))
        try require(model.passwords.savePrompt != nil, "Teardown must begin with an actual pending save candidate")
        let operationsBeforeTeardown = await vault.operations()
        if shutdown { model.shutdown() } else { model.closePage(pageID) }
        try require(try await handlerAbsent(retainedView!), "\(shutdown ? "Shutdown" : "Tab close") must detach the isolated password handler")
        _ = try await isolated(retainedView!, "window.__latePasswordFixture(); return true;")
        try await settle()
        try require(model.passwords.savePrompt == nil && model.passwords.fillOffer == nil,
                    "A callback retained by a torn-down document must not recreate password presentation")
        try require(await vault.operations() == operationsBeforeTeardown, "Late document callbacks must not access the password vault")
        window.orderOut(nil)
        window.contentView = nil
        retainedView = nil
        try await wait("\(shutdown ? "Shutdown" : "Tab close") must release its enabled WebPage and WKWebView") { references.released }
    }

    @MainActor private final class References {
        weak var view: WKWebView?
        weak var page: WebPage?
        init(_ view: WKWebView) throws {
            self.view = view
            page = view.uiDelegate as? WebPage
            try require(page != nil, "Lifecycle fixture must use the production WebPage")
        }
        var released: Bool { view == nil && page == nil }
    }

    @MainActor private static func handlerAbsent(_ view: WKWebView) async throws -> Bool {
        try await isolated(view, "return typeof window.webkit?.messageHandlers?.aerPasswordBridge === 'undefined';") == true
    }

    @MainActor private static func isolated(_ view: WKWebView, _ script: String) async throws -> Bool? {
        try await view.callAsyncJavaScript(script, arguments: [:], in: nil,
                                          contentWorld: .world(name: "dev.aer.passwords")) as? Bool
    }

    @MainActor private static func ready(_ view: WKWebView) async throws {
        try await wait("The local password form must finish loading") { !view.isLoading && view.title == "password-standard" }
        try await settle()
    }

    @MainActor private static func settle() async throws { try await Task.sleep(nanoseconds: 150_000_000) }

    @MainActor private static func wait(_ description: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if autoreleasepool(invoking: condition) { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw TestFailure(description: description)
    }
}

@MainActor private final class DisabledFillClient: PasswordFillClient {
    func fillWindowState(for target: PasswordFillTarget) -> PasswordFillWindowState { .invalid }
    func inspectFillTarget() async throws -> PasswordFillTarget? { nil }
    func fill(_ target: PasswordFillTarget, username: String, password: String) async throws -> Bool { false }
}

private actor CountingPasswordVault: PasswordStore {
    private var calls: [String] = []
    private let account: SavedPasswordMetadata
    init(origin: PasswordOrigin) { account = SavedPasswordMetadata(id: SavedPasswordID(origin: origin, username: "fixture-account")) }
    func operations() -> [String] { calls }
    func list(origin: PasswordOrigin?) async throws -> [SavedPasswordMetadata] {
        calls.append("list")
        return origin == nil || origin == account.origin ? [account] : []
    }
    func password(for id: SavedPasswordID) async throws -> String? { calls.append("password"); return "fixture-secret" }
    func save(_ password: String, for id: SavedPasswordID) async throws { calls.append("save") }
    func insertIfAbsent(_ password: String, for id: SavedPasswordID) async throws -> Bool { calls.append("insert"); return true }
    func delete(_ id: SavedPasswordID) async throws { calls.append("delete") }
}
