import AppKit
import Darwin
import SwiftUI
import WebKit

@MainActor private final class SidebarResizeHost: NSHostingView<BrowserRootView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The top row no longer has a pinned-only divider. Exercise the current
/// sidebar divider through NSApplication's queue; direct mouseDown calls
/// would miss interference from the tab/window bridge.
@main struct PinnedTabsResizeTests {
    @MainActor private static var watchdog: Timer?

    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        watchdog = Timer(timeInterval: 25, repeats: false) { _ in
            reportTestFailure(TestFailure(description: "Sidebar divider native input stalled"))
        }
        if let watchdog { RunLoop.main.add(watchdog, forMode: .common) }
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    try await checkResize()
                    watchdog?.invalidate(); watchdog = nil
                    print("PASS: unified top row and queued native sidebar resize support bounds, reset, keyboard/AX, native identity, lazy pages, resize memory and independent private state")
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private static func checkInvisibleEdge(_ handle: NSView) throws {
        let bounds = handle.bounds.integral
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(bounds.width),
                                            pixelsHigh: Int(bounds.height), bitsPerSample: 8, samplesPerPixel: 4,
                                            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                            bytesPerRow: Int(bounds.width) * 4, bitsPerPixel: 32),
              let context = NSGraphicsContext(bitmapImageRep: bitmap), let pixels = bitmap.bitmapData else {
            throw TestFailure(description: "Could not render the sidebar edge")
        }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        context.cgContext.clear(bounds)
        handle.draw(bounds)
        let bytes = UnsafeBufferPointer(start: pixels, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
        try require(bytes.allSatisfy { $0 == 0 }, "The sidebar resize target must not draw a grip")
    }

    @MainActor private static func checkResize() async throws {
        let f = try await Fixture()
        defer { f.close() }
        let order = f.model.pages.map(\.id)
        let active = f.model.activeID
        guard let pin = f.tabControl(pinned: true), let ordinary = f.tabControl(pinned: false) else {
            throw TestFailure(description: "The unified top row must expose a real pin and its selected ordinary tab")
        }
        try require(pin.enclosingScrollView == nil && ordinary.enclosingScrollView == nil &&
                    f.find("aer-pinned-tabs-resize", in: f.host) == nil && f.find("aer-tab-sidebar-resize", in: f.host) == nil,
                    "The unified top row must not mount the retired pinned divider or horizontal scroll views")

        await f.showSidebar()
        let scroll = try f.sidebarScroll()
        let document = scroll.documentView
        try require(f.find("aer-layout-sidebar-new-tab", in: f.host) == nil &&
                    f.find("aer-layout-tab-select-page-4", in: f.host)?.enclosingScrollView === scroll,
                    "The sidebar list must retain its last tab without a separate New Tab row")
        let initialWidth = try f.sidebarWidth()
        let liveCount = f.model.livePageCount
        guard let activeWeb = f.model.webView(for: active) else { throw TestFailure(description: "The selected WebKit document must exist") }
        let initialPageWidth = activeWeb.bounds.width
        let windowFrame = f.window.frame
        try require(initialWidth == TabLayout.left.sidebarWidth && liveCount == 1,
                    "The sidebar must start at its default width and mount only the selected page")
        let handle = try f.handle()
        try require(handle.bounds.width >= 10 && handle.bounds.height >= 32 &&
                    !(handle.accessibilityLabel() ?? "").isEmpty,
                    "The inner edge must provide a real accessible native resize target")

        try checkInvisibleEdge(handle)
        let point = handle.convert(NSPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil)
        let initialHit = f.host.hitTest(f.host.superview?.convert(point, from: nil) ?? point)
        try require(initialHit === handle,
                    "The sidebar edge must hit its resize control: view=\(String(describing: initialHit)), point=\(point), handle=\(handle.convert(handle.bounds, to: f.host))")
        try await f.drag(by: 72)
        let resizedWidth = try f.sidebarWidth()
        let selectedWidth = activeWeb.bounds.width
        try require(abs(resizedWidth - initialWidth - 72) < 2 &&
                    abs(selectedWidth - initialPageWidth + 72) < 2,
                    "The queued drag must transfer its delta from the retained page to the sidebar: sidebar=\(initialWidth)→\(resizedWidth), page=\(initialPageWidth)→\(selectedWidth), preference=\(String(describing: f.model.preferences.appearance.tabSidebarWidth))")
        try await f.drag(by: -40)
        try require(try abs(f.sidebarWidth() - initialWidth - 32) < 2,
                    "Dragging the same native control left must shrink the sidebar")
        try await f.drag(by: 2_000)
        let maximum = TabSidebarWidth.maximum(in: f.host.bounds.width)
        try require(try abs(f.sidebarWidth() - maximum) < 1, "Expansion must stop at the actual sidebar maximum")
        try await f.drag(by: -2_000)
        try require(try abs(f.sidebarWidth() - CGFloat(TabSidebarWidth.minimum)) < 1,
                    "Contraction must retain the minimum usable sidebar")
        try await f.click(clickCount: 2)
        try require(try abs(f.sidebarWidth() - initialWidth) < 1 && f.model.preferences.appearance.tabSidebarWidth == nil,
                    "Native double-click must reset the sidebar width and preference")
        try await f.cancelledDrag(by: 65)
        try require(try abs(f.sidebarWidth() - initialWidth) < 1 && f.model.preferences.appearance.tabSidebarWidth == nil,
                    "Escape must cancel the native resize and retain its starting preference")

        try require(f.window.makeFirstResponder(handle), "The divider must support native keyboard focus")
        try await f.key(code: 124, characters: "\u{f703}")
        try require(try abs(f.sidebarWidth() - initialWidth - 32) < 2, "Right Arrow must expand the mounted left sidebar")
        let keyboardWidth = try f.sidebarWidth()
        try require(handle.accessibilityPerformIncrement(), "The divider must support accessibility adjustment")
        await f.settle()
        try require(try abs(f.sidebarWidth() - keyboardWidth - 32) < 2,
                    "The accessibility increment must expand the actual mounted sidebar")

        try await f.drag(by: 2_000)
        let preferredWidth = try f.sidebarWidth()
        f.window.setContentSize(NSSize(width: 700, height: 650))
        await f.settle()
        let clamped = try f.sidebarWidth()
        try require(clamped < preferredWidth - 1 &&
                    abs(clamped - TabSidebarWidth.maximum(in: f.host.bounds.width)) < 1 &&
                    activeWeb.bounds.width >= 378 && f.model.preferences.appearance.tabSidebarWidth == Int(preferredWidth),
                    "A narrow window must clamp the displayed width, preserve usable page space, and not overwrite the saved preference")
        f.window.setContentSize(NSSize(width: 1_000, height: 650))
        await f.settle()
        try require(try abs(f.sidebarWidth() - preferredWidth) < 1,
                    "Growing the window must recover the preferred width")

        try require(try f.sidebarScroll() === scroll && scroll.documentView === document && f.handle() === handle,
                    "Resizing must retain the native tab scroller, scroll document and resize control")
        try require(f.model.pages.map(\.id) == order && f.model.activeID == active && f.model.livePageCount == liveCount &&
                    f.model.webView(for: active) === activeWeb,
                    "The divider must not reorder, activate, create or replace page documents")
        try require(abs(f.window.frame.minX - windowFrame.minX) < 1 && abs(f.window.frame.maxY - windowFrame.maxY) < 1,
                    "Divider input must not begin native window dragging")

        let privateFixture = try await Fixture(privateMode: true)
        defer { privateFixture.close() }
        await privateFixture.showSidebar()
        try require(try abs(privateFixture.sidebarWidth() - initialWidth) < 1,
                    "A private window must start with its own default sidebar width")
        try await privateFixture.drag(by: 46)
        try require(try abs(privateFixture.sidebarWidth() - initialWidth - 46) < 2 &&
                    abs(f.sidebarWidth() - preferredWidth) < 1,
                    "Private resizing must actually change its own sidebar without changing the ordinary window")
        f.window.makeKeyAndOrderFront(nil)
        f.host = SidebarResizeHost(rootView: BrowserRootView(model: f.model))
        f.window.contentView = f.host
        await f.settle()
        try require(try abs(f.sidebarWidth() - preferredWidth) < 1,
                    "The same window model must remember width after the sidebar is remounted")
    }

    @MainActor private final class Fixture {
        let folder: URL
        let model: BrowserModel
        var host: SidebarResizeHost
        let window: BrowserWindow
        private var nextEventNumber = 1

        init(privateMode: Bool = false) async throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-pinned-resize-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("fixture.sqlite3")),
                                 websiteDataStore: .nonPersistent(), isPrivate: privateMode)
            await model.restore()
            model.pages = (1...24).map { PageRecord(id: "pin-\($0)", title: "Pinned \($0)", url: "about:blank", pinned: true) }
                + (1...4).map { PageRecord(id: "page-\($0)", title: "Page \($0)", url: "about:blank") }
            model.activeID = "page-1"
            model.preferences.theme = "light"
            host = SidebarResizeHost(rootView: BrowserRootView(model: model))
            window = BrowserWindow(contentRect: NSRect(x: 150, y: 150, width: 1_000, height: 650),
                                        styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = "aer disposable sidebar divider checks"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isMovableByWindowBackground = false
            window.tabbingMode = .disallowed
            window.contentView = host
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            await settle()
            try require(NSApp.isActive && window.isKeyWindow, "The disposable divider fixture must own native input")
        }

        func close() {
            model.shutdown()
            window.contentView = nil
            window.close()
            try? FileManager.default.removeItem(at: folder)
        }

        func settle() async {
            try? await Task.sleep(for: .milliseconds(220))
            host.layoutSubtreeIfNeeded()
            if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) { host.cacheDisplay(in: host.bounds, to: bitmap) }
        }

        func showSidebar() async {
            var preferences = model.preferences
            preferences.appearance.tabLayout = .left
            model.updatePreferences(preferences)
            try? await Task.sleep(for: .milliseconds(240))
            await settle()
        }

        func handle() throws -> NSView {
            guard let value = find("aer-tab-sidebar-resize", in: host) else {
                throw TestFailure(description: "The full sidebar must expose a native inner-edge resize handle")
            }
            return value
        }

        func tabControl(pinned: Bool) -> NSView? {
            find(pinned ? "aer-layout-pinned-pin-1" : "aer-layout-tab-select-page-1", in: host)
        }

        func sidebarWidth() throws -> CGFloat {
            guard let strip = find("aer-layout-tab-strip", in: host) else {
                throw TestFailure(description: "Missing the mounted native tab sidebar")
            }
            return strip.bounds.width
        }

        func sidebarScroll() throws -> NSScrollView {
            guard let scroll = tabControl(pinned: true)?.enclosingScrollView, scroll.documentView != nil,
                  tabControl(pinned: false)?.enclosingScrollView === scroll else {
                throw TestFailure(description: "The sidebar must preserve one real scroll container shared by pinned and ordinary tabs")
            }
            return scroll
        }

        func drag(by delta: CGFloat) async throws {
            let control = try handle()
            let start = control.convert(NSPoint(x: control.bounds.midX, y: control.bounds.midY), to: nil)
            try await post([
                mouse(.leftMouseDown, at: start),
                mouse(.leftMouseDragged, at: NSPoint(x: start.x + delta / 2, y: start.y)),
                mouse(.leftMouseDragged, at: NSPoint(x: start.x + delta, y: start.y)),
                mouse(.leftMouseUp, at: NSPoint(x: start.x + delta, y: start.y))
            ])
            await settle()
        }

        func click(clickCount: Int) async throws {
            let control = try handle()
            let point = control.convert(NSPoint(x: control.bounds.midX, y: control.bounds.midY), to: nil)
            try await post([mouse(.leftMouseDown, at: point, clickCount: clickCount), mouse(.leftMouseUp, at: point, clickCount: clickCount)])
            await settle()
        }

        func cancelledDrag(by delta: CGFloat) async throws {
            let control = try handle()
            let point = control.convert(NSPoint(x: control.bounds.midX, y: control.bounds.midY), to: nil)
            let end = NSPoint(x: point.x + delta, y: point.y)
            try await post([mouse(.leftMouseDown, at: point), mouse(.leftMouseDragged, at: end)])
            await settle()
            try await key(code: 53, characters: "\u{1b}")
            try await post([mouse(.leftMouseUp, at: end)])
            await settle()
        }

        func key(code: UInt16, characters: String) async throws {
            guard let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: window.windowNumber, context: nil, characters: characters,
                                              charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code),
                  let up = NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, characters: characters,
                                            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else {
                throw TestFailure(description: "Could not create divider keyboard input")
            }
            try await post([down, up])
            await settle()
        }

        private func mouse(_ type: NSEvent.EventType, at point: NSPoint, clickCount: Int = 1) throws -> NSEvent {
            nextEventNumber += 1
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: nextEventNumber,
                                                 clickCount: clickCount, pressure: type == .leftMouseUp ? 0 : 1) else {
                throw TestFailure(description: "Could not create sidebar divider native mouse event")
            }
            return event
        }

        private func post(_ events: [NSEvent]) async throws {
            let ticket = Int(ProcessInfo.processInfo.systemUptime * 1_000_000)
            var delivered = false
            guard let barrier = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                                   timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                   context: nil, subtype: 0, data1: ticket, data2: 0),
                  let monitor = NSEvent.addLocalMonitorForEvents(matching: .applicationDefined, handler: { event in
                      if event.data1 == ticket { delivered = true; return nil }
                      return event
                  }) else { throw TestFailure(description: "Could not create sidebar divider native event queue barrier") }
            defer { NSEvent.removeMonitor(monitor) }
            for event in events { NSApp.postEvent(event, atStart: false) }
            NSApp.postEvent(barrier, atStart: false)
            let deadline = ProcessInfo.processInfo.systemUptime + 2
            while !delivered && ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try require(delivered, "All native divider events must leave the application queue before their result is inspected")
        }

        func find(_ identifier: String, in view: NSView) -> NSView? {
            if view.identifier?.rawValue == identifier { return view }
            for child in view.subviews { if let found = find(identifier, in: child) { return found } }
            return nil
        }
    }
}
