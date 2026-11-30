import AppKit
import WebKit

@MainActor private final class DirectPanePlacementWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

/// Exercise the production drag state and retained native documents. A grip
/// must enter the same placement path as a tab without extracting the group.
@main struct DirectPanePlacementTests {
    private static let content = CGRect(x: 0, y: 60, width: 900, height: 600)

    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = DirectPanePlacementDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    @MainActor fileprivate static func runChecks() async {
        do {
            for privateMode in [false, true] {
                for pinned in [false, true] { try await check(privateMode: privateMode, pinned: pinned) }
            }
            print("PASS: pane grips directly preview and place every edge/third/half, retain native documents and pins in ordinary/private windows, cancel self/Escape, and preserve row detachment")
            RunLoop.main.perform { NSApp.terminate(nil) }
        } catch { reportTestFailure(error) }
    }

    @MainActor private static func check(privateMode: Bool, pinned: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-direct-pane-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = CoreStore(databaseURL: folder.appendingPathComponent("fixture.sqlite3"))
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), isPrivate: privateMode)
        await model.restore()
        defer { model.shutdown() }
        model.pages = ["A", "outside", "B", "C", "D", "E"].map { PageRecord(id: $0, title: $0, url: "about:blank") }
        model.activeID = "D"
        try require(model.placePage("E", on: .right, fraction: 1.0 / 3), "Create an unrelated saved group")
        let unrelated = model.splitLayout
        try arrangeSource(model)
        if pinned { model.togglePagePin("A") }

        let window = DirectPanePlacementWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1280, height: 960),
                                                styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 1280, height: 960))
        window.contentView = container
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        var views: [String: WKWebView] = [:]
        var offsets: [String: CGPoint] = [:]
        for (index, id) in ["A", "B", "C", "D", "E"].enumerated() {
            guard let view = model.webView(for: id) else { throw TestFailure(description: "Missing native document \(id)") }
            view.frame = CGRect(x: CGFloat(index % 3) * 420, y: CGFloat(index / 3) * 420, width: 400, height: 380)
            container.addSubview(view)
            try await ready(view)
            _ = try await view.evaluateJavaScript("""
                window.aerDirectPane = '\(id)';
                document.body.innerHTML = '<input id="draft" value="unsent-\(id)"><div style="width:2400px;height:3200px"></div>';
                window.scrollTo(40, 320); null
                """)
            views[id] = view
            let scrollDeadline = Date().addingTimeInterval(5)
            while Date() < scrollDeadline, try await scrollOffset(view) != CGPoint(x: 40, y: 320) {
                try await Task.sleep(for: .milliseconds(20))
            }
            offsets[id] = try await scrollOffset(view)
            try require(offsets[id] == CGPoint(x: 40, y: 320), "Pane \(id) must start with nonzero scroll before testing retention")
        }
        try await wait("The disposable fixture must own native Escape input") { NSApp.isActive && window.isKeyWindow }

        // Each expectation is a hand-derived final B rectangle. C expands
        // into B's former half before the replacement divides A's 447x600.
        let choices: [(SplitDropPlacement, CGPoint, CGRect)] = [
            (.leftThird, CGPoint(x: 0.08, y: 0.5), CGRect(x: 0, y: 60, width: 147, height: 600)),
            (.leftHalf, CGPoint(x: 0.35, y: 0.5), CGRect(x: 0, y: 60, width: 220.5, height: 600)),
            (.rightHalf, CGPoint(x: 0.65, y: 0.5), CGRect(x: 226.5, y: 60, width: 220.5, height: 600)),
            (.rightThird, CGPoint(x: 0.92, y: 0.5), CGRect(x: 300, y: 60, width: 147, height: 600)),
            (.topThird, CGPoint(x: 0.5, y: 0.08), CGRect(x: 0, y: 60, width: 447, height: 198)),
            (.topHalf, CGPoint(x: 0.5, y: 0.35), CGRect(x: 0, y: 60, width: 447, height: 297)),
            (.bottomHalf, CGPoint(x: 0.5, y: 0.65), CGRect(x: 0, y: 363, width: 447, height: 297)),
            (.bottomThird, CGPoint(x: 0.5, y: 0.92), CGRect(x: 0, y: 462, width: 447, height: 198))
        ]
        for (choice, normalizedPoint, expectedFrame) in choices {
            try arrangeSource(model)
            let state = dragState(pinned: pinned)
            let beforePages = model.pages
            let beforeLayout = model.splitLayout
            let beforeSaved = try await store.execute(["op": "snapshot"])
            let target = CGRect(x: 0, y: 60, width: 447, height: 600)
            let drop = CGPoint(x: target.minX + target.width * normalizedPoint.x,
                               y: target.minY + target.height * normalizedPoint.y)
            state.beginOrUpdate(sourceID: "B", location: drop, startLocation: CGPoint(x: 675, y: 72),
                                fromPane: true, in: model)
            try require(state.isPaneDrag && state.draggingID == "B" && state.insertion == nil &&
                        state.splitPreview == SplitDropPreview(targetID: "A", placement: choice, bounds: target),
                        "A physical pane grip must preview \(choice) on its sibling without a tab-strip detour (private=\(privateMode), pinned=\(pinned))")
            let previewSaved = try await store.execute(["op": "snapshot"])
            try require(model.pages == beforePages && model.splitLayout == beforeLayout && model.activeID == "C" &&
                        previewSaved.pages == beforeSaved.pages && previewSaved.splitGroups == beforeSaved.splitGroups,
                        "The pane preview must preserve records, focus and persisted arrangement until release")
            try require(state.finish(sourceID: "B", location: drop, in: model), "Release must commit the direct \(choice) placement")
            let geometry = model.splitGeometry(in: content)
            try require(close(geometry.pages.first(where: { $0.id == "B" })?.frame, expectedFrame) &&
                        close(geometry.pages.first(where: { $0.id == "C" })?.frame,
                              CGRect(x: 453, y: 60, width: 447, height: 600)),
                        "Release must move only B into the previewed \(choice) and collapse its former branch")
            try require(model.pages == beforePages && model.activeID == "C" && model.activeTabID == "A" &&
                        model.topLevelPages.map(\.id) == ["A", "outside", "D"] && model.tabPaneCount("A") == 3 &&
                        !model.canReopenClosedPage && state.draggingID == nil && !state.isPaneDrag &&
                        state.splitPreview == nil && state.insertion == nil && state.motion.frame == nil,
                        "Direct placement must retain the common tab, pins, focus and unrelated tabs, then clear the gesture")
            try require(!state.finish(sourceID: "B", location: drop, in: model), "A completed direct move must commit once")
            try await retainedDocuments(model, views: views, offsets: offsets)
            model.activateTab("D")
            try require(model.splitLayout == unrelated && model.visiblePageIDs == ["D", "E"],
                        "Moving B must preserve an unrelated hidden group's layout")
            model.activateTab("A")
            model.focusSplitPage("C")
        }

        // Moving the representative removes A before previewing B, so B's
        // target expands to the full width. Its common tab remains A.
        try arrangeSource(model)
        let representativeState = dragState(pinned: pinned)
        let representativeDrop = CGPoint(x: 676.5, y: 60 + 297 * 0.35)
        representativeState.beginOrUpdate(sourceID: "A", location: representativeDrop, fromPane: true, in: model)
        try require(representativeState.splitPreview == SplitDropPreview(targetID: "B", placement: .topHalf,
                                                                          bounds: CGRect(x: 0, y: 60, width: 900, height: 297)),
                    "A representative's preview must use the sibling bounds after removing only that physical pane")
        try require(representativeState.finish(sourceID: "A", location: representativeDrop, in: model) &&
                    close(model.splitGeometry(in: content).pages.first(where: { $0.id == "A" })?.frame,
                          CGRect(x: 0, y: 60, width: 900, height: 145.5)) && model.activeTabID == "A" && model.activeID == "C",
                    "The representative grip must reposition A while keeping its common tab identity and focused C")

        try arrangeSource(model)
        let cancelledLayout = model.splitLayout
        let cancelledPages = model.pages
        let ownDrop = CGPoint(x: 480, y: 200)
        let ownState = dragState(pinned: pinned)
        ownState.beginOrUpdate(sourceID: "B", location: ownDrop, fromPane: true, in: model)
        try require(ownState.splitPreview == nil && !ownState.finish(sourceID: "B", location: ownDrop, in: model) &&
                    model.splitLayout == cancelledLayout && model.pages == cancelledPages && model.activeID == "C",
                    "Dropping the grip on its own physical pane must cancel without changing geometry or focus")

        let escapeState = dragState(pinned: pinned)
        let siblingDrop = CGPoint(x: 35, y: 360)
        escapeState.beginOrUpdate(sourceID: "B", location: siblingDrop, fromPane: true, in: model)
        try require(escapeState.splitPreview != nil, "Escape must start from an offered direct pane placement")
        guard let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                           isARepeat: false, keyCode: 53) else {
            throw TestFailure(description: "Could not construct a native Escape event")
        }
        NSApp.sendEvent(escape)
        escapeState.beginOrUpdate(sourceID: "B", location: siblingDrop, fromPane: true, in: model)
        try require(!escapeState.finish(sourceID: "B", location: siblingDrop, in: model) && escapeState.draggingID == nil &&
                    escapeState.splitPreview == nil && model.splitLayout == cancelledLayout && model.pages == cancelledPages,
                    "Native Escape must cancel the preview and suppress its remaining update/release")

        let headerState = dragState(pinned: pinned)
        headerState.beginOrUpdate(sourceID: "A", location: siblingDrop, in: model)
        try require(headerState.splitPreview == nil && !headerState.finish(sourceID: "A", location: siblingDrop, in: model) &&
                    model.splitLayout == cancelledLayout,
                    "A common-header drag onto its own group must remain a no-op")

        let detachState = dragState(pinned: pinned)
        detachState.beginOrUpdate(sourceID: "B", location: siblingDrop, fromPane: true, in: model)
        let rowDrop = CGPoint(x: pinned ? 25 : 180, y: 16)
        detachState.beginOrUpdate(sourceID: "B", location: rowDrop, fromPane: true, in: model)
        try require(detachState.splitPreview == nil && detachState.insertion == TabInsertion(targetID: "A", after: true) &&
                    detachState.finish(sourceID: "B", location: rowDrop, in: model) && model.activeID == "B" &&
                    model.tabPaneCount("A") == 2 && model.tabPaneCount("B") == 1 &&
                    model.pages.first(where: { $0.id == "B" })?.pinned == pinned,
                    "Moving a pane preview back into the row must still detach only B beside its former common tab")
        try await retainedDocuments(model, views: views, offsets: offsets)
        let saved = try await store.execute(["op": "snapshot"])
        if privateMode {
            try require(saved.pages.isEmpty && saved.splitGroups.isEmpty, "Private pane moves must never write a regular session")
        } else {
            try require(saved.pages == model.pages && saved.splitGroups.count == 2,
                        "A normal pane move must persist the completed groups and physical pages")
        }
    }

    @MainActor private static func arrangeSource(_ model: BrowserModel) throws {
        model.activatePage("A")
        model.exitSplit()
        try require(model.placePage("B", on: .right, fraction: 0.5) &&
                    model.placePage("C", on: .bottom, fraction: 0.5, relativeTo: "B"), "Create the A | B/C fixture")
        model.focusSplitPage("C")
    }

    @MainActor private static func dragState(pinned: Bool) -> TabDragState {
        let state = TabDragState()
        state.setLayout(frames: ["A": CGRect(x: pinned ? 0 : 100, y: 0, width: pinned ? 32 : 100, height: 32),
                                 "outside": CGRect(x: 220, y: 0, width: 100, height: 32),
                                 "D": CGRect(x: 340, y: 0, width: 100, height: 32)],
                        bounds: CGRect(x: 0, y: 0, width: 900, height: 38))
        state.setViewports([true: CGRect(x: 0, y: 0, width: 80, height: 38),
                            false: CGRect(x: 100, y: 0, width: 800, height: 38)])
        state.setContentBounds(content)
        return state
    }

    private static func close(_ actual: CGRect?, _ expected: CGRect) -> Bool {
        guard let actual else { return false }
        return abs(actual.minX - expected.minX) < 0.001 && abs(actual.minY - expected.minY) < 0.001 &&
               abs(actual.width - expected.width) < 0.001 && abs(actual.height - expected.height) < 0.001
    }

    @MainActor private static func retainedDocuments(_ model: BrowserModel, views: [String: WKWebView], offsets: [String: CGPoint]) async throws {
        try require(model.livePageCount == 5, "Pane moves must not create or destroy native documents")
        for (id, view) in views {
            try require(model.webView(for: id) === view, "Pane \(id) must keep its exact WKWebView")
            let marker = try await view.evaluateJavaScript("window.aerDirectPane") as? String
            let draft = try await view.evaluateJavaScript("document.getElementById('draft').value") as? String
            let offset = try await scrollOffset(view)
            try require(marker == id && draft == "unsent-" + id && offset == offsets[id],
                        "Pane \(id) must retain its live document, unsent form and scroll after layout placement")
        }
    }

    @MainActor private static func scrollOffset(_ view: WKWebView) async throws -> CGPoint {
        guard let values = try await view.evaluateJavaScript("[window.scrollX, window.scrollY]") as? [NSNumber], values.count == 2 else {
            throw TestFailure(description: "Could not read the fixture's scroll offset")
        }
        return CGPoint(x: values[0].doubleValue, y: values[1].doubleValue)
    }

    @MainActor private static func ready(_ view: WKWebView) async throws {
        try await wait("The local pane document did not finish loading") { !view.isLoading }
        let state = try await view.evaluateJavaScript("document.readyState") as? String
        try require(state == "complete", "The local pane document must be ready before adding its retained state")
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

@MainActor private final class DirectPanePlacementDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { await DirectPanePlacementTests.runChecks() }
    }
}
