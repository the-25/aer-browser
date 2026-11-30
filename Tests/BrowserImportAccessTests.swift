import AppKit
import Foundation
import WebKit

@main struct BrowserImportAccessTests {
    @MainActor private static var watchdog: Timer?
    @MainActor static func main() {
        setbuf(stdout, nil)
        print("START: import access fixture")
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let timeout = Timer(timeInterval: CommandLine.arguments.contains("panel-manual") ? 180 : 30, repeats: false) { _ in
            reportTestFailure(TestFailure(description: "import access fixture exceeded its deadline"))
        }
        watchdog = timeout
        RunLoop.main.add(timeout, forMode: .common)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                do { try await run(); watchdog?.invalidate(); app.terminate(nil) }
                catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor static func run() async throws {
            print("START: running import access cases")
            try require(geteuid() != 0, "permission fixtures require an unprivileged process")
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("aer-access-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let selected = CommandLine.arguments.dropFirst().first
            if selected == nil || selected == "wrong-folder" { try await wrongFolder(root) }
            if selected == nil || selected == "manual" { try await manualPreview(root) }
            if selected == nil || selected == "profile" { try await selectedProfile(root) }
            if selected == nil || selected == "cancel" { try await cancelledRequest(root) }
            if selected == nil || selected == "blocked" { try await repeatedDenial(root) }
            if selected == nil || selected == "profile-change" { try await changedProfile(root) }
            if selected == nil || selected == "cancel-blocked" { try await cancelledDenial(root) }
            if selected == nil || selected == "panel" { try await nativePanel(root) }
            if selected == "panel-manual" { try await nativePanel(root, manualConfirmation: true) }
            print("PASS: exact import access recovery, manual preview, profile choice and cancellation")
    }

    @MainActor static func fixture(_ root: URL, _ name: String) async throws -> (CoreStore, BrowserModel) {
        let store = CoreStore(databaseURL: root.appendingPathComponent(name + ".sqlite3"))
        _ = try await store.execute(["op": "save_session", "pages": [["id": "home", "title": "New Tab", "url": "", "pinned": false]], "activeID": "home"])
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await model.restore()
        return (store, model)
    }

    static func safari(_ directory: URL, site: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("Bookmarks.plist")
        let object: [String: Any] = ["WebBookmarkType": "WebBookmarkTypeList", "Children": [["WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": site, "URIDictionary": ["title": "Saved site"]]]]
        try PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0).write(to: file)
        return file
    }

    static func chrome(_ directory: URL, site: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("Bookmarks")
        let object: [String: Any] = ["version": 1, "roots": ["bookmark_bar": ["type": "folder", "children": [["type": "url", "url": site, "name": "Saved site"]]]]]
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        return file
    }

    @MainActor static func settle(_ session: BrowserImportSession) async throws {
        for _ in 0..<500 {
            if !session.busy { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw TestFailure(description: "import access operation did not finish")
    }

    @MainActor static func wrongFolder(_ root: URL) async throws {
        let home = root.appendingPathComponent("wrong-home", isDirectory: true)
        let expected = home.appendingPathComponent("Library/Safari", isDirectory: true)
        let source = try safari(expected, site: "https://intended.test/")
        let other = root.appendingPathComponent("unrelated-source", isDirectory: true)
        _ = try safari(other, site: "https://wrong-source.test/")
        let bytes = try Data(contentsOf: source)
        let (store, model) = try await fixture(root, "wrong-folder")
        let session = BrowserImportSession(homeURL: home)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: source.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: source.path) }
        session.importFromBrowser(using: model)
        try await settle(session)
        try require(session.needsAccess, "protected source must request access")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: source.path)
        session.allowAccess(to: other, using: model)
        try await settle(session)
        let untouched = try await store.execute(["op": "snapshot"])
        try require(!session.imported && session.needsAccess && untouched.pages.count == 1 && untouched.history.isEmpty,
                    "a wrong-folder grant must not silently import a different browser source")
        session.allowAccess(to: expected, using: model)
        try await settle(session)
        try require(!session.imported && session.payload?.sites.first?.url == "https://intended.test/",
                    "the correct grant resumes review without importing")
        await session.performImport(using: model)
        let imported = try await store.execute(["op": "snapshot"])
        try require(session.imported && imported.pages.count == 1 && imported.bookmarks.first?.url == "https://intended.test/" && model.livePageCount == 0,
                    "the correct grant resumes the original import without loading imported pages")
        try require(try Data(contentsOf: source) == bytes, "permission retry preserves source bytes")
    }

    @MainActor static func manualPreview(_ root: URL) async throws {
        let export = root.appendingPathComponent("manual-export", isDirectory: true)
        try FileManager.default.createDirectory(at: export, withIntermediateDirectories: true)
        let file = export.appendingPathComponent("Bookmarks.html")
        try Data("<!DOCTYPE NETSCAPE-Bookmark-file-1><DL><DT><A HREF=\"https://manual.test/\">Manual site</A></DL>".utf8).write(to: file)
        let (store, model) = try await fixture(root, "manual")
        let session = BrowserImportSession(homeURL: root.appendingPathComponent("empty-home"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        session.read(file)
        try await settle(session)
        try require(session.needsAccess && session.manualPreview, "a denied manual export keeps its preview intent")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        session.allowAccess(to: export, using: model)
        try await settle(session)
        let untouched = try await store.execute(["op": "snapshot"])
        try require(!session.imported && session.manualPreview && session.payload?.sites.first?.url == "https://manual.test/" && untouched.pages.count == 1,
                    "granting access to a manual export resumes preview and cannot auto-import it")
        await session.performImport(using: model)
        try require(session.imported, "the manual preview still has an explicit working Import action")
    }

    @MainActor static func selectedProfile(_ root: URL) async throws {
        let home = root.appendingPathComponent("chrome-home", isDirectory: true)
        let chromeRoot = home.appendingPathComponent("Library/Application Support/Google/Chrome", isDirectory: true)
        _ = try chrome(chromeRoot.appendingPathComponent("Default", isDirectory: true), site: "https://default.test/")
        let selected = chromeRoot.appendingPathComponent("Profile 2", isDirectory: true)
        let file = try chrome(selected, site: "https://selected.test/")
        let (store, model) = try await fixture(root, "profile")
        let session = BrowserImportSession(homeURL: home)
        session.select(.chrome)
        session.importFromBrowser(using: model)
        try await settle(session)
        try require(session.sources.count == 2 && !session.imported, "multiple Chrome profiles require a choice")
        session.selectedSourceID = "chrome/Profile 2"
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        session.importFromBrowser(using: model)
        try await settle(session)
        try require(session.needsAccess && session.accessFolder.standardizedFileURL == selected.standardizedFileURL,
                    "access recovery targets the chosen Chrome profile, not the default Chrome root")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        session.allowAccess(to: selected, using: model)
        try await settle(session)
        try require(!session.imported && session.payload?.sites.first?.url == "https://selected.test/", "grant must resume preview")
        await session.performImport(using: model)
        let result = try await store.execute(["op": "snapshot"])
        try require(session.imported && session.selectedSourceID == "chrome/Profile 2" && result.pages.count == 1 && result.bookmarks.first?.url == "https://selected.test/",
                    "the chosen profile survives permission recovery and other profiles are untouched")
    }

    @MainActor static func cancelledRequest(_ root: URL) async throws {
        let home = root.appendingPathComponent("cancel-home", isDirectory: true)
        let directory = home.appendingPathComponent("Library/Safari", isDirectory: true)
        let file = try safari(directory, site: "https://stale-grant.test/")
        let (store, model) = try await fixture(root, "cancel")
        let session = BrowserImportSession(homeURL: home)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        session.importFromBrowser(using: model)
        try await settle(session)
        try require(session.needsAccess)
        session.select(.chrome)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        session.allowAccess(to: directory, using: model)
        try await settle(session)
        let result = try await store.execute(["op": "snapshot"])
        try require(!session.imported && session.payload == nil && session.error == nil && result.pages.count == 1,
                    "a late folder grant cannot import data after its browser request was cancelled")
        session.select(.safari)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        session.importFromBrowser(using: model)
        try await settle(session)
        guard let oldID = session.accessRequest?.id else { throw TestFailure(description: "expected an access request") }
        session.cancelReading()
        session.importFromBrowser(using: model)
        try await settle(session)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        session.allowAccess(to: directory, requestID: oldID, using: model)
        try await settle(session)
        try require(session.needsAccess && !session.imported && session.payload == nil,
                    "an earlier grant response cannot satisfy a newer request for the same folder")
    }

    @MainActor static func repeatedDenial(_ root: URL) async throws {
        let home = root.appendingPathComponent("blocked-home", isDirectory: true)
        let directory = home.appendingPathComponent("Library/Safari", isDirectory: true)
        let file = try safari(directory, site: "https://retry-after-settings.test/")
        let (store, model) = try await fixture(root, "blocked")
        let session = BrowserImportSession(homeURL: home)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        session.importFromBrowser(using: model)
        try await settle(session)
        session.allowAccess(to: directory, using: model)
        try await settle(session)
        try require(session.needsAccess && session.accessStillDenied && session.error != nil && !session.imported,
                    "a repeated denial explains system access and leaves an explicit retry without opening another panel")
        let unchanged = try await store.execute(["op": "snapshot"])
        try require(unchanged.pages.count == 1)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        session.retryAccess(using: model)
        try await settle(session)
        try require(!session.imported && session.payload != nil && !session.needsAccess && !session.accessStillDenied,
                    "retry after system access changes resumes the same pending review")
        await session.performImport(using: model)
        try require(session.imported, "the reviewed data can then be imported explicitly")
    }

    @MainActor static func changedProfile(_ root: URL) async throws {
        let home = root.appendingPathComponent("changed-home", isDirectory: true)
        let chromeRoot = home.appendingPathComponent("Library/Application Support/Google/Chrome", isDirectory: true)
        _ = try chrome(chromeRoot.appendingPathComponent("Default", isDirectory: true), site: "https://new-choice.test/")
        let previous = chromeRoot.appendingPathComponent("Profile 2", isDirectory: true)
        let file = try chrome(previous, site: "https://old-choice.test/")
        let (store, model) = try await fixture(root, "changed-profile")
        let session = BrowserImportSession(homeURL: home)
        session.select(.chrome)
        session.importFromBrowser(using: model)
        try await settle(session)
        session.selectedSourceID = "chrome/Profile 2"
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        session.importFromBrowser(using: model)
        try await settle(session)
        guard let previousID = session.accessRequest?.id else { throw TestFailure(description: "expected denied profile request") }
        session.selectedSourceID = "chrome/Default"
        try require(!session.needsAccess && !session.accessStillDenied,
                    "changing the displayed Chrome profile must invalidate recovery for the old profile")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        session.allowAccess(to: previous, requestID: previousID, using: model)
        session.importFromBrowser(using: model)
        try await settle(session)
        try require(!session.imported && session.payload?.sites.first?.url == "https://new-choice.test/", "new profile is reviewed before writing")
        await session.performImport(using: model)
        let result = try await store.execute(["op": "snapshot"])
        try require(session.imported && result.pages.count == 1 && result.bookmarks.first?.url == "https://new-choice.test/",
                    "imported data must match the newly displayed profile after an old grant response")
    }

    @MainActor static func cancelledDenial(_ root: URL) async throws {
        let home = root.appendingPathComponent("cancel-blocked-home", isDirectory: true)
        let directory = home.appendingPathComponent("Library/Safari", isDirectory: true)
        let file = try safari(directory, site: "https://reopen-import.test/")
        let (_, model) = try await fixture(root, "cancel-blocked")
        let session = BrowserImportSession(homeURL: home)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        session.importFromBrowser(using: model)
        try await settle(session)
        session.allowAccess(to: directory, using: model)
        try await settle(session)
        try require(session.accessStillDenied)
        session.cancelReading()
        try require(!session.accessStillDenied && !session.needsAccess,
                    "closing a denied import must not leave a Try again action without its pending operation")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        session.importFromBrowser(using: model)
        try await settle(session)
        try require(!session.imported && session.payload != nil, "reopening prepares a review")
        await session.performImport(using: model)
        try require(session.imported, "reopening import after cancellation must have a working primary action")
    }

    @MainActor static func wait(_ description: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<500 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw TestFailure(description: description)
    }

    @MainActor static func nativePanel(_ root: URL, manualConfirmation: Bool = false) async throws {
        print("START: native permission panel")
        let directory = root.appendingPathComponent("known-browser-folder", isDirectory: true)
        _ = try safari(directory, site: "https://panel.test/")
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 760, height: 520), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        defer { window.close() }
        let request = BrowserImportAccessRequest(browser: .safari, folderURL: directory)
        let grant = BrowserImportFolderGrant(request: request)
        let panel = grant.makePanel()
        var response: NSApplication.ModalResponse?
        var presentedTarget = false
        let cancellation = Timer(timeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                if window.attachedSheet === panel, panel.directoryURL.map(request.accepts) == true {
                    presentedTarget = true
                    if !manualConfirmation { panel.cancel(nil) }
                }
            }
        }
        RunLoop.main.add(cancellation, forMode: .common)
        RunLoop.main.add(cancellation, forMode: .modalPanel)
        defer { cancellation.invalidate() }
        print("GRANT TARGET: \(directory.path)")
        // Apple forbids programmatic ok(_:) since macOS 10.15. Confirmation is
        // exercised only by the separate interactive CUA probe, using the real button.
        panel.beginSheetModal(for: window) { response = $0 }
        defer { if response == nil { panel.cancel(nil) } }
        if manualConfirmation {
            while response == nil { try await Task.sleep(for: .milliseconds(50)) }
            try require(response == .OK && panel.url.map(request.accepts) == true,
                        "one real UI confirmation must return the known folder without file selection")
            print("PASS: real UI confirmation returned the exact known folder")
        } else {
            try await wait("the preopened folder grant must cancel cleanly") { response != nil }
            try require(presentedTarget && response == .cancel, "a known-folder access panel opens and cancels without granting another source")
        }
        do {
            try grant.panel(panel, validate: root)
            throw TestFailure(description: "a parent folder must not pass the narrow grant validation")
        } catch let failure as TestFailure { throw failure }
        catch { }
        withExtendedLifetime(grant) { }
        print("PASS: native permission panel restricts its grant to the known folder")
    }
}
