import AppKit
import SwiftUI
import WebKit
import Darwin

/// Exercise the production SwiftUI/AppKit host, not only the model's cache.
/// Recreating a document on activation, retaining an old representable or keeping
/// a script-handler/monitor cycle makes these identity and weak-reference checks fail.
@main struct TabLifecycleTests {
    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    guard CommandLine.arguments.count == 2, let port = Int(CommandLine.arguments[1]) else {
                        throw TestFailure(description: "Local lifecycle fixture port required")
                    }
                    for privateMode in [false, true] {
                        try await run(port: port, privateMode: privateMode)
                    }
                    print("PASS: hosted ordinary/private tabs preserve WebView/document/scroll on switching and split rearrangement; closed/sleeping pages, native containers and final model are released")
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private final class Clock { var now: TimeInterval = 0 }
    @MainActor private final class ModelReference {
        weak var value: BrowserModel?
        init(_ model: BrowserModel?) { value = model }
    }
    @MainActor private final class References {
        weak var view: WKWebView?
        weak var page: WebPage?
        weak var container: NSView?
        let identity: ObjectIdentifier

        init(_ view: WKWebView) throws {
            self.view = view
            self.page = view.uiDelegate as? WebPage
            self.container = view.superview
            identity = ObjectIdentifier(view)
            try require(page != nil && container != nil && view.window != nil,
                        "Fixture must capture a production WebPage attached through SplitPageHost")
        }
        var released: Bool { view == nil && page == nil && container == nil }
    }

    @MainActor private static func run(port: Int, privateMode: Bool) async throws {
        let base = "http://127.0.0.1:\(port)"
        let clock = Clock()
        var model: BrowserModel? = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent(),
                                               tabSleepClock: { clock.now }, isPrivate: privateMode)
        let releasedModel = ModelReference(model)
        let window = NSWindow(contentRect: CGRect(x: 40, y: 40, width: 1040, height: 760),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            model?.shutdown()
            window.contentView = nil
            window.close()
        }
        await model!.restore()
        model!.navigate(URL(string: base + "/a")!)
        let firstID = model!.activeID
        window.contentView = NSHostingView(rootView: BrowserRootView(model: model!))
        window.makeKeyAndOrderFront(nil)
        try await ready(model!, id: firstID, window: window)
        let first = try references(model!, id: firstID)
        let firstDocument = try await prepare(first, marker: "first-document", scroll: 1234)

        model!.newPage()
        model!.navigate(URL(string: base + "/b")!)
        let secondID = model!.activeID
        try await ready(model!, id: secondID, window: window)
        let second = try references(model!, id: secondID)
        let secondDocument = try await prepare(second, marker: "second-document", scroll: 1666)
        try require(first.view != nil && first.page != nil,
                    "Inactive visited tabs retain their document until close or automatic sleep")

        for _ in 0..<6 {
            model!.activatePage(firstID)
            try await ready(model!, id: firstID, window: window)
            try await preserved(first, document: firstDocument, marker: "first-document", scroll: 1234)
            model!.activatePage(secondID)
            try await ready(model!, id: secondID, window: window)
            try await preserved(second, document: secondDocument, marker: "second-document", scroll: 1666)
        }

        try require(model!.placePage(firstID, on: .left, fraction: 0.5))
        try await ready(model!, id: firstID, window: window)
        try await ready(model!, id: secondID, window: window)
        try require(model!.placePage(secondID, on: .bottom, fraction: 0.5, relativeTo: firstID))
        model!.resizeSplit(0.6)
        try await ready(model!, id: firstID, window: window)
        try await ready(model!, id: secondID, window: window)
        try await preserved(first, document: firstDocument, marker: "first-document", scroll: 1234)
        try await preserved(second, document: secondDocument, marker: "second-document", scroll: 1666)

        // Physical leaf closure repairs a saved arrangement without closing its siblings.
        model!.closePage(secondID)
        try await wait("Closing an attached split tab releases WebPage, WKWebView and native container") { second.released }
        try await ready(model!, id: firstID, window: window)
        try await preserved(first, document: firstDocument, marker: "first-document", scroll: 1234)
        model!.closePage(firstID)
        try await wait("Closing the last attached tab releases its document while the browser remains open") { first.released }
        try require(model!.pages.count == 1 && model!.isNewPage && model!.livePageCount == 0,
                    "Closing the last tab leaves only a metadata placeholder")

        // The common tab's cross closes every attached leaf as one undo entry.
        model!.navigate(URL(string: base + "/group-a")!)
        let groupFirstID = model!.activeID
        try await ready(model!, id: groupFirstID, window: window)
        model!.newPage()
        model!.navigate(URL(string: base + "/group-b")!)
        let groupSecondID = model!.activeID
        try await ready(model!, id: groupSecondID, window: window)
        try require(model!.placePage(groupFirstID, on: .left, fraction: 0.5))
        try await ready(model!, id: groupFirstID, window: window)
        try await ready(model!, id: groupSecondID, window: window)
        let groupedFirst = try references(model!, id: groupFirstID)
        let groupedSecond = try references(model!, id: groupSecondID)
        _ = try await prepare(groupedFirst, marker: "closed-group-first", scroll: 1000)
        _ = try await prepare(groupedSecond, marker: "closed-group-second", scroll: 1200)
        model!.closeTab(model!.activeTabID)
        try await wait("Closing a common tab releases both WebPages, WebViews and native containers") {
            groupedFirst.released && groupedSecond.released
        }
        try require(model!.pages.count == 1 && model!.isNewPage && model!.livePageCount == 0 && model!.splitLayout == nil,
                    "Closing the final common tab leaves only a metadata placeholder and no retained split documents")
        try require(model!.reopenClosedPage() && Set(model!.visiblePageIDs) == [groupFirstID, groupSecondID],
                    "One undo must restore both physical leaves through their saved common tab")
        try await ready(model!, id: groupFirstID, window: window)
        try await ready(model!, id: groupSecondID, window: window)
        let reopenedGroupFirst = try references(model!, id: groupFirstID)
        let reopenedGroupSecond = try references(model!, id: groupSecondID)
        let reopenedFirstMarker = try await string(reopenedGroupFirst, "String(window.__tabLifecycleMarker)")
        let reopenedSecondMarker = try await string(reopenedGroupSecond, "String(window.__tabLifecycleMarker)")
        try require(groupedFirst.released && groupedSecond.released &&
                    reopenedFirstMarker == "undefined" && reopenedSecondMarker == "undefined",
                    "Group undo must allocate fresh real documents without retaining the closed JavaScript heaps or native hosts")
        model!.closeTab(model!.activeTabID)
        try await wait("Closing the reopened common tab releases both replacement native documents") {
            reopenedGroupFirst.released && reopenedGroupSecond.released
        }

        model!.navigate(URL(string: base + "/sleep")!)
        let sleepID = model!.activeID
        try await ready(model!, id: sleepID, window: window)
        let sleeping = try references(model!, id: sleepID)
        let beforeSleepDocument = try await prepare(sleeping, marker: "before-sleep", scroll: 1444)
        model!.newPage()
        model!.navigate(URL(string: base + "/keeper")!)
        let keeperID = model!.activeID
        try await ready(model!, id: keeperID, window: window)
        let keeper = try references(model!, id: keeperID)
        clock.now = 899
        await model!.sleepInactivePages()
        try require(!model!.isPageSleeping(sleepID) && sleeping.view != nil,
                    "Background documents remain alive before the fifteen-minute deadline")
        clock.now = 900
        await model!.sleepInactivePages()
        try require(model!.isPageSleeping(sleepID), "Automatic inactivity sweep must unload eligible hosted documents")
        try await wait("Automatic sleep releases a previously attached page, WebView and container") { sleeping.released }

        model!.activatePage(sleepID)
        try await ready(model!, id: sleepID, window: window)
        let restored = try references(model!, id: sleepID)
        let restoredDocument = try await string(restored, "String(performance.timeOrigin)")
        try require(restoredDocument != beforeSleepDocument,
                    "Sleep wake-up restores into a fresh document rather than retaining the unloaded one")
        try await waitForScroll(restored, expected: 1444, stableFor: 0.2)
        try require(try await string(restored, "String(window.__tabLifecycleMarker)") == "undefined",
                    "An evicted document must not retain its old JavaScript heap")

        // Close immediately after loading an icon-bearing document. Deferred
        // KVO, ready and icon callbacks must neither retain nor resurrect it.
        model!.newPage()
        model!.navigate(URL(string: base + "/late-icon")!)
        let lateID = model!.activeID
        try await ready(model!, id: lateID, window: window)
        let late = try references(model!, id: lateID)
        model!.closePage(lateID)
        try await wait("Closing during deferred icon work releases the document") { late.released }
        try require(!model!.pages.contains(where: { $0.id == lateID }) && model!.webView(for: lateID) == nil,
                    "Late callbacks must not recreate a closed tab")

        model!.shutdown()
        window.contentView = nil
        window.close()
        model = nil
        try await wait("Window teardown releases BrowserModel, pages and native hosts") {
            releasedModel.value == nil && restored.released && keeper.released
        }
        print("PASS: \(privateMode ? "private" : "ordinary") production host lifecycle")
    }

    @MainActor private static func references(_ model: BrowserModel, id: String) throws -> References {
        try autoreleasepool {
            guard let view = model.webView(for: id) else { throw TestFailure(description: "Missing live WebView for \(id)") }
            return try References(view)
        }
    }
    @MainActor private static func ready(_ model: BrowserModel, id: String, window: NSWindow) async throws {
        try await wait("Hosted local page \(id) becomes ready") {
            guard let view = model.webView(for: id) else { return false }
            return view.window === window && !view.isLoading && view.title == "Lifecycle fixture"
        }
    }
    @MainActor private static func prepare(_ references: References, marker: String, scroll: Double) async throws -> String {
        _ = try await string(references, "window.__tabLifecycleMarker = '\(marker)'; window.scrollTo(0, \(scroll)); String(performance.timeOrigin)")
        try await waitForScroll(references, expected: scroll)
        return try await string(references, "String(performance.timeOrigin)")
    }
    @MainActor private static func preserved(_ references: References, document: String, marker: String, scroll: Double) async throws {
        try require(references.view.map { ObjectIdentifier($0) } == references.identity,
                    "Tab activation must keep the same WKWebView instance")
        try require(try await string(references, "String(performance.timeOrigin)") == document,
                    "Tab activation and split layout must not reload the document")
        try require(try await string(references, "String(window.__tabLifecycleMarker)") == marker,
                    "Tab activation must preserve JavaScript state")
        try await waitForScroll(references, expected: scroll)
    }
    @MainActor private static func string(_ references: References, _ script: String) async throws -> String {
        guard let view = references.view else { throw TestFailure(description: "Document released before JavaScript inspection") }
        guard let value = try await view.evaluateJavaScript(script) as? String else {
            throw TestFailure(description: "JavaScript string fixture result required")
        }
        return value
    }
    @MainActor private static func waitForScroll(_ references: References, expected: Double, stableFor: TimeInterval = 0) async throws {
        let deadline = Date().addingTimeInterval(5)
        var actual = "unknown"
        var stableSince: Date?
        while Date() < deadline {
            actual = try await string(references, "String(window.scrollY)")
            if let value = Double(actual), abs(value - expected) <= 2 {
                let now = Date()
                if stableSince == nil { stableSince = now }
                if let stableSince, now.timeIntervalSince(stableSince) >= stableFor { return }
            } else {
                stableSince = nil
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TestFailure(description: "Expected preserved scroll \(expected), got \(actual)")
    }
    @MainActor private static func wait(_ description: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if autoreleasepool(invoking: condition) { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TestFailure(description: description)
    }
}
