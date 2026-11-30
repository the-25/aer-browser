import AppKit
import WebKit

@main struct BookmarksPanelTests {
    @MainActor static func main() async {
        do {
            _ = NSApplication.shared
            let store = CoreStore(inMemory: ())
            let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
            await model.restore()
            try await model.addBookmark(url: "https://example.net/path", title: "Example")
            try require(model.bookmarks.count == 1 && model.bookmarks[0].title == "Example", "Adding a page must publish its bookmark")
            try await model.addBookmark(url: "https://example.net/path", title: "Example")
            try require(model.bookmarks.count == 1, "Saving an existing page must not remove or duplicate it")
            let repeated = try await store.execute(["op": "bookmark_add", "url": "https://example.net/path", "title": "Other window"])
            try require(repeated.bookmarks.count == 1 && repeated.bookmarks[0].title == "Example", "A stale window must not delete or replace an existing bookmark")
            let id = model.bookmarks[0].id
            try await model.removeBookmark(id)
            let snapshot = try await store.execute(["op": "snapshot"])
            try require(model.bookmarks.isEmpty && snapshot.bookmarks.isEmpty, "Removing a bookmark must persist")
            let privateModel = BrowserModel(store: store, websiteDataStore: .nonPersistent(), isPrivate: true)
            await privateModel.restore()
            do {
                try await privateModel.addBookmark(url: "https://private.example/", title: "Private")
                throw TestFailure(description: "Private bookmarks must not be saved")
            } catch is CoreStoreError { }
            try require(try await store.execute(["op": "snapshot"]).bookmarks.isEmpty, "Private browsing must not modify regular bookmarks")
            print("PASS: bookmarks add, avoid duplicates, remove and respect private storage")
        } catch { reportTestFailure(error) }
    }
}
