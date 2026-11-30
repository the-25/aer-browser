import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

@MainActor private final class UniversalImportFixtureHost: NSHostingView<AnyView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor private final class UniversalImportFixtureWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

@main struct UniversalImportUITests {
    @MainActor static func main() {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        let delegate = UniversalImportTestDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }

    @MainActor fileprivate static func runChecks() async {
        do {
            try await verify()
            NSApp.terminate(nil)
        } catch { reportTestFailure(error) }
    }

    @MainActor private static func verify() async throws {
        let originalLanguage = AerL10n.language
        AerL10n.language = "en"
        defer { AerL10n.language = originalLanguage }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aer-universal-import-ui-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let vivaldi = home.appendingPathComponent("Library/Application Support/Vivaldi/Default", isDirectory: true)
        try FileManager.default.createDirectory(at: vivaldi, withIntermediateDirectories: true)
        try Data(#"{"version":1,"roots":{"bookmark_bar":{"type":"folder","children":[{"type":"url","url":"https://vivaldi-choice.test/","name":"Vivaldi site"}]}}}"#.utf8)
            .write(to: vivaldi.appendingPathComponent("Bookmarks"))
        let file = root.appendingPathComponent("Export.html")
        try Data(#"<!DOCTYPE NETSCAPE-Bookmark-file-1><DL><DT><A HREF="https://universal-file.test/">Universal site</A></DL>"#.utf8).write(to: file)

        let store = CoreStore(databaseURL: root.appendingPathComponent("ui.sqlite3"))
        _ = try await store.execute(["op": "save_session", "pages": [["id": "home", "title": "New Tab", "url": "", "pinned": false]], "activeID": "home"])
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await model.restore()
        let session = BrowserImportSession(homeURL: home)
        let palette = AerPalette(.light)
        let host = UniversalImportFixtureHost(rootView: AnyView(
            BrowserImportView(model: model, session: session, palette: palette)
                .padding(20).frame(width: 440, height: 410, alignment: .top)
                .background(palette.canvas).preferredColorScheme(.light)))
        let window = UniversalImportFixtureWindow(contentRect: NSRect(x: 120, y: 120, width: 440, height: 410),
                                                 styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Import UI fixture"
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        defer { session.cancelReading(); window.orderOut(nil); window.contentView = nil }
        await settle()
        try capture(host, name: "universal-import-initial")

        try require(session.sources.isEmpty && session.payload == nil && !session.busy,
                    "Showing all browser choices must not discover or read a profile")

        if CommandLine.arguments.contains("--manual") {
            try await manualChecks(session: session, store: store, model: model, host: host, window: window, bookmarksFile: file)
            return
        }

        session.select(.vivaldi)
        await settle()
        try require(session.browser == .vivaldi && session.sources.isEmpty,
                    "Choosing Vivaldi must change the active source without discovering Chrome")
        session.importFromBrowser(using: model)
        try await wait("The selected Vivaldi source must prepare review") { !session.busy && session.preview != nil }
        try require(!session.imported, "Review must not write the selected source")
        await session.performImport(using: model)
        var snapshot = try await store.execute(["op": "snapshot"])
        try require(snapshot.pages.count == 1 && snapshot.bookmarks.first?.url == "https://vivaldi-choice.test/" && model.livePageCount == 0,
                    "The selected Vivaldi source must import its fixture profile without loading its saved site")

        session.select(.other)
        await settle()
        try require(session.browser == .other && !session.imported && session.payload == nil,
                    "Switching to another browser must clear the completed direct source")
        session.importFromBrowser(using: model)
        try require(!session.busy && session.sources.isEmpty && session.payload == nil,
                    "Other browser must never dispatch a direct browser-profile discovery")

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        session.read(file)
        try await wait("An unreadable HTML export must finish with a useful recovery") { !session.busy }
        try require(session.error != nil && !session.needsAccess && session.payload == nil && !session.imported,
                    "An unreadable chosen HTML file must ask for a readable export without requesting a profile-folder grant")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)

        session.read(file)
        try await wait("The HTML export must prepare its review state") { !session.busy && session.payload != nil }
        await settle()
        try require(session.manualPreview && session.payload?.browser == .other && !session.includeHistory && session.includeSites && !session.imported,
                    "A file from another browser must prepare only bookmarks for explicit review")
        snapshot = try await store.execute(["op": "snapshot"])
        try require(snapshot.pages.count == 1 && snapshot.bookmarks.count == 1 && snapshot.history.isEmpty,
                    "Preparing another browser's bookmarks must not silently import them")
        session.includeSites = false
        await session.performImport(using: model)
        snapshot = try await store.execute(["op": "snapshot"])
        try require(!session.imported && snapshot.pages.count == 1 && snapshot.bookmarks.count == 1,
                    "No data must import when the preview's saved sites are deselected")
        session.includeSites = true
        await session.performImport(using: model)
        snapshot = try await store.execute(["op": "snapshot"])
        try require(session.imported && snapshot.pages.count == 1 && snapshot.bookmarks.contains(where: { $0.url == "https://universal-file.test/" }) && snapshot.history.isEmpty && model.livePageCount == 0,
                    "Explicit import must add only the reviewed HTML bookmarks without creating a WebView")
        print("PASS: import view renders; selected Vivaldi and Other workflows, unreadable HTML recovery, no-write preview and explicit bookmarks-only import")
    }

    /// Passive fixture: only real CUA input may activate the production buttons
    /// and accept the native file panel. No event synthesis runs in this mode.
    @MainActor private static func manualChecks(session: BrowserImportSession, store: CoreStore, model: BrowserModel,
                                               host: NSView, window: NSWindow, bookmarksFile: URL) async throws {
        print("MANUAL_BOOKMARKS_FILE: \(bookmarksFile.path)")
        print("MANUAL: Open From another browser and click Vivaldi. Click Import selected data and Import more. Open From another browser if needed, choose the fixture HTML file, deselect and reselect Bookmarks, then import.")
        fflush(stdout)
        var sawDirectImport = false
        var sawPreview = false
        var sawDeselection = false
        var checkedPanels = Set<ObjectIdentifier>()
        let deadline = Date().addingTimeInterval(600)
        while Date() < deadline {
            if let panel = window.attachedSheet as? NSOpenPanel, checkedPanels.insert(ObjectIdentifier(panel)).inserted {
                try require(panel.canChooseFiles && !panel.canChooseDirectories && !panel.allowsMultipleSelection && !panel.allowsOtherFileTypes,
                            "The universal fallback must choose one bookmarks file without accepting a profile folder")
                let extensions = Set(panel.allowedContentTypes.flatMap { $0.tags[.filenameExtension] ?? [] }.map { $0.lowercased() })
                try require(extensions.contains("html") && extensions.contains("htm"),
                            "The universal file panel must restrict selection to HTML bookmarks exports")
                print("MANUAL: HTML-only native file chooser observed")
                fflush(stdout)
            }
            if session.browser == .vivaldi && session.imported && !sawDirectImport {
                let snapshot = try await store.execute(["op": "snapshot"])
                try require(snapshot.pages.count == 1 && snapshot.bookmarks.contains(where: { $0.url == "https://vivaldi-choice.test/" }) && snapshot.history.isEmpty && model.livePageCount == 0,
                            "The real Vivaldi button must import only its fixture source without loading the saved site")
                sawDirectImport = true
                print("MANUAL: Vivaldi direct button imported its source without loading a WebView")
                fflush(stdout)
            }
            if session.browser == .other && session.manualPreview && session.payload != nil && !session.imported && !session.importing {
                let snapshot = try await store.execute(["op": "snapshot"])
                try require(sawDirectImport && snapshot.pages.count == 1 && snapshot.bookmarks.count == 1 && snapshot.history.isEmpty && session.payload?.history.isEmpty == true && session.payload?.sites.first?.url == "https://universal-file.test/",
                            "Confirming universal HTML from Vivaldi must switch to Other browser and preview without writing")
                if !sawPreview {
                    sawPreview = true
                    try capture(host, name: "universal-import-manual-preview")
                    print("MANUAL: universal HTML changed source to Other browser and prepared a no-write preview")
                    fflush(stdout)
                }
                if !session.includeSites { sawDeselection = true }
            }
            if session.browser == .other && session.imported {
                let snapshot = try await store.execute(["op": "snapshot"])
                try require(sawDirectImport && sawPreview && sawDeselection && snapshot.pages.count == 1 && snapshot.bookmarks.contains(where: { $0.url == "https://universal-file.test/" }) && snapshot.history.isEmpty && model.livePageCount == 0,
                            "The real preview checkbox and explicit Import data button must import only the selected bookmarks")
                try capture(host, name: "universal-import-manual-success")
                let result: [String: Any] = ["pages": snapshot.pages.map(\.url), "historyCount": snapshot.history.count,
                                             "livePageCount": model.livePageCount, "source": session.browser.rawValue,
                                             "reviewedBeforeImport": sawPreview, "deselectionObserved": sawDeselection]
                try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to:
                    URL(fileURLWithPath: ".build/tests/universal-import-manual-result.json"))
                print("PASS: real CUA browser choice, Vivaldi direct button, HTML-only panel confirmation, automatic Other browser mode, no-write preview, saved-sites checkbox and explicit import; zero live WebViews")
                fflush(stdout)
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw TestFailure(description: "The passive universal import CUA fixture timed out after 600 seconds")
    }

    @MainActor private static func capture(_ host: NSView, name: String) throws {
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            throw TestFailure(description: "Could not capture the native import fixture")
        }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            throw TestFailure(description: "Could not encode the native import fixture capture")
        }
        try data.write(to: URL(fileURLWithPath: ".build/tests/" + name + ".png"))
    }

    @MainActor private static func wait(_ description: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<500 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw TestFailure(description: description)
    }

    @MainActor private static func settle() async {
        try? await Task.sleep(for: .milliseconds(100))
        await Task.yield()
    }
}

@MainActor private final class UniversalImportTestDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { await UniversalImportUITests.runChecks() }
    }
}
