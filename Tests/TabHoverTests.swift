import AppKit
import SwiftUI
import WebKit

@MainActor private final class HoverFixtureWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

@main struct TabHoverTests {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = HoverTestDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    @MainActor fileprivate static func runChecks() async {
        do {
            try checkStatusCopy()
            try await checkDwellAndCancellation()
            try await checkCompleteRoot()
            print("PASS: tab hover waits, cancels stale/native interactions, fits the root, and leaves lazy tabs unloaded")
            NSApp.terminate(nil)
        } catch { reportTestFailure(error) }
    }

    private static func checkStatusCopy() throws {
        let page = PageRecord(id: "site", title: "Video", url: "https://www.youtube.com/watch?v=example")
        AerL10n.language = "en"
        let visible = TabHoverInfo(page: page, state: .loaded, isVisible: true)
        let background = TabHoverInfo(page: page, state: .loaded, isVisible: false)
        let sleeping = TabHoverInfo(page: page, state: .sleeping)
        try require(visible.status == "Active" && background.status == "Background",
                    "Visible split panes and retained hidden pages need distinct understandable status")
        try require(sleeping.status == "Unloaded" && TabHoverInfo(page: page, state: .unloaded).status == "Not loaded",
                    "Deliberate release and an unvisited tab must stay distinct")
        try require(visible.domain == "youtube.com" && visible.accessibilityValue == "youtube.com. Active" && visible.detail.isEmpty,
                    "Primary information must omit technical memory placeholders and the redundant www prefix")
        let commonTab = PageRecord(id: "site", title: "Video · Notes", url: page.url)
        let focused = PageRecord(id: "notes", title: "Notes", url: "https://www.example.test/notes")
        let group = TabHoverInfo(page: commonTab, state: .loaded, isVisible: true,
                                 memory: TabMemorySample(processID: 1, bytes: 120_000_000, isShared: false),
                                 paneCount: 2, focusedPage: focused)
        try require(group.title == "Video · Notes" && group.domain == "example.test" &&
                    group.memoryLabel == "Focused pane memory" && group.memoryText == "≈ 120 MB" &&
                    group.accessibilityValue == "2 panes. example.test. Active. Focused pane memory. ≈ 120 MB",
                    "A common tab's card must keep its group title and count while identifying the remembered pane's domain and memory, without presenting that sample as a group total")
        AerL10n.language = "ru"
        try require(visible.status == "Активна" && background.status == "В фоне" && sleeping.status == "Выгружена",
                    "The compact status follows the chosen language")
        try require(group.memoryLabel == "Память выбранной панели" && group.memoryText == "≈ 120 МБ" &&
                    group.accessibilityValue == "Панелей: 2. example.test. Активна. Память выбранной панели. ≈ 120 МБ",
                    "The common tab's pane count and focused-pane memory explanation must follow the chosen language")
        AerL10n.language = "en"
    }

    @MainActor private static func checkDwellAndCancellation() async throws {
        let state = TabHoverState()
        let pages = [PageRecord(id: "A", title: "First", url: "https://a.example"),
                     PageRecord(id: "B", title: "Second", url: "https://b.example"),
                     PageRecord(id: "P", title: "Pin", url: "https://p.example", pinned: true)]
        state.setLayout(frames: ["P": CGRect(x: 16, y: 61, width: 32, height: 32),
                                 "A": CGRect(x: 64, y: 61, width: 150, height: 32),
                                 "B": CGRect(x: 218, y: 61, width: 150, height: 32)],
                        bounds: CGRect(x: 0, y: 58, width: 700, height: 38), pages: pages)
        state.setViewports([true: CGRect(x: 16, y: 61, width: 32, height: 32),
                            false: CGRect(x: 64, y: 61, width: 250, height: 32)])
        state.setWindowActive(true)
        state.move(to: CGPoint(x: 100, y: 77))
        state.move(to: CGPoint(x: 115, y: 77))
        await settle(90)
        try require(state.pageID == nil, "Moving through a tab must not immediately flash a card")
        state.move(to: CGPoint(x: 230, y: 77))
        await settle(160)
        try require(state.pageID == nil, "Moving to another tab must cancel the previous tab's pending dwell")
        await settle(100)
        try require(state.pageID == "B" && state.anchor == CGRect(x: 218, y: 61, width: 96, height: 32),
                    "The card must use the hovered tab's visible intersection with its overflow viewport")
        state.move(to: CGPoint(x: 340, y: 77))
        await settle(260)
        try require(state.pageID == nil, "A clipped-off portion of an overflow tab must not count as hover")

        state.move(to: CGPoint(x: 25, y: 77))
        await settle(250)
        try require(state.pageID == "P", "Pinned tabs must receive the same hover card")
        state.setWindowActive(false)
        await settle(250)
        try require(state.pageID == nil, "Window resignation must clear visible and pending hover cards")
        state.move(to: CGPoint(x: 25, y: 77))
        await settle(250)
        try require(state.pageID == nil, "An inactive window must not schedule cards")
        state.setWindowActive(true)
        state.move(to: CGPoint(x: 100, y: 77))
        state.setSuppressed(true)
        await settle(250)
        try require(state.pageID == nil, "Opening another browser surface must invalidate a pending dwell")
        state.setSuppressed(false)
        state.move(to: CGPoint(x: 100, y: 77))
        await settle(250)
        state.setLayout(frames: ["A": CGRect(x: 220, y: 61, width: 150, height: 32)],
                        bounds: CGRect(x: 0, y: 58, width: 700, height: 38), pages: pages)
        try require(state.pageID == nil, "Reflow must hide a card when its tab moves away from a stationary cursor")

        let left = TabHoverLayout.cardFrame(anchor: CGRect(x: 16, y: 61, width: 32, height: 32),
                                           canvas: CGSize(width: 700, height: 500))
        let right = TabHoverLayout.cardFrame(anchor: CGRect(x: 640, y: 61, width: 40, height: 32),
                                            canvas: CGSize(width: 700, height: 500))
        try require(left.minX >= 12 && right.maxX <= 688 && left.minY >= 99 && right.maxY < 500,
                    "Cards at either tab-row edge must stay inside the root and below the tab strip")
    }

    @MainActor private static func checkCompleteRoot() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-tab-hover-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("hover.sqlite3")),
                                 websiteDataStore: .nonPersistent())
        await model.restore()
        // cacheDisplay skips system glass. Use the opaque fallback to check clipping.
        model.preferences.appearance.glassStrength = 0
        model.pages = [PageRecord(id: "P", title: "Pinned site", url: "https://pin.example", pinned: true),
                       PageRecord(id: "A", title: "Current page", url: "about:blank"),
                       PageRecord(id: "B", title: "A long background article title that wraps in its compact hover card", url: "https://lazy.example/article")]
        model.activeID = "A"
        // Regular browser chrome now follows the environment rather than
        // the old stored theme; keep the fixture deterministic across Macs.
        let scheme: ColorScheme = .dark
        let host = NSHostingView(rootView: BrowserRootView(model: model).environment(\.colorScheme, scheme))
        let window = HoverFixtureWindow(contentRect: CGRect(x: -10000, y: -10000, width: 700, height: 500),
                                        styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; model.shutdown() }
        let deadline = ContinuousClock.now + .seconds(3)
        while (!NSApp.isActive || !window.isKeyWindow), ContinuousClock.now < deadline { await settle(15) }
        try require(NSApp.isActive && window.isKeyWindow, "The isolated hover fixture must own native input")
        await settle(160)
        render(host)
        guard let bridge = findBridge(in: host), let tab = findProbe("tab-select-B", in: host),
              let pin = findProbe("pinned-P", in: host) else {
            throw TestFailure(description: "The production root must mount the passive hover bridge and both tab kinds")
        }
        let before = model.livePageCount
        let tabFrame = tab.convert(tab.bounds, to: host)
        let tabPoint = CGPoint(x: tabFrame.midX, y: tabFrame.midY)
        try send(.mouseMoved, at: tabPoint, host: host, window: window)
        await settle(430)
        try require(bridge.state.pageID == "B" && model.activeID == "A" && model.livePageCount == before,
                    "Real tab hovering must show B without selecting or allocating its lazy WebView")
        try require(model.pageResourceState("B") == .unloaded, "The card must preserve the lazy page's resource state")
        guard let anchor = bridge.state.anchor else { throw TestFailure(description: "A visible card must have a real tab anchor") }
        let card = TabHoverLayout.cardFrame(anchor: anchor, canvas: host.bounds.size)
        let pixel = try pixel(at: CGPoint(x: card.minX + 7, y: card.minY + 42), in: host)
        guard let beforeBitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw TestFailure(description: "Could not capture hover failure diagnostic") }
        host.cacheDisplay(in: host.bounds, to: beforeBitmap)
        guard let beforePNG = beforeBitmap.representation(using: .png, properties: [:]) else { throw TestFailure(description: "Could not encode hover failure diagnostic") }
        let screenshotDirectory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/perf", isDirectory: true)
        try FileManager.default.createDirectory(at: screenshotDirectory, withIntermediateDirectories: true)
        try beforePNG.write(to: screenshotDirectory.appendingPathComponent("tab-memory-hover-before.png"))
        let cardColor = NSColor(AerPalette(scheme, neutral: true).floating)
        try require(matches(pixel, cardColor),
                    "The complete root must render the card below the ScrollView instead of clipping it to the tab row; actual=\(pixel), expected=\(cardColor)")

        // Exercise the tracking-area owner without going through NSApp's local monitor.
        model.preferences.appearance.glassStrength = 85
        let pinFrame = pin.convert(pin.bounds, to: host)
        let pinPoint = CGPoint(x: pinFrame.midX, y: pinFrame.midY)
        guard let movement = NSEvent.mouseEvent(with: .mouseMoved, location: host.convert(pinPoint, to: nil),
                                                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                clickCount: 0, pressure: 0) else {
            throw TestFailure(description: "Could not construct tracking-area movement")
        }
        bridge.mouseMoved(with: movement)
        await settle(430)
        try require(bridge.state.pageID == "P" && model.activeID == "A" && model.livePageCount == before,
                    "Direct tracking-area movement must switch the hover card without selecting or loading the pin")
        model.preferences.appearance.glassStrength = 0

        // Native input dismisses through the real local event monitor, without consuming the event.
        try send(.leftMouseDown, at: CGPoint(x: 10, y: 120), host: host, window: window)
        try send(.leftMouseUp, at: CGPoint(x: 10, y: 120), host: host, window: window)
        try require(bridge.state.pageID == nil, "Mouse-down must dismiss an already visible card")
        try send(.mouseMoved, at: tabPoint, host: host, window: window)
        await settle(60)
        guard let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                        context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 53) else {
            throw TestFailure(description: "Could not construct the isolated hover cancellation key")
        }
        NSApp.sendEvent(key)
        await settle(250)
        try require(bridge.state.pageID == nil, "Keyboard input must cancel a pending card")
        try send(.mouseMoved, at: tabPoint, host: host, window: window)
        await settle(70)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        await settle(250)
        try require(bridge.state.pageID == nil, "The owning window's key resignation must cancel pending native hover")
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        try send(.mouseMoved, at: pinPoint, host: host, window: window)
        await settle(270)
        try require(bridge.state.pageID == "P" && model.livePageCount == before,
                    "Pinned-card presentation must also leave inactive web content unloaded")
        guard let current = model.webView(for: "A") else { throw TestFailure(description: "The active hover fixture needs its retained page") }
        current.loadHTMLString("<html><head><title>Memory card fixture</title></head><body>Local page</body></html>", baseURL: nil)
        let pageDeadline = ContinuousClock.now + .seconds(8)
        while (current.isLoading || current.title != "Memory card fixture"), ContinuousClock.now < pageDeadline { await settle(20) }
        guard let currentProbe = findProbe("tab-select-A", in: host) else { throw TestFailure(description: "Current tab layout probe missing") }
        let currentFrame = currentProbe.convert(currentProbe.bounds, to: host)
        try send(.mouseMoved, at: CGPoint(x: currentFrame.midX, y: currentFrame.midY), host: host, window: window)
        await settle(450)
        try require(bridge.state.pageID == "A" && model.pageMemorySample("A") != nil,
                    "A visible native hover must have a readable live process sample")
        render(host)
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw TestFailure(description: "Could not render the memory hover fixture") }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw TestFailure(description: "Could not encode the memory hover fixture") }
        try png.write(to: screenshotDirectory.appendingPathComponent("tab-memory-hover-20261023.png"))
        model.openSearch()
        await settle(270)
        try require(bridge.state.pageID == nil, "Opening the real search surface must dismiss a card")
    }

    @MainActor private static func send(_ type: NSEvent.EventType, at point: CGPoint, host: NSView, window: NSWindow) throws {
        guard let event = NSEvent.mouseEvent(with: type, location: host.convert(point, to: nil), modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                            context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1, pressure: 0) else {
            throw TestFailure(description: "Could not construct native hover input \(type)")
        }
        NSApp.sendEvent(event)
    }

    @MainActor private static func findBridge(in view: NSView) -> TabHoverTrackingView? {
        if let view = view as? TabHoverTrackingView { return view }
        return view.subviews.lazy.compactMap { findBridge(in: $0) }.first
    }

    @MainActor private static func findProbe(_ name: String, in view: NSView) -> NSView? {
        if view.identifier?.rawValue == "aer-layout-" + name { return view }
        return view.subviews.lazy.compactMap { findProbe(name, in: $0) }.first
    }

    @MainActor private static func render(_ view: NSView) {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
    }

    @MainActor private static func pixel(at point: CGPoint, in view: NSView) throws -> NSColor {
        render(view)
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw TestFailure(description: "Could not render the isolated root's hover card")
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let scaleX = CGFloat(bitmap.pixelsWide) / view.bounds.width
        let scaleY = CGFloat(bitmap.pixelsHigh) / view.bounds.height
        let x = Int(point.x * scaleX)
        let y = Int((view.isFlipped ? point.y : view.bounds.height - point.y) * scaleY)
        guard let color = bitmap.colorAt(x: x, y: y) else { throw TestFailure(description: "Hover sample fell outside the root bitmap") }
        // Cached display bitmaps use the screen's profile, but colorAt returns
        // calibrated RGB with those raw components. Preserve the bitmap profile
        // before comparing with the palette's explicitly sRGB colors.
        let components = [color.redComponent, color.greenComponent, color.blueComponent, color.alphaComponent]
        return NSColor(colorSpace: bitmap.colorSpace, components: components, count: components.count)
    }

    private static func matches(_ lhs: NSColor, _ rhs: NSColor) -> Bool {
        guard let a = lhs.usingColorSpace(.sRGB), let b = rhs.usingColorSpace(.sRGB) else { return false }
        return abs(a.redComponent - b.redComponent) < 0.025 && abs(a.greenComponent - b.greenComponent) < 0.025 && abs(a.blueComponent - b.blueComponent) < 0.025
    }

    private static func settle(_ milliseconds: Int) async { try? await Task.sleep(for: .milliseconds(milliseconds)) }
}

@MainActor private final class HoverTestDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) { Task { await TabHoverTests.runChecks() } }
}
