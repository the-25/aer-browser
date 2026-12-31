import AppKit
import WebKit

@main @MainActor enum PeekContentBlockingTests {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                guard CommandLine.arguments.count == 3,
                      let exempt = Int(CommandLine.arguments[1]), let protected = Int(CommandLine.arguments[2]),
                      exempt != protected else { throw TestFailure(description: "Expected two loopback ports") }
                for isPrivate in [false, true] {
                    for (source, target) in [(exempt, protected), (protected, exempt)] {
                        try await check(source: source, target: target, exempt: exempt, isPrivate: isPrivate)
                    }
                }
                app.terminate(nil)
            } catch { reportTestFailure(error) }
        }
        app.run()
    }

    private static func check(source: Int, target: Int, exempt: Int, isPrivate: Bool) async throws {
        let engine = ContentBlocker.temporary { try ContentBlocker.ruleJSON(blockedDomains: ["localhost"]) }
        let model = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent(),
                                 isPrivate: isPrivate, contentBlocker: engine)
        defer { model.shutdown() }
        model.preferences.blockAds = true
        model.preferences.adBlockExceptions = ["http://127.0.0.1:\(exempt)"]
        let label = "Peek private=\(isPrivate) sourceExempt=\(source == exempt)"
        let requests = URLSession(configuration: .ephemeral)
        defer { requests.invalidateAndCancel() }

        func url(_ port: Int, _ path: String, _ token: String) throws -> URL {
            guard let url = URL(string: "http://127.0.0.1:\(port)/\(path)?token=\(token)") else {
                throw TestFailure(description: "Invalid loopback URL")
            }
            return url
        }
        let initial = UUID().uuidString
        let first = try url(source, "fixture", initial)
        model.linkPeekURL = first
        let session = LinkPeekSession(url: first)
        defer { session.stop() }
        session.start(model: model)

        func counts(_ port: Int, _ token: String) async throws -> [String: Int] {
            let (data, _) = try await requests.data(from: url(port, "requests", token))
            return try JSONDecoder().decode([String: Int].self, from: data)
        }

        func verify(_ port: Int, _ token: String, _ step: String) async throws {
            let expected = try url(port, "fixture", token)
            let context = "\(label) \(step)"
            let deadline = ContinuousClock.now + .seconds(8)
            while session.destination != expected || session.loading || session.view.isLoading {
                guard !session.failed && ContinuousClock.now < deadline else {
                    throw TestFailure(description: "\(context) failed to reach \(expected), current \(session.destination)")
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            let state = try await session.view.evaluateJavaScript("""
                ({loaded: window.fixtureComplete === true && window.ordinaryLoaded === true,
                  hidden: getComputedStyle(document.getElementById('ad')).display === 'none',
                  tracker: window.trackerLoaded === true})
                """) as? [String: Bool]
            let counts = try await counts(port, token)
            let shouldBlock = port != exempt
            try require(!session.failed && state?["loaded"] == true && (counts["ordinary"] ?? 0) > 0,
                        "\(context) missing ordinary script")
            try require(state?["hidden"] == shouldBlock && state?["tracker"] == !shouldBlock &&
                        (counts["tracker"] == 0) == shouldBlock,
                        "\(context) expected blocking=\(shouldBlock), document \(String(describing: state)), requests \(counts)")
        }
        func click(_ destination: URL) async throws {
            _ = try await session.view.callAsyncJavaScript("""
                const link = document.createElement('a');
                link.href = destination;
                document.body.append(link);
                link.click();
                """, arguments: ["destination": destination.absoluteString], in: nil, contentWorld: .page)
        }

        try await verify(source, initial, "initial")
        for redirect in [false, true] {
            let token = UUID().uuidString
            let step = redirect ? "HTTP 302" : "link"
            let destination = try url(redirect ? source : target, redirect ? "redirect" : "fixture", token)
            try await click(destination)
            try await verify(target, token, step)
            try require(session.canGoBack, "\(label) missing history after \(step)")
            session.view.goBack()
            try await verify(source, initial, "back after \(step)")
        }
        // The destination has not answered yet. The original document must
        // keep its network policy both now and after the provisional failure.
        let pending = UUID().uuidString
        try await click(url(target, "pending", pending))
        let deadline = ContinuousClock.now + .seconds(8)
        while try await counts(target, pending)["pending"] == 0 {
            try require(ContinuousClock.now < deadline, "\(label) missing provisional request")
            try await Task.sleep(for: .milliseconds(25))
        }
        for step in ["pending", "aborted"] {
            let token = UUID().uuidString
            let loaded = try await session.view.callAsyncJavaScript("""
                async function probe(url) {
                    try {
                        await fetch(url, {mode: 'no-cors', keepalive: true});
                        return true;
                    } catch { return false; }
                }
                return [await probe('/ordinary.js?token=' + token), await probe(tracker)];
                """, arguments: ["token": token, "tracker": "http://localhost:\(source)/tracker.js?token=\(token)"],
                in: nil, contentWorld: .page) as? [Bool]
            let hits = try await counts(source, token)
            try require(loaded == [true, source == exempt] && hits["ordinary"] == 1 &&
                        hits["tracker"] == (source == exempt ? 1 : 0),
                        "\(label) \(step) document probes \(String(describing: loaded)), requests \(hits)")
            if step == "pending" {
                try require(session.loading && !session.failed, "\(label) provisional load ended early")
                _ = try await requests.data(from: url(target, "release", pending))
                while !session.failed {
                    try require(ContinuousClock.now < deadline, "\(label) abort was not reported")
                    try await Task.sleep(for: .milliseconds(25))
                }
            }
        }
        print("PASS: \(label) links, redirects, back, pending load, abort, cosmetic and network rules")
    }
}
