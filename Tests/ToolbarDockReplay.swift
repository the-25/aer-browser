import AppKit
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import SwiftUI
import WebKit

/// Compositor-only verification, restricted to one synthetic fixture window.
private final class ToolbarDockReplayPixels: NSObject, SCStreamOutput {
    struct Sample {
        let time: Double
        let top: Double
        let sidebar: Double
        let middle: Double
        let topMaterial: Double
        let sideMaterial: Double
        let topNeighbor: Double
        let sideNeighbor: Double
    }

    private let lock = NSLock()
    private var frames: [Sample] = []
    private let points: [CGPoint]
    private let size: CGSize

    private init(top: CGRect, sidebar: CGRect, size: CGSize) {
        points = [CGPoint(x: top.midX, y: top.midY), CGPoint(x: sidebar.midX, y: sidebar.midY),
                  CGPoint(x: (top.midX + sidebar.midX) / 2, y: (top.midY + sidebar.midY) / 2)]
        self.size = size
    }

    @MainActor static func begin(in window: NSWindow, top: CGRect, sidebar: CGRect) async throws -> (SCStream, ToolbarDockReplayPixels)? {
        guard CGPreflightScreenCaptureAccess() else { return nil }
        let contents = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let id = CGWindowID(window.windowNumber)
        guard let own = contents.windows.first(where: { $0.windowID == id &&
            $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier }) else {
            throw TestFailure(description: "Only the fixture's own visible window can be captured")
        }
        let size = window.frame.size
        let config = SCStreamConfiguration()
        config.width = Int(size.width * 2)
        config.height = Int(size.height * 2)
        config.ignoreShadowsSingleWindow = true
        config.ignoreGlobalClipSingleWindow = true
        config.showsCursor = false
        config.queueDepth = 5
        config.minimumFrameInterval = CMTime(value: 1, timescale: 120)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        let filter = SCContentFilter(desktopIndependentWindow: own)
        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        let trace = ToolbarDockReplayPixels(top: top, sidebar: sidebar, size: size)
        try stream.addStreamOutput(trace, type: .screen, sampleHandlerQueue: DispatchQueue(label: "aer.toolbar-fade-test"))
        try await stream.startCapture()
        return (stream, trace)
    }

    func drain(keepLast: Bool = false) -> [Sample] {
        lock.lock()
        defer { lock.unlock() }
        let captured = frames
        frames.removeAll(keepingCapacity: true)
        // ScreenCaptureKit can omit idle duplicates between the two switches.
        if keepLast, let last = captured.last { frames.append(last) }
        return captured
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of outputType: SCStreamOutputType) {
        guard outputType == .screen, let image = sample.imageBuffer,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int,
              status == SCFrameStatus.complete.rawValue || status == SCFrameStatus.started.rawValue else { return }
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let data = CVPixelBufferGetBaseAddress(image) else { return }
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        let w = CVPixelBufferGetWidth(image), h = CVPixelBufferGetHeight(image), stride = CVPixelBufferGetBytesPerRow(image)
        let scale = min(Double(w) / size.width, Double(h) / size.height)
        func luma(_ x: Int, _ y: Int) -> Double {
            let i = y * stride + x * 4
            return Double(pixels[i+2]) * 0.21 + Double(pixels[i+1]) * 0.72 + Double(pixels[i]) * 0.07
        }
        func measure(at point: CGPoint, neighborOffset: CGFloat) -> (ink: Double, material: Double, neighbor: Double) {
            let x = Int((point.x * Double(w) / size.width).rounded())
            let y = Int((point.y * Double(h) / size.height).rounded())
            let border = max(7, Int(7 * scale))
            guard x > border, x < w - border, y > border, y < h - border else { return (0, 0, 0) }
            let background = (luma(x-border, y-border) + luma(x+border, y-border) +
                              luma(x-border, y+border) + luma(x+border, y+border)) / 4
            let arm = max(2, Int(3 * scale))
            var total = 0.0
            for delta in -arm...arm {
                total += abs(luma(x + delta, y) - background) + abs(luma(x, y + delta) - background)
            }
            let outside = min(h - 1, max(0, y + Int(neighborOffset * scale)))
            let neighbor = (luma(x-border, outside) + luma(x, outside) + luma(x+border, outside)) / 3
            return (total / Double(4 * arm + 2), background, neighbor)
        }
        let top = measure(at: points[0], neighborOffset: 24)
        let side = measure(at: points[1], neighborOffset: -24)
        let middle = measure(at: points[2], neighborOffset: 0)
        let frame = Sample(time: sample.presentationTimeStamp.seconds, top: top.ink, sidebar: side.ink, middle: middle.ink,
                           topMaterial: top.material, sideMaterial: side.material, topNeighbor: top.neighbor, sideNeighbor: side.neighbor)
        lock.lock()
        frames.append(frame)
        lock.unlock()
    }

    static func profileFocus(_ frames: [Sample], label: String) {
        guard let first = frames.first else { return }
        let luma = frames.map { max(abs($0.topMaterial - first.topMaterial), abs($0.sideMaterial - first.sideMaterial)) }.max() ?? 0
        let ink = frames.map { max(abs($0.top - first.top), abs($0.sidebar - first.sidebar)) }.max() ?? 0
        print(String(format: "FOCUS %@ samples=%d materialDelta=%.1f glyphDelta=%.1f", label, frames.count, luma, ink))
    }

    static func profile(_ all: [Sample], start: Double, fromTop: Bool, label: String) throws {
        let source: KeyPath<Sample, Double> = fromTop ? \.top : \.sidebar
        let target: KeyPath<Sample, Double> = fromTop ? \.sidebar : \.top
        let fromMaterial: KeyPath<Sample, Double> = fromTop ? \.topMaterial : \.sideMaterial
        let toMaterial: KeyPath<Sample, Double> = fromTop ? \.sideMaterial : \.topMaterial
        let oldPeak = all.map { $0[keyPath: source] }.max() ?? 0
        let newPeak = all.map { $0[keyPath: target] }.max() ?? 0
        try require(oldPeak > 40 && newPeak > 40, "Missing visible glyphs at either endpoint: \(oldPeak), \(newPeak)")
        // Switching layouts moves the whole viewport over 300 ms. Measure the
        // rendered endpoints and frame delivery, not the old in-place toggle.
        let changing = all.filter { $0.time >= start && $0.time < start + 0.30 }
        let gaps = zip(changing, changing.dropFirst()).map { ($1.time - $0.time) * 1000 }
        let pairs = zip(all, all.dropFirst())
        let outgoing = pairs.filter { $1.time >= start && $1.time < start + 0.09 &&
            $1[keyPath: source] > oldPeak * 0.88 }
        let late = pairs.filter { $1.time > start + 0.30 && $1[keyPath: target] > newPeak * 0.83 }
        let biggestStart = outgoing.map { abs($1[keyPath: fromMaterial] - $0[keyPath: fromMaterial]) }.max() ?? 0
        let biggestLate = late.map { abs($1[keyPath: toMaterial] - $0[keyPath: toMaterial]) }.max() ?? 0
        let values = all.map { String(format: "%.0f:%.2f/%.2f/%.2f", 1000 * ($0.time - start),
            $0[keyPath: source] / oldPeak, $0[keyPath: target] / newPeak, $0.middle / min(oldPeak, newPeak)) }
        print("CURVE \(label) \(values.joined(separator: " "))")
        let materialValues = all.map { String(format: "%.0f:%.0f/%.0f(n%.0f/%.0f)",
            1_000 * ($0.time - start), $0[keyPath: fromMaterial], $0[keyPath: toMaterial], $0.topNeighbor, $0.sideNeighbor)
        }.joined(separator: " ")
        print("MATERIAL \(label) \(materialValues)")
        print(String(format: "DOCK %@ frames=%d maxGap=%.1fms earlySourceStep=%.1f lateTargetStep=%.1f",
                     label, changing.count, gaps.max() ?? 0, biggestStart, biggestLate))
        if CommandLine.arguments.contains("--require-material") {
            try require(biggestStart <= 7 && biggestLate <= 7,
                        "The toolbar must avoid abrupt tint changes at its endpoints")
        }
        if CommandLine.arguments.contains("--require-fluid") {
            try require(changing.count >= 7 && (gaps.max() ?? 999) < 44,
                        "The layout switch must deliver intermediate frames without a long gap")
        }
    }
}

@main enum ToolbarDockReplay {
    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        let delegate = AerAppDelegate(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent(),
                                      automaticallyShowWelcome: false, passwordStore: InMemoryPasswordStore())
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification, object: app, queue: .main) { _ in
            Task { @MainActor in
                do { try await run(delegate); RunLoop.main.perform { app.terminate(nil) } }
                catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime((delegate, observer)) { app.run() }
    }

    @MainActor private static func run(_ delegate: AerAppDelegate) async throws {
        try await wait("Browser fixture starts and restores") { delegate.model?.needsStorageRecovery == false && !NSApp.windows.isEmpty }
        guard let model = delegate.model,
              let browser = NSApp.windows.compactMap({ $0 as? BrowserWindow }).first(where: { $0.tabModel === model }),
              let host = browser.contentView,
              let page = ProcessInfo.processInfo.environment["AER_DOCK_REPLAY_PAGE"].flatMap(URL.init(string:)),
              let screen = browser.screen?.visibleFrame ?? NSScreen.main?.visibleFrame else {
            throw TestFailure(description: "Missing replay browser, synthetic page, or screen")
        }
        browser.setFrame(NSRect(x: screen.minX + 12, y: screen.maxY - 533, width: 790, height: 515), display: true)
        browser.title = "Aer isolated toolbar replay"
        if CommandLine.arguments.contains("--dark") { browser.appearance = NSAppearance(named: .darkAqua) }
        var prefs = model.preferences
        prefs.language = "en"
        prefs.appearance.alwaysShowAddressBar = true
        prefs.appearance.interfaceAnimations = false
        prefs.appearance.tabLayout = .left
        if CommandLine.arguments.contains("--no-glass") { prefs.appearance.glassStrength = 0 }
        model.updatePreferences(prefs)
        model.newPage()
        model.navigate(page)
        try await wait("Synthetic WebKit document loads") { !model.loading && model.currentPageLink == page.absoluteString }
        let pageID = model.activeID
        let web = model.webView(for: pageID)
        guard let web else { throw TestFailure(description: "Expected the synthetic native WebKit view") }
        _ = try await web.evaluateJavaScript("document.body.dataset.replay = 'alive';")
        browser.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        try await wait("Browser receives focus for the Settings menu action") { NSApp.keyWindow === browser }
        try require(NSApp.sendAction(NSSelectorFromString("settings"), to: delegate, from: nil), "Call the production Settings menu command")
        try await wait("The real detached Settings window becomes key") { NSApp.keyWindow?.identifier?.rawValue == "aer-settings-window" }
        guard let settings = NSApp.keyWindow, settings !== browser, let settingsHost = settings.contentView else {
            throw TestFailure(description: "The production app needs a separate Settings window")
        }
        settings.setFrame(NSRect(x: screen.maxX - 773, y: screen.minY + 8, width: 760, height: 540), display: true)
        if CommandLine.arguments.contains("--dark") { settings.appearance = NSAppearance(named: .darkAqua) }
        try await wait("Settings search field probe") { probe("settings-search-field", in: settingsHost) != nil }
        try click("settings-search-field", in: settingsHost, window: settings)
        try await wait("Native Settings search editor receives focus") { settings.firstResponder is NSTextView }
        for input in ["Tab position", "\r"] {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: settings.windowNumber, context: nil,
                characters: input, charactersIgnoringModifiers: input, isARepeat: false, keyCode: input == "\r" ? 36 : 0) else {
                throw TestFailure(description: "Native Settings key input required")
            }
            settings.sendEvent(event)
            await settle(155)
        }
        try await wait("Settings search scrolls the layout picker into view") {
            guard let view = probe("settings-tab-layout", in: settingsHost) else { return false }
            let r = view.convert(view.bounds, to: settingsHost)
            return settingsHost.bounds.contains(CGPoint(x: r.midX, y: r.midY))
        }
        func frame(_ name: String) throws -> CGRect {
            host.layoutSubtreeIfNeeded()
            guard let v = probe(name, in: host) else { throw TestFailure(description: "Missing browser probe: \(name)") }
            let r = v.convert(v.bounds, to: host)
            return host.isFlipped ? r : CGRect(x: r.minX, y: host.bounds.height - r.maxY, width: r.width, height: r.height)
        }
        let measurePixels = ["--focus-control", "--require-material", "--require-fluid"].contains {
            CommandLine.arguments.contains($0)
        }
        for layout in [TabLayout.left, .right] {
            var next = model.preferences
            next.appearance.selectTabLayout(layout)
            next.appearance.tabSidebarWidth = layout == .left ? 156 : 267
            next.appearance.sidebar.material = CommandLine.arguments.contains("--no-glass") ? .standard : .liquid
            next.appearance.fillWindow = true
            next.appearance.interfaceAnimations = false
            next.appearance.selectTabLayout(.top)
            model.updatePreferences(next)
            await settle(300)
            let top = try frame("add-tab")
            next.appearance.selectTabLayout(layout)
            next.appearance.interfaceAnimations = true
            model.updatePreferences(next)
            await settle(520)
            let rail = try frame("tab-sidebar-card")
            let nav = try frame("toolbar-sidebar-navigation"), actions = try frame("toolbar-sidebar-actions")
            try require(rail.contains(nav) && rail.contains(actions) && nav.maxY < actions.minY,
                        "All controls belong in the sidebar")
            let side = try frame("add-tab")
            try require(rail.contains(side) && !side.intersects(top), "Replay needs two distinct button positions")
            let capture = measurePixels ? try await ToolbarDockReplayPixels.begin(in: browser, top: top, sidebar: side) : nil
            if measurePixels && capture == nil {
                throw TestFailure(description: "Existing ScreenCaptureKit access required for compositor measurements")
            }
            if capture != nil { await settle(150) }
            if CommandLine.arguments.contains("--focus-control") {
                browser.makeKeyAndOrderFront(nil)
                await settle(150)
                try require(browser.isKeyWindow, "Focus should move to the browser")
                settings.makeKeyAndOrderFront(nil)
                await settle(170)
                ToolbarDockReplayPixels.profileFocus(capture?.1.drain(keepLast: true) ?? [], label: "\(layout)")
            }
            try require(NSApp.keyWindow === settings && !browser.isKeyWindow,
                        "Replay must be triggered from detached Settings")
            try require(probe("settings-address-with-tabs", in: settingsHost) == nil &&
                        probe("settings-music-with-tabs", in: settingsHost) == nil,
                        "The fixed sidebar controls should not offer placement toggles")
            for target in [TabLayout.top, layout] {
                guard let index = TabLayout.allCases.firstIndex(of: target) else {
                    throw TestFailure(description: "Missing tab position")
                }
                let fraction = (CGFloat(index) + 0.5) / CGFloat(TabLayout.allCases.count)
                let startPage = try frame("web-viewport")
                var widths = [CGFloat]()
                let start = ProcessInfo.processInfo.systemUptime
                try click("settings-tab-layout", in: settingsHost, window: settings, fraction: fraction)
                try await wait("Settings must select \(target)") { model.preferences.appearance.tabLayout == target }
                for _ in 0..<24 {
                    await settle(20)
                    widths.append(try frame("web-viewport").width)
                    try require(model.activeID == pageID && model.webView(for: pageID) === web,
                                "Switching between top and side tabs must keep WebKit alive")
                }
                let address = try frame("search-shell"), page = try frame("web-viewport")
                try require(!address.intersects(page), "Address must clear the site: \(address), \(page)")
                let button = try frame("add-tab")
                try require(button == (target == .top ? top : side) && !button.intersects(page),
                            "The live button must return to its calibrated position outside the site: \(button)")
                if let (_, trace) = capture {
                    try ToolbarDockReplayPixels.profile(trace.drain(keepLast: true), start: start, fromTop: target == layout,
                                                        label: "\(layout) ↔ top, target=\(target)")
                }
                let span = page.width - startPage.width
                try require(abs(span) > 15, "Switching the layout must resize the site")
                let progress = ([startPage.width] + widths + [page.width]).map { ($0 - startPage.width) / span }
                let intermediate = Set(progress.filter { (0.09...0.91).contains($0) }.map { Int(($0 * 100).rounded()) })
                let jump = zip(progress, progress.dropFirst()).map { abs($1 - $0) }.max() ?? 0
                print("LAYOUT \(layout) ↔ top, target=\(target) intermediate=\(intermediate.count) maxStep=\(jump)")
                if CommandLine.arguments.contains("--require-glide") {
                    if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                        try require(intermediate.isEmpty, "Reduced motion must switch the layout immediately")
                    } else {
                        try require(intermediate.count >= 3 && jump < 0.60 &&
                                    zip(progress, progress.dropFirst()).allSatisfy { $1 >= $0 - 0.06 },
                                    "The viewport must glide without bounce: \(progress)")
                    }
                }
                if target == layout {
                    let liveNav = try frame("toolbar-sidebar-navigation"), liveActions = try frame("toolbar-sidebar-actions")
                    try require(nav == liveNav && actions == liveActions && rail.contains(address) &&
                                address.minY >= nav.maxY, "Returning to a sidebar must restore all controls")
                }
            }
            if let (stream, _) = capture { try await stream.stopCapture() }
        }
        let sentinel = try await web.evaluateJavaScript("document.body.dataset.replay")
        try require(sentinel as? String == "alive", "Calibration and replay must not reload the native page")
        print("PASS: exact optimized app launch, real detached Settings tab picker, stable sidebar controls and live WebKit")
    }

    @MainActor private static func probe(_ name: String, in view: NSView) -> NSView? {
        if view.identifier?.rawValue == "aer-layout-" + name { return view }
        return view.subviews.lazy.compactMap { probe(name, in: $0) }.first
    }

    @MainActor private static func click(_ name: String, in host: NSView, window: NSWindow, fraction: CGFloat = 0.5) throws {
        guard let view = probe(name, in: host) else { throw TestFailure(description: "Missing AppKit replay target: " + name) }
        let frame = view.convert(view.bounds, to: host)
        let point = host.convert(CGPoint(x: frame.minX + fraction * frame.width, y: frame.midY), to: nil)
        for (type, pressure) in [(NSEvent.EventType.leftMouseDown, Float(1)), (.leftMouseUp, 0)] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: pressure) else {
                throw TestFailure(description: "Could not construct the replay click")
            }
            window.sendEvent(event)
        }
    }

    @MainActor private static func wait(_ message: String, _ condition: () -> Bool) async throws {
        for _ in 0..<165 {
            if condition() { return }
            await settle(25)
        }
        throw TestFailure(description: message)
    }

    @MainActor private static func settle(_ milliseconds: Int) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
    }
}
