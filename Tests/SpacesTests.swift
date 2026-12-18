import AppKit
import Foundation
import WebKit

@main enum SpacesTests {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do { try await run(); print("PASS: spaces persist with separate tabs and split groups"); app.terminate(nil) }
            catch { reportTestFailure(error) }
        }
        app.run()
    }

    @MainActor private static func flush(_ store: CoreStore) async {
        await withCheckedContinuation { continuation in store.flush { continuation.resume() } }
    }

    @MainActor private static func run() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-spaces-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = CoreStore(databaseURL: folder.appendingPathComponent("profile.sqlite3"))
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await model.restore()
        var legacyPreferences = model.preferences
        legacyPreferences.appearance.hiddenHomeItems = [.spaces, .bookmarks]
        model.updatePreferences(legacyPreferences)
        let first = model.activeID
        model.pages[0].url = "about:blank"
        model.newPage()
        let second = model.activeID
        guard let index = model.pages.firstIndex(where: { $0.id == second }) else { throw TestFailure(description: "Missing second tab") }
        model.pages[index].url = "about:blank"
        try require(model.placePage(first, on: .left, fraction: 0.5), "Split group must be created")
        guard let firstView = model.webView(for: first) else { throw TestFailure(description: "Missing live split page") }
        model.previewCreateSpace(name: "Работа", symbol: "", color: 3)
        guard model.previewSpaces.count == 2 else { throw TestFailure(description: "Space was not created") }
        try require(model.preferences.appearance.hiddenHomeItems == [.bookmarks],
                    "Creating the first custom space must reveal its button even after legacy first-run setup")
        let work = model.previewSpaceID
        let workPage = model.activeID
        model.previewCreateSpace(name: "Чтение", symbol: "book.closed.fill", color: 0, activate: false)
        guard let reading = model.previewSpaces.last?.id else { throw TestFailure(description: "Missing reading space") }
        try require(model.previewSpaces.count == 3 && model.previewSpaceID == work && model.activeID == workPage,
                    "Creating from Settings must preserve the active space and page")
        model.previewCreateSpace(name: "Поездки", symbol: "", color: 2, activate: false)
        guard let travel = model.previewSpaces.last?.id else { throw TestFailure(description: "Missing travel space") }
        model.moveSpace(reading, by: 1)
        try require(model.moveSpace(reading, to: work), "Dragging must move a space across multiple positions")
        try require(!model.moveSpace(reading, to: "default") && !model.moveSpace("default", to: work),
                    "The main space must stay fixed during reordering")
        try require(model.previewSpaces.map(\.id) == ["default", reading, work, travel],
                    "Moving a space must preserve the relative order of the other spaces")
        try require(model.topLevelPages.count == 1 && model.topLevelPages[0].id == workPage, "Only current space tabs must be visible")
        guard let searchIndex = model.pages.firstIndex(where: { $0.id == first }) else {
            throw TestFailure(description: "Missing tab in the other space")
        }
        model.pages[searchIndex].title = "Research paper"
        model.openSearch()
        try require(!model.filteredPages.contains { $0.id == first },
                    "Opening the island without a query must remain scoped to the current space")
        model.searchText = "  RESEARCH  "
        model.searchEdited = true
        try require(model.filteredPages.map(\.id) == [first],
                    "Typing in the island must find an existing tab in another space")
        try require(model.searchResultSpaceName(for: first) == model.previewSpaces[0].name,
                    "A result from another space must show its space name")
        let pageCount = model.pages.count
        model.activateSearchPage(first)
        try require(model.previewSpaceID == "default" && model.activeID == first && !model.searchExpanded &&
                    model.pages.count == pageCount, "Selecting a result must switch to that existing pane without opening a tab")
        try require(Set(model.visiblePageIDs) == Set([first, second]), "Split group must survive space switching")
        try require(model.webView(for: first) === firstView, "Switching spaces must keep live WebKit pages")
        model.previewSwitchSpace(work)
        model.closeTab(workPage)
        try require(model.previewSpaceID == work && model.activeID != workPage && model.topLevelPages.count == 1, "Closing the last tab must keep the user in the same space")
        let replacement = model.activeID
        await model.prepareSessionForClosing()
        await flush(store)
        try require(model.sessionSaveError == nil, "Session save must succeed")
        model.shutdown()
        let reopened = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await reopened.restore()
        try require(reopened.previewSpaces.map(\.id) == ["default", reading, work, travel] && reopened.previewSpaceID == work,
                    "Space order and active selection must survive restart")
        reopened.removeSpace(reading)
        reopened.removeSpace(travel)
        try require(reopened.activeID == replacement && reopened.topLevelPages.count == 1, "Active space must restore its tab")
        reopened.previewSwitchSpace("default")
        try require(Set(reopened.visiblePageIDs) == Set([first, second]), "Split group must survive restart")
        reopened.previewSwitchSpace(work)
        try require(reopened.activeID == replacement, "Each space must remember its active tab")
        reopened.previewSwitchSpace("default")
        let group = reopened.activeTabID
        reopened.moveTab(group, to: work)
        try require(reopened.previewSpaceID == "default" && reopened.topLevelPages.count == 1, "Moving the last tab must leave a blank tab behind")
        reopened.previewSwitchSpace(work)
        try require(Set(reopened.visiblePageIDs) == Set([first, second]), "Moving a split tab must move every pane together")
        await reopened.prepareSessionForClosing()
        await flush(store)
        try require(reopened.sessionSaveError == nil, "Moved split group must save atomically")
        reopened.shutdown()
        let final = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await final.restore()
        try require(final.previewSpaceID == work && Set(final.visiblePageIDs) == Set([first, second]), "Moved split group must survive restart")
        final.updateSpace(work, name: "Учёба", symbol: "book.closed.fill", color: 1)
        try require(final.previewSpaces.first(where: { $0.id == work })?.name == "Учёба", "Space edits must apply")
        final.removeSpace(work)
        try require(final.previewSpaceID == "default" && final.previewSpaces.count == 1, "Removing active space must return to default")
        try require(Set(final.visiblePageIDs) == Set([first, second]), "Removing a space must preserve the active split group")
        await final.prepareSessionForClosing()
        await flush(store)
        try require(final.sessionSaveError == nil, "Removing a space must save")
        final.shutdown()
        let afterRemoval = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await afterRemoval.restore()
        try require(afterRemoval.previewSpaces.count == 1 && Set(afterRemoval.visiblePageIDs) == Set([first, second]), "Removal and retained tabs must survive restart")
        afterRemoval.shutdown()

        let legacyStore = CoreStore(databaseURL: folder.appendingPathComponent("legacy.sqlite3"))
        _ = try await legacyStore.execute(["op": "save_session", "pages": [
            ["id": "old-a", "title": "A", "url": "about:blank", "pinned": true],
            ["id": "old-b", "title": "B", "url": "about:blank", "pinned": false]
        ], "activeID": "old-b", "splitGroups": []])
        let migrated = BrowserModel(store: legacyStore, websiteDataStore: .nonPersistent())
        await migrated.restore()
        try require(migrated.previewSpaces.count == 1 && migrated.previewSpaceID == "default", "Existing session must become the first space")
        try require(Set(migrated.topLevelPages.map(\.id)) == Set(["old-a", "old-b"]) && migrated.activeID == "old-b", "Migration must keep existing tabs and active selection")
        await migrated.prepareSessionForClosing()
        await flush(legacyStore)
        let migratedSnapshot = try await legacyStore.execute(["op": "snapshot"])
        try require(migratedSnapshot.spaces?.membership == ["old-a": "default", "old-b": "default"], "Migrated membership must be saved")
        migrated.shutdown()
    }
}
