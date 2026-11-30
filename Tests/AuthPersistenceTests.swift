import AppKit
import Foundation
import WebKit

// Deliberately excluded from scripts/test.sh: this fixture needs an explicit
// exception to AGENTS.md's nonpersistent-store rule. Only synthetic loopback
// credentials enter its freshly generated, named WebKit store.
@main enum AuthPersistenceTests {
    // Production's default store is process-global. Keep the injected named
    // store alive through AppKit termination too: dropping it earlier destroys
    // its network session before WebKit's normal connection-close disk flush.
    @MainActor private static var storeDuringTermination: WKWebsiteDataStore?

    @MainActor static func main() {
        setbuf(stdout, nil)
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        let observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didFinishLaunchingNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                do {
                    try await run(Configuration())
                    RunLoop.main.perform { application.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { application.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    private struct Configuration {
        let mode: String
        let identifier: UUID
        let directory: URL
        let port: Int
        var proof: URL { directory.appendingPathComponent("store-created-by-fixture") }
        var database: URL { directory.appendingPathComponent("profile.sqlite3") }
        var base: String { "http://127.0.0.1:\(port)" }

        init() throws {
            let arguments = CommandLine.arguments
            guard arguments.count == 6, arguments[1] == "--persistent-restart",
                  ["seed", "verify", "verify-logout", "cleanup"].contains(arguments[2]),
                  let identifier = UUID(uuidString: arguments[3]),
                  identifier.uuidString == arguments[3],
                  identifier != UUID(uuidString: "00000000-0000-0000-0000-000000000000"),
                  let port = Int(arguments[5]),
                  (arguments[2] == "cleanup" || (1...65535).contains(port)) else {
                throw TestFailure(description: "Explicit --persistent-restart MODE UUID TEMP_DIRECTORY PORT required")
            }
            try require(Bundle.main.bundleIdentifier == "dev.aer.auth-persistence-tests",
                        "Refusing to use a production or unknown application identity")
            if arguments[2] != "cleanup" {
                let expectedVersion = arguments[2] == "seed" ? "1" : "2"
                try require(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String == expectedVersion,
                            "Each process must observe its expected original/replacement helper version")
            }
            let directory = URL(fileURLWithPath: arguments[4], isDirectory: true).resolvingSymlinksInPath()
            let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            try require(directory.deletingLastPathComponent() == temporary &&
                        directory.lastPathComponent.hasPrefix("aer-auth-persistence.\(identifier.uuidString)."),
                        "Fixture directory must be this run's immediate temporary child")
            let owner = try String(contentsOf: directory.appendingPathComponent("owner-uuid"), encoding: .utf8)
            try require(owner.trimmingCharacters(in: .whitespacesAndNewlines) == identifier.uuidString,
                        "Temporary directory ownership does not match the generated UUID")
            self.mode = arguments[2]
            self.identifier = identifier
            self.directory = directory
            self.port = port
        }

        func requireOwnershipProof() throws {
            let value = try String(contentsOf: proof, encoding: .utf8)
            try require(value == identifier.uuidString, "Refusing a WebKit store without this run's exact ownership proof")
        }
    }

    @MainActor private static func run(_ configuration: Configuration) async throws {
        // Initialize WebKit's main run loop through an empty ephemeral view
        // before its registry API dispatches work back to that loop. No default
        // or named persistent store is opened by this bootstrap.
        let bootstrapConfiguration = WKWebViewConfiguration()
        bootstrapConfiguration.websiteDataStore = .nonPersistent()
        let bootstrap = WKWebView(frame: .zero, configuration: bootstrapConfiguration)
        defer { bootstrap.stopLoading() }
        if configuration.mode == "cleanup" {
            // This process never constructs a data store or a web view. The
            // preceding child has exited before the runner starts cleanup.
            guard FileManager.default.fileExists(atPath: configuration.proof.path) else {
                print("PASS: no owned WebKit store was created; cleanup has nothing to remove")
                return
            }
            try configuration.requireOwnershipProof()
            if await WKWebsiteDataStore.allDataStoreIdentifiers.contains(configuration.identifier) {
                try await WKWebsiteDataStore.remove(forIdentifier: configuration.identifier)
            }
            let remaining = await WKWebsiteDataStore.allDataStoreIdentifiers
            try require(!remaining.contains(configuration.identifier), "Owned WebKit store must be removed completely")
            print("PASS: removed only this fixture's generated WebKit store")
            return
        }

        let identifiers = await WKWebsiteDataStore.allDataStoreIdentifiers
        if configuration.mode == "seed" {
            try require(!identifiers.contains(configuration.identifier), "Refusing a UUID that already has a WebKit profile")
            try require(!FileManager.default.fileExists(atPath: configuration.database.path), "Seed SQLite file must be new")
            try require(!FileManager.default.fileExists(atPath: configuration.proof.path), "Seed ownership proof must be new")
            // Record removal permission only after proving that this identifier
            // has no existing profile, and before an interrupted creation.
            try configuration.identifier.uuidString.write(to: configuration.proof, atomically: true, encoding: .utf8)
        } else {
            try configuration.requireOwnershipProof()
            try require(identifiers.contains(configuration.identifier), "Previous process must have persisted its named WebKit store")
            try require(FileManager.default.fileExists(atPath: configuration.database.path), "Previous process must have saved its temporary SQLite session")
        }
        try await exercise(configuration)
    }

    @MainActor private static func exercise(_ configuration: Configuration) async throws {
        let websiteStore = WKWebsiteDataStore(forIdentifier: configuration.identifier)
        storeDuringTermination = websiteStore
        try require(websiteStore.isPersistent && websiteStore.identifier == configuration.identifier,
                    "Only the explicitly owned named WebKit store may be used")
        let core = CoreStore(databaseURL: configuration.database)
        let model = BrowserModel(store: core, websiteDataStore: websiteStore)
        await model.restore()
        defer { model.shutdown() }
        try require(model.storageError == nil, "Temporary browser session must restore successfully")

        if configuration.mode == "seed" {
            model.navigate(URL(string: configuration.base + "/login")!)
            try await ready(model, title: "Auth seeded")
            model.navigate(URL(string: configuration.base + "/account")!)
            try await ready(model, title: "Signed in")
            try await signedIn(model, store: websiteStore, requireSessionCookie: true)
            print("PASS: seeded a real HTTP-only durable cookie, unpromoted session cookie and localStorage")
        } else if configuration.mode == "verify" {
            // This navigation also bypasses any restored document contents.
            model.navigate(URL(string: configuration.base + "/account")!)
            try await ready(model, title: "Signed in")
            try await signedIn(model, store: websiteStore, requireSessionCookie: false)
            print("PASS: durable sign-in and localStorage survive a new process with the replacement helper")
            try await privateIsolation(configuration, regular: model, store: websiteStore)
            model.navigate(URL(string: configuration.base + "/logout")!)
            try await ready(model, title: "Signed out")
            // The logout response describes the authenticated request that
            // triggered it. Check expiry on the following real request.
            model.navigate(URL(string: configuration.base + "/account")!)
            try await ready(model, title: "Signed out")
            try await signedOut(model, store: websiteStore)
            print("PASS: explicit logout clears synthetic authentication without resurrection")
        } else {
            model.navigate(URL(string: configuration.base + "/account")!)
            try await ready(model, title: "Signed out")
            try await signedOut(model, store: websiteStore)
            print("PASS: a further fresh process remains signed out after logout")
        }

        weak var oldView: WKWebView?
        autoreleasepool { oldView = model.webView(for: model.activeID) }
        model.shutdown()
        _ = try await core.execute(["op": "snapshot"])
        try await wait("All regular views must be released before this process terminates") { oldView == nil }
        // A public WebKit read is a round trip, not an invented persistence
        // flush. Durability is established only by the following process.
        _ = await websiteStore.httpCookieStore.allCookies()
    }

    @MainActor private static func privateIsolation(_ configuration: Configuration, regular: BrowserModel,
                                                   store: WKWebsiteDataStore) async throws {
        let privateStore = WKWebsiteDataStore.nonPersistent()
        let privateModel = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: privateStore, isPrivate: true)
        await privateModel.restore()
        defer { privateModel.shutdown() }
        privateModel.navigate(URL(string: configuration.base + "/account")!)
        try await ready(privateModel, title: "Signed out")
        try require(privateModel.webView(for: privateModel.activeID)?.configuration.websiteDataStore === privateStore,
                    "Private child must use its own nonpersistent store")
        try await signedOut(privateModel, store: privateStore)
        weak var oldView: WKWebView?
        autoreleasepool { oldView = privateModel.webView(for: privateModel.activeID) }
        privateModel.shutdown()
        try await wait("Private child must release its view") { oldView == nil }
        try await signedIn(regular, store: store, requireSessionCookie: false)
        print("PASS: closing the isolated private child leaves regular sign-in intact")
    }

    @MainActor private static func signedIn(_ model: BrowserModel, store: WKWebsiteDataStore,
                                          requireSessionCookie: Bool) async throws {
        try require(model.webView(for: model.activeID)?.configuration.websiteDataStore === store,
                    "Signed-in pages must use the explicitly injected store")
        let state = try await accountState(model)
        try require(state["durable"] as? Bool == true && state["restricted"] as? Bool == false,
                    "Account requests must retain durable auth and cookie path boundaries")
        try require(state["readable"] as? String == "", "HTTP-only tokens must remain unavailable to page JavaScript")
        try require(state["local"] as? String == "local-fixture", "Site localStorage must survive process replacement")
        let cookies = await store.httpCookieStore.allCookies()
        guard let durable = cookies.first(where: { $0.name == "aer_auth_durable" }) else {
            throw TestFailure(description: "Durable HTTP-only authentication cookie missing")
        }
        try require(durable.isHTTPOnly && !durable.isSessionOnly && durable.expiresDate.map { $0 > Date() } == true,
                    "Durable cookie must retain its server-provided lifetime")
        let session = cookies.first { $0.name == "aer_auth_session" }
        if requireSessionCookie { try require(session != nil && state["session"] as? Bool == true, "Seed request must send its session cookie") }
        if let session {
            try require(session.isHTTPOnly && session.isSessionOnly && session.expiresDate == nil,
                        "Session authentication must never be promoted to an expiring durable cookie")
        }
        if !requireSessionCookie {
            print("INFO: WebKit session cookie after process restart: \(session == nil ? "absent" : "present, still session-only"); persistence is not forced")
        }
    }

    @MainActor private static func signedOut(_ model: BrowserModel, store: WKWebsiteDataStore) async throws {
        let state = try await accountState(model)
        try require(state["durable"] as? Bool == false && state["session"] as? Bool == false,
                    "Signed-out account requests must send no authentication cookies")
        try require(state["local"] is NSNull, "Logout/private browsing must not expose local sign-in state")
        let cookies = await store.httpCookieStore.allCookies()
        try require(!cookies.contains { ["aer_auth_durable", "aer_auth_session"].contains($0.name) },
                    "Expired authentication cookies must not remain in the store")
    }

    @MainActor private static func accountState(_ model: BrowserModel) async throws -> [String: Any] {
        guard let view = model.webView(for: model.activeID),
              let result = try await view.evaluateJavaScript("JSON.stringify({durable: authRequest.durable, session: authRequest.session, restricted: authRequest.restricted, readable: document.cookie, local: localStorage.getItem('aer-auth-local')})") as? String,
              let bytes = result.data(using: .utf8),
              let state = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            throw TestFailure(description: "Loopback authentication state missing")
        }
        return state
    }

    @MainActor private static func ready(_ model: BrowserModel, title: String) async throws {
        do {
            try await wait("Loopback page must be ready: " + title) {
                guard let view = model.webView(for: model.activeID) else { return false }
                return !view.isLoading && !model.loading && view.title == title
            }
        } catch {
            throw TestFailure(description: "Expected \(title), actual title=\(model.webView(for: model.activeID)?.title ?? "nil"), loading=\(model.loading), error=\(model.pageError ?? "none")")
        }
    }

    @MainActor private static func wait(_ message: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try require(condition(), message)
    }
}
