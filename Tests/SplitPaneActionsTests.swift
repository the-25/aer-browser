import AppKit
import SwiftUI
import WebKit

@MainActor private final class PaneActionsWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

/// The user must be able to manage one leaf directly over real WebKit content,
/// without knowing about the separate Search list of physical pages.
@main struct SplitPaneActionsTests {
    @MainActor private final class ClosingReferences {
        weak var view: WKWebView?
        weak var page: WebPage?
        weak var container: NSView?

        init(_ view: WKWebView?) {
            self.view = view
            page = view?.uiDelegate as? WebPage
            container = view?.superview
        }

        var released: Bool { view == nil && page == nil && container == nil }
    }

    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    try await run(privateMode: false)
                    try await run(privateMode: true)
                    try await checkDetachContract()
                    print("PASS: real pane buttons detach a background page without reloading, close only one leaf and release it, preserve unrelated groups and support one-page undo in regular/private windows")
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private static func run(privateMode: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-pane-actions-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = CoreStore(databaseURL: folder.appendingPathComponent("test.sqlite3"))
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), isPrivate: privateMode)
        await model.restore()
        model.pages = ["A", "B", "C", "D", "E"].map { PageRecord(id: $0, title: "Page " + $0, url: "about:blank") }
        model.activeID = "D"
        try require(model.placePage("E", on: .right, fraction: 0.5))
        model.resizeSplit(0.6)
        let unrelated = model.splitLayout
        model.activatePage("A")
        try require(model.placePage("B", on: .right, fraction: 0.5))
        try require(model.placePage("C", on: .bottom, fraction: 0.5, relativeTo: "A"))
        model.togglePagePin("A")
        let host = NSHostingView(rootView: BrowserRootView(model: model))
        let window = PaneActionsWindow(contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 700),
                                       styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        defer {
            model.shutdown()
            window.contentView = nil
            window.close()
        }
        try await wait("The pane fixture must own native input") { window.isKeyWindow && NSApp.isActive }
        await settle(host)
        if !privateMode { try writeBitmap(host) }

        // RED: before the feature there is only a single global Exit button.
        // Both actions must be visibly reachable in every physical pane.
        for id in ["A", "B", "C"] {
            _ = try actionPoint(.close, pageID: id, model: model, host: host)
            _ = try actionPoint(.detach, pageID: id, model: model, host: host)
        }
        let oldAControlPoint = try actionPoint(.close, pageID: "A", model: model, host: host)
        guard let kept = model.webView(for: "A"), let detached = model.webView(for: "C") else {
            throw TestFailure(description: "The visible panes must have real WebKit documents")
        }
        try await ready(kept)
        try await ready(detached)
        _ = try await kept.evaluateJavaScript("window.aerPaneMarker = 'keep-A'; document.body.innerHTML = '<input id=draft value=unsent-A>'; null")
        _ = try await detached.evaluateJavaScript("window.aerPaneMarker = 'keep-C'; document.body.innerHTML = '<input id=draft value=unsent-C>'; null")
        model.focusSplitPage("A")
        await settle(host)

        // A native click over background C must invoke its action, without
        // first being swallowed by WebKit or closing the currently focused A.
        try await click(.detach, pageID: "C", model: model, host: host, window: window)
        try require(model.activeID == "C" && model.activeTabID == "C" && model.splitLayout == nil &&
                    model.topLevelPages.contains(where: { $0.id == "C" && $0.pinned }) &&
                    model.tabID(for: "B") == "A" && model.tabPaneCount("A") == 2,
                    "Move to Tab must select background C as its own pinned header and leave A/B grouped")
        try require(model.webView(for: "C") === detached && model.webView(for: "A") === kept,
                    "Detaching must retain the original native documents, not copy or reload them")
        let detachedMarker = try await detached.evaluateJavaScript("window.aerPaneMarker") as? String
        let detachedDraft = try await detached.evaluateJavaScript("document.getElementById('draft').value") as? String
        try require(detachedMarker == "keep-C" && detachedDraft == "unsent-C" && !model.canReopenClosedPage,
                    "Detaching retains C's unsent form and JavaScript state without creating a closed-tab entry")

        model.activateTab("A")
        await settle(host)
        try require(model.activeID == "A" && Set(model.visiblePageIDs) == ["A", "B"],
                    "Returning to the group must retain its remaining focus and leaves")
        let closing = ClosingReferences(model.webView(for: "B"))
        try require(closing.view != nil && closing.page != nil && closing.container != nil,
                    "Closing must test an attached production page and its native container")
        try await click(.close, pageID: "B", model: model, host: host, window: window)
        try await wait("A closed pane must release its WebPage, WKWebView and native container") {
            closing.released
        }
        try require(!model.pages.contains(where: { $0.id == "B" }) && model.activeID == "A" && model.splitLayout == nil &&
                    model.webView(for: "A") === kept && model.topLevelPages.contains(where: { $0.id == "C" }),
                    "Close Page must remove only B, collapse the last split, and preserve A and detached C")
        let keptMarker = try await kept.evaluateJavaScript("window.aerPaneMarker") as? String
        let keptDraft = try await kept.evaluateJavaScript("document.getElementById('draft').value") as? String
        try require(keptMarker == "keep-A" && keptDraft == "unsent-A",
                    "Closing a background pane must not reload or clear the surviving document")
        let collapsedHit = hit(at: oldAControlPoint, host: host)
        try require(collapsedHit === kept || collapsedHit?.isDescendant(of: kept) == true,
                    "Pane-specific controls must disappear when the selected tab is no longer split")
        try require(model.reopenClosedPage() && model.activeID == "B" && model.splitLayout == nil &&
                    model.pages.count == 5 && !model.canReopenClosedPage,
                    "One undo must reopen only the physically closed B as an ordinary page")
        model.activateTab("D")
        await settle(host)
        try require(model.splitLayout == unrelated && Set(model.visiblePageIDs) == ["D", "E"],
                    "Individual pane actions must preserve another hidden group's geometry and membership")
        try await saved(model, store: store)
        let snapshot = try await store.execute(["op": "snapshot"])
        if privateMode {
            try require(snapshot.pages.isEmpty && snapshot.splitGroups.isEmpty,
                        "Private pane actions must not write their session to the regular store")
        } else {
            try require(snapshot.splitGroups.count == 1 && snapshot.splitGroups[0].id == "D" && snapshot.pages.count == 5,
                        "Saving after pane actions must retain only the unrelated group's metadata and all surviving/reopened pages")
        }
    }

    @MainActor private static func checkDetachContract() async throws {
        let store = CoreStore(inMemory: ())
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await model.restore()
        defer { model.shutdown() }
        model.pages = ["A", "B", "C", "outside"].map { PageRecord(id: $0, title: $0, url: "about:blank") }
        model.activeID = "A"
        try require(model.placePage("B", on: .right, fraction: 0.5))
        try require(model.placePage("C", on: .bottom, fraction: 0.5, relativeTo: "B"))
        model.focusSplitPage("C")
        let a = model.webView(for: "A")
        let b = model.webView(for: "B")
        let c = model.webView(for: "C")
        let count = model.livePageCount
        try require(model.detachSplitPage("A") && model.activeID == "A" && model.activeTabID == "A" &&
                    model.topLevelPages.map(\.id) == ["B", "A", "outside"] &&
                    model.tabID(for: "C") == "B" && model.tabFocusedPageID("B") == "C" &&
                    model.tabPaneCount("B") == 2,
                    "Detaching representative A must replace its group's anchor with B, remember focused C, and insert A immediately after the remaining group")
        try require(a != nil && b != nil && c != nil && model.webView(for: "A") === a &&
                    model.webView(for: "B") === b && model.webView(for: "C") === c &&
                    model.livePageCount == count && !model.canReopenClosedPage,
                    "Detaching a representative must preserve all physical native documents without loading another page or creating undo history")
        try await saved(model, store: store)
        let detachedSnapshot = try await store.execute(["op": "snapshot"])
        try require(detachedSnapshot.activeID == "A" && detachedSnapshot.splitGroups.count == 1 &&
                    detachedSnapshot.splitGroups[0].id == "B" && detachedSnapshot.splitGroups[0].activeID == "C",
                    "Representative replacement and the background group's remembered focus must be saved atomically with detached A")

        let beforeRepeat = model.pages
        try require(!model.detachSplitPage("A") && !model.detachSplitPage("missing") && model.pages == beforeRepeat && model.activeID == "A",
                    "An ordinary, already detached or missing page must be an unchanged no-op")
        model.activateTab("B")
        try require(model.activeID == "C" && Set(model.visiblePageIDs) == ["B", "C"],
                    "Returning through replacement B must select its remembered physical pane C")
        try require(model.detachSplitPage("C") && model.activeID == "C" && model.splitLayout == nil &&
                    model.tabPaneCount("B") == 1 && model.topLevelPages.map(\.id) == ["B", "C", "A", "outside"] &&
                    model.webView(for: "B") === b && model.webView(for: "C") === c && !model.canReopenClosedPage,
                    "Detaching one leaf of a two-page group must leave two ordinary tabs while retaining both native documents")

        model.activatePage("B")
        try require(model.placePage("C", on: .right, fraction: 0.5))
        let blockedPages = model.pages
        let blockedLayout = model.splitLayout
        let blockedFocus = model.activeID
        model.welcomePresented = true
        try require(!model.detachSplitPage("C") && model.pages == blockedPages && model.splitLayout == blockedLayout && model.activeID == blockedFocus,
                    "Welcome must block pane detachment without changing pages, geometry or focus")
        model.welcomePresented = false
        model.dataImportBusy = true
        try require(!model.detachSplitPage("C") && model.pages == blockedPages && model.splitLayout == blockedLayout && model.activeID == blockedFocus,
                    "An active import must block pane detachment without changing pages, geometry or focus")
        model.dataImportBusy = false
        model.shutdown()
        let stoppedPages = model.pages
        let stoppedFocus = model.activeID
        try require(!model.detachSplitPage("C") && model.pages == stoppedPages && model.activeID == stoppedFocus && model.livePageCount == 0,
                    "A shut-down model must not detach a pane or recreate its native document")
    }

    @MainActor private static func writeBitmap(_ host: NSView) throws {
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            throw TestFailure(description: "Could not render the visible pane actions")
        }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw TestFailure(description: "Could not encode the visible pane actions")
        }
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/tests", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try png.write(to: directory.appendingPathComponent("split-pane-actions-preview.png"))
    }

    private enum PaneAction { case detach, close }

    @MainActor private static func hit(at point: NSPoint, host: NSView) -> NSView? {
        host.hitTest(host.superview.map { host.convert(point, to: $0) } ?? point)
    }

    @MainActor private static func actionPoint(_ action: PaneAction, pageID: String,
                                               model: BrowserModel, host: NSView) throws -> NSPoint {
        guard let page = model.webView(for: pageID), page.window != nil else {
            throw TestFailure(description: "The action must target a mounted native pane: \(pageID)")
        }
        let frame = page.convert(page.bounds, to: host)
        try require(frame.width >= 86 && frame.height >= 38,
                    "The fixture uses panes large enough for both visible actions")
        // Actual rendered pane frame; each target is 22pt with an 8pt inset
        // and a 4pt gap. This measures the native host, not an AX mock.
        let point = NSPoint(x: frame.maxX - (action == .detach ? 45 : 19),
                            y: host.isFlipped ? frame.minY + 19 : frame.maxY - 19)
        let target = hit(at: point, host: host)
        try require(target != nil && target !== page && target?.isDescendant(of: page) != true,
                    "The visible individual pane action must receive native input above WebKit: \(pageID), \(action)")
        return point
    }

    @MainActor private static func click(_ action: PaneAction, pageID: String, model: BrowserModel,
                                         host: NSView, window: NSWindow) async throws {
        let point = try actionPoint(action, pageID: pageID, model: model, host: host)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: host.convert(point, to: nil), modifierFlags: [],
                                                timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil,
                                                eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else {
                throw TestFailure(description: "Could not construct the native pane action click")
            }
            NSApp.sendEvent(event)
        }
        await settle(host)
    }

    @MainActor private static func ready(_ view: WKWebView) async throws {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if !view.isLoading, (try? await view.evaluateJavaScript("document.readyState")) as? String == "complete" { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        throw TestFailure(description: "The pane's local document did not finish loading")
    }

    @MainActor private static func settle(_ host: NSView) async {
        try? await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()
        if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) { host.cacheDisplay(in: host.bounds, to: bitmap) }
    }

    @MainActor private static func wait(_ message: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TestFailure(description: message)
    }

    @MainActor private static func saved(_ model: BrowserModel, store: CoreStore) async throws {
        await withCheckedContinuation { continuation in
            store.flush { DispatchQueue.main.async { continuation.resume() } }
        }
        try await wait("Pane actions must finish saving without a session error") { !model.hasUnsavedSession && model.sessionSaveError == nil }
    }
}
