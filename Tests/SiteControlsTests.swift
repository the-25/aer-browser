import AppKit
import Foundation
import WebKit

@main struct SiteControlsTests {
    @MainActor static func main() async {
        do { try await run() }
        catch { reportTestFailure(error) }
    }

    @MainActor private static func run() async throws {
        _ = NSApplication.shared
        let store = CoreStore(inMemory: ())
        let data = WKWebsiteDataStore.nonPersistent()
        let model = BrowserModel(store: store, websiteDataStore: data, automaticallyShowWelcome: false)
        await model.restore()
        defer { model.shutdown() }

        let origin = "https://first.example"
        try require(SiteOrigin.key(URL(string: "HTTPS://FIRST.example:443/path?q=1#x")) == origin,
                    "Permission origins must normalize scheme, host and default port without path/query")
        try require(SiteOrigin.key(URL(string: "https://first.example:8443/path")) == "https://first.example:8443",
                    "A different effective port must remain an independent permission origin")
        try require(SiteOrigin.key(URL(string: "https://user:secret@first.example")) == nil &&
                    SiteOrigin.key(URL(string: "file:///tmp/page.html")) == nil,
                    "Credentials and non-web schemes cannot identify permission origins")
        try require(SiteOrigin.key(protocol: "https", host: "first.example", port: 0) == origin,
                    "WebKit's omitted security-origin port must resolve to the protocol default")
        try require(SiteOrigin.key(URL(string: "https://пример.рф/path")) == "https://xn--e1afmkfd.xn--p1ai" &&
                    SiteOrigin.key(protocol: "https", host: "2001:0DB8:0:0:0:0:0:1", port: 443) == "https://[2001:db8::1]" &&
                    SiteOrigin.key(URL(string: "https://first.example./")) == "https://first.example.",
                    "International domains, canonical IPv6 and trailing DNS dots must retain exact origin identity")

        try require(model.sitePermissions(forOrigin: origin) == SitePermissions(), "New sites must ask by default")
        model.setSitePermissions(SitePermissions(camera: .allow, microphone: .ask), forOrigin: origin)
        try require(model.mediaCaptureDecision(forOrigin: origin, type: .camera) == .grant &&
                    model.mediaCaptureDecision(forOrigin: origin, type: .microphone) == .prompt &&
                    model.mediaCaptureDecision(forOrigin: origin, type: .cameraAndMicrophone) == .prompt,
                    "Camera and microphone decisions must be independent; a combined request must still ask for the undecided device")
        model.setSitePermissions(SitePermissions(camera: .allow, microphone: .block), forOrigin: origin)
        try require(model.mediaCaptureDecision(forOrigin: origin, type: .cameraAndMicrophone) == .deny,
                    "Blocking either device must deny the combined camera/microphone request")
        model.setSitePermissions(SitePermissions(camera: .allow, microphone: .allow), forOrigin: origin)
        try require(model.mediaCaptureDecision(forOrigin: origin, type: .cameraAndMicrophone) == .grant &&
                    model.mediaCaptureDecision(forOrigin: "http://first.example", type: .camera) == .prompt &&
                    model.mediaCaptureDecision(forOrigin: "https://first.example:8443", type: .camera) == .prompt &&
                    model.mediaCaptureDecision(forOrigin: nil, type: .camera) == .deny,
                    "Permission grants must stay within their exact validated origin")
        let saved = try await store.execute(["op": "snapshot"])
        try require(saved.sitePermissions[origin] == SitePermissions(camera: .allow, microphone: .allow),
                    "Ordinary site permissions must persist through the real SQLite core")
        let restored = BrowserModel(store: store, websiteDataStore: .nonPersistent(), automaticallyShowWelcome: false)
        await restored.restore()
        try require(restored.sitePermissions(forOrigin: origin) == saved.sitePermissions[origin],
                    "A new browser model must restore saved permission choices")
        restored.shutdown()
        model.setSitePermissions(SitePermissions(), forOrigin: origin)
        let reset = try await store.execute(["op": "snapshot"])
        try require(reset.sitePermissions[origin] == nil && !model.websiteOrigins.contains(origin),
                    "Returning both devices to Ask removes the saved exception")

        let privateData = WKWebsiteDataStore.nonPersistent()
        let privateModel = BrowserModel(store: store, websiteDataStore: privateData, isPrivate: true)
        await privateModel.restore()
        defer { privateModel.shutdown() }
        privateModel.setSitePermissions(SitePermissions(camera: .block), forOrigin: origin)
        try require(privateModel.sitePermissions(forOrigin: origin).camera == .block &&
                    model.sitePermissions(forOrigin: origin).camera == .ask,
                    "Private permission changes must not change an ordinary browser's choices")
        let afterPrivate = try await store.execute(["op": "snapshot"])
        try require(afterPrivate.sitePermissions == reset.sitePermissions,
                    "Private permission choices must not be written to ordinary SQLite storage")

        let cookies = data.httpCookieStore
        for domain in ["first.example", "sub.first.example", "notfirst.example", "second.example"] {
            guard let cookie = HTTPCookie(properties: [.domain: domain, .path: "/", .name: "aer_fixture", .value: domain]) else {
                throw TestFailure(description: "Isolated test cookie must be constructible")
            }
            await cookies.setCookie(cookie)
        }
        let records = await model.websiteDataRecords()
        guard let selected = records.first(where: { $0.displayName == "first.example" }) else {
            throw TestFailure(description: "WebKit must report the first isolated website's stored data")
        }
        guard let pageURL = URL(string: "https://deep.first.example/path") else {
            throw TestFailure(description: "Expected a valid fixture subdomain")
        }
        let scope = await model.websiteDataScope(for: pageURL)
        try require(scope.record?.displayName == "first.example" && scope.cookieDomain == "first.example",
                    "The site card must find its WebKit data and cookie scope from a subdomain")
        await model.clearWebsiteCookies(forDomain: "first.example")
        let afterCookieClear = await cookies.allCookies()
        try require(Set(afterCookieClear.map(\.domain)) == ["notfirst.example", "second.example"],
                    "Cookie-only clearance must cover the confirmed domain and preserve unrelated cookies")
        guard let restoredCookie = HTTPCookie(properties: [.domain: "first.example", .path: "/", .name: "aer_fixture", .value: "restored"]) else {
            throw TestFailure(description: "Replacement cookie required for the full cleanup check")
        }
        guard let privateCookie = HTTPCookie(properties: [.domain: "first.example", .path: "/", .name: "aer_private_fixture", .value: "private"]) else {
            throw TestFailure(description: "Private fixture cookie required")
        }
        await cookies.setCookie(restoredCookie)
        await privateData.httpCookieStore.setCookie(privateCookie)
        // A cookie can be visible through WKHTTPCookieStore even when the data-record lookup yields no match.
        let fallback = BrowserModel.SiteDataScope(record: nil, cookieDomain: scope.cookieDomain).clearTarget
        guard case .cookies("first.example") = fallback else {
            throw TestFailure(description: "Without a website data record, the toolbar must offer to clear cookies for the discovered domain")
        }
        await model.clearWebsiteData(fallback)
        let afterFallback = await cookies.allCookies()
        try require(Set(afterFallback.map(\.domain)) == ["notfirst.example", "second.example"],
                    "Confirming the cookie fallback must remove cookies for the presented domain and preserve unrelated cookies")
        let privateAfterFallback = await privateData.httpCookieStore.allCookies()
        try require(privateAfterFallback.contains(where: { $0.name == "aer_private_fixture" }),
                    "Confirming the fallback in the regular store must preserve the same site's private cookie")
        guard case .empty = BrowserModel.SiteDataScope(record: nil, cookieDomain: nil).clearTarget else {
            throw TestFailure(description: "The toolbar must report empty data only when neither a website data record nor a cookie domain matches")
        }

        await cookies.setCookie(restoredCookie)
        guard case .record(let fullRecord) = scope.clearTarget, fullRecord.displayName == selected.displayName else {
            throw TestFailure(description: "When a website data record exists, the toolbar must offer full site data clearance")
        }
        await model.clearWebsiteData(scope.clearTarget)
        let remaining = await cookies.allCookies()
        try require(!remaining.contains(where: {
                        let host = $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))
                        return host == "first.example" || host.hasSuffix(".first.example")
                    }) &&
                    remaining.contains(where: { $0.domain.contains("second.example") }),
                    "Clearing one actual WebKit domain record must preserve another domain's cookies; records=\(records.map(\.displayName)), selectedTypes=\(selected.dataTypes), remaining=\(remaining.map(\.domain))")
        try require(remaining.contains(where: { $0.domain == "notfirst.example" }),
                    "Domain cleanup must respect the dot boundary and preserve similarly named unrelated sites")
        let ownPrivateRecords = await privateModel.websiteDataRecords()
        try require(!ownPrivateRecords.contains(where: { $0.displayName == "second.example" }),
                    "Private website controls must only inspect their temporary WebKit store")
        guard let privateRecord = ownPrivateRecords.first(where: { $0.displayName == "first.example" }) else {
            throw TestFailure(description: "Private data must be discoverable in its own temporary store")
        }
        await privateModel.clearWebsiteData(for: privateRecord)
        let afterPrivateClear = await privateData.httpCookieStore.allCookies()
        let regularAfterPrivateClear = await cookies.allCookies()
        try require(afterPrivateClear.isEmpty && regularAfterPrivateClear.count == remaining.count,
                    "Clearing a private site's data must leave regular cookies unchanged")
        try require(model.history.isEmpty, "Clearing site data must not create visits or modify history")
        model.shutdown()
        try require(!model.canManageWebsites && model.mediaCaptureDecision(forOrigin: origin, type: .camera) == .deny,
                    "A closed browser cannot manage site settings or grant media access")
        print("PASS: canonical origin permissions persist in SQLite, private choices stay temporary, capture decisions are scoped and clearing one WebKit domain preserves another")
    }
}
