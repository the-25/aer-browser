import AppKit
import Foundation
import SQLite3
import WebKit

@main struct PermissionSaveTests {
    @MainActor static func main() async {
        do { try await run() }
        catch { reportTestFailure(error) }
    }

    @MainActor private static func run() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-permission-save-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = folder.appendingPathComponent("test.sqlite3")
        let store = CoreStore(databaseURL: database)
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), automaticallyShowWelcome: false)
        await model.restore()
        defer { model.shutdown() }
        let origin = "https://permission-save.example"
        model.setSitePermissions(SitePermissions(camera: .allow), forOrigin: origin)
        try await wait("The initial permission must be durably saved") { !model.hasUnsavedSitePermissions }
        let initial = try await store.execute(["op": "snapshot"])
        try require(initial.sitePermissions[origin]?.camera == .allow)

        try execute("CREATE TRIGGER deny_permission_save BEFORE INSERT ON site_permissions WHEN NEW.camera='block' BEGIN SELECT RAISE(ABORT,'fixture permission save failure'); END;", database: database)
        model.setSitePermissions(SitePermissions(camera: .block), forOrigin: origin)
        try await wait("A failed permission write must show explicit unsaved feedback") {
            model.permissionSaveError != nil && model.hasUnsavedSitePermissions
        }
        let failed = try await store.execute(["op": "snapshot"])
        try require(model.sitePermissions(forOrigin: origin).camera == .block && failed.sitePermissions[origin]?.camera == .allow,
                    "A failed save must keep the restriction effective in memory while exposing that the old durable policy remains")
        model.retrySitePermissionSaving()
        _ = try await store.execute(["op": "snapshot"])
        try await wait("A repeated storage failure must remain visible") { model.permissionSaveError != nil && model.hasUnsavedSitePermissions }
        try execute("DROP TRIGGER deny_permission_save", database: database)
        model.retrySitePermissionSaving()
        try await wait("Retry must commit the current permission and clear the unsaved error") {
            !model.hasUnsavedSitePermissions && model.permissionSaveError == nil
        }
        let repaired = try await store.execute(["op": "snapshot"])
        try require(repaired.sitePermissions[origin]?.camera == .block && model.sitePermissions(forOrigin: origin).camera == .block)

        // Queue several updates without yielding: early completions must not
        // declare a later choice saved, or restore an obsolete in-memory value.
        model.setSitePermissions(SitePermissions(camera: .allow), forOrigin: origin)
        model.setSitePermissions(SitePermissions(camera: .block), forOrigin: origin)
        model.setSitePermissions(SitePermissions(), forOrigin: origin)
        try require(model.hasUnsavedSitePermissions, "The latest queued change remains unsaved until its own completion")
        try await wait("The latest revision must be the final durable permission") { !model.hasUnsavedSitePermissions }
        let latest = try await store.execute(["op": "snapshot"])
        try require(latest.sitePermissions[origin] == nil && model.sitePermissions(forOrigin: origin) == SitePermissions() && model.permissionSaveError == nil,
                    "Stale completions cannot override the latest Ask selection or leave a stale save error")

        let privateModel = BrowserModel(store: store, websiteDataStore: .nonPersistent(), isPrivate: true)
        await privateModel.restore()
        privateModel.setSitePermissions(SitePermissions(camera: .allow), forOrigin: origin)
        privateModel.retrySitePermissionSaving()
        try require(!privateModel.hasUnsavedSitePermissions && privateModel.permissionSaveError == nil,
                    "Private policies must remain in memory and never present durable-save state")
        let afterPrivate = try await store.execute(["op": "snapshot"])
        try require(afterPrivate.sitePermissions == latest.sitePermissions, "Private retries must not write ordinary profile data")
        privateModel.shutdown()
        print("PASS: permission save failures retain immediate restrictions, expose unsaved state, retry the latest revision and keep private choices temporary")
    }

    private static func execute(_ sql: String, database: URL) throws {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(database.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let handle else {
            throw TestFailure(description: "Could not open the isolated permission fixture database")
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 3000)
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            throw TestFailure(description: "Could not update the isolated fixture trigger: " + String(cString: sqlite3_errmsg(handle)))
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
}
