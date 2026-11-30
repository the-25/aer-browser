import AppKit
import Darwin
import SwiftUI
import WebKit

@MainActor private final class PinnedResizeWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

/// Production break: an inert separator cannot widen the pinned viewport.
/// Exercise the complete mounted root through NSApplication's native queue;
/// direct mouseDown calls would miss interference from the tab/window bridge.
@main struct PinnedTabsResizeTests {
    @MainActor private static var watchdog: Timer?

    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        watchdog = Timer(timeInterval: 25, repeats: false) { _ in
            reportTestFailure(TestFailure(description: "Pinned divider native input stalled"))
        }
        if let watchdog { RunLoop.main.add(watchdog, forMode: .common) }
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    try await checkResize()
                    watchdog?.invalidate(); watchdog = nil
                    print("PASS: queued native pinned divider drag, bounds, reset, keyboard, native identity, lazy pages, resize memory and independent private state")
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
        let originalPins = try f.scroll(pinned: true)
        let originalPages = try f.scroll(pinned: false)
        let originalPinDocument = originalPins.documentView
        let originalPageDocument = originalPages.documentView
        let initialWidth = originalPins.contentView.bounds.width
        let initialPagesWidth = originalPages.contentView.bounds.width
        let order = f.model.pages.map(\.id)
        let active = f.model.activeID
        let liveCount = f.model.livePageCount
        let activeWeb = f.model.webView(for: active)
        let windowFrame = f.window.frame
        try require(originalPins !== originalPages && initialWidth > 32 && initialPagesWidth >= 104,
                    "Fixture needs two independent native tab viewports")
        try require(liveCount == 1 && activeWeb != nil, "The root must mount only its active about:blank page")

        // Dynamic native lookup keeps RED a runtime failure against today's row.
        let handle = try f.handle()
        try require(handle.bounds.width >= 16 && handle.bounds.height >= 32,
                    "The separator must provide a usable native resize target")
        try require(!(handle.accessibilityLabel() ?? "").isEmpty,
                    "The native divider must expose its purpose to accessibility")
        try await f.drag(by: 160)
        try require(abs(originalPins.contentView.bounds.width - initialWidth - 160) < 2,
                    "Dragging the separator right must expand pinned tabs by the window-coordinate delta; before=\(initialWidth), after=\(originalPins.contentView.bounds.width)")
        try require(abs(originalPages.contentView.bounds.width - initialPagesWidth + 160) < 2,
                    "Pinned expansion must yield width from the existing ordinary viewport")
        try await f.drag(by: -80)
        try require(abs(originalPins.contentView.bounds.width - initialWidth - 80) < 2,
                    "Dragging left must shrink the pinned group on the same native control")

        f.window.setContentSize(NSSize(width: 1_600, height: 650))
        await f.settle()
        try await f.drag(by: 2_000)
        try require(abs(originalPins.contentView.bounds.width - 860) < 1,
                    "Expansion in a wide window must stop at the 24 pins' actual content width")
        f.window.setContentSize(NSSize(width: 1_000, height: 650))
        await f.settle()
        try require(originalPages.contentView.bounds.width >= 103.5,
                    "Expansion must retain a usable ordinary tab when the window becomes narrower")
        try await f.drag(by: -2_000)
        try require(abs(originalPins.contentView.bounds.width - 32) < 1,
                    "Contraction must retain one complete 32pt pin")
        try await f.click(clickCount: 2)
        try require(abs(originalPins.contentView.bounds.width - initialWidth) < 1,
                    "Double-click must restore the compact default")
        try await f.cancelledDrag(by: 110)
        try require(abs(originalPins.contentView.bounds.width - initialWidth) < 1,
                    "Escape must cancel the divider's original drag sequence and restore its starting preference")

        try require(f.window.makeFirstResponder(try f.handle()), "The divider must support native keyboard focus")
        try await f.key(code: 124, characters: "\u{f703}")
        try require(originalPins.contentView.bounds.width > initialWidth + 1,
                    "Right Arrow on the focused native divider must expand pinned tabs")
        let keyboardWidth = originalPins.contentView.bounds.width
        try require(try f.handle().accessibilityPerformIncrement(), "The divider must support accessibility adjustment")
        await f.settle()
        try require(originalPins.contentView.bounds.width > keyboardWidth + 1,
                    "The accessibility increment must expand the actual pinned viewport")
        try await f.click(clickCount: 2)
        try await f.drag(by: 372)
        let preferredWidth = originalPins.contentView.bounds.width
        try require(preferredWidth > 590, "Fixture must request a width large enough to clamp in a 700pt window")
        f.window.setContentSize(NSSize(width: 700, height: 650))
        await f.settle()
        try require(originalPins.contentView.bounds.width < preferredWidth - 20 && originalPages.contentView.bounds.width >= 103.5,
                    "Shrinking the window must clamp the visible pin width and preserve ordinary tabs")
        f.window.setContentSize(NSSize(width: 1_000, height: 650))
        await f.settle()
        try require(abs(originalPins.contentView.bounds.width - preferredWidth) < 1,
                    "Growing the window must recover the user's preferred width")

        try require(try f.scroll(pinned: true) === originalPins && f.scroll(pinned: false) === originalPages &&
                    originalPins.documentView === originalPinDocument && originalPages.documentView === originalPageDocument,
                    "Resizing must retain both native scroll views and documents")
        try require(f.model.pages.map(\.id) == order && f.model.activeID == active && f.model.livePageCount == liveCount &&
                    f.model.webView(for: active) === activeWeb,
                    "The divider must not reorder, activate, create or replace page documents")
        try require(abs(f.window.frame.minX - windowFrame.minX) < 1 && abs(f.window.frame.maxY - windowFrame.maxY) < 1,
                    "Divider input must not begin native window dragging")

        let privateFixture = try await Fixture(privateMode: true)
        defer { privateFixture.close() }
        try require(abs(try privateFixture.scroll(pinned: true).contentView.bounds.width - initialWidth) < 1,
                    "A private window must start with its own compact pin width")
        try await privateFixture.drag(by: 90)
        try require(abs(try f.scroll(pinned: true).contentView.bounds.width - preferredWidth) < 1,
                    "Private resizing must not change another window's preference")
        f.window.makeKeyAndOrderFront(nil)
        f.host = NSHostingView(rootView: BrowserRootView(model: f.model))
        f.window.contentView = f.host
        await f.settle()
        try require(abs(try f.scroll(pinned: true).contentView.bounds.width - preferredWidth) < 1,
                    "The same window model must remember pin width after the row is remounted")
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
            host = NSHostingView(rootView: BrowserRootView(model: model))
            window = PinnedResizeWindow(contentRect: NSRect(x: 150, y: 150, width: 1_000, height: 650),
                                        styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = "aer disposable pinned divider checks"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isMovableByWindowBackground = true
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

        func handle() throws -> NSView {
            guard let value = find("aer-pinned-tabs-resize", in: host) else {
                throw TestFailure(description: "The pinned/ordinary separator must expose a native resize handle; the current separator is inert")
            }
            return value
        }

        func scroll(pinned: Bool) throws -> NSScrollView {
            let identifier = pinned ? "aer-layout-pinned-pin-1" : "aer-layout-tab-select-page-1"
            guard let view = find(identifier, in: host), let scroll = view.enclosingScrollView else {
                throw TestFailure(description: "Missing production native \(pinned ? "pinned" : "ordinary") scroll viewport")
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
                throw TestFailure(description: "Could not create pinned divider native mouse event")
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
                  }) else { throw TestFailure(description: "Could not create pinned divider native event queue barrier") }
            defer { NSEvent.removeMonitor(monitor) }
            for event in events { NSApp.postEvent(event, atStart: false) }
            NSApp.postEvent(barrier, atStart: false)
            let deadline = ProcessInfo.processInfo.systemUptime + 2
            while !delivered && ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try require(delivered, "All native divider events must leave the application queue before their result is inspected")
        }

        private func find(_ identifier: String, in view: NSView) -> NSView? {
            if view.identifier?.rawValue == identifier { return view }
            for child in view.subviews { if let found = find(identifier, in: child) { return found } }
            return nil
        }
    }
}
