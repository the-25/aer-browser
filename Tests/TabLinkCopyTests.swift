import AppKit
import WebKit

@main struct TabLinkCopyTests {
    @MainActor static func main() async {
        do { try await run() }
        catch { reportTestFailure(error) }
    }

    @MainActor private static func run() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-tab-copy-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = CoreStore(databaseURL: folder.appendingPathComponent("copy.sqlite3"))
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await model.restore()
        let original = [PageRecord(id: "active", title: "Active", url: ""),
                        PageRecord(id: "background", title: "Background", url: "https://example.org/background?q=1#part"),
                        PageRecord(id: "pin", title: "Pinned", url: "https://example.net/pinned", pinned: true)]
        model.pages = original
        model.activeID = "active"
        model.searchText = "An unfinished query"
        model.searchEdited = true
        model.searchExpanded = true
        let focusToken = model.searchFocusToken
        let views = model.livePageCount
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let input = NSTextField(frame: CGRect(x: 10, y: 10, width: 260, height: 24))
        window.contentView?.addSubview(input)
        _ = window.makeFirstResponder(input)
        let responder = window.firstResponder
        defer { window.close() }

        try require(model.copyPageLink("background", to: board), "A background tab's context action must copy that tab, even when the active page is blank")
        try require(board.string(forType: .URL) == "https://example.org/background?q=1#part" && board.string(forType: .string) == "https://example.org/background?q=1#part",
                    "Copy must put the full chosen URL, including query and fragment, on both pasteboard types")
        try require(model.copyPageLink("pin", to: board) && board.string(forType: .string) == "https://example.net/pinned",
                    "Pinned tabs must support the same copy action")
        try require(model.pages == original && model.activeID == "active" && model.livePageCount == views,
                    "Copying a background or pinned tab must preserve selection and session without creating WebViews")
        try require(model.searchText == "An unfinished query" && model.searchEdited && model.searchExpanded && model.searchFocusToken == focusToken && window.firstResponder === responder,
                    "Copy must preserve the search draft and native first responder")

        for (id, address) in [("blank", ""), ("internal", "about:blank"), ("script", "javascript:alert(1)"), ("hostless", "https:///"), ("relative", "some text")] {
            model.pages.append(PageRecord(id: id, title: id, url: address))
            try require(model.pageLink(id) == nil && !model.copyPageLink(id, to: board), "Blank or unusable tab URLs must disable copying")
            try require(board.string(forType: .string) == "https://example.net/pinned" && board.string(forType: .URL) == "https://example.net/pinned",
                        "An unavailable copy action must preserve the existing clipboard")
        }
        try require(model.pageLink("missing") == nil && !model.copyPageLink("missing", to: board), "A removed tab must not copy a stale URL")

        model.pages.append(PageRecord(id: "live", title: "Live", url: "about:blank"))
        model.activeID = "live"
        guard let webView = model.webView(for: "live") else { throw TestFailure(description: "The visible fixture tab must create its WebView") }
        webView.loadHTMLString("<title>Live document</title><p>Local fixture</p>", baseURL: URL(string: "https://live.example/redirected?from=tab#here")!)
        try await waitUntil("The local HTML fixture must acquire its actual URL") { webView.url?.absoluteString == "https://live.example/redirected?from=tab#here" && !webView.isLoading }
        let index = model.pages.firstIndex { $0.id == "live" }!
        model.pages[index].url = "https://stale.example/old-address"
        model.activeID = "active"
        try require(model.copyPageLink("live", to: board) && board.string(forType: .URL) == "https://live.example/redirected?from=tab#here",
                    "The live WebView address must win when stored tab metadata is stale")
        model.activeID = "live"
        try require(model.copyCurrentPageLink(to: board) && board.string(forType: .string) == "https://live.example/redirected?from=tab#here",
                    "The Search copy action must share the current live URL rules")
        print("PASS: chosen background/pinned tab URL and text copying, lazy metadata, stale live URLs, invalid URL guards, selection/draft/native focus preservation")
    }

    @MainActor private static func waitUntil(_ message: String, condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        try require(false, message)
    }
}
