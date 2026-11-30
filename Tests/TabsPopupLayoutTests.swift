import AppKit
import Combine
import CoreGraphics
import SwiftUI
import WebKit

@MainActor private final class TabStripFixtureHost: NSHostingView<BrowserRootView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor private final class TabStripFixtureWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

/// Uses the complete production root and its native view bounds: an
/// isolated drawer fixture would miss a containing ZStack that shrink-wraps it.
@main struct TabsPopupLayoutTests {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            do { try await run(); exit(EXIT_SUCCESS) }
            catch { reportTestFailure(error) }
        }
        app.run()
    }

    @MainActor private static func run() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-popup-layout-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var failures: [String] = []
        try await checkOverflowMouseAccess(folder)
        try await checkReorderingKeepsScrollPosition(folder)
        try await checkMixedPinnedRow(folder)
        try await checkSearchDoesNotCoverTabs(folder)
        for width in [700.0, 1160.0, 1600.0] {
            for count in [1, 5, 24] {
                let model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("\(Int(width))-\(count).sqlite3")), websiteDataStore: .nonPersistent())
                await model.restore()
                model.pages = (0..<count).map { _ in
                    var page = PageRecord.blank()
                    page.pinned = true
                    return page
                }
                model.pages[0].url = "about:blank"
                model.activeID = model.pages[0].id
                model.preferences.theme = "light"
                model.searchText = "an unfinished pinned-page query"
                model.searchEdited = true
                let host = NSHostingView(rootView: BrowserRootView(model: model))
                let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: 780),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.contentView = host
                window.orderBack(nil)
                host.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(100))
                try checkPinnedHeader(host, model: model, failures: &failures)
                try require(findProbe("icon", in: host) == nil, "The old hover tabs button must not remain in the toolbar")
                model.toggleTabs()
                try await waitForPopupLayout(host, count: count, phase: "keyboard list")
                try require(model.tabsPinned, "The existing shortcut must still open the full list")
                _ = try checkLayout(host, count: count, phase: "keyboard list", failures: &failures)

                // Exercise the same mounted root after both growing and shrinking
                // its window, including the product's minimum content height.
                let resizedWidth = width == 700 ? 1600.0 : 700.0
                window.setContentSize(NSSize(width: resizedWidth, height: 500))
                try await waitForPopupLayout(host, count: count, phase: "pinned after resize")
                try checkPinnedHeader(host, model: model, failures: &failures)
                _ = try checkLayout(host, count: count, phase: "pinned after resize", failures: &failures)
                model.dismissTabs()
                try await waitForPopupDismissal(host)
                window.orderOut(nil)
                window.contentView = nil
            }
        }
        try await checkEmptyPinnedHeader(folder)
        try await checkSearchPaletteAndCopyLayout(folder)
        try await checkVisibleTabSwitching(folder)
        try require(failures.isEmpty, failures.joined(separator: "\n"))
        print("PASS: pinned icons stay left in the shared row without loading inactive pages; keyboard-only list fits 700/1160/1600px and 1/5/24 tabs, including resizing")
    }

    /// Production break: without a usable scrollbar, an ordinary mouse cannot
    /// reach inactive tabs clipped out of either native horizontal viewport.
    /// Drive the real root with mouse events rather than setting its clip bounds.
    @MainActor private static func checkOverflowMouseAccess(_ folder: URL) async throws {
        let model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("overflow-mouse.sqlite3")), websiteDataStore: .nonPersistent())
        await model.restore()
        model.pages = (1...16).map { PageRecord(id: "mouse-pin-\($0)", title: "Pinned \($0)", url: "about:blank", pinned: true) }
            + (1...12).map { PageRecord(id: "mouse-page-\($0)", title: "Article \($0)", url: "about:blank") }
        model.activeID = "mouse-page-1"
        let host = TabStripFixtureHost(rootView: BrowserRootView(model: model))
        let window = TabStripFixtureWindow(contentRect: NSRect(x: -10000, y: -10000, width: 700, height: 500),
                                          styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try? await Task.sleep(for: .milliseconds(150))
        renderTabStrip(host)
        guard let page = findProbe("tab-select-mouse-page-12", in: host), let pages = page.enclosingScrollView,
              let pin = findProbe("pinned-mouse-pin-16", in: host), let pins = pin.enclosingScrollView,
              let pageDocument = pages.documentView, let pinDocument = pins.documentView else {
            throw TestFailure(description: "Overflow mouse access needs both production native scroll viewports")
        }
        try require(pages !== pins, "Pinned and ordinary tabs must retain independent native scroll viewports")
        try require(pageDocument.bounds.width - pages.contentView.bounds.width > 100 && pinDocument.bounds.width - pins.contentView.bounds.width > 100,
                    "The mouse fixture must put inactive tabs beyond both native viewports")
        try require(abs(pages.contentView.bounds.minX) < 1 && abs(pins.contentView.bounds.minX) < 1,
                    "Both groups must begin at the left so the final tabs need mouse scrolling")
        try require(!fullyVisible(page, in: pages) && !fullyVisible(pin, in: pins), "The last tabs must initially be clipped out")
        guard let pageBar = findProbe("tab-scrollbar-pages", in: host), let pinBar = findProbe("tab-scrollbar-pins", in: host) else {
            throw TestFailure(description: "F02: overflowing tabs must expose mouse-draggable scrollbars; hidden tabs are otherwise unreachable with an ordinary mouse")
        }
        try checkOverflowBand(pageBar, above: page, in: host)
        try checkOverflowBand(pinBar, above: pin, in: host)
        // Keep a visual review artifact of the mounted production chrome; its
        // pixels are not an assertion or a substitute for the native geometry.
        if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if let png = bitmap.representation(using: .png, properties: [:]) {
                let previews = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/tests")
                try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: true)
                try png.write(to: previews.appendingPathComponent("tab-overflow-preview.png"))
            }
        }
        let order = model.pages.map(\.id)
        let active = model.activeID
        let liveCount = model.livePageCount
        var activations: [String] = []
        let observation = model.$activeID.dropFirst().sink { activations.append($0) }
        defer { observation.cancel() }
        let pinsBefore = pins.contentView.bounds.minX
        try await dragOverflowThumbToEnd(pageBar, scroll: pages, host: host, window: window)
        try require(abs(pages.contentView.bounds.minX - max(0, pageDocument.bounds.width - pages.contentView.bounds.width)) < 1,
                    "Dragging the ordinary scrollbar must reach the end of the real native document")
        try require(fullyVisible(page, in: pages), "Dragging the scrollbar must reveal the last ordinary tab")
        try require(abs(pins.contentView.bounds.minX - pinsBefore) < 1, "Ordinary scrolling must leave the pinned viewport in place")
        let pagesBefore = pages.contentView.bounds.minX
        try await dragOverflowThumbToEnd(pinBar, scroll: pins, host: host, window: window)
        try require(abs(pins.contentView.bounds.minX - max(0, pinDocument.bounds.width - pins.contentView.bounds.width)) < 1,
                    "Dragging the pinned scrollbar must reach the end of its own native document")
        try require(fullyVisible(pin, in: pins), "Dragging the pinned scrollbar must reveal its last icon")
        try require(abs(pages.contentView.bounds.minX - pagesBefore) < 1, "Pinned scrolling must leave the ordinary viewport in place")
        try require(model.pages.map(\.id) == order && model.activeID == active && model.livePageCount == liveCount && activations.isEmpty,
                    "Mouse scrollbar dragging must preserve tab order and activation without loading hidden pages")
        try clickTabProbe("tab-select-mouse-page-12", in: host, window: window)
        try? await Task.sleep(for: .milliseconds(80))
        renderTabStrip(host)
        try require(model.activeID == "mouse-page-12" && activations == ["mouse-page-12"] && !model.tabsPresented,
                    "One mouse click on the revealed final tab must activate exactly once")
        try require(model.pages.map(\.id) == order && model.livePageCount == liveCount + 1,
                    "Selecting the revealed tab must retain order and load only that page")
        try await characterizeOrdinaryWheel(pages, other: pins, model: model, in: host, window: window)
        try require(model.pages.map(\.id) == order && model.activeID == "mouse-page-12" && model.livePageCount == liveCount + 1 && activations == ["mouse-page-12"],
                    "An ordinary mouse wheel must scroll without activating or loading another tab")

        // A larger viewport removes actual ordinary overflow; pins still need
        // their separate bar because their compact group remains width-limited.
        window.setContentSize(NSSize(width: 1600, height: 500))
        try? await Task.sleep(for: .milliseconds(120))
        renderTabStrip(host)
        try require(findProbe("tab-scrollbar-pages", in: host) == nil && findProbe("tab-scrollbar-pins", in: host) != nil,
                    "A scrollbar must mount only while its own native viewport actually overflows")
        try require(abs(pages.contentView.bounds.minX) < 1 && fullyVisible(page, in: pages),
                    "Growing the window must clamp the former ordinary scroll offset and retain its selected tab")
        try require(abs(page.bounds.height - 32) < 1 && abs(pin.bounds.height - 32) < 1,
                    "Resizing must preserve the 32pt tab and pin click targets")

        model.pages = model.pages.filter { ["mouse-pin-1", "mouse-page-1", "mouse-page-12"].contains($0.id) }
        window.setContentSize(NSSize(width: 700, height: 500))
        // The native document can still overflow while surviving slots reflow.
        // Check convergence after actual layout updates, not a shorter fixed
        // delay than the visible animation.
        let fitsDeadline = ProcessInfo.processInfo.systemUptime + 1
        repeat {
            try await Task.sleep(for: .milliseconds(16))
            renderTabStrip(host)
        } while (findProbe("tab-scrollbar-pages", in: host) != nil || findProbe("tab-scrollbar-pins", in: host) != nil)
                    && ProcessInfo.processInfo.systemUptime < fitsDeadline
        guard let remainingPin = findProbe("pinned-mouse-pin-1", in: host),
              let remainingPage = findProbe("tab-select-mouse-page-12", in: host), let strip = findProbe("tab-strip", in: host) else {
            throw TestFailure(description: "Reducing overflow must preserve the remaining visible controls")
        }
        try require(findProbe("tab-scrollbar-pages", in: host) == nil && findProbe("tab-scrollbar-pins", in: host) == nil,
                    "Few tabs must remove both scrollbar hit regions")
        try require(remainingPin.enclosingScrollView === pins && remainingPage.enclosingScrollView === pages,
                    "Overflow changes must preserve the two native ScrollViews")
        try require(abs(pins.contentView.bounds.minX) < 1 && abs(pages.contentView.bounds.minX) < 1,
                    "Removing overflow must clamp both native clip offsets")
        try require(abs(strip.bounds.height - 38) < 1 && abs(remainingPin.bounds.height - 32) < 1 && abs(remainingPage.bounds.height - 32) < 1,
                    "Scrollbar visibility must keep the 38pt row and 32pt controls")
        print("PASS: ordinary mouse drags reveal both overflow groups independently, preserve model state, activate once and hide/clamp bars when tabs fit")
    }

    @MainActor private static func fullyVisible(_ control: NSView, in scroll: NSScrollView) -> Bool {
        scroll.contentView.bounds.insetBy(dx: -1, dy: -1).contains(control.convert(control.bounds, to: scroll.contentView))
    }

    @MainActor private static func checkOverflowBand(_ bar: NSView, above control: NSView, in host: NSView) throws {
        guard let strip = findProbe("tab-strip", in: host), let scroll = control.enclosingScrollView else {
            throw TestFailure(description: "Scrollbar bands must belong to the production tab row")
        }
        let barFrame = bar.convert(bar.bounds, to: host)
        let controlFrame = control.convert(control.bounds, to: host)
        let viewportFrame = scroll.contentView.convert(scroll.contentView.bounds, to: host)
        let gap = host.isFlipped ? barFrame.minY - controlFrame.maxY : controlFrame.minY - barFrame.maxY
        try require(abs(strip.bounds.height - 38) < 1 && abs(control.bounds.height - 32) < 1 && abs(barFrame.height - 6) < 1,
                    "Overflow access must use a 6pt band beneath 32pt controls inside the existing 38pt row")
        try require(abs(gap) < 1 && strip.convert(strip.bounds, to: host).insetBy(dx: -1, dy: -1).contains(barFrame),
                    "The scrollbar hit region must sit directly beneath its controls, within the row: \(barFrame) / \(controlFrame)")
        try require(abs(barFrame.minX - viewportFrame.minX) < 1 && abs(barFrame.width - viewportFrame.width) < 1,
                    "The full scrollbar track must span its own visible group viewport")
    }

    @MainActor private static func dragOverflowThumbToEnd(_ bar: NSView, scroll: NSScrollView, host: NSView, window: NSWindow) async throws {
        guard let document = scroll.documentView else { throw TestFailure(description: "A scrollbar needs its native document") }
        let frame = bar.convert(bar.bounds, to: host)
        let thumbWidth = min(frame.width, max(28, frame.width * scroll.contentView.bounds.width / document.bounds.width))
        let start = NSPoint(x: frame.minX + thumbWidth / 2, y: frame.midY)
        let end = NSPoint(x: frame.maxX - thumbWidth / 2, y: frame.midY)
        for step in 0...9 {
            let type: NSEvent.EventType = step == 0 ? .leftMouseDown : (step == 9 ? .leftMouseUp : .leftMouseDragged)
            let fraction = min(1, CGFloat(step) / 8)
            let point = NSPoint(x: start.x + (end.x - start.x) * fraction, y: start.y)
            guard let event = NSEvent.mouseEvent(with: type, location: host.convert(point, to: nil), modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                 context: nil, eventNumber: step, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else {
                throw TestFailure(description: "Could not construct the ordinary mouse scrollbar drag")
            }
            NSApp.sendEvent(event)
            try? await Task.sleep(for: .milliseconds(15))
        }
        renderTabStrip(host)
    }

    /// Only use a real line-based CGEvent if AppKit can associate it with this
    /// offscreen fixture. Unsupported association is explicit, never fabricated
    /// with otherEvent(.scrollWheel), which is not a valid NSEvent constructor.
    @MainActor private static func characterizeOrdinaryWheel(_ scroll: NSScrollView, other: NSScrollView, model: BrowserModel, in host: NSView, window: NSWindow) async throws {
        let location = scroll.contentView.convert(NSPoint(x: scroll.contentView.bounds.midX, y: scroll.contentView.bounds.midY), to: nil)
        var candidates: [CGEvent] = []
        if let display = NSScreen.screens.first,
           let cgEvent = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 3, wheel2: 0, wheel3: 0) {
            let screenLocation = window.convertPoint(toScreen: location)
            cgEvent.location = CGPoint(x: screenLocation.x, y: display.frame.maxY - screenLocation.y)
            cgEvent.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
            cgEvent.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.windowNumber))
            cgEvent.setIntegerValueField(.scrollWheelEventIsContinuous, value: 0)
            candidates.append(cgEvent)
        }
        // The public mouse factory supplies native window context. Its CGEvent
        // may retain that context when changed to a wheel, but AppKit does not
        // promise this round trip, so this fallback gets the same strict guard.
        if let mouse = NSEvent.mouseEvent(with: .mouseMoved, location: location, modifierFlags: [],
                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                          context: nil, eventNumber: 0, clickCount: 0, pressure: 0),
           let cgEvent = mouse.cgEvent?.copy() {
            cgEvent.type = .scrollWheel
            cgEvent.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: 3)
            cgEvent.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: 0)
            cgEvent.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: 3)
            cgEvent.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: 0)
            cgEvent.setIntegerValueField(.scrollWheelEventIsContinuous, value: 0)
            candidates.append(cgEvent)
        }
        let event = candidates.lazy.compactMap { NSEvent(cgEvent: $0) }.first {
            $0.type == .scrollWheel && $0.window === window && !$0.hasPreciseScrollingDeltas && $0.scrollingDeltaY > 0 &&
                hypot($0.locationInWindow.x - location.x, $0.locationInWindow.y - location.y) < 1
        }
        guard let event else {
            print("SKIP: AppKit cannot associate a real line-wheel CGEvent with the isolated window; ordinary wheel still needs manual review")
            return
        }

        model.showWelcome()
        defer { if model.welcomePresented { model.dismissWelcome() } }
        try? await Task.sleep(for: .milliseconds(120))
        renderTabStrip(host)
        try require(model.welcomePresented, "The real Welcome overlay must cover the tab row for the wheel guard fixture")
        let coveredBefore = scroll.contentView.bounds.minX
        let otherCoveredBefore = other.contentView.bounds.minX
        NSApp.sendEvent(event)
        try? await Task.sleep(for: .milliseconds(40))
        renderTabStrip(host)
        try require(abs(scroll.contentView.bounds.minX - coveredBefore) < 1 && abs(other.contentView.bounds.minX - otherCoveredBefore) < 1,
                    "A mouse wheel over Welcome-covered tab coordinates must leave both native viewports unchanged")
        model.dismissWelcome()
        try? await Task.sleep(for: .milliseconds(120))
        renderTabStrip(host)
        try require(!model.welcomePresented, "Dismissing Welcome must restore direct tab mouse access")
        let before = scroll.contentView.bounds.minX
        let otherBefore = other.contentView.bounds.minX
        NSApp.sendEvent(event)
        try? await Task.sleep(for: .milliseconds(40))
        renderTabStrip(host)
        try require(scroll.contentView.bounds.minX < before - 0.5,
                    "An ordinary vertical wheel over the tab viewport must move its horizontal offset")
        try require(abs(other.contentView.bounds.minX - otherBefore) < 1,
                    "An ordinary wheel must leave the other tab group's native viewport in place")
        print("PASS: a real nonprecise mouse wheel ignores Welcome-covered tabs and scrolls only its hovered native viewport after dismissal")
    }

    @MainActor private static func checkReorderingKeepsScrollPosition(_ folder: URL) async throws {
        let model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("drag-scroll.sqlite3")), websiteDataStore: .nonPersistent())
        await model.restore()
        model.pages = (1...12).map { PageRecord(id: "drag-\($0)", title: "Article \($0)", url: "about:blank") }
        model.activeID = "drag-1"
        let host = TabStripFixtureHost(rootView: BrowserRootView(model: model))
        let window = TabStripFixtureWindow(contentRect: NSRect(x: -10000, y: -10000, width: 700, height: 500),
                                          styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try? await Task.sleep(for: .milliseconds(100))
        renderTabStrip(host)
        guard let last = findProbe("tab-select-drag-12", in: host), let scroll = last.enclosingScrollView,
              let document = scroll.documentView else { throw TestFailure(description: "Overflow tabs must use a native scroll viewport") }
        let offset = max(0, document.bounds.width - scroll.contentView.bounds.width)
        try require(offset > 100, "The fixture must exercise real overflow")
        scroll.contentView.scroll(to: NSPoint(x: offset, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        try? await Task.sleep(for: .milliseconds(80))
        let before = scroll.contentView.bounds.origin.x
        try require(model.movePage("drag-12", relativeTo: "drag-10", after: false), "The inactive tab must move within its group")
        try? await Task.sleep(for: .milliseconds(100))
        renderTabStrip(host)
        guard let moved = findProbe("tab-select-drag-12", in: host) else { throw TestFailure(description: "The moved tab control must remain mounted") }
        try require(moved.enclosingScrollView === scroll && abs(scroll.contentView.bounds.origin.x - before) < 1,
                    "Reordering an inactive tab must retain the viewport instead of jumping to the active page: \(before) / \(scroll.contentView.bounds.origin.x)")
        try require(model.activeID == "drag-1" && model.livePageCount == 1, "Reordering must not activate or load the dragged page")
        print("PASS: reordering inactive overflow tabs preserves the native scroll viewport and active page")
    }

    @MainActor private static func checkMixedPinnedRow(_ folder: URL) async throws {
        let model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("mixed-pins.sqlite3")), websiteDataStore: .nonPersistent())
        await model.restore()
        model.pages = [PageRecord(id: "pin", title: "Pinned site", url: "about:blank", pinned: true),
                       PageRecord(id: "regular", title: "Regular site", url: "about:blank"),
                       PageRecord(id: "other", title: "Other site", url: "about:blank")]
        model.activeID = "regular"
        let order = model.pages.map(\.id)
        let host = TabStripFixtureHost(rootView: BrowserRootView(model: model))
        let window = TabStripFixtureWindow(contentRect: NSRect(x: -10000, y: -10000, width: 700, height: 500),
                                          styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try? await Task.sleep(for: .milliseconds(150))
        renderTabStrip(host)
        guard let pin = findProbe("pinned-pin", in: host), let regular = findProbe("tab-select-regular", in: host) else {
            throw TestFailure(description: "Both pinned and ordinary pages must be directly available")
        }
        let pinFrame = pin.convert(pin.bounds, to: host)
        let regularFrame = regular.convert(regular.bounds, to: host)
        try require(abs(pinFrame.minX - 16) < 1 && abs(pinFrame.midY - regularFrame.midY) < 1 && pinFrame.maxX < regularFrame.minX,
                    "Pinned icons must be on the left of the same row as ordinary tabs: \(pinFrame) / \(regularFrame)")
        try require(pinFrame.width <= 34 && findProbe("tab-select-pin", in: host) == nil,
                    "Pinned pages must use compact icons without a duplicate titled tab")
        try require(findProbe("icon", in: host) == nil, "The hover tabs icon beside plus must be removed")
        try clickTabProbe("pinned-pin", in: host, window: window)
        try require(model.activeID == "pin" && model.pages.map(\.id) == order, "A pinned icon must select immediately without reordering the session")
        model.togglePagePin("pin")
        try? await Task.sleep(for: .milliseconds(20))
        renderTabStrip(host)
        try require(findProbe("pinned-pin", in: host) == nil && findProbe("tab-select-pin", in: host) != nil,
                    "Unpinning must remove the old native pin and return the page to the ordinary row before motion settles")
        try require(model.pages.map(\.id) == order, "Unpinning must preserve session order")
        model.togglePagePin("pin")
        model.pages += (1...15).map { PageRecord(id: "mixed-\($0)", title: "Article \($0)", url: "about:blank") }
        model.activatePage("mixed-15")
        try await awaitVisibleLayout(host) {
            guard let selected = findProbe("tab-select-mixed-15", in: host) else { return false }
            return host.bounds.contains(selected.convert(selected.bounds, to: host))
        }
        guard let persistentPin = findProbe("pinned-pin", in: host), let selected = findProbe("tab-select-mixed-15", in: host) else {
            throw TestFailure(description: "Overflow must retain both the pinned group and selected ordinary tab")
        }
        try require(abs(persistentPin.convert(persistentPin.bounds, to: host).minX - 16) < 1,
                    "Scrolling ordinary tabs must not scroll the pinned group away")
        try require(host.bounds.contains(selected.convert(selected.bounds, to: host)), "The selected ordinary overflow tab must remain visible beside pins")
        try require(model.livePageCount == 3, "Pin layout and overflow must not load unselected pages")
        model.pages += (1...15).map { PageRecord(id: "extra-pin-\($0)", title: "Pinned \($0)", url: "about:blank", pinned: true) }
        model.togglePagePin("mixed-15")
        try await awaitVisibleLayout(host) {
            guard let selected = findProbe("pinned-mixed-15", in: host), let viewport = findProbe("pins", in: host) else { return false }
            return viewport.convert(viewport.bounds, to: host).insetBy(dx: -1, dy: -1).contains(selected.convert(selected.bounds, to: host))
        }
        guard let selectedPin = findProbe("pinned-mixed-15", in: host), let pinViewport = findProbe("pins", in: host) else {
            throw TestFailure(description: "Pinning the selected overflow page must move it into the icon group")
        }
        try require(pinViewport.convert(pinViewport.bounds, to: host).insetBy(dx: -1, dy: -1).contains(selectedPin.convert(selectedPin.bounds, to: host)),
                    "The active page must remain visible when moved into an overflowing pinned group")
        model.togglePagePin("mixed-15")
        try await awaitVisibleLayout(host) {
            guard let selected = findProbe("tab-select-mixed-15", in: host) else { return false }
            return host.bounds.contains(selected.convert(selected.bounds, to: host))
        }
        guard let unpinned = findProbe("tab-select-mixed-15", in: host) else { throw TestFailure(description: "Unpinning must restore the selected ordinary tab") }
        try require(host.bounds.contains(unpinned.convert(unpinned.bounds, to: host)) && model.activeID == "mixed-15" && model.livePageCount == 3,
                    "Unpinning into ordinary overflow must reveal the current page without loading other sites")
        print("PASS: pinned icons share the left of the tab row, select immediately, unpin without reordering and remain visible during ordinary overflow")
    }

    @MainActor private static func awaitVisibleLayout(_ host: NSView, ready: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        repeat {
            try await Task.sleep(for: .milliseconds(16))
            renderTabStrip(host)
        } while !ready() && ProcessInfo.processInfo.systemUptime < deadline
    }

    @MainActor private static func checkSearchDoesNotCoverTabs(_ folder: URL) async throws {
        for language in ["en", "ru"] {
            let model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("tabs-search-\(language).sqlite3")), websiteDataStore: .nonPersistent())
            await model.restore()
            model.pages[0].url = "about:blank"
            _ = model.webView(for: model.activeID)
            model.pages[0].url = "https://example.test/current-page"
            model.pages += (1...3).map { PageRecord(id: "search-tab-\($0)", title: "Article \($0)", url: "about:blank") }
            var preferences = model.preferences
            preferences.language = language
            model.updatePreferences(preferences)
            let host = TabStripFixtureHost(rootView: BrowserRootView(model: model))
            let window = TabStripFixtureWindow(contentRect: NSRect(x: -10000, y: -10000, width: 700, height: 500),
                                              styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil); window.contentView = nil }
            model.openSearch()
            try? await Task.sleep(for: .milliseconds(400))
            renderTabStrip(host)
            guard let strip = findProbe("tab-strip", in: host), let copy = findProbe("copy-link", in: host) else {
                throw TestFailure(description: "Expanded Search must expose both the visible tab row and current-page link")
            }
            let stripFrame = strip.convert(strip.bounds, to: host)
            let copyFrame = copy.convert(copy.bounds, to: host)
            if language == "ru" {
                try require(copyFrame.width > 120, "The Russian fixture must render the localized copy label rather than the shorter English button")
            }
            try require(!stripFrame.intersects(copyFrame),
                        "Expanded Search must not cover visible tabs in a minimum-size \(language) window: \(stripFrame) / \(copyFrame)")
            try clickTabProbe("tab-select-search-tab-3", in: host, window: window)
            try require(model.activeID == "search-tab-3" && !model.searchExpanded,
                        "A tab click while Search is expanded must select the page immediately instead of copying its link")
        }
        print("PASS: expanded Search and localized Copy link leave the visible tabs clickable at 700×500")
    }

    /// Catches hidden tab controls, delayed activation, stale web content and
    /// overflow that leaves the selected page outside the visible row.
    @MainActor private static func checkVisibleTabSwitching(_ folder: URL) async throws {
        let model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("visible-tabs.sqlite3")), websiteDataStore: .nonPersistent())
        await model.restore()
        model.pages = [PageRecord(id: "first", title: "First article", url: "about:blank"),
                       PageRecord(id: "second", title: "Second article", url: "about:blank"),
                       PageRecord(id: "third", title: "Third article", url: "about:blank")]
        model.activeID = "first"
        let host = TabStripFixtureHost(rootView: BrowserRootView(model: model))
        let window = TabStripFixtureWindow(contentRect: NSRect(x: -10000, y: -10000, width: 700, height: 500),
                                          styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try? await Task.sleep(for: .milliseconds(150))
        renderTabStrip(host)
        guard let strip = findProbe("tab-strip", in: host) else {
            throw TestFailure(description: "Multiple open pages must have directly visible tab controls without opening the popup")
        }
        let stripFrame = strip.convert(strip.bounds, to: host)
        try require(stripFrame.width <= 700 && stripFrame.height <= 42 && stripFrame.height >= 28,
                    "The visible tabs must fit a thin row in the minimum-size window")
        try require(model.livePageCount == 1, "Rendering tab titles must not load inactive pages")
        let order = model.pages.map(\.id)
        try clickTabProbe("tab-select-second", in: host, window: window)
        try require(model.activeID == "second" && !model.tabsPresented,
                    "A visible tab click must activate immediately without opening or waiting for the popup")
        try require(model.pages.map(\.id) == order, "Switching must preserve the visible tab order")
        try? await Task.sleep(for: .milliseconds(60))
        renderTabStrip(host)
        let webViews = mountedWebViews(in: host)
        try require(webViews.count == 1 && webViews[0] === model.webView(for: "second"),
                    "Switching must replace the mounted web page without leaving outgoing content attached")
        guard let secondClose = findProbe("tab-close-second", in: host) else { throw TestFailure(description: "Selected close target missing") }
        let vacatedCloseX = secondClose.convert(secondClose.bounds, to: host).midX
        try clickTabProbe("tab-close-second", in: host, window: window)
        try require(model.activeID == "third" && model.pages.map(\.id) == ["first", "third"],
                    "Closing the selected tab must activate its existing neighbor and preserve the other tabs")
        // This layout helper calls NSWindow directly, bypassing production
        // local event monitors. Moving-pixel input is covered by TabMotionTests;
        // here wait until C occupies the vacated native slot before direct input.
        try await awaitVisibleLayout(host) {
            guard let close = findProbe("tab-close-third", in: host) else { return false }
            return abs(close.convert(close.bounds, to: host).midX - vacatedCloseX) < 0.5
        }
        try clickTabProbe("tab-close-third", in: host, window: window)
        try? await Task.sleep(for: .milliseconds(60))
        renderTabStrip(host)
        try require(model.pages.count == 1 && findProbe("tab-strip", in: host) == nil,
                    "Closing down to one page must remove the extra row")

        // Selecting an overflow page through the existing full list should
        // reveal its tab directly, without loading the other restored pages.
        model.pages += (1...15).map { PageRecord(id: "overflow-\($0)", title: "Article \($0)", url: "about:blank") }
        model.activatePage("overflow-15")
        try? await Task.sleep(for: .milliseconds(150))
        renderTabStrip(host)
        guard let target = findProbe("tab-select-overflow-15", in: host),
              let viewport = findProbe("tab-strip", in: host) else {
            throw TestFailure(description: "Overflow selection must retain the visible strip and selected control")
        }
        let targetFrame = target.convert(target.bounds, to: host)
        let viewportFrame = viewport.convert(viewport.bounds, to: host)
        try require(viewportFrame.insetBy(dx: -1, dy: -1).contains(targetFrame),
                    "The selected overflow tab must be visible immediately in its scrollable row: \(targetFrame) / \(viewportFrame)")
        try require(model.livePageCount == 2, "Showing an overflowing strip must not load inactive restored pages")
        window.setContentSize(NSSize(width: 1160, height: 780))
        try? await Task.sleep(for: .milliseconds(100))
        renderTabStrip(host)
        try clickTabProbe("tab-select-overflow-15", in: host, window: window)
        try require(model.activeID == "overflow-15", "Selected overflow tabs must remain clickable after resizing")
        print("PASS: visible tabs activate by one native click, retain order, close to their neighbor, hide at one page and reveal overflow without loading inactive pages")
    }

    @MainActor private static func clickTabProbe(_ name: String, in host: NSView, window: NSWindow) throws {
        renderTabStrip(host)
        guard let probe = findProbe(name, in: host) else { throw TestFailure(description: "Missing visible tab control: \(name)") }
        let point = probe.convert(NSPoint(x: probe.bounds.midX, y: probe.bounds.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                 context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else {
                throw TestFailure(description: "Could not construct the isolated tab click")
            }
            window.sendEvent(event)
        }
    }

    @MainActor private static func renderTabStrip(_ host: NSView) {
        host.layoutSubtreeIfNeeded()
        if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: bitmap)
        }
    }

    @MainActor private static func mountedWebViews(in view: NSView) -> [WKWebView] {
        if let web = view as? WKWebView { return [web] }
        return view.subviews.flatMap { mountedWebViews(in: $0) }
    }

    @MainActor private static func checkEmptyPinnedHeader(_ folder: URL) async throws {
        let model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("no-pins.sqlite3")), websiteDataStore: .nonPersistent())
        await model.restore()
        model.pages[0].url = "about:blank"
        model.searchText = "an unfinished pinned-page query"
        model.searchEdited = true
        let host = NSHostingView(rootView: BrowserRootView(model: model))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1160, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try? await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        try require(findProbe("pins", in: host) == nil, "A header with no pinned pages must not mount an empty strip")
        try require(model.livePageCount == 1 && model.searchText == "an unfinished pinned-page query" && model.searchEdited,
                    "An empty pinned header must preserve the search draft and load only its active page")
    }

    @MainActor private static func checkSearchPaletteAndCopyLayout(_ folder: URL) async throws {
        for width in [700.0, 1160.0] {
            let model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("copy-\(Int(width)).sqlite3")), websiteDataStore: .nonPersistent())
            await model.restore()
            // Mount a local blank WebView first; stored site metadata then exercises
            // the production search chrome without an external network request.
            model.pages[0].url = "about:blank"
            _ = model.webView(for: model.activeID)
            model.pages[0].url = "https://example.test/current-page"
            model.preferences.theme = "light"
            let host = NSHostingView(rootView: BrowserRootView(model: model))
            let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: 500),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            window.orderBack(nil)
            defer { window.orderOut(nil); window.contentView = nil }
            model.openSearch()
            try? await Task.sleep(for: .milliseconds(400))
            host.layoutSubtreeIfNeeded()
            guard let field = findField(in: host), let copy = findProbe("copy-link", in: host) else {
                throw TestFailure(description: "Open-site Search must expose its persistent field and Copy link control")
            }
            let copyFrame = copy.convert(copy.bounds, to: host)
            let fieldFrame = field.convert(field.bounds, to: host)
            try require(copyFrame.minY >= 58 && copyFrame.maxY < fieldFrame.minY && copyFrame.maxX <= width - 12,
                        "Copy link must sit above the field, clear of the toolbar and window edges: \(copyFrame), field=\(fieldFrame)")
            model.searchText = "an unfinished query"
            model.searchEdited = true
            let focusToken = model.searchFocusToken
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                window.appearance = NSAppearance(named: appearance)
                try? await Task.sleep(for: .milliseconds(60))
                host.layoutSubtreeIfNeeded()
                try require(findField(in: host) === field && field.stringValue == "an unfinished query" && model.searchFocusToken == focusToken,
                            "Changing inherited appearance must retain the native field, search draft and focus request")
            }
        }
        print("PASS: current-site Copy link clears the toolbar and address field at 700/1160px; light and dark appearance preserve native field identity and drafts")
    }

    @MainActor private static func findField(in view: NSView) -> AerTextField? {
        if let field = view as? AerTextField { return field }
        return view.subviews.lazy.compactMap { findField(in: $0) }.first
    }

    @MainActor private static func checkPinnedHeader(_ host: NSView, model: BrowserModel, failures: inout [String]) throws {
        host.layoutSubtreeIfNeeded()
        guard let strip = findProbe("pins", in: host),
              let firstPage = model.pinnedPages.first, let firstPin = findProbe("pinned-" + firstPage.id, in: host) else {
            throw TestFailure(description: "Pinned pages must be visible in the real header without opening the popup")
        }
        let frame = strip.convert(strip.bounds, to: host)
        let pinFrame = firstPin.convert(firstPin.bounds, to: host)
        let context = "\(Int(host.bounds.width))px/\(model.pages.count) pins"
        // The 38pt row now reserves 6pt beneath its unchanged 32pt controls
        // for mouse scrolling, so controls start directly below the 58pt header.
        if abs(frame.minX - 16) > 0.5 || abs(pinFrame.minX - 16) > 0.5 || abs(frame.minY - 58) > 0.5 {
            failures.append("\(context): pins must begin at the left of the shared row below the toolbar: viewport=\(frame), pin=\(pinFrame)")
        }
        if frame.width < 31 || frame.maxX > host.bounds.width - 15.5 || abs(frame.height - 32) > 1 {
            failures.append("\(context): pinned viewport must fit the row within the window: \(frame)")
        }
        if !frame.insetBy(dx: -1, dy: -1).contains(pinFrame) {
            failures.append("\(context): the first pinned page must be visible and clickable: \(pinFrame)")
        }
        try require(model.livePageCount == 1, "Displaying page pins must not instantiate inactive WebViews")
        try require(model.searchText == "an unfinished pinned-page query" && model.searchEdited,
                    "Displaying or resizing page pins must preserve an unfinished search draft")
        print("PINS \(context) viewport=\(frame) first=\(pinFrame)")
    }

    /// SwiftUI can deliver a late transition frame under shared machine load.
    /// Wait for native geometry, not an assumed wall-clock duration. The target
    /// size synchronizes the transition; independent edge assertions below still
    /// reject a stable card attached to the wrong part of the root.
    @MainActor private static func waitForPopupLayout(_ host: NSView, count: Int, phase: String) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        let targetHeight = min(392, max(184, CGFloat(count) * 62 + 122))
        var previousFrame: NSRect?
        var stableSamples = 0
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            if let popup = findProbe("popup", in: host) {
                let frame = popup.convert(popup.bounds, to: host)
                let atTargetSize = abs(frame.width - 320) <= 0.1 && abs(frame.height - targetHeight) <= 0.1
                if atTargetSize, let previousFrame, frameDifference(previousFrame, frame) <= 0.1 {
                    stableSamples += 1
                    if stableSamples >= 3 { return }
                } else {
                    stableSamples = 0
                }
                previousFrame = frame
            } else {
                previousFrame = nil
                stableSamples = 0
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        throw TestFailure(description: "Native popup geometry did not settle during \(phase) within two seconds")
    }

    @MainActor private static func waitForPopupDismissal(_ host: NSView) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            if findProbe("popup", in: host) == nil { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
        throw TestFailure(description: "Native popup did not finish dismissal within two seconds")
    }

    private static func frameDifference(_ lhs: NSRect, _ rhs: NSRect) -> CGFloat {
        max(abs(lhs.minX - rhs.minX), abs(lhs.minY - rhs.minY), abs(lhs.width - rhs.width), abs(lhs.height - rhs.height))
    }

    @MainActor private static func checkLayout(_ host: NSView, count: Int, phase: String, failures: inout [String]) throws -> NSRect {
        guard let icon = findProbe("add-tab", in: host), let popup = findProbe("popup", in: host) else {
            throw TestFailure(description: "Production root did not expose native toolbar anchor and keyboard list bounds during \(phase)")
        }
        let iconFrame = icon.convert(icon.bounds, to: host)
        let popupFrame = popup.convert(popup.bounds, to: host)
        let rootFrame = host.bounds
        let gap = host.isFlipped ? popupFrame.minY - iconFrame.maxY : iconFrame.minY - popupFrame.maxY
        let context = "\(Int(rootFrame.width))px/\(count) tabs/\(phase)"
        print("LAYOUT \(context) icon=\(iconFrame) popup=\(popupFrame) gap=\(gap)")
        if abs(popupFrame.maxX - iconFrame.maxX) > 2 {
            failures.append("\(context): popup right edge \(popupFrame.maxX) must follow icon right edge \(iconFrame.maxX)")
        }
        if gap < 6 || gap > 24 {
            failures.append("\(context): popup must start immediately below icon; gap=\(gap)")
        }
        if popupFrame.minX < rootFrame.minX + 10 || popupFrame.maxX > rootFrame.maxX - 10 || popupFrame.minY < rootFrame.minY + 10 || popupFrame.maxY > rootFrame.maxY - 10 {
            failures.append("\(context): popup escaped its window")
        }
        return popupFrame
    }

    @MainActor private static func findProbe(_ name: String, in view: NSView) -> NSView? {
        if view.identifier?.rawValue == "aer-layout-" + name { return view }
        return view.subviews.lazy.compactMap { findProbe(name, in: $0) }.first
    }
}
