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
        try await verifyExternalSpaceChoice(in: folder)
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


    @MainActor private static func verifyExternalSpaceChoice(in folder: URL) async throws {
        let store = CoreStore(databaseURL: folder.appendingPathComponent("choose-space.sqlite3"))
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), automaticallyShowWelcome: false)
        await model.restore()
        defer { model.shutdown() }
        model.previewCreateSpace(name: "Work", symbol: "briefcase", color: 2, activate: false)
        guard let work = model.previewSpaces.first(where: { $0.name == "Work" })?.id,
              let matched = URL(string: "http://127.0.0.1:9/known"),
              let first = URL(string: "http://localhost:9/first?q=a%20b#section"),
              let second = URL(string: "http://localhost:9/second"),
              let third = URL(string: "http://localhost:9/third") else {
            throw TestFailure(description: "Missing space-routing test inputs")
        }
        try require(model.setSpaceLinkRule("127.0.0.1", spaceID: work), "Fixture host rule is missing")
        var payload = try json(model.preferences) as? [String: Any] ?? [:]
        var appearance = payload["appearance"] as? [String: Any] ?? [:]
        appearance["askExternalLinkSpace"] = true
        payload["appearance"] = appearance
        let optedIn = try JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: payload))
        model.updatePreferences(optedIn)
        model.openExternalURLs([first, matched, second])
        try require(model.previewSpaceID == work && model.activePage?.url == matched.absoluteString &&
                    !model.pages.contains { [first.absoluteString, second.absoluteString].contains($0.url) },
                    "The saved rule must open now; links without a rule must not load before a Space choice")

        guard let pending = model.externalLinkSpaceRequest else { throw TestFailure(description: "Missing first chooser") }
        try require(pending.urls == [first, second] && pending.fallbackSpaceID == "default" &&
                    model.previewSpaces.count == 2, "The default plus one custom Space must qualify and preserve incoming order")

        guard let laterMatch = URL(string: "http://127.0.0.1:9/later-rule") else {
            throw TestFailure(description: "Missing queued-rule URL")
        }
        model.openExternalURLs([third, laterMatch])
        try require(model.externalLinkSpaceRequest?.id == pending.id && model.activePage?.url == laterMatch.absoluteString,
                    "Later host matches must still open immediately instead of replacing a visible chooser")
        model.resolveExternalLinkSpaceRequest(UUID(), spaceID: work)
        try require(model.externalLinkSpaceRequest?.id == pending.id, "A stale native response must not dismiss the active chooser")
        model.resolveExternalLinkSpaceRequest(pending.id, spaceID: "default")
        try require(model.previewSpaceID == "default" && model.activePage?.url == second.absoluteString &&
                    model.topLevelPages.filter { !$0.url.isEmpty }.map(\.url) == [first.absoluteString, second.absoluteString],
                    "Choosing the default explicitly must route to it rather than to the currently active Work Space")
        guard let next = model.externalLinkSpaceRequest else { throw TestFailure(description: "Missing queued chooser") }
        try require(next.urls == [third] && next.fallbackSpaceID == work && next.id != pending.id,
                    "Later unmatched URLs must get the next chooser with their original fallback")
        model.resolveExternalLinkSpaceRequest(next.id, spaceID: nil)
        try require(model.externalLinkSpaceRequest == nil && !model.pages.contains(where: { $0.url == third.absoluteString }),
                    "An explicit Don't Open must cancel only its own batch")
        let afterChoice = try await store.execute(["op": "snapshot"])
        try require(afterChoice.preferences.appearance.askExternalLinkSpace &&
                    afterChoice.spaces?.externalLinkRules == ["127.0.0.1": work],
                    "The preference must persist, but a one-off selection must never create a rule")

        model.searchText = third.absoluteString
        model.searchEdited = true
        model.submitSearch()
        try require(model.externalLinkSpaceRequest == nil && model.previewSpaceID == "default",
                    "A typed URL must never open the external chooser")
        model.showWelcome()
        model.openExternalURLs([first])
        try require(model.welcomePresented && model.externalLinkSpaceRequest == nil, "Welcome must queue the chooser")
        await model.completeSetup()
        try require(model.setupGuidePresented && model.externalLinkSpaceRequest == nil,
                    "The setup guide must appear before the external chooser")
        model.dismissSetupGuide()
        guard let afterGuide = model.externalLinkSpaceRequest else { throw TestFailure(description: "Guide did not release its queued chooser") }
        model.removeSpace(work)
        model.resolveExternalLinkSpaceRequest(afterGuide.id, spaceID: work)
        try require(model.externalLinkSpaceRequest == nil && model.previewSpaceID == "default" &&
                    model.activePage?.url == first.absoluteString, "Removing a selected Space must not lose its URL when only the default remains")
        model.openExternalURLs([second])
        try require(model.externalLinkSpaceRequest == nil && model.activePage?.url == second.absoluteString,
                    "With only one Space the app must open directly even when the switch is enabled")
        print("PASS: external Space prompt, exact rules, ordered multi-batch choice, explicit cancel, setup guide, destination removal and saved opt-in")
    }

    private static func json<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }
}
