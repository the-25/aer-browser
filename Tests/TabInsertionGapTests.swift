import AppKit
import SwiftUI
import WebKit

@MainActor private final class TabGapWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

/// Native geometry, not animation constants: the prospective row must reserve
/// the same usable space that the extracted/reordered tab occupies on release.
@main struct TabInsertionGapTests {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    if ProcessInfo.processInfo.arguments.contains("--overflow-only") {
                        try await checkClippedHeaderLanding()
                    } else if ProcessInfo.processInfo.arguments.contains("--header-tail-only") {
                        try await checkCancelledHeaderTail()
                    } else {
                        for privateMode in [false, true] {
                            try await checkPaneAndHeader(privateMode: privateMode, pinned: false)
                            try await checkPaneAndHeader(privateMode: privateMode, pinned: true)
                        }
                        try await checkCompressedAndOverflow()
                        try await checkClippedHeaderLanding()
                        try await checkCancelledHeaderTail()
                        try await checkRapidPaneReversal()
                    }
                    print("PASS: native ordinary/private pane and header gestures reserve real insertion gaps, retain stable targets and page documents, grow pinned and overflow extents, and commit the advertised order without selecting an inactive tab")
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private static func checkPaneAndHeader(privateMode: Bool, pinned: Bool) async throws {
        let fixture = try await Fixture(width: 1000, privateMode: privateMode, pinned: pinned)
        defer { fixture.close() }
        let model = fixture.model
        let host = fixture.host
        let original = model.pages
        let originalGroup = model.splitLayout
        let windowFrame = fixture.window.frame
        guard let a = model.webView(for: "A"), let b = model.webView(for: "B") else {
            throw TestFailure(description: "The insertion fixture requires two existing native documents")
        }
        try await ready(b)
        _ = try await b.evaluateJavaScript("window.gapMarker = 'kept'; document.body.innerHTML = '<input id=draft value=unsent>'; null")
        let rightBefore = try frame("tab-slot-right", in: host)
        let ordinaryBefore = pinned ? try frame("tab-slot-ordinary", in: host) : nil
        let start = try fixture.grip("B")
        let target = NSPoint(x: rightBefore.minX + 3, y: rightBefore.midY)
        try await fixture.beginDrag(from: start, to: target)
        let gap = try frame("tab-insertion-gap", in: host)
        let left = try frame("tab-slot-left", in: host)
        let right = try frame("tab-slot-right", in: host)
        try require(gap.width >= (pinned ? 31 : 103) && abs(gap.height - 32) < 1,
                    "A prospective \(pinned ? "pinned" : "ordinary") insertion must reserve a complete tab-sized slot, not a thin line: \(gap)")
        try require(left.maxX <= gap.minX + 0.75 && gap.maxX <= right.minX + 0.75 &&
                    right.minX - left.maxX >= gap.width,
                    "Neighboring native tabs must move apart around the actual insertion slot: left=\(left), gap=\(gap), right=\(right)")
        try require(right.minX > rightBefore.minX + gap.width - 2,
                    "The right neighbor must move to make room before release")
        if !pinned {
            try writeBitmap(host, name: privateMode ? "tab-insertion-gap-private-preview" : "tab-insertion-gap-preview")
        }
        if let ordinaryBefore {
            let ordinaryDuring = try frame("tab-slot-ordinary", in: host)
            try require(ordinaryDuring.minX > ordinaryBefore.minX + 30,
                        "Adding a pinned slot below the pin cap must grow its viewport and move the ordinary section instead of clipping the last pin")
        }
        try require(model.pages == original && model.splitLayout == originalGroup && model.activeID == "A" &&
                    fixture.window.frame == windowFrame && model.webView(for: "B") === b,
                    "The insertion preview must not commit session membership, select a pane, recreate its native page or drag the window")
        let persistenceDuring = try await fixture.store.execute(["op": "snapshot"])
        try require(persistenceDuring.pages == fixture.persistedBefore.pages && persistenceDuring.splitGroups == fixture.persistedBefore.splitGroups,
                    "Holding an insertion preview must not write an uncommitted row to the session")

        // The slot moves underneath the pointer. Remaining in that open slot
        // must keep the same destination across native layout updates.
        let gapPoint = NSPoint(x: gap.midX, y: gap.midY)
        for _ in 0..<4 {
            try fixture.send(.leftMouseDragged, at: gapPoint)
            await settle(host)
            let repeated = try frame("tab-insertion-gap", in: host)
            try require(abs(repeated.minX - gap.minX) < 1 && abs(repeated.width - gap.width) < 1,
                        "A stationary pointer in the opened slot must not make the gap oscillate between neighbors")
        }
        try fixture.send(.leftMouseUp, at: gapPoint)
        let expected = pinned ? ["A", "left", "B", "right", "ordinary"] : ["A", "left", "B", "right"]
        try require(model.topLevelPages.map(\.id) == expected && model.activeID == "B" && model.pages.count == original.count,
                    "The release must immediately insert the physical pane into exactly the advertised gap")
        try await wait("The extracted pane must keep a passive landing surface until the real tab is ready", timeout: 0.12) {
            host.layoutSubtreeIfNeeded()
            return find("pane-landing-B", in: host) != nil
        }
        try await wait("The extracted tab must finish landing", timeout: 1) { find("pane-landing-B", in: host) == nil }
        await settle(host)
        let landed = try frame("tab-slot-B", in: host)
        try require(abs(landed.minX - gap.minX) < 1 && abs(landed.width - gap.width) < 1,
                    "The real tab must occupy the prepared slot without making its neighbors jump: gap=\(gap), landed=\(landed)")
        try require(model.webView(for: "A") === a && model.webView(for: "B") === b,
                    "Insertion must reuse both existing WebKit views")
        let draft = try await b.evaluateJavaScript("window.gapMarker + ':' + document.getElementById('draft').value") as? String
        try require(draft == "kept:unsent", "The extracted page's unsent form and JavaScript must survive insertion")

        // Move an inactive rightmost header into the middle. Its former slot
        // supplies the space; selection must stay on B throughout.
        let headerStart = try frame("tab-slot-right", in: host)
        let leftBefore = try frame("tab-slot-left", in: host)
        let selected = model.activeID
        let beforeReorder = model.pages
        try await fixture.beginDrag(from: NSPoint(x: headerStart.midX, y: headerStart.midY),
                                    to: NSPoint(x: leftBefore.minX + 3, y: leftBefore.midY))
        let reorderGap = try frame("tab-insertion-gap", in: host)
        let leftDuring = try frame("tab-slot-left", in: host)
        try require(reorderGap.width >= (pinned ? 31 : 103) && leftDuring.minX > leftBefore.minX + reorderGap.width - 2 &&
                    model.pages == beforeReorder && model.activeID == selected,
                    "Moving an upper header must smoothly shift its neighbors into the source's available space before committing")
        let reorderPoint = NSPoint(x: reorderGap.midX, y: reorderGap.midY)
        try fixture.send(.leftMouseUp, at: reorderPoint)
        let reordered = pinned ? ["A", "right", "left", "B", "ordinary"] : ["A", "right", "left", "B"]
        try require(model.topLevelPages.map(\.id) == reordered && model.activeID == selected,
                    "An inactive header reorder must commit once without switching the selected document")
        try await wait("A reordered header must finish its placement with a passive landing card", timeout: 0.12) {
            host.layoutSubtreeIfNeeded()
            return find("pane-landing-right", in: host) != nil
        }
        try await wait("The header landing must release its overlay", timeout: 1) { find("pane-landing-right", in: host) == nil }
        try require(model.webView(for: "B") === b && model.activeID == selected && fixture.window.frame == windowFrame,
                    "Header landing must preserve the selected native document and window")
        if privateMode {
            let privateSnapshot = try await fixture.store.execute(["op": "snapshot"])
            try require(privateSnapshot.pages.isEmpty && privateSnapshot.splitGroups.isEmpty,
                        "Private insertion previews and completed drags must not save their pages")
        }
    }

    @MainActor private static func checkCompressedAndOverflow() async throws {
        for overflow in [false, true] {
            let fixture = try await Fixture(width: 700, privateMode: false, pinned: false, extraCount: overflow ? 10 : 2)
            defer { fixture.close() }
            let host = fixture.host
            let rightBefore = try frame("tab-slot-right", in: host)
            guard let control = find("tab-slot-right", in: host) ?? find("tab-select-right", in: host), let scroll = control.enclosingScrollView,
                  let document = scroll.documentView else {
                throw TestFailure(description: "The prospective row must preserve its actual native scroll viewport")
            }
            let extentBefore = document.frame.width
            try await fixture.beginDrag(from: fixture.grip("B"),
                                        to: NSPoint(x: rightBefore.minX + 3, y: rightBefore.midY))
            let gap = try frame("tab-insertion-gap", in: host)
            let left = try frame("tab-slot-left", in: host)
            let right = try frame("tab-slot-right", in: host)
            try require(gap.width >= 103 && left.maxX <= gap.minX + 1 && gap.maxX <= right.minX + 1,
                        "A compressed or overflowing row must still reserve a nonoverlapping usable insertion slot")
            if overflow {
                try require(document.frame.width > extentBefore + 100,
                            "An overflowing insertion must grow the scroll document by a real slot; visual offsets alone would hide the last tab")
            } else {
                let viewport = scroll.contentView.bounds.width
                try require(document.frame.width <= viewport + 1,
                            "A row that can fit after compression must resize its ordinary slots instead of creating avoidable overflow")
            }
            let unchanged = fixture.model.pages
            try fixture.escape()
            try fixture.send(.leftMouseUp, at: NSPoint(x: gap.midX, y: gap.midY))
            await settle(host)
            try require(find("tab-insertion-gap", in: host) == nil && fixture.model.pages == unchanged &&
                        fixture.model.tabPaneCount("A") == 2 && abs(document.frame.width - extentBefore) < 1,
                        "Escape must close the prospective slot, restore the document extent and leave the split untouched")
        }
    }

    @MainActor private static func checkClippedHeaderLanding() async throws {
        let fixture = try await Fixture(width: 700, privateMode: false, pinned: false, extraCount: 10)
        defer { fixture.close() }
        let host = fixture.host
        guard let control = find("tab-slot-left", in: host), let scroll = control.enclosingScrollView else {
            throw TestFailure(description: "The clipped drop requires the real native overflow viewport")
        }
        // At offset40, extra-3 exposes its right half at the right viewport
        // edge. Moving left after it leaves the prepared source slot clipped.
        scroll.contentView.scroll(to: NSPoint(x: 40, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        await settle(host)
        let source = try frame("tab-slot-left", in: host)
        let clipped = try frame("tab-slot-extra-3", in: host)
        let viewport = scroll.contentView.convert(scroll.contentView.bounds, to: host)
        try require(clipped.maxX > viewport.maxX + 10 && clipped.midX < viewport.maxX - 2,
                    "The overflow regression must expose enough of a clipped destination to drop after its midpoint")
        let destination = NSPoint(x: viewport.maxX - 3, y: clipped.midY)
        let active = fixture.model.activeID
        try await fixture.beginDrag(from: NSPoint(x: source.minX + 6, y: source.midY), to: destination)
        let gap = try frame("tab-insertion-gap", in: host)
        try require(gap.maxX > viewport.maxX + 10 && gap.minX < viewport.maxX - 10,
                    "The prepared inactive source slot must genuinely straddle the clipped viewport edge")
        try fixture.send(.leftMouseUp, at: destination)
        try require(fixture.model.activeID == active &&
                    Array(fixture.model.topLevelPages.map(\.id).prefix(7)) == ["A", "right", "extra-0", "extra-1", "extra-2", "extra-3", "left"],
                    "A clipped-edge reorder must commit after the advertised neighbor without selecting the moved tab")
        try await wait("A clipped-edge inactive drop must reveal its full destination and fly the landing card into that actual row slot instead of timing out at the pointer", timeout: 0.23) {
            host.layoutSubtreeIfNeeded()
            guard let slot = try? frame("tab-slot-left", in: host),
                  let card = try? frame("pane-landing-left", in: host) else { return false }
            let visible = scroll.contentView.convert(scroll.contentView.bounds, to: host)
            return slot.minX >= visible.minX - 1 && slot.maxX <= visible.maxX + 1 &&
                abs(card.minX - slot.minX) < 2 && abs(card.width - slot.width) < 1 && abs(card.midY - slot.midY) < 2
        }
        try await wait("A revealed overflow landing must release its cosmetic card", timeout: 1) { find("pane-landing-left", in: host) == nil }
        try require(fixture.model.activeID == active, "Revealing the dropped header must scroll the strip without activating its page")
    }

    @MainActor private static func checkCancelledHeaderTail() async throws {
        let fixture = try await Fixture(width: 1000, privateMode: false, pinned: false)
        defer { fixture.close() }
        let right = try frame("tab-slot-right", in: fixture.host)
        let left = try frame("tab-slot-left", in: fixture.host)
        let pages = fixture.model.pages
        let active = fixture.model.activeID
        try await fixture.beginDrag(from: NSPoint(x: right.midX, y: right.midY),
                                    to: NSPoint(x: left.minX + 3, y: left.midY))
        try fixture.escape()
        // Header controls receive a complete native sequence so their SwiftUI
        // recognizers can reset; its cancelled tail must still have no action.
        try fixture.send(.leftMouseDragged, at: NSPoint(x: left.midX, y: left.midY))
        try fixture.send(.leftMouseUp, at: NSPoint(x: left.midX, y: left.midY))
        await settle(fixture.host)
        try require(fixture.model.pages == pages && fixture.model.activeID == active &&
                    fixture.model.tabPaneCount("A") == 2 && find("tab-insertion-gap", in: fixture.host) == nil &&
                    find("pane-landing-right", in: fixture.host) == nil,
                    "The cancelled header's event tail must not reorder, click another tab, split a page, or leave a stale gap/card")
    }

    @MainActor private static func checkRapidPaneReversal() async throws {
        let fixture = try await Fixture(width: 1000, privateMode: true, pinned: false)
        defer { fixture.close() }
        guard let b = fixture.model.webView(for: "B") else { throw TestFailure(description: "The rapid pane fixture requires its live source") }
        try await ready(b)
        _ = try await b.evaluateJavaScript("window.rapidGapMarker = 'kept'; null")
        let right = try frame("tab-slot-right", in: fixture.host)
        let left = try frame("tab-slot-left", in: fixture.host)
        try fixture.send(.leftMouseDown, at: fixture.grip("B"))
        try fixture.send(.leftMouseDragged, at: NSPoint(x: right.minX + 3, y: right.midY))
        fixture.host.layoutSubtreeIfNeeded()
        // Reverse and release immediately; the first gap has no opportunity to
        // complete its 140ms movement before the new target is committed.
        let release = NSPoint(x: left.minX + 3, y: left.midY)
        try fixture.send(.leftMouseDragged, at: release)
        try fixture.send(.leftMouseUp, at: release)
        try require(fixture.model.topLevelPages.map(\.id) == ["A", "B", "left", "right"] && fixture.model.activeID == "B",
                    "A rapid direction change followed by immediate release must insert at the last pointer target, not the previous animated gap")
        try await wait("The rapid pane drop must retain its landing card", timeout: 0.12) {
            fixture.host.layoutSubtreeIfNeeded()
            return find("pane-landing-B", in: fixture.host) != nil
        }
        try await wait("The rapid pane landing must finish without a stale overlay", timeout: 1) { find("pane-landing-B", in: fixture.host) == nil }
        let marker = try await b.evaluateJavaScript("window.rapidGapMarker") as? String
        try require(fixture.model.webView(for: "B") === b && marker == "kept",
                    "Rapid reversal must preserve the existing private WebKit document")
    }

    @MainActor private final class Fixture {
        let folder: URL
        let store: CoreStore
        let model: BrowserModel
        let host: NSHostingView<BrowserRootView>
        let window: TabGapWindow
        let persistedBefore: Snapshot

        init(width: CGFloat, privateMode: Bool, pinned: Bool, extraCount: Int = 0) async throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-insertion-gap-" + UUID().uuidString)
            store = CoreStore(databaseURL: folder.appendingPathComponent("fixture.sqlite3"))
            model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), isPrivate: privateMode)
            await model.restore()
            model.pages = (["A", "B", "left", "right"] + (0..<extraCount).map { "extra-\($0)" }).map {
                PageRecord(id: $0, title: "Page " + $0, url: "about:blank", pinned: pinned)
            }
            if pinned { model.pages.append(PageRecord(id: "ordinary", title: "Ordinary", url: "about:blank")) }
            model.activeID = "A"
            try require(model.placePage("B", on: .right, fraction: 0.5), "Fixture must create a real two-page split")
            persistedBefore = try await store.execute(["op": "snapshot"])
            host = NSHostingView(rootView: BrowserRootView(model: model))
            window = TabGapWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: 700),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            try await wait("The insertion fixture must own native input") { self.window.isKeyWindow && NSApp.isActive }
            await settle(host)
        }

        func close() {
            model.shutdown()
            window.contentView = nil
            window.close()
            try? FileManager.default.removeItem(at: folder)
        }

        func grip(_ id: String) throws -> NSPoint {
            guard let view = model.webView(for: id), view.window === window else {
                throw TestFailure(description: "A pane drag requires a mounted source document")
            }
            let rect = view.convert(view.bounds, to: host)
            return NSPoint(x: rect.midX, y: host.isFlipped ? rect.minY + 12 : rect.maxY - 12)
        }

        func beginDrag(from start: NSPoint, to target: NSPoint) async throws {
            try send(.leftMouseDown, at: start)
            for step in 1...6 {
                let fraction = Double(step) / 6
                try send(.leftMouseDragged, at: NSPoint(x: start.x + (target.x - start.x) * fraction,
                                                      y: start.y + (target.y - start.y) * fraction))
                try await Task.sleep(for: .milliseconds(12))
            }
            await settle(host)
        }

        func send(_ type: NSEvent.EventType, at point: NSPoint) throws {
            guard let event = NSEvent.mouseEvent(with: type, location: host.convert(point, to: nil), modifierFlags: [],
                                                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else {
                throw TestFailure(description: "Could not construct a native insertion gesture")
            }
            NSApp.sendEvent(event)
        }

        func escape() throws {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                              timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                              context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53) else {
                throw TestFailure(description: "Could not construct native Escape")
            }
            NSApp.sendEvent(event)
        }
    }

    @MainActor private static func frame(_ name: String, in host: NSView) throws -> CGRect {
        if find(name, in: host) == nil, name.hasPrefix("tab-slot-") {
            let id = String(name.dropFirst("tab-slot-".count))
            if let pin = find("pinned-" + id, in: host) { return pin.convert(pin.bounds, to: host) }
            if let select = find("tab-select-" + id, in: host), let close = find("tab-close-" + id, in: host) {
                return select.convert(select.bounds, to: host).union(close.convert(close.bounds, to: host))
            }
        }
        guard let probe = find(name, in: host) else { throw TestFailure(description: "Missing native insertion probe: \(name)") }
        let result = probe.convert(probe.bounds, to: host)
        try require(result.width > 0 && result.height > 0, "Insertion geometry must have nonempty native bounds: \(name)")
        return result
    }

    @MainActor private static func find(_ name: String, in view: NSView) -> NSView? {
        if view.identifier == NSUserInterfaceItemIdentifier("aer-layout-" + name) { return view }
        for child in view.subviews { if let match = find(name, in: child) { return match } }
        return nil
    }

    @MainActor private static func ready(_ view: WKWebView) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if !view.isLoading, (try? await view.evaluateJavaScript("document.readyState")) as? String == "complete" { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        throw TestFailure(description: "The native insertion source did not finish loading")
    }

    @MainActor private static func settle(_ host: NSView) async {
        try? await Task.sleep(for: .milliseconds(190))
        host.layoutSubtreeIfNeeded()
    }

    @MainActor private static func wait(_ message: String, timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw TestFailure(description: message)
    }

    @MainActor private static func writeBitmap(_ host: NSView, name: String) throws {
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw TestFailure(description: "Could not capture native tab insertion gap") }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw TestFailure(description: "Could not encode native tab insertion gap") }
        let folder = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/tests", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try png.write(to: folder.appendingPathComponent(name + ".png"))
    }
}
