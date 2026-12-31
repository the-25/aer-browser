import AppKit
import Foundation
import SQLite3
import WebKit
import Darwin

@main struct WebNavigationTests {
    @MainActor static func main() async {
        do { try await run() }
        catch {
            FileHandle.standardError.write(Data("FAIL: \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    @MainActor static func run() async throws {
        guard (2...3).contains(CommandLine.arguments.count), let port = Int(CommandLine.arguments[1]), (1...65535).contains(port) else {
            throw testError("navigation test requires fixture port in 1...65535")
        }
        _ = NSApplication.shared
        for (code, text) in [(NSURLErrorTimedOut, "too long"), (NSURLErrorNotConnectedToInternet, "offline"),
                             (NSURLErrorCannotFindHost, "DNS"), (NSURLErrorDNSLookupFailed, "DNS"),
                             (NSURLErrorCannotConnectToHost, "connect"), (NSURLErrorServerCertificateUntrusted, "secure"),
                             (NSURLErrorHTTPTooManyRedirects, "redirected")] {
            let localized = NSError(domain: NSURLErrorDomain, code: code, userInfo: [NSLocalizedDescriptionKey: "System-language message"])
            try require(WebPage.navigationFailureMessage(for: localized).contains(text), "Browser network status uses the selected English copy")
        }
        try require(WebPage.navigationFailureMessage(for: NSError(domain: "Other", code: 1, userInfo: [NSLocalizedDescriptionKey: "Private diagnostic text"])) == "Couldn't load this page. Check the address or try again.",
                    "Unknown errors must not expose localized system diagnostic text in browser chrome")
        try await checkDNSRecovery()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-web-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let coreStore = CoreStore(databaseURL: folder.appendingPathComponent("test.sqlite3"))
        let model = BrowserModel(store: coreStore,
                                 websiteDataStore: .nonPersistent())
        await model.restore()
        if CommandLine.arguments.count == 3 {
            switch CommandLine.arguments[2] {
            case "--retry": try await checkFailedNavigationRetry(model, store: coreStore, port: port)
            case "--popup": try await checkPopupPost(model, port: port)
            case "--popup-window": try await checkPopupWindow(model, port: port)
            case "--same-document": try await checkSameDocumentURL(model, port: port)
            default: throw testError("Unknown navigation regression check")
            }
            return
        }
        let url = try fixtureURL(port, path: "/post")
        model.navigate(url)
        guard let view = model.webView(for: model.activeID) else { throw testError("HTTP navigation did not create a WebView") }
        try await waitForTitle("GET result", view)
        try await checkSupersededDNSRetry(model, view: view, url: url)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = Data("q=test".utf8)
        view.load(request)
        try await waitForTitle("POST result 1", view)
        model.reloadOrStop()
        try await waitForTitle("POST result 2", view)
        try require(model.webView(for: model.activeID) === view, "refresh retains WebView identity")
        print("PASS: native WebKit HTTP navigation and POST-preserving refresh")
        // Hold a real writer transaction so a page callback arrives during an
        // import, then reject that import with an SQL trigger. The browser must
        // flush the deferred title update on the failure path as well.
        _ = try await coreStore.execute(["op": "snapshot"])
        var writer: OpaquePointer?
        try require(sqlite3_open(folder.appendingPathComponent("test.sqlite3").path, &writer) == SQLITE_OK, "Open the fixture writer")
        defer { sqlite3_close(writer) }
        try require(sqlite3_exec(writer, "BEGIN IMMEDIATE; CREATE TRIGGER reject_fixture_import BEFORE INSERT ON visits WHEN NEW.url = 'https://import-failure.example/' BEGIN SELECT RAISE(ABORT, 'fixture import rejected'); END;", nil, nil, nil) == SQLITE_OK, "Hold the writer and install the rejection trigger")
        let pendingImport = Task { try await model.importBrowserData(BrowserImportPayload(browser: .safari,
            history: [ImportedVisit(title: "Fixture", url: "https://import-failure.example/", visitedAt: 1_700_000_000)], sites: [])) }
        while !model.dataImportBusy { await Task.yield() }
        _ = try await view.evaluateJavaScript("document.title = 'Title changed during import'")
        try await waitForTitle("Title changed during import", view)
        model.webStateChanged(model.activeID)
        try require(model.dataImportBusy && model.hasUnsavedSession &&
                    model.pages.first(where: { $0.id == model.activeID })?.title == "Title changed during import",
                    "The live document title must be dirty while the fixture import still owns the transaction")
        // A title save is normally coalesced; explicitly request it while the
        // writer is held so this test exercises the *deferred* save path,
        // rather than racing the 500ms timer against the fixture's COMMIT.
        model.retrySessionSaving()
        try require(sqlite3_exec(writer, "COMMIT", nil, nil, nil) == SQLITE_OK, "Release the fixture writer")
        do { try await pendingImport.value; throw testError("The fixture import must fail") }
        catch is CoreStoreError { }
        let deadline = ContinuousClock.now + .seconds(4)
        var persistedTitle: String?
        repeat {
            let metadataAfterFailure = try await coreStore.execute(["op": "snapshot"])
            persistedTitle = metadataAfterFailure.pages.first { $0.id == model.activeID }?.title
            if persistedTitle == "Title changed during import" || model.sessionSaveError != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        try require(persistedTitle == "Title changed during import" && !model.dataImportBusy && model.sessionSaveError == nil,
                    "A failed import must flush deferred live-page metadata; persisted=\(persistedTitle ?? "none"), error=\(model.sessionSaveError ?? "none")")
        try require(sqlite3_exec(writer, "DROP TRIGGER reject_fixture_import", nil, nil, nil) == SQLITE_OK, "Remove the fixture trigger")
        print("PASS: live-page metadata persists when a concurrent import fails")
        let userAgent = try await view.evaluateJavaScript("navigator.userAgent") as? String ?? ""
        print("OBSERVED: WebKit user agent: \(userAgent)")
        try require(userAgent.contains("Safari/") && userAgent.contains("aer/"),
                     "Sites receive a desktop WebKit-compatible browser identity")
        model.navigate(try fixtureURL(port, path: "/appearance"))
        try await waitForTitle("Appearance result", view)
        _ = try await view.evaluateJavaScript("document.body.dataset.themeProbe = 'alive'")
        var legacyPreferences = model.preferences
        legacyPreferences.theme = "dark"
        model.updatePreferences(legacyPreferences)
        try require(view.appearance?.name == .darkAqua, "Dark must reach the live page before the next UI update")
        try await waitForJavaScript("getComputedStyle(document.body).backgroundColor", expected: "rgb(20, 20, 20)", view)
        legacyPreferences.theme = "light"
        model.updatePreferences(legacyPreferences)
        try require(view.appearance?.name == .aqua && model.webView(for: model.activeID) === view,
                    "Light must reach the same live page synchronously")
        try await waitForJavaScript("getComputedStyle(document.body).backgroundColor", expected: "rgb(245, 245, 245)", view)
        let themeProbe = try await view.evaluateJavaScript("document.body.dataset.themeProbe") as? String
        try require(themeProbe == "alive", "Changing theme must retain the live document")
        print("PASS: appearance changes reach site CSS without reloading the document")
        try await waitForIcon(model)
        print("PASS: same-origin favicon reaches the page without a third-party proxy")
        model.navigate(try fixtureURL(port, path: "/bounded-icons"))
        try await waitForTitle("Bounded icon result", view)
        try await waitForIcon(model)
        model.navigate(try fixtureURL(port, path: "/private-icons"))
        try await waitForTitle("Private icon result", view)
        try await waitForIcon(model)
        model.navigate(try fixtureURL(port, path: "/cdn-icons"))
        try await waitForTitle("CDN icon result", view)
        try await waitForIcon(model, expectedSize: 24)
        let requestsURL = try fixtureURL(port, path: "/requests")
        let (data, _) = try await URLSession.shared.data(from: requestsURL)
        let requests = try JSONDecoder().decode(NavigationRequests.self, from: data)
        let paths = requests.paths
        try require(paths.contains("/oversize.png") && paths.contains("/huge.png"), "oversized icon fixtures were exercised")
        try require(paths.contains("/redirect-icon.png"), "favicon redirect policy was exercised")
        try require(!paths.contains("/foreign-icon.png"), "favicon fetching must not send requests to another origin")
        try require(!paths.contains("/never-icon.png"), "favicon fetching must not exceed two declared icons plus a fallback")
        try require(!requests.cdnCookies.isEmpty && requests.cdnCookies.allSatisfy { $0.isEmpty }, "page cookies must not be sent to a declared CDN icon")
        print("PASS: bounded icons, fallbacks, restricted redirects, and declared CDN icons without page cookies")
        model.navigate(try fixtureURL(port, path: "/early-icons"))
        var earlyIconFound = false
        for _ in 0..<30 {
            if view.title == "Early icon result", model.pageIcons[model.activeID]?.size == NSSize(width: 24, height: 24) {
                earlyIconFound = true
                break
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try require(earlyIconFound && view.isLoading, "A stalled subresource must not delay the real favicon until navigation finishes")
        let visibleText = try await view.evaluateJavaScript("document.body.innerText") as? String ?? ""
        try require(visibleText.contains("Early icon result"), "The delayed-resource fixture has a usable document")
        print("OBSERVED: usable document, WebKit loading=\(view.isLoading), progress=\(view.estimatedProgress), chrome loading=\(model.loading)")
        try require(!model.loading, "A usable document must clear loading chrome while its subresource continues loading")
        try require(model.progress == 1, "Main-document progress completes when its DOM is ready")
        try await waitForJavaScript("String(document.querySelector('img').complete)", expected: "true", view)
        print("PASS: document-ready chrome and favicon complete while the real subresource finishes normally")
        model.navigate(try fixtureURL(port, path: "/history-icons"))
        try await waitForTitle("History icon result", view)
        try await waitForJavaScript("location.pathname", expected: "/history-current", view)
        try await waitForIcon(model, expectedSize: 24)
        print("PASS: same-document URL changes preserve the pending real favicon")
        try await checkLoadingLifecycle(model, view: view, port: port)
        try await checkFailedNavigationRetry(model, store: coreStore, port: port)
        try await checkPopupPost(model, port: port)
        try await checkPopupWindow(model, port: port)
        try await checkSameDocumentURL(model, port: port)
        try await checkReturningToPinnedAddress(model, store: coreStore, port: port)
    }

    @MainActor static func checkReturningToPinnedAddress(_ model: BrowserModel, store: CoreStore, port: Int) async throws {
        let origin = try fixtureURL(port, path: "/post")
        let destination = try fixtureURL(port, path: "/appearance")
        model.newPage()
        let pinID = model.activeID
        model.navigate(origin)
        guard let view = model.webView(for: pinID) else { throw testError("Pin fixture needs a live WebView") }
        try await waitForTitle("GET result", view)
        model.togglePagePin(pinID)
        try require(model.activePage?.pinnedURL == origin.absoluteString && !model.canReturnPinnedTab(pinID),
                    "Pinning remembers the current address and does not offer to return there")
        model.navigate(destination)
        try await waitForTitle("Appearance result", view)
        try require(model.canReturnPinnedTab(pinID), "A navigated pin exposes the return command")
        model.returnPinnedTab(pinID)
        try await waitForTitle("GET result", view)
        try require(view.url == origin && model.webView(for: pinID) === view &&
                    model.activePage?.pinned == true && !model.canReturnPinnedTab(pinID),
                    "Returning must navigate the existing pinned view without changing the selection")

        model.navigate(destination)
        try await waitForTitle("Appearance result", view)
        model.newPage()
        let activeID = model.activeID
        await model.prepareSessionForClosing()
        model.shutdown()
        let restored = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        defer { restored.shutdown() }
        await restored.restore()
        try require(restored.activeID == activeID && restored.canReturnPinnedTab(pinID) &&
                    restored.webView(for: pinID) == nil, "Restore must retain the changed pin and its original address without loading it")
        restored.returnPinnedTab(pinID)
        try require(restored.activeID == activeID && restored.webView(for: pinID) == nil &&
                    restored.pages.first { $0.id == pinID }?.url == origin.absoluteString,
                    "Returning an unloaded pin must leave it unloaded and keep the active tab")
        let snapshot = try await store.execute(["op": "snapshot"])
        try require(snapshot.pages.first { $0.id == pinID }?.pinnedURL == origin.absoluteString &&
                    !restored.canReturnPinnedTab(pinID), "The reset pin still remembers its origin after saving")
        restored.togglePagePin(pinID)
        try require(restored.pages.first { $0.id == pinID }?.pinnedURL == nil,
                    "Unpinning forgets the old address")
        print("PASS: return a pinned tab to its original address, retain the native view and restore unloaded pins")
    }

    @MainActor static func checkDNSRecovery() async throws {
        for code in [NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed] {
            try require(WebPage.allowsDNSRetry(NSError(domain: NSURLErrorDomain, code: code), provisional: true, canReload: true), "Recognize DNS failure")
            try require(!WebPage.allowsDNSRetry(NSError(domain: "Other", code: code), provisional: true, canReload: true), "Require URL error domain")
        }
        let failure = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost)
        try require(!WebPage.allowsDNSRetry(failure, provisional: true, canReload: false), "Do not retry a submitted form")
        try require(!WebPage.allowsDNSRetry(failure, provisional: false, canReload: true), "Require a provisional failure")
        try require(!WebPage.allowsDNSRetry(failure, provisional: true, canReload: true, isRetry: true),
                    "A DNS retry that fails after a redirect must not start a second retry")
        for code in [NSURLErrorCannotConnectToHost, NSURLErrorTimedOut, NSURLErrorServerCertificateUntrusted,
                     NSURLErrorNotConnectedToInternet, NSURLErrorCancelled] {
            try require(!WebPage.allowsDNSRetry(NSError(domain: NSURLErrorDomain, code: code), provisional: true, canReload: true), "Keep non-DNS errors separate")
        }
        for input in ["http://example.org", "https://user@example.org", "https://example.org:1234",
                      "https://localhost", "https://printer.local", "https://office.internal", "https://127.0.0.1",
                      "https://192.168.1.1", "https://[::1]", "https://host.onion", "https://host.local."] {
            try require(DNSRecovery.candidate(URL(string: input)) == nil, "Unsafe retry destination: " + input)
        }
        let host = DNSRecovery.candidate(URL(string: "https://Example.org:443/path?token=secret#part"))
        try require(host == "example.org", "Only the normalized hostname may reach the resolver")
        let hosts: Set<String> = ["example.org"]
        try require(DNSRecovery.connectHost("CONNECT example.org:443 HTTP/1.1", allowed: hosts) == "example.org",
                    "Allow an exact HTTPS authority")
        for line in ["CONNECT img.example.org:443 HTTP/1.1", "CONNECT example.org:8080 HTTP/1.1",
                     "CONNECT example.org.evil:443 HTTP/1.1", "GET / HTTP/1.1"] {
            try require(DNSRecovery.connectHost(line, allowed: hosts) == nil, "Reject unselected destination")
        }
        let store = WKWebsiteDataStore.nonPersistent()
        let other = WKWebsiteDataStore.nonPersistent()
        let recovery = DNSRecovery(store: store)
        defer { recovery.stop() }
        try await recovery.prepare()
        try require(store.proxyConfigurations.isEmpty, "Starting the listener alone cannot route requests")
        if recovery.canEnable("example.org") {
            try recovery.enable("example.org")
            try recovery.enable("example.org") // Another tab may already be waiting on the same listener.
            try require(store.proxyConfigurations.count == 1 &&
                        Set(store.proxyConfigurations[0].matchDomains) == ["example.org", "www.example.org"],
                        "Scope the retry to the selected site and its www address")
            try require(!recovery.canEnable("example.org") && other.proxyConfigurations.isEmpty,
                        "No repeated automatic retry or access from another profile")
            recovery.stop()
            try require(store.proxyConfigurations.isEmpty, "Closing the session restores normal routing")
        }
        print("PASS: DNS retry classification, hostname filtering and WebKit session isolation")
    }

    @MainActor static func checkSupersededDNSRetry(_ model: BrowserModel, view: WKWebView, url: URL) async throws {
        guard let page = view.navigationDelegate as? WebPage, let failed = URL(string: "https://example.org/") else {
            throw testError("DNS retry fixture needs a live tab")
        }
        let store = view.configuration.websiteDataStore
        let allowed = DNSRecovery(store: store).canEnable("example.org")
        guard let navigation = view.load(URLRequest(url: url)) else { throw testError("Missing local navigation") }
        page.webView(view, didStartProvisionalNavigation: navigation)
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost,
                            userInfo: [NSURLErrorFailingURLErrorKey: failed])
        page.webView(view, didFailProvisionalNavigation: navigation, withError: error)
        let scheduled = model.loading && model.pageError == nil
        // Supersede synchronously, before the task can route a request outside the fixture.
        model.navigate(url)
        try require(scheduled == allowed, "Automatic retry must respect the system proxy")
        try await waitForReadyDocument("GET result", model: model, view: view)
        try require(store.proxyConfigurations.isEmpty && model.pageError == nil && view.url == url,
                    "A later navigation must invalidate the queued DNS retry")
        print("PASS: a new navigation cancels a queued DNS retry without changing routes")
    }

    @MainActor static func checkFailedNavigationRetry(_ model: BrowserModel, store: CoreStore, port: Int) async throws {
        _ = try await URLSession.shared.data(from: fixtureURL(port, path: "/retry-control?allow=false"))
        model.navigate(try fixtureURL(port, path: "/post"))
        guard let view = model.webView(for: model.activeID) else { throw testError("Retry fixture needs a live WebView") }
        try await waitForTitle("GET result", view)
        let destination = try fixtureURL(port, path: "/retry-destination")
        model.navigate(destination)
        for _ in 0..<100 {
            if model.pageError != nil && !model.loading { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        try require(model.pageError != nil && !model.loading, "The replacement navigation must fail before Retry")
        try require(view.configuration.websiteDataStore.proxyConfigurations.isEmpty,
                    "Transport failures must not activate encrypted DNS")
        try require(model.activePage?.url == destination.absoluteString,
                    "A failed replacement must retain its destination instead of the previous committed URL")
        let snapshot = try await store.execute(["op": "snapshot"])
        try require(snapshot.pages.first { $0.id == model.activeID }?.url == destination.absoluteString,
                    "The failed destination must also survive session persistence")
        _ = try await URLSession.shared.data(from: fixtureURL(port, path: "/retry-control?allow=true"))
        model.reloadOrStop()
        try await waitForTitle("Retry recovered result", view)
        try require(view.url == destination && model.pageError == nil,
                    "Retry must request the failed destination and clear its error when it recovers")
        print("PASS: failed replacement destination persists and Retry opens the recovered destination")
    }

    @MainActor static func checkPopupPost(_ model: BrowserModel, port: Int) async throws {
        model.navigate(try fixtureURL(port, path: "/popup-form"))
        guard let view = model.webView(for: model.activeID) else { throw testError("Popup fixture needs a live WebView") }
        try await waitForTitle("Popup form result", view)
        let previousID = model.activeID
        let count = model.pages.count
        _ = try await view.evaluateJavaScript("document.getElementById('popup-submit').click()")
        for _ in 0..<80 {
            if model.activeID != previousID && model.pages.count == count + 1 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        try require(model.activeID != previousID && model.pages.count == count + 1,
                    "A target=_blank form must create exactly one new active tab")
        guard let popup = model.webView(for: model.activeID) else { throw testError("Popup navigation did not create a WebView") }
        try await waitForTitle("Popup POST result", popup)
        let (data, _) = try await URLSession.shared.data(from: fixtureURL(port, path: "/requests"))
        let requests = try JSONDecoder().decode(NavigationRequests.self, from: data)
        try require(requests.popupRequests.last?.method == "POST" && requests.popupRequests.last?.body == "fixture_token=post-body-sentinel",
                    "A popup form must keep its POST method and body")
        let expectedReferer = try fixtureURL(port, path: "/popup-form").absoluteString
        try require(requests.popupRequests.last?.cookie.contains("aer_icon_session=private") == true &&
                    requests.popupRequests.last?.referer == expectedReferer,
                    "A popup form must keep its session cookie and originating referrer")
        try require(model.webView(for: previousID) === view,
                    "Opening a popup must preserve the originating tab and its WebView")
        try require(popup.configuration.websiteDataStore === view.configuration.websiteDataStore,
                    "A popup must retain WebKit's website data store")
        print("PASS: target=_blank form keeps its original POST method and body in the new tab")
    }

    @MainActor static func checkPopupWindow(_ model: BrowserModel, port: Int) async throws {
        model.navigate(try fixtureURL(port, path: "/popup-window"))
        guard let view = model.webView(for: model.activeID) else { throw testError("Popup opener fixture needs a live WebView") }
        try await waitForTitle("Popup opener result", view)
        let previousID = model.activeID
        let count = model.pages.count
        _ = try await view.evaluateJavaScript("window.addEventListener('message', event => { if (event.data === 'aer-popup-message') document.title = 'Popup message result'; })")
        _ = try await view.evaluateJavaScript("document.getElementById('popup-open').click()")
        let opened = try await view.evaluateJavaScript("window.aerFixturePopup !== null") as? Bool
        try require(opened == true, "A user-triggered about:blank popup must return a usable window to its opener")
        guard let popup = model.webView(for: model.activeID), model.activeID != previousID else {
            throw testError("The about:blank popup must become its own active tab")
        }
        try await waitForTitle("Written popup result", popup)
        try require(!model.isNewPage && model.pages.count == count + 1,
                    "A document-written popup must display its document instead of the new-tab search surface")
        let hasOpener = try await popup.evaluateJavaScript("window.opener !== null") as? Bool
        try require(hasOpener == true, "A named popup must keep its opener relationship")
        _ = try await popup.evaluateJavaScript("window.opener.postMessage('aer-popup-message', '*')")
        try await waitForTitle("Popup message result", view)
        _ = try await view.evaluateJavaScript("window.aerFixturePopup.close()")
        for _ in 0..<40 {
            if model.pages.count == count { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        try require(model.pages.count == count && model.activeID == previousID,
                    "A popup's window.close must close its own tab and return to the preceding tab")
        model.navigate(try fixtureURL(port, path: "/history-ready"))
        try await waitForReadyDocument("History ready result", model: model, view: view)
        try require(view.isLoading && !model.loading,
                    "Closing a popup must preserve its opener's document-ready handler while resources load")
        print("PASS: about:blank popup supports document.write, opener messaging, window.close, and parent readiness")
    }

    @MainActor static func checkSameDocumentURL(_ model: BrowserModel, port: Int) async throws {
        model.navigate(try fixtureURL(port, path: "/same-document"))
        guard let view = model.webView(for: model.activeID) else { throw testError("Same-document fixture needs a live WebView") }
        try await waitForTitle("Same document result", view)
        _ = try await view.evaluateJavaScript("document.getElementById('fragment-link').click()")
        try await waitForJavaScript("location.hash", expected: "#first", view)
        let replacement = try fixtureURL(port, path: "/same-document-current#second")
        _ = try await view.evaluateJavaScript("history.replaceState({}, '', '/same-document-current#second')")
        for _ in 0..<40 {
            if model.activePage?.url == replacement.absoluteString { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        print("OBSERVED: same-document view=\(view.url?.absoluteString ?? "nil"), record=\(model.activePage?.url ?? "nil"), link=\(model.currentPageLink ?? "nil")")
        try require(view.url == replacement && model.activePage?.url == replacement.absoluteString &&
                    model.currentPageLink == replacement.absoluteString,
                    "A fragment navigation must not mask a later history URL change from the page record or Copy link")
        print("PASS: fragment navigation followed by history replacement keeps the current page URL")
    }

    @MainActor static func checkLoadingLifecycle(_ model: BrowserModel, view: WKWebView, port: Int) async throws {
        model.navigate(try fixtureURL(port, path: "/reload-ready"))
        try await waitForReadyDocument("Ready reload 1", model: model, view: view)
        try require(view.isLoading, "Refresh fixture still has a pending subresource")
        model.reloadOrStop()
        try await waitForReadyDocument("Ready reload 2", model: model, view: view)
        try require(view.isLoading, "Refreshing a ready document does not merely stop its old resource")
        print("PASS: refresh reloads a ready document while its old subresource is pending")

        model.navigate(try fixtureURL(port, path: "/slow-document"))
        try await waitForLoading(model, view: view)
        try require(view.title != "Slow document result", "The genuine provisional document has not arrived")
        let retainedTitle = view.title
        model.reloadOrStop()
        try await waitForIdle(model)
        // The fixture sends the new main document after two seconds. Ensure
        // Stop prevents that commit even if the old document still has an image
        // in flight and WebKit continues reporting isLoading for that image.
        for _ in 0..<25 {
            try require(view.title == retainedTitle && !model.loading, "Stopping a provisional navigation preserves the usable previous document")
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try require(model.pageError == nil, "User cancellation does not create a navigation error")
        print("PASS: a genuine slow main-document load keeps Stop available and cancellation clears it")

        model.navigate(try fixtureURL(port, path: "/redirect-ready"))
        try await waitForLoading(model, view: view)
        try await waitForTitle("Slow document result", view)
        try require(!model.loading, "A completed redirected main document clears loading chrome")
        print("PASS: redirects retain loading until the replacement main document is ready")

        model.navigate(try fixtureURL(port, path: "/history-ready"))
        try await waitForReadyDocument("History ready result", model: model, view: view)
        try await waitForJavaScript("location.pathname", expected: "/history-ready-current", view)
        try require(view.isLoading, "History fixture keeps its image pending after changing its URL")
        model.navigate(try fixtureURL(port, path: "/slow-document"))
        try await waitForLoading(model, view: view)
        try await waitForTitle("Slow document result", view)
        model.goBack()
        try await waitForReadyDocument("History ready result", model: model, view: view)
        model.goForward()
        try await waitForReadyDocument("Slow document result", model: model, view: view)
        print("PASS: immediate same-document URL changes, replacement navigation, and back/forward reset readiness")

        model.navigate(try fixtureURL(port, path: "/disconnect"))
        for _ in 0..<100 {
            if model.pageError != nil && !model.loading { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try require(model.pageError != nil && !model.loading, "A failed main-document request preserves its error and clears loading chrome")
        model.navigate(try fixtureURL(port, path: "/post"))
        try await waitForReadyDocument("GET result", model: model, view: view)
        try require(model.pageError == nil, "A successful replacement clears the earlier main-document error")
        print("PASS: main-document transport failure clears chrome and a replacement navigation recovers")
    }

    @MainActor static func waitForReadyDocument(_ title: String, model: BrowserModel, view: WKWebView) async throws {
        for _ in 0..<120 {
            if view.title == title && !model.loading { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw testError("Expected ready document \(title), actual \(view.title ?? "<no title>"), chrome loading=\(model.loading)")
    }

    @MainActor static func waitForLoading(_ model: BrowserModel, view: WKWebView) async throws {
        for _ in 0..<30 {
            if model.loading && view.isLoading { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw testError("A genuine main-document request did not show loading chrome")
    }

    @MainActor static func waitForIdle(_ model: BrowserModel) async throws {
        for _ in 0..<30 {
            if !model.loading { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw testError("Cancelling navigation did not clear loading chrome")
    }

    @MainActor static func waitForIcon(_ model: BrowserModel, expectedSize: Int = 16) async throws {
        for _ in 0..<80 {
            if model.pageIcons[model.activeID] != nil { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        guard let icon = model.pageIcons[model.activeID] else {
            throw NSError(domain: "AerNavigationTest", code: 3, userInfo: [NSLocalizedDescriptionKey: "Same-origin site icon did not reach its tab"])
        }
        try require(icon.size == NSSize(width: expectedSize, height: expectedSize), "loaded icon uses real image dimensions")
    }

    static func testError(_ message: String) -> NSError {
        NSError(domain: "AerNavigationTest", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    static func fixtureURL(_ port: Int, path: String) throws -> URL {
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else { throw testError("Invalid navigation fixture URL") }
        return url
    }

    static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw testError(message) }
    }

    @MainActor static func waitForTitle(_ title: String, _ view: WKWebView) async throws {
        for _ in 0..<120 {
            if view.title == title && !view.isLoading { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw NSError(domain: "AerNavigationTest", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Expected \(title), actual \(view.title ?? "<no title>")"
        ])
    }

    @MainActor static func waitForJavaScript(_ script: String, expected: String, _ view: WKWebView) async throws {
        var actual: String?
        for _ in 0..<80 {
            actual = try await view.evaluateJavaScript(script) as? String
            if actual == expected { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw NSError(domain: "AerNavigationTest", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "Expected site value \(expected), actual \(actual ?? "<no value>")"
        ])
    }
}

struct NavigationRequests: Codable {
    var paths: [String]
    var cdnCookies: [String]
    var popupRequests: [PopupRequest]
}

struct PopupRequest: Codable {
    var method: String
    var body: String
    var cookie: String
    var referer: String
}
