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

    func drain() -> [Sample] {
        lock.lock()
        defer { lock.unlock() }
        let captured = frames
        frames.removeAll(keepingCapacity: true)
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
        let oldPeak = all.map { $0[keyPath: source] }.max() ?? 0
        let newPeak = all.map { $0[keyPath: target] }.max() ?? 0
        try require(oldPeak > 40 && newPeak > 40, "Missing visible glyphs at either fixed endpoint: \(oldPeak), \(newPeak)")
        let frames = all.filter { $0.time - start > -0.10 && $0.time - start < 0.51 }.map {
            (t: 1000 * ($0.time - start), old: $0[keyPath: source] / oldPeak, new: $0[keyPath: target] / newPeak,
             mid: $0.middle / min(oldPeak, newPeak))
        }
        // ScreenCaptureKit can omit idle duplicates, including the
        // pre-click baseline; both real endpoint traces still must exist.
        try require(frames.first.map { $0.old > 0.50 } == true &&
                    frames.last.map { $0.old < 0.15 && $0.new > 0.85 } == true, "Expected both endpoint plateaus in the changing frames")
        var distinct: [Int] = [0]
        for i in frames.indices.dropFirst() {
            let other = frames[distinct.last ?? 0]
            let f = frames[i]
            if max(abs(f.old - other.old), abs(f.new - other.new)) >= 0.025 { distinct.append(i) }
        }
        let changed = distinct.dropFirst().map { frames[$0] }
        // Separate a material-color update after the blend from the cadence
        // while opacity is actively changing. Keep a separate bound for it.
        let finish = changed.firstIndex { $0.old < 0.035 && $0.new > 0.92 }
        let blend = finish.map { Array(changed.prefix(through: $0)) } ?? changed
        let gaps = zip(blend, blend.dropFirst()).map { $1.t - $0.t }
        let materialJump = abs((blend.last?.new ?? 0) - (frames.last?.new ?? 0))
        let completeGaps = zip(frames, frames.dropFirst()).map { $1.t - $0.t }.filter { $0 > 0 }
        let cadence = completeGaps.sorted().dropFirst(completeGaps.count / 2).first ?? 0
        let singleDark = frames.enumerated().filter { $0.element.old < 0.16 && $0.element.new < 0.16 }
        let dark = singleDark.reduce(0.0) { span, sample in
            sample.offset + 1 < frames.count ? span + frames[sample.offset + 1].t - sample.element.t : span
        }
        let mixed = frames.filter { $0.old >= 0.18 && $0.new >= 0.18 }.count
        let weakOverlap = frames.contains { $0.old > 0.12 && $0.new > 0.12 }
        let bothStrong = frames.contains { $0.old > 0.38 && $0.new > 0.38 }
        let distinctMid = changed.filter { $0.old > 0.04 && $0.old < 0.96 || $0.new > 0.04 && $0.new < 0.96 }.count
        let highestMid = frames.map(\.mid).max() ?? 0
        let missed = cadence > 0 ? gaps.filter { $0 > 1.55 * cadence }.count : -1
        let first = changed.first?.t ?? -1
        let last = blend.last?.t ?? -1
        let values = changed.map { String(format: "%.0f:%.2f/%.2f", $0.t, $0.old, $0.new) }.joined(separator: " ")
        print(String(format:"DOCK %@ total=%d distinct=%d intermediate=%d deliveryMedian=%.1fms changeGapMax=%.1fms changeGapsOver1.55x=%d blank=%.1fms overlap=%d first=%.1fms last=%.1fms midpoint=%.2f materialJump=%.2f",label,frames.count,changed.count,distinctMid,cadence,gaps.max() ?? 0,missed,dark,mixed,first,last,highestMid,materialJump))
        print("CURVE \(label) \(values)")
        let fromMaterial: KeyPath<Sample, Double> = fromTop ? \.topMaterial : \.sideMaterial
        let toMaterial: KeyPath<Sample, Double> = fromTop ? \.sideMaterial : \.topMaterial
        let rounds = all.filter { $0.time - start > -0.11 && $0.time - start < 0.51 }
        let materialValues = rounds.map { String(format: "%.0f:%.0f/%.0f(n%.0f/%.0f)",
            1_000 * ($0.time - start), $0[keyPath: fromMaterial], $0[keyPath: toMaterial], $0.topNeighbor, $0.sideNeighbor)
        }.joined(separator: " ")
        let pairs = zip(rounds, rounds.dropFirst())
        let late = pairs.filter { $1.time - start > 0.145 && $1[keyPath: target] > newPeak * 0.83 }
        let biggestLate = late.map { abs($1[keyPath: toMaterial] - $0[keyPath: toMaterial]) }.max() ?? 0
        let outgoing = pairs.filter { $1.time - start > 0 && $1.time - start < 0.09 &&
            $1[keyPath: source] > oldPeak * 0.88 }
        let biggestStart = outgoing.map { abs($1[keyPath: fromMaterial] - $0[keyPath: fromMaterial]) }.max() ?? 0
        print(String(format:"CAPSULE %@ earlySourceStep=%.1f lateTargetStep=%.1f", label, biggestStart, biggestLate))
        print("MATERIAL \(label) \(materialValues)")
        if CommandLine.arguments.contains("--require-material") {
            try require(biggestStart <= 7 && biggestLate <= 7,
                        "Native capsule and glyph must dissolve together without an abrupt start/end tint swap")
        }
        if CommandLine.arguments.contains("--require-fluid") {
            try require(highestMid < 0.24 && distinctMid >= 7 && weakOverlap && !bothStrong && dark <= cadence &&
                        finish != nil && (gaps.max() ?? 999) < 44 && materialJump < 0.11 && first < 128 && last < 265,
                        "The optimized replay must blend at the fixed endpoints without a visible trough or a long delivery gap")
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
        let neighborID = model.activeID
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
        for input in ["Move toolbar buttons with tabs", "\r"] {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: settings.windowNumber, context: nil,
                characters: input, charactersIgnoringModifiers: input, isARepeat: false, keyCode: input == "\r" ? 36 : 0) else {
                throw TestFailure(description: "Native Settings key input required")
            }
            settings.sendEvent(event)
            await settle(155)
        }
        try await wait("Settings search scrolls the actual toggle into view") {
            guard let view = probe("settings-toolbar-with-tabs", in: settingsHost) else { return false }
            let r = view.convert(view.bounds, to: settingsHost)
            return settingsHost.bounds.contains(CGPoint(x: r.midX, y: r.midY))
        }
        func frame(_ name: String) throws -> CGRect {
            host.layoutSubtreeIfNeeded()
            guard let v = probe(name, in: host) else { throw TestFailure(description: "Missing browser probe: \(name)") }
            let r = v.convert(v.bounds, to: host)
            return host.isFlipped ? r : CGRect(x: r.minX, y: host.bounds.height - r.maxY, width: r.width, height: r.height)
        }
        func setForCalibration(_ layout: TabLayout, _ docked: Bool, _ animates: Bool) {
            var next = model.preferences
            next.appearance.tabLayout = layout
            next.appearance.moveToolbarButtonsWithTabs = docked
            next.appearance.interfaceAnimations = animates
            model.updatePreferences(next)
        }
        func sidebarGeometry() throws -> [CGFloat] {
            let strip = try frame("tab-strip")
            let active = try frame("tab-slot-" + pageID)
            let neighbor = try frame("tab-slot-" + neighborID)
            return [strip.minY, strip.maxY, active.midY, neighbor.midY]
        }
        func checkGlide(_ samples: [[CGFloat]], from start: [CGFloat], to end: [CGFloat],
                        label: String, animated: Bool) throws {
            for i in start.indices {
                let span = end[i] - start[i]
                try require(abs(span) > 15, "Replay requires a visibly displaced sidebar element")
                let progress = ([start] + samples + [end]).map { ($0[i] - start[i]) / span }
                let intermediate = progress.filter { (0.09...0.91).contains($0) }
                let distinct = Set(intermediate.map { Int(($0 * 100).rounded()) }).count
                let jump = zip(progress, progress.dropFirst()).map { abs($1 - $0) }.max() ?? 0
                print("LAYOUT \(label) part=\(i) \(start[i])→\(end[i]) intermediate=\(distinct) maxStep=\(jump)")
                if CommandLine.arguments.contains("--require-glide") {
                    if animated {
                        try require(distinct >= 3 && jump < 0.60 &&
                                    zip(progress, progress.dropFirst()).allSatisfy { $1 >= $0 - 0.06 },
                                    "\(label) sidebar part \(i) must glide without bounce, not jump: \(progress)")
                    } else {
                        try require(distinct == 0, "Motion disabled must keep sidebar reflow immediate")
                    }
                }
            }
        }
        for layout in [TabLayout.left, .right] {
            setForCalibration(layout, false, false)
            await settle(365)
            let top = try frame("add-tab")
            let unreserved = try sidebarGeometry()
            let address = try frame("search-shell")
            setForCalibration(layout, true, false)
            await settle(160)
            let side = try frame("add-tab")
            let reserved = try sidebarGeometry()
            try require(top != side && (try frame("search-shell")) == address, "Top address must not move during calibration")
            setForCalibration(layout, false, false)
            await settle(120)
            setForCalibration(layout, false, true)
            await settle(80)
            guard let (stream, trace) = try await ToolbarDockReplayPixels.begin(in: browser, top: top, sidebar: side) else {
                throw TestFailure(description: "Existing ScreenCaptureKit access required for isolated replay")
            }
            if CommandLine.arguments.contains("--focus-control") {
                await settle(140)
                browser.makeKeyAndOrderFront(nil)
                await settle(150)
                try require(browser.isKeyWindow, "The focus control must activate only the own browser")
                settings.makeKeyAndOrderFront(nil)
                await settle(170)
                try require(settings.isKeyWindow, "The focus control must restore detached Settings")
                ToolbarDockReplayPixels.profileFocus(trace.drain(), label: "\(layout)")
            }
            for index in 0..<4 {
                await settle(130)
                _ = trace.drain()
                await settle(120)
                try require(NSApp.keyWindow === settings && !browser.isKeyWindow, "Replay must be triggered from real detached Settings")
                let start = ProcessInfo.processInfo.systemUptime
                try click("settings-toolbar-with-tabs", in: settingsHost, window: settings)
                var sidebarFrames: [[CGFloat]] = []
                for _ in 0..<23 {
                    await settle(12)
                    sidebarFrames.append(try sidebarGeometry())
                    try require((try frame("search-shell")) == address, "Address must remain still during sidebar reflow")
                }
                await settle(305)
                try require(model.preferences.appearance.moveToolbarButtonsWithTabs == (index % 2 == 0), "Actual Settings switch click must update its owner")
                try require((try frame("search-shell")) == address && model.activeID == pageID &&
                            model.webView(for: pageID) === web, "One stable URL field and WebKit view must survive the replay")
                let intoSidebar = index % 2 == 0
                let label = "\(layout)-\(index)-glass\(model.preferences.appearance.glassStrength)"
                try ToolbarDockReplayPixels.profile(trace.drain(), start: start, fromTop: intoSidebar, label: label)
                try checkGlide(sidebarFrames, from: intoSidebar ? unreserved : reserved,
                               to: intoSidebar ? reserved : unreserved, label: label,
                               animated: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            }
            try await stream.stopCapture()
        }
        let sentinel = try await web.evaluateJavaScript("document.body.dataset.replay")
        try require(sentinel as? String == "alive", "Calibration and replay must not reload the native page")
        print("PASS: exact optimized app launch, real detached Settings native toggle, stable address and live WebKit")
    }

    @MainActor private static func probe(_ name: String, in view: NSView) -> NSView? {
        if view.identifier?.rawValue == "aer-layout-" + name { return view }
        return view.subviews.lazy.compactMap { probe(name, in: $0) }.first
    }

    @MainActor private static func click(_ name: String, in host: NSView, window: NSWindow) throws {
        guard let view = probe(name, in: host) else { throw TestFailure(description: "Missing AppKit replay target: " + name) }
        let frame = view.convert(view.bounds, to: host)
        let point = host.convert(CGPoint(x: frame.midX, y: frame.midY), to: nil)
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
