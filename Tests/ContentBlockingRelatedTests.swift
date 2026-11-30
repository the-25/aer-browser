import AppKit
import Foundation
import WebKit

@MainActor
func checkRelatedContentBlocking(port: Int, folder: URL) async throws {
    let engine = ContentBlocker(storeURL: folder.appendingPathComponent("related-rules"), identifier: "related-v1") {
        try ContentBlocker.ruleJSON(blockedDomains: ["localhost"])
    }
    let model = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent(), contentBlocker: engine)
    await model.restore()
    defer { model.shutdown() }

    let origin = "http://127.0.0.1:\(port)"
    let openerToken = UUID().uuidString
    guard let openerURL = URL(string: origin + "/fixture?token=" + openerToken) else {
        throw TestFailure(description: "Related content-blocking opener URL must be valid")
    }
    model.navigate(openerURL)
    let openerID = model.activeID
    guard let opener = model.webView(for: openerID) else {
        throw TestFailure(description: "Related content-blocking opener must have a native view")
    }
    opener.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
    let window = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 700, height: 500),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = opener
    window.orderFront(nil)
    defer { window.contentView = nil; window.close() }
    try await relatedBlockingReady(opener, token: nil, tracker: false, context: "Protected opener")

    for exempt in [false, true] {
        model.setContentBlockingEnabled(!exempt, forOrigin: origin)
        try require(model.preferences.blockAds && model.isContentBlockingEnabled(forOrigin: origin) == !exempt,
                    "Related fixture must change only the opener's exact-origin exception")
        for kind in ["about", "blob"] {
            let token = UUID().uuidString
            let tokenLiteral = try relatedBlockingLiteral(token)
            let html = """
                <!doctype html><html><head><title>Related blocking fixture</title>
                <script src="http://localhost:\(port)/tracker.js?token=\(token)"></script>
                </head><body>Related document
                <script>window.relatedFixtureToken = \(tokenLiteral);</script></body></html>
                """
            let htmlLiteral = try relatedBlockingLiteral(html)
            let nameLiteral = try relatedBlockingLiteral("aerRelated-" + token)
            let script: String
            if kind == "about" {
                script = """
                    (() => {
                        const popup = window.open('about:blank', \(nameLiteral));
                        if (!popup) return false;
                        window.__aerRelatedPopup = popup;
                        popup.document.open();
                        popup.document.write(\(htmlLiteral));
                        popup.document.close();
                        return true;
                    })()
                    """
            } else {
                script = """
                    (() => {
                        const url = URL.createObjectURL(new Blob([\(htmlLiteral)], {type: 'text/html'}));
                        window.__aerRelatedBlobURL = url;
                        const popup = window.open(url, \(nameLiteral));
                        if (!popup) { URL.revokeObjectURL(url); return false; }
                        window.__aerRelatedPopup = popup;
                        return true;
                    })()
                    """
            }
            let oldCount = model.pages.count
            let opened = try await opener.evaluateJavaScript(script) as? Bool
            try require(opened == true, "The \(kind) fixture must create its related popup")
            let deadline = ContinuousClock.now + .seconds(12)
            while (model.activeID == openerID || model.pages.count != oldCount + 1) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(15))
            }
            let popupID = model.activeID
            guard popupID != openerID, model.pages.count == oldCount + 1,
                  let popup = model.webView(for: popupID) else {
                throw TestFailure(description: "The \(kind) fixture must register exactly one related native view")
            }
            window.contentView = popup
            let context = "\(exempt ? "Exempt" : "Protected") opener's \(kind) popup"
            try await relatedBlockingReady(popup, token: token, tracker: exempt, context: context)
            let actualOrigin = try await popup.evaluateJavaScript("window.location.origin") as? String
            if kind == "blob" {
                try require(actualOrigin == origin, "A blob popup must retain its creator's exact origin")
            } else {
                let canReadOpener = try await popup.evaluateJavaScript("window.opener.location.origin") as? String
                try require(canReadOpener == origin, "An about:blank popup must retain same-origin access to its opener")
            }
            let count = try await relatedBlockingTrackerRequests(port: port, token: token)
            try require(count == (exempt ? 1 : 0),
                        "\(context) must \(exempt ? "allow" : "block") the real tracker request; received \(count)")
            window.contentView = opener
            model.closePage(popupID)
            model.activatePage(openerID)
            _ = try await opener.evaluateJavaScript("""
                if (window.__aerRelatedBlobURL) URL.revokeObjectURL(window.__aerRelatedBlobURL);
                window.__aerRelatedBlobURL = null;
                window.__aerRelatedPopup = null;
                true;
                """)
        }
    }
    print("PASS: protected and exempt origins carry their policy into related about:blank and blob popups")
}

@MainActor
private func relatedBlockingReady(_ view: WKWebView, token: String?, tracker: Bool, context: String) async throws {
    let documentReady: String
    if let token { documentReady = "window.relatedFixtureToken === \(try relatedBlockingLiteral(token))" }
    else { documentReady = "window.fixtureComplete === true" }
    let deadline = ContinuousClock.now + .seconds(12)
    while ContinuousClock.now < deadline {
        if !view.isLoading,
           (try? await view.evaluateJavaScript(documentReady)) as? Bool == true {
            let loaded = try await view.evaluateJavaScript("window.trackerLoaded === true") as? Bool
            try require(loaded == tracker, "\(context) must finish with tracker=\(tracker); received \(String(describing: loaded))")
            return
        }
        try await Task.sleep(for: .milliseconds(15))
    }
    throw TestFailure(description: "\(context) must finish its generated document with tracker=\(tracker)")
}

private func relatedBlockingLiteral(_ value: String) throws -> String {
    let data = try JSONEncoder().encode(value)
    guard let literal = String(data: data, encoding: .utf8) else {
        throw TestFailure(description: "Related fixture JavaScript string must encode as UTF-8")
    }
    return literal
}

private func relatedBlockingTrackerRequests(port: Int, token: String) async throws -> Int {
    guard let url = URL(string: "http://127.0.0.1:\(port)/requests?token=" + token) else {
        throw TestFailure(description: "Related fixture request-log URL must be valid")
    }
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let (data, _) = try await session.data(from: url)
    let counts = try JSONDecoder().decode([String: Int].self, from: data)
    guard let count = counts["tracker"] else {
        throw TestFailure(description: "Related fixture request log must contain a tracker count")
    }
    return count
}
