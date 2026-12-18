import AppKit
import Darwin
import SwiftUI
import WebKit

@MainActor private final class PinnedResizeWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

/// The native splitter now resizes the left/right sidebar rather than dividing
/// the non-scrolling horizontal tab row. Using the real application event
/// queue still checks that the tab/window bridge leaves the sidebar drag alone.
@main struct PinnedTabsResizeTests {
    @MainActor private static var watchdog: Timer?

    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        watchdog = Timer(timeInterval: 25, repeats: false) { _ in
            reportTestFailure(TestFailure(description: "Tab sidebar native input stalled"))
        }
        if let watchdog { RunLoop.main.add(watchdog, forMode: .common) }
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    try await checkResize()
                    watchdog?.invalidate(); watchdog = nil
                    print("PASS: queued native sidebar drag, bounds, reset, keyboard/accessibility, native identity, lazy pages, resize memory and independent private state")
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private static func checkResize() async throws {
        let f = try await Fixture()
        defer { f.close() }
        let originalScroll = try f.scroll()
        let originalDocument = originalScroll.documentView
        let initialWidth = try f.width()
        let order = f.model.pages.map(\.id)
        let active = f.model.activeID
        let liveCount = f.model.livePageCount
        let activeWeb = f.model.webView(for: active)
        let windowFrame = f.window.frame
        let handle = try f.handle()
        try require(abs(initialWidth - TabLayout.left.sidebarWidth) < 1 && originalDocument != nil,
                    "The left sidebar must start at its default width and retain a native scrolling document")
        try require(liveCount == 1 && activeWeb != nil, "Showing the pinned and ordinary tabs must load only the active page")
        try require(handle.bounds.width >= 11 && handle.bounds.height >= 32 && handle.accessibilityRole() == .splitter,
                    "The sidebar edge must expose a usable native accessibility splitter")
        try require(!(handle.accessibilityLabel() ?? "").isEmpty, "The native splitter must describe its purpose")

        try await f.drag(by: 80)
        try require(abs(try f.width() - initialWidth - 80) < 2,
                    "Dragging the sidebar edge right must grow the real sidebar by the window-coordinate delta")
        try await f.drag(by: -40)
        try require(abs(try f.width() - initialWidth - 40) < 2,
                    "Dragging left must shrink the sidebar without replacing the handle")
        try await f.click(clickCount: 2)
        try require(abs(try f.width() - initialWidth) < 1 && f.model.preferences.appearance.tabSidebarWidth == nil,
                    "Double-click must reset persisted width to the sidebar default")

        try await f.cancelledDrag(by: 70)
        try require(abs(try f.width() - initialWidth) < 1 && f.model.preferences.appearance.tabSidebarWidth == nil,
                    "Escape must cancel the original mouse sequence and restore its starting preference")
        try require(f.window.makeFirstResponder(try f.handle()), "The sidebar splitter must support native keyboard focus")
        try await f.key(code: 124, characters: "\u{f703}")
        try require(abs(try f.width() - initialWidth - 32) < 1, "Right Arrow must widen a focused left sidebar")
        let keyboardWidth = try f.width()
        try require(try f.handle().accessibilityPerformIncrement(), "The sidebar splitter must support accessibility adjustment")
        await f.settle()
        try require(abs(try f.width() - keyboardWidth - 32) < 1, "The accessibility increment must widen the actual sidebar")

        try await f.drag(by: -2_000)
        try require(abs(try f.width() - CGFloat(TabSidebarWidth.minimum)) < 1,
                    "Contraction must stop at the supported width for both pinned and ordinary tabs")
        try await f.drag(by: 2_000)
        let preferredWidth = try f.width()
        try require(abs(preferredWidth - TabSidebarWidth.maximum(in: f.host.bounds.width)) < 1 &&
                    f.model.preferences.appearance.tabSidebarWidth == Int(preferredWidth),
                    "Expansion must stop at the window's supported maximum and persist that preference")
        f.window.setContentSize(NSSize(width: 700, height: 650))
        await f.settle()
        let clampedWidth = TabSidebarWidth.maximum(in: f.host.bounds.width)
        try require(clampedWidth < preferredWidth && abs(try f.width() - clampedWidth) < 1 &&
                    f.model.preferences.appearance.tabSidebarWidth == Int(preferredWidth),
                    "A narrow window must clamp the sidebar without overwriting the user preference")
        f.window.setContentSize(NSSize(width: 1_000, height: 650))
        await f.settle()
        try require(abs(try f.width() - preferredWidth) < 1, "Growing the window must recover the user's preferred width")

        try require(try f.handle() === handle && f.scroll() === originalScroll && originalScroll.documentView === originalDocument,
                    "Resizing must retain the splitter and the shared native tab viewport")
        try require(f.model.pages.map(\.id) == order && f.model.activeID == active && f.model.livePageCount == liveCount &&
                    f.model.webView(for: active) === activeWeb,
                    "Sidebar resizing must not reorder, activate, create or replace page documents")
        try require(abs(f.window.frame.minX - windowFrame.minX) < 1 && abs(f.window.frame.maxY - windowFrame.maxY) < 1,
                    "Dragging the sidebar edge must not begin native window dragging")

        let privateFixture = try await Fixture(privateMode: true)
        defer { privateFixture.close() }
        try require(abs(try privateFixture.width() - initialWidth) < 1,
                    "An independent private window must start with the default sidebar width")
        try await privateFixture.drag(by: 60)
        try require(abs(try privateFixture.width() - initialWidth - 60) < 2 &&
                    abs(try f.width() - preferredWidth) < 1 && f.model.preferences.appearance.tabSidebarWidth == Int(preferredWidth),
                    "Private resizing must affect the private sidebar without changing another window")
        f.window.makeKeyAndOrderFront(nil)
        f.host = NSHostingView(rootView: BrowserRootView(model: f.model))
        f.window.contentView = f.host
        await f.settle()
        try require(abs(try f.width() - preferredWidth) < 1,
                    "The same window model must remember the sidebar width after remounting")
    }


    @MainActor private final class Fixture {
        let folder: URL
        let model: BrowserModel
        var host: NSHostingView<BrowserRootView>
        let window: PinnedResizeWindow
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
            model.preferences.appearance.tabLayout = .left
            host = NSHostingView(rootView: BrowserRootView(model: model))
            window = PinnedResizeWindow(contentRect: NSRect(x: 150, y: 150, width: 1_000, height: 650),
                                        styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = "aer disposable sidebar checks"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isMovableByWindowBackground = true
            window.tabbingMode = .disallowed
            window.contentView = host
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            await settle()
            try require(NSApp.isActive && window.isKeyWindow, "The disposable sidebar fixture must own native input")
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

        func handle() throws -> PinnedTabsResizeView {
            guard let value = find("aer-tab-sidebar-resize", in: host) as? PinnedTabsResizeView else {
                throw TestFailure(description: "A full sidebar must expose its production native width splitter")
            }
            return value
        }

        func scroll() throws -> NSScrollView {
            guard let pin = find("aer-layout-pinned-pin-1", in: host),
                  let page = find("aer-layout-tab-select-page-1", in: host),
                  let viewport = pin.enclosingScrollView, page.enclosingScrollView === viewport else {
                throw TestFailure(description: "Pinned and ordinary entries must share the production vertical sidebar")
            }
            return viewport
        }

        func width() throws -> CGFloat {
            guard let sidebar = find("aer-layout-tab-strip", in: host) else {
                throw TestFailure(description: "Missing native sidebar geometry")
            }
            return sidebar.bounds.width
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
                throw TestFailure(description: "Could not create splitter keyboard input")
            }
            try await post([down, up])
            await settle()
        }

        private func mouse(_ type: NSEvent.EventType, at point: NSPoint, clickCount: Int = 1) throws -> NSEvent {
            nextEventNumber += 1
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: nextEventNumber,
                                                 clickCount: clickCount, pressure: type == .leftMouseUp ? 0 : 1) else {
                throw TestFailure(description: "Could not create pinned splitter native mouse event")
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
                  }) else { throw TestFailure(description: "Could not create pinned splitter native event queue barrier") }
            defer { NSEvent.removeMonitor(monitor) }
            for event in events { NSApp.postEvent(event, atStart: false) }
            NSApp.postEvent(barrier, atStart: false)
            let deadline = ProcessInfo.processInfo.systemUptime + 2
            while !delivered && ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try require(delivered, "All native splitter events must leave the application queue before their result is inspected")
        }

        private func find(_ identifier: String, in view: NSView) -> NSView? {
            if view.identifier?.rawValue == identifier { return view }
            for child in view.subviews { if let found = find(identifier, in: child) { return found } }
            return nil
        }
    }
}
