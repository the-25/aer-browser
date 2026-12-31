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
                        try await checkOverflowEdgeLanding()
                        try await checkClippedHeaderLanding()
                    } else if ProcessInfo.processInfo.arguments.contains("--header-tail-only") {
                        try await checkCancelledHeaderTail()
                    } else {
                        for privateMode in [false, true] {
                            try await checkPaneAndHeader(privateMode: privateMode, pinned: false)
                            try await checkPaneAndHeader(privateMode: privateMode, pinned: true)
                        }
                        try await checkCompressedAndOverflow()
                        try await checkOverflowEdgeLanding()
                        try await checkClippedHeaderLanding()
                        try await checkCancelledHeaderTail()
                        try await checkRapidPaneReversal()
                    }
                    print("PASS: native ordinary/private pane and header gestures reserve real insertion gaps, retain stable targets and page documents, keep overflow reachable in the compressed row, and commit the advertised order without selecting an inactive tab")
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
        if pinned {
            try require(right.minX > rightBefore.minX + gap.width - 2,
                        "The fixed-width pin must move by a full slot before release")
        } else {
            try require(right.minX > rightBefore.minX + 1 && abs(right.maxX - rightBefore.maxX) < 1 &&
                        abs(right.width - gap.width) < 1 && abs(left.width - gap.width) < 1,
                        "Ordinary neighbors must share the row with the new slot and keep the trailing edge aligned")
        }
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
            let fixture = try await Fixture(width: 700, privateMode: false, pinned: false, extraCount: overflow ? 24 : 2)
            defer { fixture.close() }
            let host = fixture.host
            let model = fixture.model
            let before = model.pages
            let active = model.activeID
            let liveCount = model.livePageCount
            let visibleBefore = try visibleTabSlots(in: fixture)
            let rightBefore = try frame("tab-slot-right", in: host)
            try require((find("tab-overflow", in: host) != nil) == overflow,
                        "The two insertion fixtures must start with and without real overflow")
            try require(visibleBefore.count < model.topLevelPages.count || !overflow,
                        "The overflow fixture must have a hidden ordinary tab")
            try await fixture.beginDrag(from: fixture.grip("B"),
                                        to: NSPoint(x: rightBefore.minX + 3, y: rightBefore.midY))
            let provisional = try frame("tab-insertion-gap", in: host)
            let provisionalLeft = try frame("tab-slot-left", in: host)
            let provisionalRight = try frame("tab-slot-right", in: host)
            // Entering the row changes its widths. The initial point chosen
            // from the old geometry can now be in the other half of a tab.
            // Move into the left half of the actual native right-hand target.
            let target = NSPoint(x: provisionalRight.minX + min(6, provisionalRight.width / 4), y: provisionalRight.midY)
            try fixture.send(.leftMouseDragged, at: target)
            await settle(host)
            let gap = try frame("tab-insertion-gap", in: host)
            let left = try frame("tab-slot-left", in: host)
            let right = try frame("tab-slot-right", in: host)
            let strip = try frame("tab-strip", in: host)
            let overflowButton = try? frame("tab-overflow", in: host)
            func describe(_ rect: CGRect) -> String {
                "x=\(rect.minX)...\(rect.maxX), y=\(rect.minY)...\(rect.maxY), w=\(rect.width), h=\(rect.height)"
            }
            let layout = "overflow=\(overflow), rightBefore=(\(describe(rightBefore))), provisional=("
                + "left: \(describe(provisionalLeft)), gap: \(describe(provisional)), right: \(describe(provisionalRight))), "
                + "retarget=\(target), final=(left: \(describe(left)), gap: \(describe(gap)), right: \(describe(right))), "
                + "strip=(\(describe(strip))), overflowButton=\(overflowButton.map(describe) ?? "absent")"
            try require(gap.width >= 31 && abs(gap.width - left.width) < 1 && abs(gap.width - right.width) < 1 && abs(gap.height - 32) < 1,
                        "Compression must reserve a complete slot of the same size as both inactive neighbors: \(layout)")
            try require(left.maxX <= gap.minX + 1 && gap.maxX <= right.minX + 1 &&
                        strip.insetBy(dx: -1, dy: -1).contains(gap),
                        "The prospective slot must be fully visible between the two native tabs without overlap: \(layout)")
            let visibleDuring = try visibleTabSlots(in: fixture)
            if overflow {
                let overflowFrame = try frame("tab-overflow", in: host)
                try require(gap.maxX <= overflowFrame.minX && visibleDuring.map(\.id) == Array(visibleBefore.dropLast()).map(\.id),
                            "A prospective insertion in the full row must leave overflow accessible and temporarily displace only its last visible tab")
            } else {
                try require(find("tab-overflow", in: host) == nil && visibleDuring.map(\.id) == visibleBefore.map(\.id),
                            "Tabs that fit through compression must remain visible without opening overflow")
            }
            try require(model.pages == before && model.activeID == active && model.livePageCount == liveCount,
                        "The preview must not select or load hidden tabs or commit a different order")
            try fixture.escape()
            try fixture.send(.leftMouseUp, at: NSPoint(x: gap.midX, y: gap.midY))
            await settle(host)
            let restored = try visibleTabSlots(in: fixture)
            try require(find("tab-insertion-gap", in: host) == nil && model.pages == before && model.activeID == active &&
                        model.livePageCount == liveCount && model.tabPaneCount("A") == 2 &&
                        restored.map(\.id) == visibleBefore.map(\.id) &&
                        zip(restored, visibleBefore).allSatisfy { abs($0.frame.minX - $1.frame.minX) < 1 && abs($0.frame.width - $1.frame.width) < 1 },
                        "Escape must close the prospective slot, restore the visible row and leave the split untouched")
        }
    }

    @MainActor private static func checkOverflowEdgeLanding() async throws {
        let fixture = try await Fixture(width: 700, privateMode: false, pinned: false, extraCount: 24)
        defer { fixture.close() }
        let host = fixture.host
        let model = fixture.model
        let source = try frame("tab-slot-left", in: host)
        let overflow = try frame("tab-overflow", in: host)
        let before = try visibleTabSlots(in: fixture)
        let ids = model.topLevelPages.map(\.id)
        guard let edge = before.last, let index = ids.firstIndex(of: edge.id),
              ids.indices.contains(index + 1) else {
            throw TestFailure(description: "The overflow fixture needs a visible edge tab followed by a hidden neighbor")
        }
        let hidden = ids[index + 1]
        try require(edge.id != "left" && edge.frame.maxX <= overflow.minX &&
                    find("tab-slot-" + hidden, in: host) == nil && model.pageResourceState(hidden) == .unloaded,
                    "The last visible tab must have a full click target next to overflow, and its hidden neighbor must be unloaded")
        let destination = NSPoint(x: edge.frame.maxX - 3, y: edge.frame.midY)
        let active = model.activeID
        let split = model.splitLayout
        let liveCount = model.livePageCount
        let windowFrame = fixture.window.frame
        try await fixture.beginDrag(from: NSPoint(x: source.minX + 6, y: source.midY), to: destination)
        let gap = try frame("tab-insertion-gap", in: host)
        let edgeDuring = try frame("tab-slot-" + edge.id, in: host)
        let overflowDuring = try frame("tab-overflow", in: host)
        try require(gap.width >= 31 && edgeDuring.maxX <= gap.minX + 1 && gap.maxX <= overflowDuring.minX + 1,
                    "The inactive source must have a fully visible prepared drop slot between the edge tab and overflow")
        try require(model.topLevelPages.map(\.id) == ids && model.activeID == active && model.livePageCount == liveCount,
                    "Holding an edge drop must not commit, select, or wake a tab")
        try fixture.send(.leftMouseUp, at: NSPoint(x: gap.midX, y: gap.midY))
        var expected = ids.filter { $0 != "left" }
        guard let targetIndex = expected.firstIndex(of: edge.id) else {
            throw TestFailure(description: "The prepared edge target disappeared from the session")
        }
        expected.insert("left", at: targetIndex + 1)
        try require(model.topLevelPages.map(\.id) == expected && model.activeID == active,
                    "The overflow-edge drop must commit after the advertised visible neighbor without selecting the moved tab")
        try await wait("An overflow-edge drop must land on its fully visible slot", timeout: 0.23) {
            host.layoutSubtreeIfNeeded()
            guard let slot = try? frame("tab-slot-left", in: host),
                  let card = try? frame("pane-landing-left", in: host),
                  let button = try? frame("tab-overflow", in: host) else { return false }
            return slot.maxX <= button.minX + 1 &&
                abs(card.minX - slot.minX) < 2 && abs(card.width - slot.width) < 1 && abs(card.midY - slot.midY) < 2
        }
        try await wait("The overflow-edge landing must release its cosmetic card", timeout: 1) {
            find("pane-landing-left", in: host) == nil && find("tab-insertion-gap", in: host) == nil
        }
        try require(try visibleTabSlots(in: fixture).last?.id == "left" && find("tab-slot-" + hidden, in: host) == nil,
                    "The reordered tab must be the last visible tab while its hidden neighbor stays in overflow")
        let titles = try await overflowMenuTitles(in: fixture)
        try require(titles.contains("Page " + hidden) && model.topLevelPages.map(\.id) == expected &&
                    model.activeID == active && model.splitLayout == split && model.livePageCount == liveCount &&
                    model.pageResourceState("left") == .unloaded && model.pageResourceState(hidden) == .unloaded &&
                    fixture.window.frame == windowFrame,
                    "Overflow must still offer the hidden neighbor without selecting or waking tabs, moving the window, or disturbing its split")
    }

    @MainActor private static func visibleTabSlots(in fixture: Fixture) throws -> [(id: String, frame: CGRect)] {
        let host = fixture.host
        let strip = try frame("tab-strip", in: host)
        let overflow = find("tab-overflow", in: host).map { $0.convert($0.bounds, to: host) }
        return try fixture.model.topLevelPages.compactMap { page in
            guard let control = find("tab-slot-" + page.id, in: host) else { return nil }
            let rect = control.convert(control.bounds, to: host)
            try require(control.enclosingScrollView == nil && rect.width >= 31 &&
                        strip.insetBy(dx: -1, dy: -1).contains(rect) && rect.maxX <= (overflow?.minX ?? strip.maxX) + 1,
                        "Every mounted tab slot must be usable inside the shared row and clear of overflow: \(page.id), \(rect)")
            return (page.id, rect)
        }.sorted { $0.frame.minX < $1.frame.minX }
    }

    @MainActor private final class NativeMenuProbe { var menu: NSMenu? }

    @MainActor private static func overflowMenuTitles(in fixture: Fixture) async throws -> [String] {
        let point = try frame("tab-overflow", in: fixture.host)
        let probe = NativeMenuProbe()
        let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification,
                                                               object: nil, queue: nil) { note in
            MainActor.assumeIsolated {
                guard let menu = note.object as? NSMenu else { return }
                probe.menu = menu
                RunLoop.current.perform(inModes: [.eventTracking, .default]) {
                    MainActor.assumeIsolated { menu.cancelTrackingWithoutAnimation() }
                }
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let center = NSPoint(x: point.midX, y: point.midY)
        try fixture.send(.leftMouseDown, at: center, queued: true)
        try fixture.send(.leftMouseUp, at: center, queued: true)
        try await wait("The real overflow menu must open at the mouse target") { probe.menu != nil }
        await settle(fixture.host)
        return probe.menu?.items.filter { !$0.isSeparatorItem }.map(\.title) ?? []
    }

    @MainActor private static func checkClippedHeaderLanding() async throws {
        // The sidebar, not the compressed top row, owns a native scroll viewport.
        let fixture = try await Fixture(width: 700, privateMode: false, pinned: false,
                                        extraCount: 20, layout: .left)
        defer { fixture.close() }
        let host = fixture.host
        guard let control = find("tab-slot-left", in: host), let scroll = control.enclosingScrollView,
              let document = scroll.documentView else {
            throw TestFailure(description: "The clipped drop requires the real native sidebar viewport")
        }
        try await Task.sleep(for: .milliseconds(180))
        await settle(host)
        let initial = scroll.contentView.convert(scroll.contentView.bounds, to: host)
        let scrollable = document.bounds.height - scroll.contentView.bounds.height
        try require(host.isFlipped && scrollable > 100, "The fixture must exercise native vertical overflow")
        func order() -> [String] { fixture.model.topLevelPages.map(\.id) }
        let originalOrder = order()
        guard let targetID = originalOrder.dropFirst(3).first(where: {
            (try? frame("tab-slot-" + $0, in: host).midY).map { $0 >= initial.maxY - 4 } ?? false
        }) else { throw TestFailure(description: "The fixture must have an actual tab straddling or beyond the viewport edge") }
        let edgeTab = try frame("tab-slot-" + targetID, in: host)
        let offset = scroll.contentView.bounds.minY + edgeTab.midY - (initial.maxY - 4)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: offset))
        scroll.reflectScrolledClipView(scroll.contentView)
        await settle(host)
        let source = try frame("tab-slot-left", in: host)
        let clipped = try frame("tab-slot-" + targetID, in: host)
        let viewport = scroll.contentView.convert(scroll.contentView.bounds, to: host)
        try require(clipped.maxY > viewport.maxY + 8 && clipped.midY < viewport.maxY - 2 && viewport.contains(source),
                    "The native sidebar must expose enough of a clipped destination to drop after its midpoint: source=\(source), clipped=\(clipped), viewport=\(viewport)")
        let destination = NSPoint(x: clipped.midX, y: viewport.maxY - 1)
        let active = fixture.model.activeID
        try await fixture.beginDrag(from: NSPoint(x: source.midX, y: source.midY), to: destination)
        let gap = try frame("tab-insertion-gap", in: host)
        try require(gap.maxY > viewport.maxY + 8 && gap.minY < viewport.maxY - 8,
                    "The prepared inactive source slot must genuinely straddle the sidebar viewport edge: gap=\(gap), viewport=\(viewport)")
        var expected = originalOrder.filter { $0 != "left" }
        guard let targetIndex = expected.firstIndex(of: targetID) else { throw TestFailure(description: "Missing original drop destination") }
        expected.insert("left", at: targetIndex + 1)
        try fixture.send(.leftMouseUp, at: destination)
        try require(fixture.model.activeID == active && order() == expected,
                    "A clipped-edge reorder must commit after the advertised neighbor without selecting the moved tab")
        try await wait("A clipped-edge inactive drop must reveal the complete destination and land in its actual sidebar slot", timeout: 0.23) {
            host.layoutSubtreeIfNeeded()
            guard let slot = try? frame("tab-slot-left", in: host),
                  let card = try? frame("pane-landing-left", in: host) else { return false }
            let visible = scroll.contentView.convert(scroll.contentView.bounds, to: host)
            return slot.minY >= visible.minY - 1 && slot.maxY <= visible.maxY + 1 &&
                abs(card.minY - slot.minY) < 2 && abs(card.height - slot.height) < 1 && abs(card.midX - slot.midX) < 2
        }
        try await wait("A revealed overflow landing must release its cosmetic card", timeout: 1) { find("pane-landing-left", in: host) == nil }
        try require(fixture.model.activeID == active, "Revealing the dropped tab must scroll the sidebar without activating its page")
    }

    @MainActor private static func checkCancelledHeaderTail() async throws {
        let fixture = try await Fixture(width: 1000, privateMode: false, pinned: false)
        defer { fixture.close() }
        let host = fixture.host
        let model = fixture.model
        let right = try frame("tab-slot-right", in: host)
        let left = try frame("tab-slot-left", in: host)
        let pages = model.pages
        let active = model.activeID
        let split = model.splitLayout
        let liveCount = model.livePageCount
        let windowFrame = fixture.window.frame
        func confirmUntouched(_ stage: String) throws {
            if model.pages != pages || model.activeID != active || model.splitLayout != split ||
                model.tabPaneCount("A") != 2 || model.livePageCount != liveCount || fixture.window.frame != windowFrame {
                throw TestFailure(description: "Cancelled header changed state \(stage): tabs=\(model.pages.map(\.id))/\(pages.map(\.id)), "
                                  + "active=\(model.activeID)/\(active), splitRetained=\(model.splitLayout == split), views=\(model.livePageCount)/\(liveCount), "
                                  + "windowRetained=\(fixture.window.frame == windowFrame), changedRecords=\(model.pages.filter { !pages.contains($0) })")
            }
        }
        try await fixture.beginDrag(from: NSPoint(x: right.midX, y: right.midY),
                                    to: NSPoint(x: left.minX + 3, y: left.midY))
        let initialGap = try frame("tab-insertion-gap", in: host)
        try confirmUntouched("before Escape")
        let cancelledAt = ProcessInfo.processInfo.systemUptime
        try fixture.escape()
        try confirmUntouched("after Escape")
        // The cancelled drag and mouse-up still run without an asynchronous
        // pause. Neither can reorder, select, wake or modify the split.
        try fixture.send(.leftMouseDragged, at: NSPoint(x: left.midX, y: left.midY))
        try confirmUntouched("after cancelled drag")
        try fixture.send(.leftMouseUp, at: NSPoint(x: left.midX, y: left.midY))
        try confirmUntouched("after cancelled mouse-up")

        // SwiftUI can hold the departing probe for another native frame.
        // Require both probes to disappear within a bounded transition.
        while ProcessInfo.processInfo.systemUptime - cancelledAt < 0.45 {
            host.layoutSubtreeIfNeeded()
            if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: bitmap)
            }
            try confirmUntouched("while clearing the cancellation animation")
            if find("tab-insertion-gap", in: host) == nil && find("pane-landing-right", in: host) == nil &&
                (try? frame("tab-slot-left", in: host)) == left && (try? frame("tab-slot-right", in: host)) == right {
                let milliseconds = Int((ProcessInfo.processInfo.systemUptime - cancelledAt) * 1_000)
                print("PASS: Escape consumed the complete header gesture; its visuals cleared in \(milliseconds) ms")
                return
            }
            try await Task.sleep(for: .milliseconds(8))
        }
        let remainingGap = try? frame("tab-insertion-gap", in: host)
        let remainingCard = try? frame("pane-landing-right", in: host)
        let milliseconds = Int((ProcessInfo.processInfo.systemUptime - cancelledAt) * 1_000)
        throw TestFailure(description: "Cancelled header visuals remained after \(milliseconds) ms: initialGap=\(initialGap), "
                          + "remainingGap=\(String(describing: remainingGap)), landing=\(String(describing: remainingCard))")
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

        init(width: CGFloat, privateMode: Bool, pinned: Bool, extraCount: Int = 0, layout: TabLayout = .top) async throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-insertion-gap-" + UUID().uuidString)
            store = CoreStore(databaseURL: folder.appendingPathComponent("fixture.sqlite3"))
            model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), isPrivate: privateMode)
            await model.restore()
            if layout != .top {
                var preferences = model.preferences
                preferences.appearance.tabLayout = layout
                model.updatePreferences(preferences)
            }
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

        func send(_ type: NSEvent.EventType, at point: NSPoint, queued: Bool = false) throws {
            guard let event = NSEvent.mouseEvent(with: type, location: host.convert(point, to: nil), modifierFlags: [],
                                                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else {
                throw TestFailure(description: "Could not construct a native insertion gesture")
            }
            if queued { NSApp.postEvent(event, atStart: false) }
            else { NSApp.sendEvent(event) }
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
