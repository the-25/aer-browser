import AppKit
import Foundation
import WebKit

@main struct ExternalURLTests {
    @MainActor static func main() async {
        do { try await run() }
        catch { reportTestFailure(error) }
    }

    @MainActor private static func run() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-external-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = CoreStore(databaseURL: folder.appendingPathComponent("saved.sqlite3"))
        let saved = PageRecord(id: "saved", title: "Existing tab", url: "about:blank", pinned: true)
        _ = try await store.execute(["op": "save_session", "pages": try json([saved]), "activeID": saved.id])
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        let first = URL(string: "https://links.invalid/first?q=a%2Bb%20c#part")!
        let second = URL(string: "http://127.0.0.1:9/second?text=%D1%82#fragment")!
        model.openExternalURLs([first, second])
        try require(model.livePageCount == 0 && model.pages.count == 1,
                    "Incoming startup URLs must wait for the saved session")
        await model.restore()
        try require(model.pages.first == saved && model.pages.dropFirst().map(\.url) == [first.absoluteString, second.absoluteString],
                    "Startup URLs must open in order without replacing restored tabs or changing encoded parameters")
        try require(model.activePage?.url == second.absoluteString && model.livePageCount <= 2,
                    "The last incoming URL is selected and other batch pages remain lazy")
        let beforeInvalid = model.pages
        let active = model.activeID
        model.openExternalURLs([URL(string: "file:///tmp/a.html")!, URL(string: "javascript:alert(1)")!,
                                URL(string: "mailto:nobody@example.net")!, URL(string: "https://name:password@links.invalid/")!,
                                URL(string: "https://links.invalid:99999/")!, URL(string: "relative/path")!])
        try require(model.pages == beforeInvalid && model.activeID == active,
                    "Unsupported, relative, credential-bearing and invalid-port links must not become searches or tabs")
        model.showWelcome()
        model.openExternalURLs([first])
        try require(model.pages == beforeInvalid && model.welcomePresented,
                    "A welcome screen must retain incoming URLs without changing tabs")
        model.dismissWelcome()
        try require(model.pages.count == beforeInvalid.count + 1 && model.activePage?.url == first.absoluteString,
                    "Dismissible welcome must release its pending links exactly once")
        model.dismissWelcome()
        try require(model.pages.count == beforeInvalid.count + 1)

        let freshStore = CoreStore(databaseURL: folder.appendingPathComponent("fresh.sqlite3"))
        let fresh = BrowserModel(store: freshStore, websiteDataStore: .nonPersistent(), automaticallyShowWelcome: true)
        fresh.openExternalURLs([first])
        await fresh.restore()
        try require(fresh.welcomePresented && fresh.isNewPage && fresh.livePageCount == 0)
        await fresh.completeSetup()
        try require(!fresh.welcomePresented && fresh.pages.count == 1 && fresh.activePage?.url == first.absoluteString,
                    "First-run completion must open its pending URL, reusing only the untouched initial blank")
        let freshSnapshot = try await freshStore.execute(["op": "snapshot"])
        try require(freshSnapshot.setupCompleted == true && freshSnapshot.pages.map(\.url) == [first.absoluteString])
        let existingView = fresh.webView(for: fresh.activeID)
        fresh.openExternalURLs([second])
        try require(fresh.pages.count == 2 && fresh.webView(for: fresh.pages[0].id) === existingView,
                    "A running browser must add an external link while preserving the old page's native document")

        let count = fresh.pages.count
        let payload = BrowserImportPayload(browser: .safari, history: [], sites: [])
        let importing = Task { try await fresh.importBrowserData(payload) }
        while !fresh.dataImportBusy { await Task.yield() }
        fresh.openExternalURLs([first])
        try require(fresh.pages.count == count, "An in-progress import must queue external links")
        try await importing.value
        try require(fresh.pages.count == count + 1 && fresh.activePage?.url == first.absoluteString,
                    "Finishing import must release its pending links")
        try await verifySpaceRules(in: folder)
        print("PASS: queued external URL startup/welcome/import, preserved session, lazy batches, exact URL data and invalid-link isolation")
    }

    @MainActor private static func verifySpaceRules(in folder: URL) async throws {
        let store = CoreStore(databaseURL: folder.appendingPathComponent("rules.sqlite3"))
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), automaticallyShowWelcome: false)
        await model.restore()
        let personalPage = model.activeID
        model.previewCreateSpace(name: "Work", symbol: "", color: 2)
        let work = model.previewSpaceID
        try require(work != "default" && model.setSpaceLinkRule("https://127.0.0.1:9/example", spaceID: work),
                    "Saving an external-link rule must accept a website URL")
        try require(!model.setSpaceLinkRule("https://a:b@127.0.0.1", spaceID: work) &&
                    !model.setSpaceLinkRule("localhost", spaceID: "removed"),
                    "Rules must reject credentials and missing destinations")
        model.previewSwitchSpace("default")
        guard let routed = URL(string: "http://127.0.0.1:9/routed"),
              let unrouted = URL(string: "http://localhost:9/unrouted"),
              let final = URL(string: "http://127.0.0.1:9/last") else {
            throw TestFailure(description: "Missing local fixture URLs")
        }
        model.searchText = routed.absoluteString
        model.searchEdited = true
        model.submitSearch()
        try require(model.previewSpaceID == "default" && model.activeID == personalPage,
                    "Typing the same address must keep the original space and page")
        model.openExternalURLs([routed, unrouted, final])
        try require(model.previewSpaceID == work && model.activePage?.url == final.absoluteString &&
                    model.topLevelPages.filter { !$0.url.isEmpty }.map(\.url) == [routed.absoluteString, final.absoluteString],
                    "A mixed batch must preserve same-space order and select the last incoming tab")
        await model.prepareSessionForClosing()
        let snapshot = try await store.execute(["op": "snapshot"])
        let unmatchedPage = snapshot.pages.first { $0.url == unrouted.absoluteString }
        try require(snapshot.spaces?.externalLinkRules == ["127.0.0.1": work] &&
                    unmatchedPage.flatMap { snapshot.spaces?.membership[$0.id] } == "default",
                    "Saving must keep the rule and leave unmatched external links in the original space")
        model.shutdown()

        let reopened = BrowserModel(store: store, websiteDataStore: .nonPersistent(), automaticallyShowWelcome: false)
        await reopened.restore()
        defer { reopened.shutdown() }
        reopened.previewSwitchSpace("default")
        reopened.openExternalURLs([routed])
        try require(reopened.previewSpaceID == work, "Restored rules must still route external links")
        reopened.removeSpace(work)
        try require(reopened.spaceLinkRules.isEmpty && reopened.previewSpaceID == "default",
                    "Removing a destination space must remove its routing rules")
    }

    private static func json<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }
}
