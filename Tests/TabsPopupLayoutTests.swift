import AppKit
import Combine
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
        // Match the other offscreen fixtures that track a real AppKit menu.
        app.setActivationPolicy(.accessory)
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
        try await checkReorderingKeepsVisibleRow(folder)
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

    /// Crowded horizontal tabs compress into one row. The native overflow menu
    /// is what makes a hidden ordinary tab or pin reachable by mouse.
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
        try await awaitVisibleLayout(host) { findProbe("tab-overflow", in: host) != nil }
        guard let overflow = findProbe("tab-overflow", in: host) else {
            throw TestFailure(description: "Crowded tabs must expose a mouse-accessible overflow button")
        }
        _ = try tabControlFrame("tab-overflow", in: host, width: 32)
        _ = try tabControlFrame("pinned-mouse-pin-1", in: host, width: 32)
        _ = try tabControlFrame("tab-select-mouse-page-1", in: host)
        try require(findProbe("tab-select-mouse-page-12", in: host) == nil && findProbe("pinned-mouse-pin-16", in: host) == nil,
                    "The last ordinary and pinned tabs must initially need overflow access")
        if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if let png = bitmap.representation(using: .png, properties: [:]) {
                let previews = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/tests")
                try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: true)
                try png.write(to: previews.appendingPathComponent("tab-overflow-preview.png"))
            }
        }
        let order = model.pages.map(\.id)
        let liveCount = model.livePageCount
        try require(liveCount == 1, "Compressing the row must not load inactive tabs")
        var activations: [String] = []
        let observation = model.$activeID.dropFirst().sink { activations.append($0) }
        defer { observation.cancel() }

        let mousePoint = centerInWindow(overflow)
        let menu = try await trackedMenu(at: mousePoint, window: window)
        try require(menuTitles(menu) == model.topLevelPages.map(\.title),
                    "The native overflow menu must show all ordinary and pinned tabs in session order: \(menuTitles(menu))")
        try require(activations.isEmpty && model.pages.map(\.id) == order && model.livePageCount == liveCount,
                    "Opening and dismissing overflow must not reorder, activate or load hidden tabs")

        model.showWelcome()
        try? await Task.sleep(for: .milliseconds(250))
        renderTabStrip(host)
        try require(model.welcomePresented, "Welcome must cover the tab row during the input check")
        let coveredMenu = try await trackedMenu(at: mousePoint, window: window)
        try require(coveredMenu == nil && activations.isEmpty && model.livePageCount == liveCount,
                    "Mouse input over a Welcome-covered row must not open overflow or load another tab")
        model.dismissWelcome()

        for (title, id, control) in [
            ("Article 12", "mouse-page-12", "tab-select-mouse-page-12"),
            ("Pinned 16", "mouse-pin-16", "pinned-mouse-pin-16")
        ] {
            try await awaitVisibleLayout(host) { findProbe("tab-overflow", in: host) != nil }
            guard let button = findProbe("tab-overflow", in: host) else {
                throw TestFailure(description: "Overflow must remain available after dismissing Welcome and switching tabs")
            }
            let choice = try await trackedMenu(at: centerInWindow(button), window: window)
            let previous = activations
            try require(menuTitles(choice).contains(title), "The native menu must expose the hidden \(title) tab")
            let item = choice?.item(withTitle: title)
            guard let item, item.isEnabled, let action = item.action else {
                throw TestFailure(description: "The hidden \(title) tab must have an enabled native menu action")
            }
            try require(NSApp.sendAction(action, to: item.target, from: item), "The native menu item must dispatch")
            try await awaitVisibleLayout(host) { findProbe(control, in: host) != nil }
            _ = try tabControlFrame(control, in: host)
            try require(model.activeID == id && activations == previous + [id] && !model.tabsPresented,
                        "Selecting \(title) in overflow must activate exactly once and reveal the selected tab")
            try require(model.pages.map(\.id) == order && model.livePageCount == liveCount + activations.count,
                        "Overflow selection must retain session order and load only the page actually selected")
        }

        window.setContentSize(NSSize(width: 1600, height: 500))
        try await awaitVisibleLayout(host) { findProbe("tab-overflow", in: host) == nil }
        try require(findProbe("tab-overflow", in: host) == nil, "Growing the window must remove overflow when all tabs fit")
        _ = try tabControlFrame("tab-select-mouse-page-12", in: host)
        _ = try tabControlFrame("pinned-mouse-pin-16", in: host, width: 32)

        window.setContentSize(NSSize(width: 700, height: 500))
        try await awaitVisibleLayout(host) { findProbe("tab-overflow", in: host) != nil }
        _ = try tabControlFrame("tab-overflow", in: host, width: 32)
        _ = try tabControlFrame("pinned-mouse-pin-16", in: host, width: 32)
        try require(activations == ["mouse-page-12", "mouse-pin-16"] && model.livePageCount == liveCount + 2,
                    "Resize must retain the selected pin without loading or activating any other tabs")

        model.pages = model.pages.filter { ["mouse-pin-16", "mouse-page-1", "mouse-page-12"].contains($0.id) }
        try await awaitVisibleLayout(host) { findProbe("tab-overflow", in: host) == nil }
        try require(findProbe("tab-overflow", in: host) == nil, "Fewer tabs must remove the overflow hit region")
        _ = try tabControlFrame("pinned-mouse-pin-16", in: host, width: 32)
        _ = try tabControlFrame("tab-select-mouse-page-12", in: host)
        print("PASS: native mouse overflow accesses pinned and ordinary tabs without side effects; Welcome blocks it and resizing preserves usable tab bounds")
    }

    @MainActor private static func tabControlFrame(_ name: String, in host: NSView, width: CGFloat? = nil) throws -> NSRect {
        guard let strip = findProbe("tab-strip", in: host), let control = findProbe(name, in: host) else {
            throw TestFailure(description: "Missing visible horizontal tab control: \(name)")
        }
        let frame = control.convert(control.bounds, to: host)
        try require(control.enclosingScrollView == nil && abs(strip.bounds.height - 38) < 1 && abs(frame.height - 32) < 1,
                    "Horizontal tabs must retain 32pt controls in one non-scrolling 38pt row")
        if let width { try require(abs(frame.width - width) < 1, "\(name) must retain a \(width)pt-wide click target") }
        try require(strip.convert(strip.bounds, to: host).insetBy(dx: -1, dy: -1).contains(frame),
                    "\(name) must fit wholly within the visible row")
        return frame
    }

    @MainActor private final class TabMenuProbe { var menu: NSMenu? }

    @MainActor private static func centerInWindow(_ view: NSView) -> NSPoint {
        view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
    }

    @MainActor private static func menuTitles(_ menu: NSMenu?) -> [String] {
        menu?.items.filter { !$0.isSeparatorItem }.map(\.title) ?? []
    }

    @MainActor private static func trackedMenu(at location: NSPoint, window: NSWindow) async throws -> NSMenu? {
        let probe = TabMenuProbe()
        let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification,
                                                               object: nil, queue: nil) { note in
            MainActor.assumeIsolated {
                guard let menu = note.object as? NSMenu else { return }
                probe.menu = menu
                // Let native tracking begin before cancelling. Cancelling from
                // the notification itself can strand a SwiftUI Menu as open.
                RunLoop.current.perform(inModes: [.eventTracking, .default]) {
                    MainActor.assumeIsolated { menu.cancelTrackingWithoutAnimation() }
                }
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let timestamp = ProcessInfo.processInfo.systemUptime
        for (type, offset, pressure) in [(NSEvent.EventType.leftMouseDown, 0.0, Float(1)), (.leftMouseUp, 0.001, Float(0))] {
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                                                 timestamp: timestamp + offset, windowNumber: window.windowNumber,
                                                 context: nil, eventNumber: 1, clickCount: 1, pressure: pressure) else {
                throw TestFailure(description: "Could not construct the isolated overflow click")
            }
            NSApp.postEvent(event, atStart: false)
        }
        try await Task.sleep(for: .milliseconds(300))
        return probe.menu
    }

    @MainActor private static func checkReorderingKeepsVisibleRow(_ folder: URL) async throws {
        let model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("drag-overflow.sqlite3")), websiteDataStore: .nonPersistent())
        await model.restore()
        model.pages = [PageRecord(id: "drag-pin", title: "Pinned article", url: "about:blank", pinned: true)]
            + (1...25).map { PageRecord(id: "drag-\($0)", title: "Article \($0)", url: "about:blank") }
        model.activeID = "drag-1"
        let host = TabStripFixtureHost(rootView: BrowserRootView(model: model))
        let window = TabStripFixtureWindow(contentRect: NSRect(x: -10000, y: -10000, width: 700, height: 500),
                                          styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await awaitVisibleLayout(host) { findProbe("tab-overflow", in: host) != nil }
        let active = try tabControlFrame("tab-select-drag-1", in: host)
        let pin = try tabControlFrame("pinned-drag-pin", in: host, width: 32)
        let visibleFirst = try tabControlFrame("tab-select-drag-2", in: host)
        try require(findProbe("tab-select-drag-25", in: host) == nil && findProbe("tab-select-drag-23", in: host) == nil,
                    "The reorder fixture must move two inactive tabs beyond the compressed row")
        try require(model.movePage("drag-25", relativeTo: "drag-23", after: false), "The inactive tab must move within its group")
        guard let button = findProbe("tab-overflow", in: host) else { throw TestFailure(description: "Reordering must retain overflow access") }
        let menu = try await trackedMenu(at: centerInWindow(button), window: window)
        let names = menuTitles(menu)
        try require(names == model.topLevelPages.map(\.title) && Array(names.suffix(3)) == ["Article 25", "Article 23", "Article 24"],
                    "Overflow must reflect the reordered hidden tabs in the new session order")
        let activeAfter = try tabControlFrame("tab-select-drag-1", in: host)
        let pinAfter = try tabControlFrame("pinned-drag-pin", in: host, width: 32)
        let firstAfter = try tabControlFrame("tab-select-drag-2", in: host)
        try require(frameDifference(active, activeAfter) < 1 && frameDifference(pin, pinAfter) < 1 && frameDifference(visibleFirst, firstAfter) < 1,
                    "Reordering hidden tabs must not jump or disturb controls in the visible row")
        try require(model.activeID == "drag-1" && model.livePageCount == 1, "Reordering must not activate or load the moved page")
        print("PASS: reordering inactive overflow tabs updates the native menu without moving visible controls or loading pages")
    }


    @MainActor private static func checkReorderingKeepsScrollPosition(_ folder: URL) async throws {
        let model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("drag-scroll.sqlite3")),
                                 websiteDataStore: .nonPersistent())
        await model.restore()
        var preferences = model.preferences
        preferences.appearance.tabLayout = .left
        preferences.appearance.interfaceAnimations = false
        model.updatePreferences(preferences)
        model.pages = (1...24).map { PageRecord(id: "drag-\($0)", title: "Article \($0)", url: "about:blank") }
        model.activeID = "drag-1"
        let host = TabStripFixtureHost(rootView: BrowserRootView(model: model))
        let window = TabStripFixtureWindow(contentRect: NSRect(x: -10000, y: -10000, width: 700, height: 500),
                                          styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; model.shutdown() }
        try await awaitVisibleLayout(host) { findProbe("tab-select-drag-24", in: host)?.enclosingScrollView != nil }
        guard let last = findProbe("tab-select-drag-24", in: host), let scroll = last.enclosingScrollView,
              let document = scroll.documentView else { throw TestFailure(description: "The sidebar needs its native scroll viewport") }
        let offset = max(0, document.bounds.height - scroll.contentView.bounds.height)
        try require(offset > 100, "The fixture must exercise real vertical overflow")
        // Let the sidebar's initial scroll-to-selection finish before moving
        // the actual clip. It can complete later than native view creation.
        try await Task.sleep(for: .milliseconds(180))
        renderTabStrip(host)
        let initial = scroll.contentView.bounds.minY
        let target = min(160, offset * 0.5)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: target))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await awaitVisibleLayout(host) { abs(scroll.contentView.bounds.minY - initial) > 60 }
        let before = scroll.contentView.bounds.minY
        try require(abs(before - initial) > 60,
                    "The native sidebar must start the reorder scrolled away from the active first tab: initial=\(initial), target=\(target), actual=\(before)")
        try require(model.movePage("drag-24", relativeTo: "drag-22", after: false), "The inactive tab must move within its group")
        try await Task.sleep(for: .milliseconds(260))
        renderTabStrip(host)
        guard let moved = findProbe("tab-select-drag-24", in: host) else { throw TestFailure(description: "The moved sidebar tab must remain mounted") }
        try require(moved.enclosingScrollView === scroll && abs(scroll.contentView.bounds.minY - before) < 1,
                    "Reordering an inactive sidebar tab must retain the native viewport instead of jumping to selection")
        try require(model.activeID == "drag-1" && model.livePageCount == 1, "Reordering must not activate or load the dragged page")
        print("PASS: reordering inactive sidebar tabs preserves the native scroll viewport and active page")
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
        guard let first = findProbe("tab-slot-regular", in: host), let last = findProbe("tab-slot-other", in: host) else {
            throw TestFailure(description: "Missing ordinary slots beside the pin")
        }
        let left = first.convert(first.bounds, to: host)
        let right = last.convert(last.bounds, to: host)
        try require(abs(left.width - right.width) < 1 && abs(left.minX - pinFrame.maxX - 4) < 1 &&
                    abs(right.maxX - host.bounds.maxX + 16) < 1,
                    "Ordinary tabs must share all space after the pin: \(left), \(right)")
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
                    "Selecting an ordinary overflow tab must not move the leading pin")
        try require(host.bounds.contains(selected.convert(selected.bounds, to: host)), "The selected ordinary overflow tab must remain visible beside pins")
        try require(model.livePageCount == 3, "Pin layout and overflow must not load unselected pages")
        model.pages += (1...15).map { PageRecord(id: "extra-pin-\($0)", title: "Pinned \($0)", url: "about:blank", pinned: true) }
        model.togglePagePin("mixed-15")
        try await awaitVisibleLayout(host) {
            guard let selected = findProbe("pinned-mixed-15", in: host), let viewport = findProbe("tab-strip", in: host) else { return false }
            return viewport.convert(viewport.bounds, to: host).insetBy(dx: -1, dy: -1).contains(selected.convert(selected.bounds, to: host))
        }
        guard let selectedPin = findProbe("pinned-mixed-15", in: host), let strip = findProbe("tab-strip", in: host) else {
            throw TestFailure(description: "Pinning the selected overflow page must move it into the icon group")
        }
        try require(strip.convert(strip.bounds, to: host).insetBy(dx: -1, dy: -1).contains(selectedPin.convert(selectedPin.bounds, to: host)),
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
        try clickTabProbe("tab-close-second", in: host, window: window)
        try require(model.activeID == "third" && model.pages.map(\.id) == ["first", "third"],
                    "Closing the selected tab must activate its existing neighbor and preserve the other tabs")
        // The surviving tabs now expand to share the entire row. The
        // rightmost close button stays on the right as its slot widens.
        try await awaitVisibleLayout(host) {
            guard let third = findProbe("tab-slot-third", in: host) else { return false }
            return abs(third.convert(third.bounds, to: host).minX - stripFrame.midX - 2) < 1
        }
        let third = try tabControlFrame("tab-slot-third", in: host)
        try require(abs(third.minX - stripFrame.midX - 2) < 1 && abs(third.maxX - stripFrame.maxX + 16) < 1,
                    "The selected neighbor must fill the right half of the row after closing the middle tab")
        // The layout probe can reach its destination before the motion
        // bridge releases the old close hit region. This case tests a click
        // on the settled row; TabMotionTests covers input during movement.
        try await Task.sleep(for: .milliseconds(250))
        try clickTabProbe("tab-close-third", in: host, window: window)
        try await awaitVisibleLayout(host) { model.pages.map(\.id) == ["first"] && findProbe("tab-strip", in: host) == nil }
        try require(model.pages.map(\.id) == ["first"] && model.activeID == "first",
                    "One close click must leave the original page active; pages=\(model.pages.map(\.id)) active=\(model.activeID)")
        try require(findProbe("tab-strip", in: host) == nil,
                    "Closing to one unpinned tab must hide the extra row when Always show tabs is off")

        // Selecting an overflow page through the existing full list should
        // reveal its tab directly, without loading the other restored pages.
        model.pages += (1...25).map { PageRecord(id: "overflow-\($0)", title: "Article \($0)", url: "about:blank") }
        model.activatePage("overflow-25")
        try? await Task.sleep(for: .milliseconds(150))
        renderTabStrip(host)
        guard let target = findProbe("tab-select-overflow-25", in: host),
              let viewport = findProbe("tab-strip", in: host) else {
            throw TestFailure(description: "Overflow selection must retain the visible strip and selected control")
        }
        let targetFrame = target.convert(target.bounds, to: host)
        let viewportFrame = viewport.convert(viewport.bounds, to: host)
        try require(viewportFrame.insetBy(dx: -1, dy: -1).contains(targetFrame),
                    "The selected overflow tab must be visible immediately in its compressed row: \(targetFrame) / \(viewportFrame)")
        try require(model.livePageCount == 2, "Showing an overflowing strip must not load inactive restored pages")
        window.setContentSize(NSSize(width: 1160, height: 780))
        try? await Task.sleep(for: .milliseconds(100))
        renderTabStrip(host)
        try clickTabProbe("tab-select-overflow-25", in: host, window: window)
        try require(model.activeID == "overflow-25", "Selected overflow tabs must remain clickable after resizing")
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
        try require(findProbe("tab-strip", in: host) == nil, "A single unpinned page must not mount an unnecessary top row")
        try require(findProbe("pinned-" + model.activeID, in: host) == nil && findProbe("tab-overflow", in: host) == nil,
                    "A header with one unpinned page must not expose pin or overflow controls")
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
        guard let strip = findProbe("tab-strip", in: host),
              let firstPage = model.pinnedPages.first, let firstPin = findProbe("pinned-" + firstPage.id, in: host) else {
            throw TestFailure(description: "Pinned pages must be visible in the real header without opening the popup")
        }
        let frame = strip.convert(strip.bounds, to: host)
        let pinFrame = firstPin.convert(firstPin.bounds, to: host)
        let context = "\(Int(host.bounds.width))px/\(model.pages.count) pins"
        guard let toolbar = findProbe("add-tab", in: host) else {
            throw TestFailure(description: "The shared tab row must sit below the real toolbar")
        }
        let toolbarFrame = toolbar.convert(toolbar.bounds, to: host)
        let belowToolbar = host.isFlipped ? pinFrame.minY >= toolbarFrame.maxY : pinFrame.maxY <= toolbarFrame.minY
        if !belowToolbar || frame.maxX > host.bounds.maxX + 1 {
            failures.append("\(context): the row must fit below the toolbar: row=\(frame), toolbar=\(toolbarFrame)")
        }
        let topInset = host.isFlipped ? pinFrame.minY - frame.minY : frame.maxY - pinFrame.maxY
        if abs(pinFrame.minX - 16) > 0.5 || abs(topInset) > 0.5 || abs(frame.height - 38) > 1 {
            failures.append("\(context): pins must begin at the left of the shared tab row: row=\(frame), pin=\(pinFrame)")
        }
        if abs(pinFrame.width - 32) > 1 || abs(pinFrame.height - 32) > 1 || !frame.insetBy(dx: -1, dy: -1).contains(pinFrame) {
            failures.append("\(context): the first pin must keep a fully visible 32pt click target: \(pinFrame)")
        }
        try require(model.livePageCount == 1, "Displaying page pins must not instantiate inactive WebViews")
        try require(model.searchText == "an unfinished pinned-page query" && model.searchEdited,
                    "Displaying or resizing page pins must preserve an unfinished search draft")
        print("PINS \(context) row=\(frame) first=\(pinFrame)")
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
