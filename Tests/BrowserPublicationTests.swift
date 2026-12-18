import AppKit
import Combine
import Foundation
import SQLite3
import WebKit

@main struct BrowserPublicationTests {
    @MainActor static func main() async {
        do { try await run() }
        catch { reportTestFailure(error) }
    }

    @MainActor private static func run() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-browser-publications-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await unchangedCallbacksStayQuiet(database: folder.appendingPathComponent("unchanged.sqlite3"))
        try await changedNavigationStillPublishes(database: folder.appendingPathComponent("navigation.sqlite3"))
        print("PASS: unchanged active/background callbacks avoid title/session writes and status publications; real navigation, zoom and error transitions remain observable")
    }

    @MainActor private static func fixture(database: URL) async throws -> (CoreStore, BrowserModel) {
        let store = CoreStore(databaseURL: database)
        let records = [PageRecord(id: "a", title: "A", url: "about:blank"),
                       PageRecord(id: "b", title: "B", url: "about:blank")]
        _ = try await store.execute(["op": "save_session", "pages": try json(records), "activeID": "a"])
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await model.restore()
        await drain(store)
        return (store, model)
    }

    @MainActor private static func unchangedCallbacksStayQuiet(database: URL) async throws {
        let (store, model) = try await fixture(database: database)
        defer { model.shutdown() }
        let longTitleA = String(repeating: "A", count: 700)
        let longTitleB = String(repeating: "B", count: 700)
        guard let first = model.webView(for: "a") else {
            throw TestFailure(description: "Missing first native publication fixture")
        }
        first.loadHTMLString(html(title: longTitleA), baseURL: nil)
        try await ready(first, title: longTitleA, model: model)
        model.activatePage("b")
        guard let second = model.webView(for: "b") else {
            throw TestFailure(description: "Missing second native publication fixture")
        }
        second.loadHTMLString(html(title: longTitleB), baseURL: nil)
        try await ready(second, title: longTitleB, model: model)
        model.activatePage("a")
        model.webStateChanged("a")
        model.webStateChanged("b")
        try await settle(model, store: store)
        try require(model.pages.first(where: { $0.id == "a" })?.title == String(longTitleA.prefix(512)) &&
                    model.pages.first(where: { $0.id == "b" })?.title == String(longTitleB.prefix(512)),
                    "Native document titles must be normalized before measuring repeated callbacks")
        let saved = try await store.execute(["op": "snapshot"])
        try require(saved.pages == model.pages, "Normalized titles must reach the actual isolated SQLite session")
        try installSessionWriteCounter(database: database)

        var pagePublications = 0
        var loadingPublications = 0
        var progressPublications = 0
        var backPublications = 0
        var forwardPublications = 0
        var errorPublications = 0
        let observations: [AnyCancellable] = [
            model.$pages.dropFirst().sink { _ in pagePublications += 1 },
            model.$loading.dropFirst().sink { _ in loadingPublications += 1 },
            model.$progress.dropFirst().sink { _ in progressPublications += 1 },
            model.$canGoBack.dropFirst().sink { _ in backPublications += 1 },
            model.$canGoForward.dropFirst().sink { _ in forwardPublications += 1 },
            model.$pageError.dropFirst().sink { _ in errorPublications += 1 }
        ]
        defer { observations.forEach { $0.cancel() } }
        for _ in 0..<6 {
            model.webStateChanged("a")
            model.webStateChanged("b")
        }
        try await settle(model, store: store)
        let writes = try sessionWriteCount(database: database)
        try require(pagePublications == 0 && writes == 0 && loadingPublications == 0 &&
                    progressPublications == 0 && backPublications == 0 && forwardPublications == 0 && errorPublications == 0,
                    "Unchanged active/background callbacks must stay quiet after normalization: pages=\(pagePublications), session writes=\(writes), loading=\(loadingPublications), progress=\(progressPublications), back=\(backPublications), forward=\(forwardPublications), error=\(errorPublications)")
        try require(!model.hasUnsavedSession && model.sessionSaveError == nil,
                    "Suppressing redundant callbacks must leave the already-saved session clean")
    }

    @MainActor private static func changedNavigationStillPublishes(database: URL) async throws {
        let (store, model) = try await fixture(database: database)
        defer { model.shutdown() }
        guard let view = model.webView(for: "a") else {
            throw TestFailure(description: "Missing native navigation publication fixture")
        }
        view.loadHTMLString(html(title: "Before navigation"), baseURL: nil)
        try await ready(view, title: "Before navigation", model: model)
        try await settle(model, store: store)

        var loadingValues: [Bool] = []
        var progressValues: [Double] = []
        var zoomValues: [Double] = []
        var errorValues: [String?] = []
        let observations: [AnyCancellable] = [
            model.$loading.dropFirst().sink { loadingValues.append($0) },
            model.$progress.dropFirst().sink { progressValues.append($0) },
            model.$pageZoom.dropFirst().sink { zoomValues.append($0) },
            model.$pageError.dropFirst().sink { errorValues.append($0) }
        ]
        defer { observations.forEach { $0.cancel() } }
        view.loadHTMLString(html(title: "After navigation"), baseURL: nil)
        try await ready(view, title: "After navigation", model: model)
        try await settle(model, store: store)
        try require(loadingValues.contains(true) && loadingValues.last == false && !model.loading,
                    "A real native navigation must still publish loading start and document readiness")
        try require(!progressValues.isEmpty && model.progress == 1 && progressValues.last == model.progress,
                    "A real native navigation must still publish progress through completion")
        try require(model.canGoBack == view.canGoBack && model.canGoForward == view.canGoForward &&
                    model.pages.first(where: { $0.id == "a" })?.title == "After navigation",
                    "Navigation must keep title and Back/Forward status synchronized with the native view")

        view.pageZoom = 1.5
        model.webStateChanged("a")
        try require(model.pageZoom == 1.5 && zoomValues.last == 1.5,
                    "A changed native zoom must still reach the published toolbar state")
        let zoomPublicationCount = zoomValues.count
        model.webStateChanged("a")
        try require(zoomValues.count == zoomPublicationCount, "An unchanged native zoom must retain its existing publication guard")

        model.navigationFailed("a", message: "Fixture navigation failure")
        try require(model.pageError == "Fixture navigation failure" && errorValues.last == "Fixture navigation failure" && !model.loading,
                    "A new navigation failure must remain visible and observable")
        let errorPublicationCount = errorValues.count
        model.webStateChanged("a")
        try require(errorValues.count == errorPublicationCount && model.pageError == "Fixture navigation failure",
                    "An unchanged callback must preserve the visible failure without publishing it again")
        model.navigationStarted("a")
        try require(model.pageError == nil && errorValues.last.map { $0 == nil } == true,
                    "Starting a later navigation must still clear and publish the prior failure")
    }

    private static func html(title: String) -> String {
        "<!doctype html><html><head><title>\(title)</title></head><body>Local publication fixture</body></html>"
    }

    @MainActor private static func ready(_ view: WKWebView, title: String, model: BrowserModel) async throws {
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if !view.isLoading, view.title == title, !model.loading,
               (try? await view.evaluateJavaScript("document.readyState")) as? String == "complete" { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        throw TestFailure(description: "Local native publication document did not reach readiness")
    }

    @MainActor private static func settle(_ model: BrowserModel, store: CoreStore) async throws {
        // WK callbacks arrive on the main actor; the app coalesces title/scroll saves
        // before enqueueing SQLite work. Flushing only today's queue could miss a
        // scheduled write and count it as the effect of the next callback.
        try await Task.sleep(for: .milliseconds(100))
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        repeat {
            await drain(store)
            if let error = model.sessionSaveError {
                throw TestFailure(description: "The publication fixture could not save its session: " + error)
            }
            if !model.hasUnsavedSession { return }
            try await Task.sleep(for: .milliseconds(20))
        } while clock.now < deadline
        throw TestFailure(description: "The publication fixture did not finish saving its isolated session")
    }

    @MainActor private static func drain(_ store: CoreStore) async {
        await withCheckedContinuation { continuation in
            store.flush { DispatchQueue.main.async { continuation.resume() } }
        }
    }

    private static func json<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }

    private static func installSessionWriteCounter(database: URL) throws {
        try withDatabase(database) { handle in
            let sql = "CREATE TABLE publication_session_writes(value INTEGER); CREATE TRIGGER count_publication_session_writes AFTER UPDATE ON session_state BEGIN INSERT INTO publication_session_writes VALUES(1); END;"
            try require(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK,
                        "Could not install the isolated SQLite session-write counter: " + String(cString: sqlite3_errmsg(handle)))
        }
    }

    private static func sessionWriteCount(database: URL) throws -> Int {
        try withDatabase(database) { handle in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            try require(sqlite3_prepare_v2(handle, "SELECT count(*) FROM publication_session_writes", -1, &statement, nil) == SQLITE_OK,
                        "Could not read the SQLite session-write counter")
            try require(sqlite3_step(statement) == SQLITE_ROW, "The SQLite session-write counter returned no row")
            return Int(sqlite3_column_int(statement, 0))
        }
    }

    private static func withDatabase<T>(_ url: URL, _ body: (OpaquePointer) throws -> T) throws -> T {
        var database: OpaquePointer?
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let database else {
            if let database { sqlite3_close(database) }
            throw TestFailure(description: "Could not open the isolated publication fixture database")
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 3000)
        return try body(database)
    }
}
