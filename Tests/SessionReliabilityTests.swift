import AppKit
import Foundation
import SQLite3
import WebKit

@main struct SessionReliabilityTests {
    @MainActor static func main() async {
        do { try await run() }
        catch { reportTestFailure(error) }
    }

    @MainActor private static func run() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-session-reliability-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await nestedLayoutRoundTrip(folder.appendingPathComponent("nested.sqlite3"))
        try await splitOnlyChanges(folder.appendingPathComponent("split-only.sqlite3"))
        try await failedSaveRetriesLatestSession(folder.appendingPathComponent("retry.sqlite3"))
        try await earlyStartupEdits(folder)
        try await privateSplitsRemainTemporary(folder.appendingPathComponent("private-isolation.sqlite3"))
        print("PASS: sessions reopen nested split geometry, focus, order and pins; split-only edits persist; failed saves remain visible and retry the latest state; startup edits and private splits stay isolated")
    }

    @MainActor private static func fixture(_ database: URL) async throws -> (CoreStore, BrowserModel) {
        let store = CoreStore(databaseURL: database)
        let pages = ["a", "b", "c", "d", "e", "hidden"].map {
            PageRecord(id: $0, title: $0.uppercased(), url: "about:blank")
        } + [PageRecord(id: "empty", title: "New Tab", url: "")]
        _ = try await store.execute(["op": "save_session", "pages": try json(pages), "activeID": "a"])
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await model.restore()
        try await saved(model, store: store)
        return (store, model)
    }

    @MainActor private static func nestedLayoutRoundTrip(_ database: URL) async throws {
        let (store, model) = try await fixture(database)
        defer { model.shutdown() }
        try require(model.placePage("b", on: .right, fraction: 1.0 / 3))
        try require(model.placePage("c", on: .bottom, fraction: 0.5, relativeTo: "a"))
        try require(model.placePage("d", on: .top, fraction: 1.0 / 3, relativeTo: "b"))
        try require(model.placePage("e", on: .left, fraction: 0.5, relativeTo: "c"))
        let bounds = CGRect(x: 11, y: 23, width: 960, height: 640)
        let dividerIDs = model.splitGeometry(in: bounds).dividers.map(\.id)
        for (id, fraction) in zip(dividerIDs, [0.58, 0.36, 0.64, 0.43]) {
            model.resizeSplit(fraction, dividerID: id)
        }
        try require(model.movePage("hidden", relativeTo: "a", after: false))
        model.togglePagePin("b")
        try require(model.pages.filter { model.visiblePageIDs.contains($0.id) }.allSatisfy(\.pinned),
                    "Pinning a saved split must normalize every member to its common tab's pin state")
        try require(model.movePage("b", relativeTo: "e", after: true))
        model.focusSplitPage("d")
        let expectedLayout = model.splitLayout
        let expectedIDs = model.pages.map(\.id)
        let expectedPins = model.pages.filter(\.pinned).map(\.id)
        let expectedGeometry = model.splitGeometry(in: bounds)
        let axes = expectedGeometry.dividers.map(\.axis)
        try require(model.visiblePageIDs.count == 5 && axes.contains(.horizontal) && axes.contains(.vertical),
                    "The durable fixture must contain five panes with mixed split axes")
        try await saved(model, store: store)

        // A separate store opens the database again instead of reusing the live handle.
        let reopenedStore = CoreStore(databaseURL: database)
        let reopened = BrowserModel(store: reopenedStore, websiteDataStore: .nonPersistent())
        await reopened.restore()
        defer { reopened.shutdown() }
        try require(reopened.splitLayout == expectedLayout && reopened.activeID == "d" &&
                    reopened.pages.map(\.id) == expectedIDs && reopened.pages.filter(\.pinned).map(\.id) == expectedPins,
                    "Reopening storage must restore the complete nested tree, divider identities, focus, tab order and pins")
        let actualGeometry = reopened.splitGeometry(in: bounds)
        try require(actualGeometry.pages.map(\.id) == expectedGeometry.pages.map(\.id) &&
                    actualGeometry.pages.map(\.frame) == expectedGeometry.pages.map(\.frame) &&
                    actualGeometry.dividers.map(\.frame) == expectedGeometry.dividers.map(\.frame) &&
                    actualGeometry.dividers.map(\.fraction) == expectedGeometry.dividers.map(\.fraction),
                    "Every restored divider must retain its axis and size fraction")
        try require(reopened.livePageCount == 5 && reopened.webView(for: "hidden") == nil && reopened.webView(for: "empty") == nil,
                    "Restoring a split must load its visible panes while unrelated tabs stay lazy")
        try await saved(reopened, store: reopenedStore)
    }

    @MainActor private static func splitOnlyChanges(_ database: URL) async throws {
        let (store, model) = try await fixture(database)
        defer { model.shutdown() }
        try require(model.placePage("b", on: .right, fraction: 0.5))
        try await saved(model, store: store)
        let placedStore = CoreStore(databaseURL: database)
        let placed = BrowserModel(store: placedStore, websiteDataStore: .nonPersistent())
        await placed.restore()
        try require(placed.activeID == "a" && placed.visiblePageIDs == ["a", "b"],
                    "Placement alone must persist without a later pane-focus change")
        try await saved(placed, store: placedStore)
        placed.shutdown()
        await drain(placedStore)

        model.resizeSplit(0.39)
        try await saved(model, store: store)
        let resizedStore = CoreStore(databaseURL: database)
        let resized = BrowserModel(store: resizedStore, websiteDataStore: .nonPersistent())
        await resized.restore()
        try require(resized.activeID == "a" && resized.splitLayout?.rootFraction == 0.39,
                    "Resizing alone must persist the final divider fraction")
        try await saved(resized, store: resizedStore)
        resized.shutdown()
        await drain(resizedStore)

        let beforeDrag = try await store.execute(["op": "snapshot"])
        model.resizeSplit(0.46, persist: false)
        await drain(store)
        let duringDrag = try await store.execute(["op": "snapshot"])
        try require(try encoded(beforeDrag.splitLayout) == encoded(duringDrag.splitLayout),
                    "Intermediate pointer-drag resize events must not write the session")
        model.commitSplitResize()
        var preferences = model.preferences
        preferences.palette = "milk"
        model.updatePreferences(preferences)
        try await saved(model, store: store)
        let draggedStore = CoreStore(databaseURL: database)
        let dragged = BrowserModel(store: draggedStore, websiteDataStore: .nonPersistent())
        await dragged.restore()
        try require(dragged.splitLayout?.rootFraction == 0.46 && dragged.preferences.palette == "milk",
                    "Pointer-drag completion must persist the final fraction before an unrelated preference save")
        try await saved(dragged, store: draggedStore)
        dragged.shutdown()
        await drain(draggedStore)

        model.exitSplit()
        try await saved(model, store: store)
        let exited = BrowserModel(store: CoreStore(databaseURL: database), websiteDataStore: .nonPersistent())
        await exited.restore()
        defer { exited.shutdown() }
        try require(exited.splitLayout == nil && exited.visiblePageIDs == ["a"] && exited.livePageCount == 1,
                    "Exiting a split alone must durably remove its tree and restore ordinary lazy tabs")
    }

    @MainActor private static func failedSaveRetriesLatestSession(_ database: URL) async throws {
        let (store, model) = try await fixture(database)
        defer { model.shutdown() }
        let before = try await store.execute(["op": "snapshot"])
        try execute("CREATE TRIGGER reject_session_save BEFORE UPDATE ON session_state BEGIN SELECT RAISE(ABORT, 'fixture session save failure'); END;", database: database)
        try require(model.movePage("hidden", relativeTo: "a", after: false))
        model.togglePagePin("b")
        try require(model.placePage("b", on: .right, fraction: 0.5))
        try require(model.placePage("c", on: .bottom, fraction: 0.5, relativeTo: "a"))
        model.resizeSplit(0.42)
        model.focusSplitPage("c")
        try await wait("A failed session save must expose recoverable unsaved state") {
            model.sessionSaveError != nil && model.hasUnsavedSession
        }
        await drain(store)
        let failed = try await store.execute(["op": "snapshot"])
        try require(failed.pages == before.pages && failed.activeID == before.activeID && failed.splitLayout == nil,
                    "A failed session transaction must retain the previous complete durable session")

        // Later edits replace the failed payload; retry must never replay that older tree.
        model.togglePagePin("c")
        try require(model.placePage("d", on: .top, fraction: 1.0 / 3, relativeTo: "b"))
        model.focusSplitPage("d")
        model.resizeSplit(0.57)
        var preferences = model.preferences
        preferences.palette = "milk"
        model.updatePreferences(preferences)
        await drain(store)
        let unrelated = try await store.execute(["op": "snapshot"])
        try require(unrelated.preferences.palette == "milk" && model.sessionSaveError != nil && model.hasUnsavedSession,
                    "An unrelated successful preference write must not hide a failed session save")
        let latestIDs = model.pages.map(\.id)
        let latestPins = model.pages.filter(\.pinned).map(\.id)
        let latestLayout = model.splitLayout
        model.retrySessionSaving()
        await drain(store)
        try require(model.sessionSaveError != nil && model.hasUnsavedSession,
                    "A retry while storage still rejects writes must keep the session error visible")
        try execute("DROP TRIGGER reject_session_save", database: database)
        model.retrySessionSaving()
        try await saved(model, store: store)

        let reopened = BrowserModel(store: CoreStore(databaseURL: database), websiteDataStore: .nonPersistent())
        await reopened.restore()
        defer { reopened.shutdown() }
        try require(reopened.pages.map(\.id) == latestIDs && reopened.pages.filter(\.pinned).map(\.id) == latestPins &&
                    reopened.activeID == "d" && reopened.splitLayout == latestLayout && reopened.preferences.palette == "milk",
                    "Retry must durably save the latest in-memory tabs, pins, focused page and split rather than the failed payload")
    }

    @MainActor private static func earlyStartupEdits(_ folder: URL) async throws {
        for draftOnly in [false, true] {
            let database = folder.appendingPathComponent("early-\(draftOnly).sqlite3")
            let (initialStore, initial) = try await fixture(database)
            try require(initial.placePage("b", on: .right, fraction: 0.5))
            let savedLayout = initial.splitLayout
            try await saved(initial, store: initialStore)
            initial.shutdown()
            await drain(initialStore)

            let store = CoreStore(databaseURL: database)
            let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
            if !draftOnly { model.newPage() }
            let earlyID = model.activeID
            model.searchText = "Keep the startup draft"
            model.searchEdited = true
            await model.restore()
            try require(model.splitLayout == nil && model.activeID == earlyID && model.searchEdited &&
                        model.searchText == "Keep the startup draft" && Set(["a", "b", "hidden"]).isSubset(of: Set(model.pages.map(\.id))),
                        "Early new-tab and draft input must merge saved tabs without forcing the old split or focus")
            try require(model.livePageCount == 0, "Restoring tabs behind a new-page draft must keep all saved pages lazy")
            try await saved(model, store: store)
            model.shutdown()
            await drain(store)
            let reopened = BrowserModel(store: CoreStore(databaseURL: database), websiteDataStore: .nonPersistent())
            await reopened.restore()
            try require(reopened.splitLayout == nil && reopened.activeID == earlyID,
                        "Saving the startup merge must preserve the selected ordinary draft")
            reopened.activateTab("a")
            try require(reopened.splitLayout == savedLayout && reopened.visiblePageIDs == ["a", "b"],
                        "Saved split groups must remain recoverable after early startup edits are persisted")
            reopened.shutdown()
        }
    }

    @MainActor private static func privateSplitsRemainTemporary(_ database: URL) async throws {
        let (store, regular) = try await fixture(database)
        defer { regular.shutdown() }
        try require(regular.placePage("b", on: .right, fraction: 0.5))
        try await saved(regular, store: store)
        let before = try await store.execute(["op": "snapshot"])
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), isPrivate: true)
        await model.restore()
        defer { model.shutdown() }
        model.pages = ["private-a", "private-b", "private-c"].map { PageRecord(id: $0, title: $0, url: "about:blank") }
        model.activeID = "private-a"
        _ = model.webView(for: "private-a")
        try require(model.placePage("private-b", on: .right, fraction: 0.5))
        try require(model.placePage("private-c", on: .bottom, fraction: 0.5, relativeTo: "private-a"))
        model.resizeSplit(0.41)
        model.focusSplitPage("private-c")
        model.togglePagePin("private-b")
        model.exitSplit()
        model.retrySessionSaving()
        await drain(store)
        let after = try await store.execute(["op": "snapshot"])
        try require(try encoded(after) == encoded(before), "Private split, focus, pin and retry operations must not change the regular profile")
        try require(!model.hasUnsavedSession && model.sessionSaveError == nil,
                    "Private split changes must not expose durable-session saving state")
    }

    @MainActor private static func saved(_ model: BrowserModel, store: CoreStore) async throws {
        await drain(store)
        try await wait("The latest session must finish saving without an error") {
            !model.hasUnsavedSession && model.sessionSaveError == nil
        }
    }

    @MainActor private static func drain(_ store: CoreStore) async {
        await withCheckedContinuation { continuation in
            store.flush { DispatchQueue.main.async { continuation.resume() } }
        }
    }

    @MainActor private static func wait(_ message: String, _ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        throw TestFailure(description: message)
    }

    private static func json<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }

    private static func encoded<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(value)
    }

    private static func execute(_ sql: String, database: URL) throws {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(database.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw TestFailure(description: "Could not open the isolated session fixture database")
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 3000)
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            throw TestFailure(description: "Could not update the isolated session fixture trigger: " + String(cString: sqlite3_errmsg(handle)))
        }
    }
}
