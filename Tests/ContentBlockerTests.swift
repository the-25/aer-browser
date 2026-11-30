import AppKit
import Foundation
import WebKit
import Darwin

/// Removing the block action must allow the loopback tracker to reach the server.
/// Removing third-party scope must break the first-party fixture. Broadening the
/// cosmetic selectors must hide ordinary article content. Dropping preparation
/// coalescing must invoke the rules supplier more than once.
@main struct ContentBlockerTests {
    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    guard CommandLine.arguments.count == 2, let port = Int(CommandLine.arguments[1]),
                          (1...65535).contains(port) else {
                        throw TestFailure(description: "A loopback fixture port is required")
                    }
                    try ruleBoundaries()
                    try await preparation()
                    try await networkAndCosmetics(port: port)
                    print("PASS: native content blocking, CSS, first-party scope, cache, coalescing and retry")
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private static func ruleBoundaries() throws {
        guard let page = URL(string: "https://example.org/"),
              let blocked = URL(string: "https://ads.doubleclick.net./icon"),
              let similar = URL(string: "https://doubleclick.net.example.org/icon"),
              let firstParty = URL(string: "https://doubleclick.net/") else {
            throw TestFailure(description: "Malformed favicon fixture URL")
        }
        try require(ContentBlocker.blocksIconRequest(blocked, pageURL: page),
                    "Native favicon fetching must reject a blocked host with a DNS root suffix")
        try require(!ContentBlocker.blocksIconRequest(similar, pageURL: page),
                    "Native favicon filtering must respect DNS-label boundaries")
        try require(!ContentBlocker.blocksIconRequest(firstParty.appendingPathComponent("favicon.ico"), pageURL: firstParty),
                    "A first-party favicon must remain available")
        let regex = try NSRegularExpression(pattern: ContentBlocker.networkFilter(for: "doubleclick.net"))
        for value in ["https://doubleclick.net/ads", "http://ads.doubleclick.net/script", "https://doubleclick.net:8443/"] {
            try require(regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil,
                        "A blocked host and its real subdomains must match: \(value)")
        }
        for value in ["https://doubleclick.net.example.net/", "https://notdoubleclick.net/", "https://example.net/doubleclick.net/"] {
            try require(regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) == nil,
                        "A hostname suffix or path must not match a blocked domain: \(value)")
        }
        let json = try ContentBlocker.ruleJSON()
        let rules = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]]
        try require(rules?.filter { ($0["action"] as? [String: String])?["type"] == "block" }.count == 44,
                    "The bundled initial ruleset must contain the reviewed 44 network domains")
        let cosmeticDomains = rules?.flatMap { ($0["trigger"] as? [String: Any])?["if-domain"] as? [String] ?? [] } ?? []
        try require(!cosmeticDomains.isEmpty && cosmeticDomains.allSatisfy { !$0.hasPrefix("*") || $0.hasPrefix("*.") },
                    "Site-specific cosmetics must use an exact hostname or a boundary-delimited subdomain wildcard")
    }

    @MainActor private static func preparation() async throws {
        let directory = try temporaryDirectory("cache")
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundled = ContentBlocker(storeURL: directory.appendingPathComponent("bundled", isDirectory: true))
        let bundledList = try await bundled.prepare()
        try require(!bundledList.identifier.isEmpty, "The complete bundled production rules must compile in native WebKit")
        var builds = 0
        let engine = ContentBlocker(storeURL: directory, identifier: "fixture-cache-v1") {
            builds += 1
            return try ContentBlocker.ruleJSON(blockedDomains: ["localhost"])
        }
        async let first = engine.prepare()
        async let second = engine.prepare()
        let (a, b) = try await (first, second)
        try require(a === b && builds == 1,
                    "Concurrent pages must share one compilation and the same prepared native list")
        let cached = try await engine.prepare()
        try require(cached === a && builds == 1, "A prepared engine must retain its working list")

        let reopened = ContentBlocker(storeURL: directory, identifier: "fixture-cache-v1") {
            throw TestFailure(description: "An existing versioned list must load without rebuilding rules")
        }
        let restored = try await reopened.prepare()
        try require(restored.identifier == "fixture-cache-v1", "A new engine must reuse the compiled on-disk version")

        let retryDirectory = try temporaryDirectory("retry")
        defer { try? FileManager.default.removeItem(at: retryDirectory) }
        var attempts = 0
        let retrying = ContentBlocker(storeURL: retryDirectory, identifier: "fixture-retry-v1") {
            attempts += 1
            return attempts == 1 ? "not valid JSON" : try ContentBlocker.ruleJSON(blockedDomains: ["localhost"])
        }
        do {
            _ = try await retrying.prepare()
            throw TestFailure(description: "Invalid rule JSON must report native compilation failure")
        } catch is TestFailure { throw TestFailure(description: "Invalid rule JSON unexpectedly compiled") }
        catch { }
        let retried = try await retrying.prepare()
        try require(attempts == 2 && retried.identifier == "fixture-retry-v1",
                    "A compilation failure must clear in-flight work and allow a later retry")
    }

    @MainActor private static func networkAndCosmetics(port: Int) async throws {
        let directory = try temporaryDirectory("network")
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = ContentBlocker(storeURL: directory, identifier: "fixture-network-v1") {
            try ContentBlocker.ruleJSON(blockedDomains: ["localhost"])
        }
        let list = try await engine.prepare()
        let window = NSWindow(contentRect: CGRect(x: 50, y: 50, width: 700, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(list)
        let view = WKWebView(frame: window.contentView?.bounds ?? .zero, configuration: configuration)
        window.contentView = view
        window.orderFront(nil)
        let blockedToken = UUID().uuidString
        try await load(view, url: fixtureURL(host: "127.0.0.1", port: port, token: blockedToken))
        try require(!view.configuration.websiteDataStore.isPersistent, "Network fixtures must use a temporary WebKit session")
        let blocked = try await state(view)
        try require(blocked["tracker"] as? Bool == false && blocked["ordinaryScript"] as? Bool == true,
                    "Native WebKit rules must stop the third-party script while preserving the ordinary script")
        try require(blocked["adDisplay"] as? String == "none" && blocked["articleDisplay"] as? String != "none" &&
                    blocked["ordinaryAdWordDisplay"] as? String != "none",
                    "Cosmetic rules must hide an exact ad-slot class and retain ordinary article and class-name substrings")
        let blockedRequests = try await requests(port: port, token: blockedToken)
        try require(blockedRequests["tracker"] == 0 && blockedRequests["ordinary"] == 1,
                    "The blocked tracker must never reach the actual loopback HTTP server")

        let firstPartyToken = UUID().uuidString
        try await load(view, url: fixtureURL(host: "localhost", port: port, token: firstPartyToken))
        let firstParty = try await state(view)
        try require(firstParty["tracker"] as? Bool == true,
                    "A listed domain's first-party script must remain available")
        let firstPartyRequests = try await requests(port: port, token: firstPartyToken)
        try require(firstPartyRequests["tracker"] == 1, "First-party preservation must be visible at the server")

        view.configuration.userContentController.remove(list)
        let exemptToken = UUID().uuidString
        try await load(view, url: fixtureURL(host: "127.0.0.1", port: port, token: exemptToken))
        let exempt = try await state(view)
        let exemptRequests = try await requests(port: port, token: exemptToken)
        try require(exempt["tracker"] as? Bool == true && exempt["adDisplay"] as? String != "none" &&
                    exemptRequests["tracker"] == 1,
                    "Removing this engine's native list must restore both network and cosmetic content on an exempt page")
    }

    private static func temporaryDirectory(_ suffix: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("aer-content-blocker-\(suffix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func fixtureURL(host: String, port: Int, token: String) throws -> URL {
        guard let url = URL(string: "http://\(host):\(port)/fixture?token=\(token)") else {
            throw TestFailure(description: "Could not construct the loopback URL")
        }
        return url
    }

    @MainActor private static func load(_ view: WKWebView, url: URL) async throws {
        view.load(URLRequest(url: url))
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if !view.isLoading, view.url == url,
               (try? await view.evaluateJavaScript("window.fixtureComplete === true")) as? Bool == true { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw TestFailure(description: "The loopback document did not finish: \(url)")
    }

    @MainActor private static func state(_ view: WKWebView) async throws -> [String: Any] {
        guard let state = try await view.evaluateJavaScript("""
            ({tracker: window.trackerLoaded === true, ordinaryScript: window.ordinaryLoaded === true,
              adDisplay: getComputedStyle(document.getElementById('ad')).display,
              articleDisplay: getComputedStyle(document.getElementById('article')).display,
              ordinaryAdWordDisplay: getComputedStyle(document.getElementById('ordinary-ad-word')).display})
            """) as? [String: Any] else { throw TestFailure(description: "The fixture must return its real document state") }
        return state
    }

    private static func requests(port: Int, token: String) async throws -> [String: Int] {
        guard let url = URL(string: "http://127.0.0.1:\(port)/requests?token=\(token)") else {
            throw TestFailure(description: "Could not construct the request log URL")
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, _) = try await session.data(from: url)
        return try JSONDecoder().decode([String: Int].self, from: data)
    }
}
