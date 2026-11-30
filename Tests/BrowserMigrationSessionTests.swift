import AppKit
import Foundation
import WebKit

@main enum BrowserMigrationSessionTests {
    @MainActor static func main() async {
        do {
            _ = NSApplication.shared
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("aer-migration-session-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let profile = root.appendingPathComponent("home/Library/Application Support/Vivaldi/Default")
            try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
            let bytes = Data(#"{"version":1,"roots":{"bookmark_bar":{"type":"folder","children":[{"type":"url","name":"Saved example","url":"https://saved.example.test/"}]}}}"#.utf8)
            try bytes.write(to: profile.appendingPathComponent("Bookmarks"))
            let store = CoreStore(databaseURL: root.appendingPathComponent("destination.sqlite3"))
            _ = try await store.execute(["op":"save_session", "pages":[["id":"home", "title":"New Tab", "url":"", "pinned":false]], "activeID":"home"])
            let model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), passwordStore: InMemoryPasswordStore())
            await model.restore()
            defer { model.shutdown() }
            let session = BrowserImportSession(homeURL: root.appendingPathComponent("home"))
            session.select(.vivaldi)
            session.importFromBrowser(using: model)
            for _ in 0..<500 {
                if !session.busy { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            try require(!session.busy && session.error == nil && session.payload?.sites.count == 1,
                        "The chosen Vivaldi profile must prepare its real bookmark preview")
            try require(session.preview?.availableCategories == [.bookmarks] && session.reviewSourceName?.contains("Vivaldi") == true,
                        "A profile review must name its source and show only discovered categories")
            let preview = try await store.execute(["op":"snapshot"])
            try require(!session.imported && preview.pages.count == 1 && preview.bookmarks.isEmpty,
                        "Direct browser discovery must preview before writing; bookmarks must not silently become tabs")
            session.includeHistory = false
            session.includeSites = true
            await session.performImport(using: model)
            let imported = try await store.execute(["op":"snapshot"])
            try require(session.imported && imported.pages.count == 1 && imported.bookmarks.count == 1 && imported.activeID == "home",
                        "Selected bookmarks must be stored separately while local tab and active identity remain intact")
            try require(session.result?.categories == [.bookmarks], "The result must report only confirmed categories")
            session.resetReview()
            try require(!session.imported && session.preview == nil && session.result == nil && session.reviewSourceName == nil &&
                        session.browser == .vivaldi && session.selectedSourceID != nil,
                        "Returning to source selection must clear the review and keep the browser profile choice")
            try require(model.livePageCount == 0 && (try Data(contentsOf: profile.appendingPathComponent("Bookmarks"))) == bytes,
                        "Import must not load inactive websites or alter the source")
            try await oneClickProfileImport(root, model: model)
            try await passwordCSVEndToEnd(root)
            try unreadableOnlyProfileExplainsRecovery(root)
            print("PASS: direct import prepares a no-write preview and imports selected bookmarks separately without loading websites")
        } catch { reportTestFailure(error) }
    }

    @MainActor static func oneClickProfileImport(_ root: URL, model: BrowserModel) async throws {
        let session = BrowserImportSession(homeURL: root.appendingPathComponent("home"), automaticallyImportProfiles: true)
        session.startFromBrowser(.vivaldi, using: model)
        for _ in 0..<500 {
            if !session.busy { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try require(session.imported && session.result?.categories == [.bookmarks] && model.bookmarks.count == 1,
                    "One click must apply the single profile and preserve existing bookmarks")

        let otherProfile = root.appendingPathComponent("home/Library/Application Support/Vivaldi/Profile 2")
        try FileManager.default.createDirectory(at: otherProfile, withIntermediateDirectories: true)
        try Data(#"{"version":1,"roots":{"bookmark_bar":{"type":"folder","children":[{"type":"url","name":"Second profile","url":"https://second-profile.test/"}]}}}"#.utf8)
            .write(to: otherProfile.appendingPathComponent("Bookmarks"))
        session.startFromBrowser(.vivaldi, using: model)
        for _ in 0..<500 {
            if !session.busy { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try require(!session.imported && session.preview == nil && session.sources.count == 2 && model.bookmarks.count == 1,
                    "Several profiles must wait for an explicit profile choice")
        session.selectedSourceID = session.sources.first { $0.url.lastPathComponent == "Profile 2" }?.id
        session.importFromBrowser(using: model)
        for _ in 0..<500 {
            if !session.busy { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try require(session.imported && model.bookmarks.contains(where: { $0.url == "https://second-profile.test/" }),
                    "Confirming the selected profile must import it immediately")
    }

    static func unreadableOnlyProfileExplainsRecovery(_ root: URL) throws {
        let profile = root.appendingPathComponent("unreadable-only", isDirectory: true)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try Data("not a database".utf8).write(to: profile.appendingPathComponent("Login Data"))
        let preview = try BrowserMigrationPreviewReader.read(at: profile, browser: .chrome)
        try require(preview.secrets.passwordCount == 0 && !preview.secrets.notes.isEmpty,
                    "A profile with only unreadable protected data must explain the CSV fallback instead of hiding the failure")
    }

    @MainActor static func passwordCSVEndToEnd(_ root: URL) async throws {
        let csv = root.appendingPathComponent("fixture-passwords.csv")
        let contents = Data("URL,Username,Password\nhttps://existing.test,alice,source-value\nhttps://new.test,bob,new-value\nhttp://unsafe.test,bad,invalid\n".utf8)
        try contents.write(to: csv)
        let vault = InMemoryPasswordStore()
        guard let existingURL = URL(string: "https://existing.test"), let existingOrigin = PasswordOrigin(url: existingURL),
              let newURL = URL(string: "https://new.test"), let newOrigin = PasswordOrigin(url: newURL) else {
            throw TestFailure(description: "Invalid credential fixture origins")
        }
        let existing = SavedPasswordID(origin: existingOrigin, username: "alice")
        let new = SavedPasswordID(origin: newOrigin, username: "bob")
        try await vault.save("local-value", for: existing)
        let core = CoreStore(databaseURL: root.appendingPathComponent("csv-destination.sqlite3"))
        let model = BrowserModel(store: core, websiteDataStore: .nonPersistent(), passwordStore: vault)
        await model.restore()
        defer { model.shutdown() }
        let session = BrowserImportSession()
        session.read(csv)
        for _ in 0..<500 {
            if !session.busy { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try require(!session.busy && session.preview?.secrets.passwordCount == 3 && !session.imported,
                    "CSV selection must prepare a no-write count")
        try require(session.preview?.availableCategories == [.passwords] && session.reviewSourceName == csv.lastPathComponent,
                    "A password file must display only its filename and the passwords category")
        let existingBefore = try await vault.password(for: existing)
        let newBefore = try await vault.password(for: new)
        try require(existingBefore == "local-value" && newBefore == nil,
                    "Preview must not alter the destination password store")
        await session.performImport(using: model)
        try require(session.imported && session.result?.passwords.imported == 1 && session.result?.passwords.existing == 1 &&
                    session.result?.passwords.skipped == 1 && session.result?.hasIssues == true &&
                    session.result?.categories == [.passwords],
                    "The result must distinguish imported, existing and unsafe CSV credentials")
        let existingAfter = try await vault.password(for: existing)
        let newAfter = try await vault.password(for: new)
        try require(existingAfter == "local-value" && newAfter == "new-value" && (try Data(contentsOf: csv)) == contents,
                    "Import must preserve the local password, add the selected one and leave its source unchanged")
    }
}
