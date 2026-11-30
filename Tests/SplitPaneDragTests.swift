import AppKit
import SwiftUI
import WebKit

@MainActor private final class SplitPaneDragWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    var observeCancelledTail = false
    var cancelledTailEvents = 0

    override func sendEvent(_ event: NSEvent) {
        if observeCancelledTail && [.leftMouseDragged, .leftMouseUp].contains(event.type) {
            cancelledTailEvents += 1
        }
        super.sendEvent(event)
    }
}

/// Real pointer routing from a physical pane to the common header row. The
/// fixture never relies on SwiftUI's lazily materialized accessibility tree.
@main struct SplitPaneDragTests {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    var reviewedFailures: [String] = []
                    do { try await checkNonAdjacentRepresentative() }
                    catch { reviewedFailures.append(String(describing: error)) }
                    do { try await run(privateMode: false) }
                    catch { reviewedFailures.append(String(describing: error)) }
                    if !reviewedFailures.isEmpty { throw TestFailure(description: reviewedFailures.joined(separator: "\n")) }
                    try await run(privateMode: true)
                    try await checkStateEdges()
                    print("PASS: native pane grips detach one retained document on row release, preserve groups and DOM, cancel body/Escape drops, keep the window fixed, and work in regular/private windows")
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private static func checkNonAdjacentRepresentative() async throws {
        var failures: [String] = []
        for after in [false, true] {
            let model = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent())
            await model.restore()
            defer { model.shutdown() }
            model.pages = ["A", "outside", "B"].map { PageRecord(id: $0, title: $0, url: "about:blank") }
            model.activeID = "A"
            do {
                try require(model.placePage("B", on: .right, fraction: 0.5))
                try require(model.topLevelPages.map(\.id) == ["A", "outside"],
                            "The representative regression must begin with one common header before an unrelated tab")
                let a = model.webView(for: "A")
                let b = model.webView(for: "B")
                try require(model.detachSplitPage("A", relativeTo: "A", after: after),
                            "A representative may be detached relative to its own common header")
                let expected = after ? ["B", "A", "outside"] : ["A", "B", "outside"]
                try require(model.topLevelPages.map(\.id) == expected && model.activeID == "A" &&
                            model.webView(for: "A") === a && model.webView(for: "B") === b && !model.canReopenClosedPage,
                            "Detaching nonadjacent representative A \(after ? "after" : "before") its own common header must keep the remainder at that header's former position, without moving outside first")
            } catch { failures.append(String(describing: error)) }
        }
        if !failures.isEmpty { throw TestFailure(description: failures.joined(separator: "\n")) }
    }

    @MainActor private static func checkStateEdges() async throws {
        let anchorModel = try await stateFixture(includePin: true)
        defer { anchorModel.shutdown() }
        let anchorState = dragState()
        let original = anchorModel.pages
        let originalLayout = anchorModel.splitLayout
        let views = ["A", "B", "C"].map { anchorModel.webView(for: $0) }
        anchorState.beginOrUpdate(sourceID: "A", location: CGPoint(x: 200, y: 150),
                                  startLocation: CGPoint(x: 200, y: 120), fromPane: true, in: anchorModel)
        try require(anchorState.isPaneDrag && anchorState.draggingID == "A" && anchorState.motion.frame != nil &&
                    anchorState.splitPreview == nil && anchorState.insertion == nil &&
                    anchorModel.pages == original && anchorModel.splitLayout == originalLayout && anchorModel.activeID == "C",
                    "A representative's floating card must represent only that physical pane without hiding, rearranging or splitting its group")
        anchorState.beginOrUpdate(sourceID: "A", location: CGPoint(x: 110, y: 16), fromPane: true, in: anchorModel)
        try require(anchorState.insertion == TabInsertion(targetID: "A", after: false) &&
                    anchorState.finish(sourceID: "A", location: CGPoint(x: 110, y: 16), in: anchorModel),
                    "The representative may be released before its own common header")
        try require(anchorModel.topLevelPages.map(\.id) == ["A", "B", "pin", "outside"] && anchorModel.activeID == "A" &&
                    anchorModel.tabID(for: "C") == "B" && anchorModel.tabFocusedPageID("B") == "C" &&
                    anchorModel.tabPaneCount("B") == 2 && !anchorModel.canReopenClosedPage &&
                    zip(["A", "B", "C"], views).allSatisfy({ anchorModel.webView(for: $0.0) === $0.1 }),
                    "Representative drop must replace the remaining group's anchor, remember focused C and preserve all physical native documents")
        try require(!anchorState.isPaneDrag && anchorState.draggingID == nil && anchorState.motion.frame == nil,
                    "A completed physical-pane drop must clear its presentation and gesture mode")

        let invalidModel = try await stateFixture(includePin: true)
        defer { invalidModel.shutdown() }
        let beforeInvalid = invalidModel.pages
        let beforeInvalidLayout = invalidModel.splitLayout
        try require(!invalidModel.detachSplitPage("B", relativeTo: "missing") &&
                    !invalidModel.detachSplitPage("B", relativeTo: "pin") &&
                    invalidModel.pages == beforeInvalid && invalidModel.splitLayout == beforeInvalidLayout && invalidModel.activeID == "C",
                    "An explicit missing or differently pinned destination must reject detachment before changing membership or selection")

        let pinnedModel = try await stateFixture()
        defer { pinnedModel.shutdown() }
        pinnedModel.togglePagePin("A")
        let pinnedState = dragState(pinned: true)
        let beforePinDrop = pinnedModel.pages
        let beforePinLayout = pinnedModel.splitLayout
        pinnedState.beginOrUpdate(sourceID: "B", location: CGPoint(x: 220, y: 16), fromPane: true, in: pinnedModel)
        try require(pinnedState.insertion == nil && !pinnedState.finish(sourceID: "B", location: CGPoint(x: 220, y: 16), in: pinnedModel) &&
                    pinnedModel.pages == beforePinDrop && pinnedModel.splitLayout == beforePinLayout,
                    "A pinned pane must not detach into the ordinary viewport or silently change its pin state")
        pinnedState.beginOrUpdate(sourceID: "B", location: CGPoint(x: 25, y: 16), fromPane: true, in: pinnedModel)
        try require(pinnedState.insertion == TabInsertion(targetID: "A", after: true) &&
                    pinnedState.finish(sourceID: "B", location: CGPoint(x: 25, y: 16), in: pinnedModel) &&
                    pinnedModel.pinnedPages.map(\.id) == ["A", "B"] && pinnedModel.activeID == "B" && pinnedModel.tabID(for: "C") == "A",
                    "A pinned pane may detach beside its remaining pinned common header")

        let onlyPins = try await stateFixture(includeOutside: false)
        defer { onlyPins.shutdown() }
        onlyPins.togglePagePin("A")
        let onlyPinState = dragState(pinned: true, onlyPins: true)
        onlyPinState.beginOrUpdate(sourceID: "B", location: CGPoint(x: 350, y: 16), fromPane: true, in: onlyPins)
        try require(onlyPinState.insertion == TabInsertion(targetID: "A", after: true) &&
                    onlyPinState.finish(sourceID: "B", location: CGPoint(x: 350, y: 16), in: onlyPins) &&
                    onlyPins.pinnedPages.map(\.id) == ["A", "B"] && onlyPins.activeID == "B",
                    "An all-pinned row's unused space must accept a pane without requiring an exact drop on its small icon")

        for change in ["closed", "pin changed", "group changed"] {
            let model = try await stateFixture()
            defer { model.shutdown() }
            let state = dragState()
            state.beginOrUpdate(sourceID: "B", location: CGPoint(x: 300, y: 16), fromPane: true, in: model)
            try require(state.isPaneDrag && state.insertion != nil, "The stale-source check must begin with a valid physical-pane drag")
            switch change {
            case "closed": model.closePage("B")
            case "pin changed": model.togglePagePin("B")
            default: model.closePage("C")
            }
            let afterChange = model.pages
            let changedLayout = model.splitLayout
            let changedFocus = model.activeID
            try require(!state.finish(sourceID: "B", location: CGPoint(x: 300, y: 16), in: model) &&
                        model.pages == afterChange && model.splitLayout == changedLayout && model.activeID == changedFocus &&
                        state.draggingID == nil && !state.isPaneDrag && state.motion.frame == nil,
                        "A pane whose source was \(change) during the gesture must not commit a stale drop")
        }
    }

    @MainActor private static func stateFixture(includePin: Bool = false, includeOutside: Bool = true) async throws -> BrowserModel {
        let model = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent())
        await model.restore()
        model.pages = ["A", "B", "C"].map { PageRecord(id: $0, title: $0, url: "about:blank") }
        if includePin { model.pages.append(PageRecord(id: "pin", title: "Pin", url: "about:blank", pinned: true)) }
        if includeOutside { model.pages.append(PageRecord(id: "outside", title: "Outside", url: "about:blank")) }
        model.activeID = "A"
        try require(model.placePage("B", on: .right, fraction: 0.5), "The state fixture must form its initial A/B split")
        try require(model.placePage("C", on: .bottom, fraction: 0.5, relativeTo: "B"), "The state fixture must add its third physical leaf")
        model.focusSplitPage("C")
        return model
    }

    @MainActor private static func dragState(pinned: Bool = false, onlyPins: Bool = false) -> TabDragState {
        let state = TabDragState()
        state.setLayout(frames: ["pin": CGRect(x: 0, y: 0, width: 32, height: 32),
                                 "A": CGRect(x: pinned ? 0 : 100, y: 0, width: pinned ? 32 : 100, height: 32),
                                 "outside": CGRect(x: 220, y: 0, width: 100, height: 32)],
                        bounds: CGRect(x: 0, y: 0, width: 430, height: 38))
        state.setViewports(onlyPins ? [true: CGRect(x: 0, y: 0, width: 32, height: 32)] :
                            [true: CGRect(x: 0, y: 0, width: 80, height: 32),
                             false: CGRect(x: 100, y: 0, width: 330, height: 32)])
        state.setContentBounds(CGRect(x: 0, y: 60, width: 430, height: 400))
        return state
    }

    @MainActor private static func run(privateMode: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-pane-drag-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = CoreStore(databaseURL: folder.appendingPathComponent("test.sqlite3"))
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), isPrivate: privateMode)
        await model.restore()
        model.pages = ["A", "B", "C"].map { PageRecord(id: $0, title: "Page " + $0, url: "about:blank") }
        if !privateMode { model.pages.append(PageRecord(id: "outside", title: "Outside", url: "about:blank")) }
        model.activeID = "A"
        try require(model.placePage("B", on: .right, fraction: 0.5))
        try require(model.placePage("C", on: .bottom, fraction: 0.5, relativeTo: "B"))
        let host = NSHostingView(rootView: BrowserRootView(model: model))
        let window = SplitPaneDragWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1000, height: 700),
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
        try await wait("The pane drag fixture must own native input") { window.isKeyWindow && NSApp.isActive }
        await settle(host)

        // RED: a website's top pixels alone cannot start a browser pane drag.
        // The actual small native grip must own this point above WebKit.
        let start = try gripPoint("B", model: model, host: host)
        guard let a = model.webView(for: "A"), let b = model.webView(for: "B"), let c = model.webView(for: "C") else {
            throw TestFailure(description: "All three split leaves must own real WebKit documents")
        }
        for view in [a, b, c] { try await ready(view) }
        _ = try await a.evaluateJavaScript("window.aerPaneDrag = 'A'; document.body.innerHTML = '<input id=draft value=keep-A>'; null")
        _ = try await b.evaluateJavaScript("window.aerPaneDrag = 'B'; document.body.innerHTML = '<input id=draft value=keep-B>'; null")
        model.focusSplitPage("A")
        await settle(host)
        let original = model.pages
        let layout = model.splitLayout
        let windowFrame = window.frame
        let initialSnapshot = try await store.execute(["op": "snapshot"])
        let rowTarget = try tabPoint(privateMode ? "A" : "outside", in: host, after: true)
        let bodyTarget = NSPoint(x: host.bounds.midX, y: host.isFlipped ? host.bounds.maxY - 80 : host.bounds.minY + 80)

        // A click, or a movement below the existing drag threshold, is harmless.
        try send(.leftMouseDown, at: start, host: host, window: window)
        try send(.leftMouseDragged, at: NSPoint(x: start.x + 2, y: start.y - 1), host: host, window: window)
        try send(.leftMouseUp, at: start, host: host, window: window)
        await settle(host)
        try unchanged(model, pages: original, layout: layout, window: window, frame: windowFrame,
                      message: "A tiny grip movement must not select, detach or move the whole window")

        // Crossing other native web content is still only a preview. A body
        // release cancels instead of rearranging or detaching the source leaf.
        try await beginDrag(from: start, to: bodyTarget, host: host, window: window)
        try unchanged(model, pages: original, layout: layout, window: window, frame: windowFrame,
                      message: "Dragging over native content must not mutate the saved arrangement")
        try send(.leftMouseUp, at: bodyTarget, host: host, window: window)
        await settle(host)
        try unchanged(model, pages: original, layout: layout, window: window, frame: windowFrame,
                      message: "Dropping a pane outside the tab row must leave its arrangement untouched")

        try await beginDrag(from: start, to: rowTarget, host: host, window: window)
        try sendEscape(window)
        window.observeCancelledTail = true
        try send(.leftMouseDragged, at: rowTarget, host: host, window: window)
        try send(.leftMouseUp, at: rowTarget, host: host, window: window)
        window.observeCancelledTail = false
        try require(window.cancelledTailEvents == 0,
                    "Escape must consume the remainder of the captured pane gesture before its drag/up events reach NSWindow.sendEvent")
        await settle(host)
        try unchanged(model, pages: original, layout: layout, window: window, frame: windowFrame,
                      message: "Escape must cancel a pane drag even after it reached the row")

        // Exercise the production resignation observer without changing the
        // user's active application or any global macOS preference. Unlike
        // Escape, notification delivery is independent of monitor ordering.
        try await beginDrag(from: start, to: rowTarget, host: host, window: window)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        window.cancelledTailEvents = 0
        window.observeCancelledTail = true
        try send(.leftMouseDragged, at: rowTarget, host: host, window: window)
        try send(.leftMouseUp, at: rowTarget, host: host, window: window)
        window.observeCancelledTail = false
        try require(window.cancelledTailEvents == 0,
                    "Window resignation must consume the remainder of the captured pane gesture before its drag/up events reach NSWindow.sendEvent")
        await settle(host)
        try unchanged(model, pages: original, layout: layout, window: window, frame: windowFrame,
                      message: "A window-resigned pane gesture must remain cancelled through its final mouse-up")

        try await beginDrag(from: start, to: rowTarget, host: host, window: window)
        try unchanged(model, pages: original, layout: layout, window: window, frame: windowFrame,
                      message: "A floating pane card must not commit membership, selection or order before release")
        let previewSnapshot = try await store.execute(["op": "snapshot"])
        try require(previewSnapshot.pages == initialSnapshot.pages && previewSnapshot.splitGroups == initialSnapshot.splitGroups &&
                    previewSnapshot.activeID == initialSnapshot.activeID,
                    "Pointer-only pane previews must not save a partial arrangement")
        if !privateMode { try writeBitmap(host) }
        try send(.leftMouseUp, at: rowTarget, host: host, window: window)
        await settle(host)
        let expected = privateMode ? ["A", "B"] : ["A", "outside", "B"]
        try require(model.topLevelPages.map(\.id) == expected && model.activeID == "B" && model.activeTabID == "B" &&
                    model.splitLayout == nil && model.tabID(for: "C") == "A" && model.tabPaneCount("A") == 2,
                    "Releasing a physical pane into the tab row must select only B as a separate tab at the chosen position")
        try require(model.webView(for: "A") === a && model.webView(for: "B") === b && model.webView(for: "C") === c &&
                    model.livePageCount == 3 && !model.canReopenClosedPage && window.frame == windowFrame,
                    "Detaching must retain each native document without loading an outside tab, adding undo or moving the window")
        let marker = try await b.evaluateJavaScript("window.aerPaneDrag") as? String
        let draft = try await b.evaluateJavaScript("document.getElementById('draft').value") as? String
        try require(marker == "B" && draft == "keep-B", "The detached document must retain its JavaScript and unsent form")
        model.activateTab("A")
        await settle(host)
        try require(model.visiblePageIDs == ["A", "C"] && model.activeID == "A" && model.webView(for: "A") === a,
                    "The remaining shared tab must still restore A/C and its remembered focused pane")
        let keptDraft = try await a.evaluateJavaScript("document.getElementById('draft').value") as? String
        try require(keptDraft == "keep-A", "Detaching another pane must not reload the remaining document")
        let saved = try await store.execute(["op": "snapshot"])
        if privateMode {
            try require(saved.pages.isEmpty && saved.splitGroups.isEmpty, "Private pane drags must leave the persistent profile empty")
        } else {
            try require(saved.pages.count == 4 && saved.splitGroups.count == 1 && saved.splitGroups[0].id == "A" &&
                        saved.splitGroups[0].activeID == "A",
                        "The completed pane drop must durably preserve the remaining shared tab and physical records")
        }
    }

    @MainActor private static func unchanged(_ model: BrowserModel, pages: [PageRecord], layout: SplitLayout?,
                                             window: NSWindow, frame: NSRect, message: String) throws {
        try require(model.pages == pages && model.splitLayout == layout && model.activeID == "A" &&
                    model.tabPaneCount("A") == 3 && !model.canReopenClosedPage && window.frame == frame, message)
    }

    @MainActor private static func gripPoint(_ id: String, model: BrowserModel, host: NSView) throws -> NSPoint {
        guard let page = model.webView(for: id), page.window != nil else {
            throw TestFailure(description: "A pane grip must belong to mounted real WebKit content")
        }
        let frame = page.convert(page.bounds, to: host)
        let point = NSPoint(x: frame.midX, y: host.isFlipped ? frame.minY + 12 : frame.maxY - 12)
        guard let target = host.hitTest(host.superview.map { host.convert(point, to: $0) } ?? point),
              target !== page, !target.isDescendant(of: page),
              ancestor(target, identified: NSUserInterfaceItemIdentifier("aer-split-grip-" + id)) != nil else {
            throw TestFailure(description: "Missing native pane drag grip above the website: " + id)
        }
        return point
    }

    @MainActor private static func ancestor(_ view: NSView, identified id: NSUserInterfaceItemIdentifier) -> NSView? {
        if view.identifier == id { return view }
        return view.superview.flatMap { ancestor($0, identified: id) }
    }

    @MainActor private static func tabPoint(_ id: String, in host: NSView, after: Bool) throws -> NSPoint {
        guard let probe = find(NSUserInterfaceItemIdentifier("aer-layout-tab-select-" + id), in: host) else {
            throw TestFailure(description: "The pane fixture needs the current visible tab probe; compile with AER_LAYOUT_TESTING")
        }
        let frame = probe.convert(probe.bounds, to: host)
        try require(frame.width > 8 && frame.height > 0, "A pane drop target must be a visible native header")
        return NSPoint(x: after ? frame.maxX - 4 : frame.minX + 4, y: frame.midY)
    }

    @MainActor private static func find(_ id: NSUserInterfaceItemIdentifier, in view: NSView) -> NSView? {
        if view.identifier == id { return view }
        for child in view.subviews { if let result = find(id, in: child) { return result } }
        return nil
    }

    @MainActor private static func beginDrag(from start: NSPoint, to end: NSPoint, host: NSView, window: NSWindow) async throws {
        try send(.leftMouseDown, at: start, host: host, window: window)
        for step in 1...6 {
            let fraction = Double(step) / 6
            try send(.leftMouseDragged, at: NSPoint(x: start.x + (end.x - start.x) * fraction,
                                                  y: start.y + (end.y - start.y) * fraction), host: host, window: window)
            try await Task.sleep(for: .milliseconds(12))
        }
        await settle(host)
    }

    @MainActor private static func send(_ type: NSEvent.EventType, at point: NSPoint, host: NSView, window: NSWindow) throws {
        guard let event = NSEvent.mouseEvent(with: type, location: host.convert(point, to: nil), modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                            context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else {
            throw TestFailure(description: "Could not construct the isolated native pane drag event")
        }
        NSApp.sendEvent(event)
    }

    @MainActor private static func sendEscape(_ window: NSWindow) throws {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                          context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53) else {
            throw TestFailure(description: "Could not construct isolated Escape cancellation")
        }
        NSApp.sendEvent(event)
    }

    @MainActor private static func writeBitmap(_ host: NSView) throws {
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            throw TestFailure(description: "Could not render the floating pane tab")
        }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw TestFailure(description: "Could not encode the floating pane tab")
        }
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/tests", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try png.write(to: directory.appendingPathComponent("split-pane-drag-preview.png"))
    }

    @MainActor private static func ready(_ view: WKWebView) async throws {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if !view.isLoading, (try? await view.evaluateJavaScript("document.readyState")) as? String == "complete" { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        throw TestFailure(description: "The local pane did not finish loading")
    }

    @MainActor private static func settle(_ host: NSView) async {
        try? await Task.sleep(for: .milliseconds(100))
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
}
