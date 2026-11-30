import AppKit
import Foundation
import WebKit

@main struct SplitGroupsTests {
    @MainActor static func main() async {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-split-groups-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try await reviewedCommandEdges(folder)
            try await switchingRetainsDocuments(folder.appendingPathComponent("switching.sqlite3"))
            try await restartAndEarlyStartup(folder.appendingPathComponent("restart.sqlite3"))
            try await wholeTabCommands(folder.appendingPathComponent("commands.sqlite3"))
            try await physicalLeafClosure(folder.appendingPathComponent("leaves.sqlite3"))
            try await mergingAndExit(folder.appendingPathComponent("merge.sqlite3"))
            try await privateGroupsStayEphemeral(folder.appendingPathComponent("private.sqlite3"))
            print("PASS: saved split tabs retain independent layouts, focus and DOM; restore lazily; close/reopen, duplicate, pin and move as one tab; repair physical leaf closure; merge and exit locally; private groups stay ephemeral")
        } catch { reportTestFailure(error) }
    }

    @MainActor private static func reviewedCommandEdges(_ folder: URL) async throws {
        var failures: [String] = []
        do { try await closingOrdinaryTabSelectsRememberedGroupFocus(folder.appendingPathComponent("close-neighbour.sqlite3")) }
        catch { failures.append(String(describing: error)) }
        do { try await pinnedGroupDuplicateUsesFirstOrdinarySlot(folder.appendingPathComponent("pinned-duplicate.sqlite3")) }
        catch { failures.append(String(describing: error)) }
        do { try await groupUndoRetainsPinGroupPosition(folder.appendingPathComponent("group-undo-position.sqlite3")) }
        catch { failures.append(String(describing: error)) }
        if !failures.isEmpty { throw TestFailure(description: failures.joined(separator: "\n")) }
    }

    @MainActor private static func closingOrdinaryTabSelectsRememberedGroupFocus(_ database: URL) async throws {
        let store = CoreStore(databaseURL: database)
        let records = ["outside", "a", "b"].map { PageRecord(id: $0, title: $0.uppercased(), url: "about:blank") }
        _ = try await store.execute(["op": "save_session", "pages": try json(records), "activeID": "a"])
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await model.restore()
        defer { model.shutdown() }
        try firstGroup(model)
        model.activateTab("outside")
        model.closeTab("outside")
        try require(model.activeID == "b" && model.activeTabID == "a" && model.tabFocusedPageID("a") == "b",
                    "Closing an ordinary tab beside a saved group must select that group's remembered pane B, not overwrite its focus with representative A")
        try await saved(model, store: store)
        let snapshot = try await store.execute(["op": "snapshot"])
        try require(snapshot.activeID == "b" && snapshot.splitGroups.first(where: { $0.id == "a" })?.activeID == "b",
                    "Closing the adjacent ordinary tab must durably retain the selected group's remembered physical focus")
    }

    @MainActor private static func pinnedGroupDuplicateUsesFirstOrdinarySlot(_ database: URL) async throws {
        let store = CoreStore(databaseURL: database)
        let records = [PageRecord(id: "x", title: "X", url: "about:blank"),
                       PageRecord(id: "a", title: "A", url: "about:blank", pinned: true),
                       PageRecord(id: "b", title: "B", url: "about:blank", pinned: true)]
        _ = try await store.execute(["op": "save_session", "pages": try json(records), "activeID": "a"])
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await model.restore()
        defer { model.shutdown() }
        try firstGroup(model)
        model.duplicatePage("a")
        let copyID = model.activeTabID
        try require(model.tabPaneCount(copyID) == 2 && model.pinnedPages.map(\.id) == ["a"] &&
                    model.topLevelPages.filter { !$0.pinned }.map(\.id) == [copyID, "x"],
                    "Duplicating a pinned group must insert its unpinned common tab before the first ordinary tab, just like duplicating a single pinned tab")
        try await saved(model, store: store)
        let snapshot = try await store.execute(["op": "snapshot"])
        try require(snapshot.splitGroups.count == 2 && snapshot.pages.filter { !$0.pinned }.first?.id == copyID,
                    "The duplicated group's first ordinary position and independent layout must survive session saving")
    }

    @MainActor private static func groupUndoRetainsPinGroupPosition(_ database: URL) async throws {
        let store = CoreStore(databaseURL: database)
        let records = [PageRecord(id: "x", title: "X", url: "about:blank")] +
            ["a", "b", "q"].map { PageRecord(id: $0, title: $0.uppercased(), url: "about:blank", pinned: true) }
        _ = try await store.execute(["op": "save_session", "pages": try json(records), "activeID": "a"])
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await model.restore()
        defer { model.shutdown() }
        try firstGroup(model)
        let layout = model.splitLayout
        model.closeTab("a")
        model.togglePagePin("x")
        try require(model.pinnedPages.map(\.id) == ["x", "q"], "The fixture must add a new pinned tab ahead of the closed group's old physical position")
        try require(model.reopenClosedPage() && model.pinnedPages.map(\.id) == ["a", "x", "q"] &&
                    model.activeID == "b" && model.splitLayout == layout,
                    "Undoing a closed group after another tab is pinned must restore its original position within the pinned group, its divider and remembered pane")
        try await saved(model, store: store)
        let snapshot = try await store.execute(["op": "snapshot"])
        try require(snapshot.pages.filter(\.pinned).first?.id == "a" && snapshot.splitGroups.first?.activeID == "b",
                    "The restored pin-group order and focused pane must be durable")
    }

    @MainActor private static func fixture(_ database: URL) async throws -> (CoreStore, BrowserModel) {
        let store = CoreStore(databaseURL: database)
        let records = ["a", "b", "c", "d", "outside"].map {
            PageRecord(id: $0, title: $0.uppercased(), url: "about:blank")
        }
        _ = try await store.execute(["op": "save_session", "pages": try json(records), "activeID": "a"])
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await model.restore()
        return (store, model)
    }

    @MainActor private static func firstGroup(_ model: BrowserModel) throws {
        model.activatePage("a")
        try require(model.placePage("b", on: .right, fraction: 0.5), "Two real pages must form an arrangement")
        model.resizeSplit(0.35)
        model.focusSplitPage("b")
    }

    @MainActor private static func secondGroup(_ model: BrowserModel) throws {
        model.activatePage("c")
        try require(model.placePage("d", on: .bottom, fraction: 0.5), "Another ordinary tab must form an independent arrangement")
        model.resizeSplit(0.61)
        model.focusSplitPage("d")
    }

    @MainActor private static func switchingRetainsDocuments(_ database: URL) async throws {
        let (_, model) = try await fixture(database)
        defer { model.shutdown() }
        try firstGroup(model)
        let layout = model.splitLayout
        let first = try liveView("a", in: model)
        let second = try liveView("b", in: model)
        try await ready(first)
        try await ready(second)
        _ = try await first.evaluateJavaScript("window.aerSavedSplit = 'a'; document.body.innerHTML = '<input id=draft value=unsent>'; null")
        _ = try await second.evaluateJavaScript("window.aerSavedSplit = 'b'; null")
        try require(model.topLevelPages.map(\.id) == ["a", "c", "d", "outside"] &&
                    model.activeTabID == "a" && model.tabID(for: "b") == "a" &&
                    model.tabFocusedPageID("a") == "b" && model.tabPaneCount("a") == 2,
                    "One common header must represent both leaves and remember its focused physical page")
        model.newPage()
        let newID = model.activeID
        try require(model.splitLayout == nil && model.visiblePageIDs == [newID], "Cmd+T must display its own ordinary tab")
        model.activateTab("a")
        try require(model.splitLayout == layout && model.visiblePageIDs == ["a", "b"] && model.activeID == "b",
                    "Returning through a common tab must restore its divider sizes and remembered pane focus")
        model.activatePage("outside")
        model.activatePage("a")
        try require(model.splitLayout == layout && model.activeID == "a" && model.visiblePageIDs == ["a", "b"],
                    "Selecting an individual pane from search must activate its owning arrangement and that exact pane")
        try secondGroup(model)
        let otherLayout = model.splitLayout
        try require(otherLayout != layout && model.topLevelPages.map(\.id) == ["a", "c", "outside", newID],
                    "Independent groups must project to separate common tabs")
        model.activateTab("a")
        try require(model.splitLayout == layout && model.activeID == "a", "Another group's creation must preserve the first group's state")
        model.activateTab("c")
        try require(model.splitLayout == otherLayout && model.activeID == "d", "Each common tab must remember its own geometry and focus")
        model.activateTab("a")
        try require(model.webView(for: "a") === first && model.webView(for: "b") === second,
                    "Switching common tabs must preserve both original WKWebViews")
        let firstMarker = try await first.evaluateJavaScript("window.aerSavedSplit") as? String
        let secondMarker = try await second.evaluateJavaScript("window.aerSavedSplit") as? String
        let draft = try await first.evaluateJavaScript("document.getElementById('draft').value") as? String
        try require(firstMarker == "a" && secondMarker == "b" && draft == "unsent",
                    "Cmd+T, outside tabs and other arrangements must retain live DOM state and unsent forms")
    }

    @MainActor private static func restartAndEarlyStartup(_ database: URL) async throws {
        let (store, model) = try await fixture(database)
        try firstGroup(model)
        let firstLayout = model.splitLayout
        try secondGroup(model)
        let secondLayout = model.splitLayout
        try await saved(model, store: store)
        let snapshot = try await store.execute(["op": "snapshot"])
        try require(snapshot.splitGroups.count == 2 && Set(snapshot.splitGroups.map(\.id)) == ["a", "c"],
                    "The durable session must include both the active and hidden groups")
        try require(snapshot.splitGroups.first(where: { $0.id == "a" })?.activeID == "b" &&
                    snapshot.splitGroups.first(where: { $0.id == "c" })?.activeID == "d",
                    "Each persisted group must store its own physical focused page")
        model.shutdown()
        await drain(store)
        let reopenedStore = CoreStore(databaseURL: database)
        let reopened = BrowserModel(store: reopenedStore, websiteDataStore: .nonPersistent())
        await reopened.restore()
        try require(reopened.topLevelPages.map(\.id) == ["a", "c", "outside"] && reopened.activeID == "d" &&
                    reopened.splitLayout == secondLayout && reopened.livePageCount == 2,
                    "A fresh store and model must restore both headers but load only the active group's leaves")
        try require(reopened.webView(for: "a") == nil && reopened.webView(for: "b") == nil && reopened.webView(for: "outside") == nil,
                    "Hidden groups and unrelated ordinary tabs must remain lazy after launch")
        reopened.activateTab("a")
        try require(reopened.splitLayout == firstLayout && reopened.activeID == "b" && reopened.livePageCount == 4,
                    "Selecting a restored hidden group must load all its leaves and recover its geometry and focus")
        try await saved(reopened, store: reopenedStore)
        reopened.shutdown()
        await drain(reopenedStore)
        let earlyStore = CoreStore(databaseURL: database)
        let early = BrowserModel(store: earlyStore, websiteDataStore: .nonPersistent())
        early.newPage()
        let draftID = early.activeID
        early.searchText = "Keep startup input"
        early.searchEdited = true
        await early.restore()
        try require(early.activeID == draftID && early.splitLayout == nil && early.searchText == "Keep startup input" &&
                    early.searchEdited && early.livePageCount == 0 && early.topLevelPages.count == 4,
                    "Early Cmd+T must merge saved common tabs behind the active input without loading their documents")
        try await saved(early, store: earlyStore)
        let merged = try await earlyStore.execute(["op": "snapshot"])
        try require(merged.splitGroups.count == 2, "Saving an early startup draft must retain every hidden saved group")
        early.shutdown()
        await drain(earlyStore)
        let next = BrowserModel(store: CoreStore(databaseURL: database), websiteDataStore: .nonPersistent())
        await next.restore()
        defer { next.shutdown() }
        try require(next.activeID == draftID && next.splitLayout == nil && next.livePageCount == 0,
                    "The startup merge must durably retain the selected ordinary draft and lazy groups")
        next.activateTab("a")
        try require(next.splitLayout == firstLayout && next.activeID == "b", "Saved groups must remain recoverable after the startup merge is reopened")
    }

    @MainActor private static func wholeTabCommands(_ database: URL) async throws {
        let (_, model) = try await fixture(database)
        defer { model.shutdown() }
        try firstGroup(model)
        let layout = model.splitLayout
        let originals = [try liveView("a", in: model), try liveView("b", in: model)]
        for view in originals {
            try await ready(view)
            _ = try await view.evaluateJavaScript("window.aerOriginalSplit = true; null")
        }
        model.togglePagePin("b")
        try require(model.pages.filter { ["a", "b"].contains($0.id) }.allSatisfy(\.pinned) && model.pinnedPages.map(\.id) == ["a"],
                    "Pinning either member must pin the complete group while exposing one pinned header")
        model.duplicatePage("a")
        let copies = model.visiblePageIDs
        try require(copies.count == 2 && Set(copies).isDisjoint(with: ["a", "b"]) &&
                    model.activeID == copies[1] && model.splitLayout?.rootFraction == layout?.rootFraction &&
                    copies.allSatisfy({ id in model.pages.first(where: { $0.id == id })?.pinned == false }),
                    "Duplicating a group must select fresh unpinned panes and preserve geometry and relative focus")
        for (index, id) in copies.enumerated() {
            let view = try liveView(id, in: model)
            try require(view !== originals[index], "Each duplicated pane must own a fresh WKWebView")
            try await ready(view)
            let marker = try await view.evaluateJavaScript("typeof window.aerOriginalSplit") as? String
            try require(marker == "undefined" && view.backForwardList.backList.isEmpty,
                        "Duplicating a group must create fresh native documents and Back lists")
        }
        model.togglePagePin("a")
        try require(model.moveTab("a", relativeTo: "outside", after: true), "A common header must be reorderable as one tab")
        try require(model.topLevelPages.last?.id == "a" && model.pages.suffix(2).map(\.id) == ["a", "b"],
                    "Reordering a common tab must move all its physical records together")
        model.activateTab("a")
        try require(model.splitLayout == layout && model.activeID == "b" && model.webView(for: "a") === originals[0],
                    "Pinning, duplication and reordering must leave the source group's focus and documents intact")
        model.closeTab("a")
        try require(Set(model.pages.map(\.id)).isDisjoint(with: ["a", "b"]) && model.canReopenClosedPage,
                    "Closing a common tab must remove all its physical leaves")
        try require(model.reopenClosedPage() && model.activeID == "b" && model.visiblePageIDs == ["a", "b"] && model.splitLayout == layout,
                    "One reopen must restore the complete group's records, geometry and remembered focus")
        try require(!model.canReopenClosedPage && model.topLevelPages.last?.id == "a",
                    "A closed group must occupy exactly one undo entry and recover its tab order")
        try require(model.webView(for: "a") !== originals[0] && model.webView(for: "b") !== originals[1],
                    "Reopening a closed group must allocate fresh native documents for all its leaves")
    }

    @MainActor private static func physicalLeafClosure(_ database: URL) async throws {
        let (_, model) = try await fixture(database)
        defer { model.shutdown() }
        try firstGroup(model)
        try require(model.placePage("c", on: .bottom, fraction: 0.5, relativeTo: "a"))
        model.focusSplitPage("c")
        let second = try liveView("b", in: model)
        let third = try liveView("c", in: model)
        model.activatePage("outside")
        model.closePage("a")
        try require(model.activeID == "outside" && model.splitLayout == nil && model.pages.contains(where: { $0.id == "b" }) &&
                    model.pages.contains(where: { $0.id == "c" }), "Closing a hidden representative must preserve siblings and the foreground tab")
        let replacement = model.tabID(for: "b")
        try require(replacement == model.tabID(for: "c") && replacement != "a" && model.tabPaneCount(replacement) == 2,
                    "A hidden group must replace a closed representative with a surviving physical member")
        model.activateTab(replacement)
        try require(Set(model.visiblePageIDs) == ["b", "c"] && model.activeID == "c" &&
                    model.webView(for: "b") === second && model.webView(for: "c") === third,
                    "Returning after hidden leaf closure must restore the repaired tree and original surviving documents")
        model.closePage("c")
        try require(model.splitLayout == nil && model.visiblePageIDs == ["b"] && model.activeID == "b" && model.tabPaneCount("b") == 1,
                    "Closing one of the final visible leaves must collapse to its surviving ordinary tab")
        try require(model.webView(for: "b") === second && model.topLevelPages.filter { $0.id == "b" }.count == 1,
                    "Final group collapse must retain one ordinary header and its original native document")
    }

    @MainActor private static func mergingAndExit(_ database: URL) async throws {
        let (store, model) = try await fixture(database)
        defer { model.shutdown() }
        try firstGroup(model)
        let firstLayout = model.splitLayout
        try secondGroup(model)
        let secondLayout = model.splitLayout
        let views = try ["a", "b", "c", "d"].map { try liveView($0, in: model) }
        model.activateTab("a")
        try require(model.placePage("c", on: .bottom, fraction: 0.5, relativeTo: "a"),
                    "Dragging another group's common header must merge that group's complete tree")
        try require(Set(model.visiblePageIDs) == ["a", "b", "c", "d"] && model.splitGeometry(in: .zero).dividers.count == 3 &&
                    model.topLevelPages.map(\.id) == ["a", "outside"], "Merging must retain every leaf once and expose one common tab")
        for (id, view) in zip(["a", "b", "c", "d"], views) {
            try require(model.webView(for: id) === view, "A group merge must retain every native document")
        }
        let fractions = model.splitGeometry(in: .zero).dividers.map(\.fraction)
        try require(fractions.contains(firstLayout?.rootFraction ?? -1) && fractions.contains(secondLayout?.rootFraction ?? -1),
                    "A group merge must preserve the nested dividers from both source trees")
        model.exitSplit()
        try require(model.splitLayout == nil && model.pages.count == 5 && model.topLevelPages.count == 5,
                    "Explicit exit must dissolve a merged group into ordinary tabs without closing pages")
        try firstGroup(model)
        let remainingLayout = model.splitLayout
        try secondGroup(model)
        model.exitSplit()
        try await saved(model, store: store)
        let snapshot = try await store.execute(["op": "snapshot"])
        try require(snapshot.splitGroups.map(\.id) == ["a"] && model.activeID == "d" && model.topLevelPages.count == 4,
                    "Exiting one active group must leave another hidden group's metadata intact")
        model.activateTab("a")
        try require(model.splitLayout == remainingLayout && model.activeID == "b", "The other group must retain its geometry and focus after exit")
    }

    @MainActor private static func privateGroupsStayEphemeral(_ database: URL) async throws {
        let (store, regular) = try await fixture(database)
        defer { regular.shutdown() }
        try firstGroup(regular)
        try await saved(regular, store: store)
        let before = try await store.execute(["op": "snapshot"])
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), isPrivate: true)
        await model.restore()
        defer { model.shutdown() }
        model.pages = ["private-a", "private-b", "private-c"].map { PageRecord(id: $0, title: $0, url: "about:blank") }
        model.activeID = "private-a"
        try require(model.placePage("private-b", on: .right, fraction: 0.5))
        model.focusSplitPage("private-b")
        model.newPage()
        model.activateTab("private-a")
        model.togglePagePin("private-a")
        model.duplicatePage("private-a")
        model.closeTab(model.activeTabID)
        try require(model.reopenClosedPage() && model.visiblePageIDs.count == 2, "Private groups must support whole-tab undo within their window")
        model.retrySessionSaving()
        await drain(store)
        let after = try await store.execute(["op": "snapshot"])
        try require(try encoded(before) == encoded(after), "Private common-tab edits and undo must never write regular pages or split metadata")
        try require(!model.hasUnsavedSession && model.sessionSaveError == nil, "Private edits must not expose durable session saving state")
    }

    @MainActor private static func liveView(_ id: String, in model: BrowserModel) throws -> WKWebView {
        guard let view = model.webView(for: id) else { throw TestFailure(description: "Expected a live fixture document for \(id)") }
        return view
    }

    @MainActor private static func ready(_ view: WKWebView) async throws {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if !view.isLoading, (try? await view.evaluateJavaScript("document.readyState")) as? String == "complete" { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        throw TestFailure(description: "The local saved-group document did not finish loading")
    }

    @MainActor private static func saved(_ model: BrowserModel, store: CoreStore) async throws {
        await drain(store)
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline {
            if !model.hasUnsavedSession && model.sessionSaveError == nil { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        throw TestFailure(description: "The latest saved-group session did not finish saving")
    }

    @MainActor private static func drain(_ store: CoreStore) async {
        await withCheckedContinuation { continuation in
            store.flush { DispatchQueue.main.async { continuation.resume() } }
        }
    }

    private static func json<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }

    private static func encoded<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(value)
    }
}
