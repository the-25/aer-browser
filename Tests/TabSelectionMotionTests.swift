import AppKit
import SwiftUI
import WebKit

@MainActor private struct TabSelectionMotionRoot: View {
    @ObservedObject var model: BrowserModel
    @ObservedObject var drag: TabDragState
    @StateObject private var hover = TabHoverState()
    let animationsDisabled: Bool
    var backdrop: TopTabBackdrop = .standard
    var strongInk = false

    var body: some View {
        TabStrip(model: model, palette: AerPalette(backdrop == .darkWallpaper || backdrop == .darkSite ? .dark : .light, neutral: true),
                 dragState: drag, hoverState: hover, backdrop: backdrop, layout: model.preferences.appearance.tabLayout,
                 strongInk: strongInk)
            .coordinateSpace(name: "aer-tabs")
            .frame(maxHeight: .infinity, alignment: .top)
            .background(backdrop == .darkWallpaper ? Color.red : (backdrop == .darkSite ? Color.black : Color.white))
            .background { TabDragWindowBridge(state: drag, model: model, contentBounds: .zero) }
            .transaction { if animationsDisabled { $0.animation = nil; $0.disablesAnimations = true } }
    }
}

@MainActor private final class TabSelectionMotionWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

@MainActor private final class TabSelectionMotionHost: NSHostingView<TabSelectionMotionRoot> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Catches a selected background that jumps or crossfades, delayed document
/// activation, and accidental movement/replacement of the actual input targets.
/// This light standalone strip does not cover private colors or the OS Reduce
/// Motion preference; the suppression case explicitly disables transactions.
@main struct TabSelectionMotionTests {
    private struct TintSample: CustomStringConvertible {
        let x: CGFloat
        let spread: CGFloat
        let count: Int
        var description: String { "(x=\(x), spread=\(spread), pixels=\(count))" }
    }

    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    try await checkBackdrops()
                    try await checkSiteTitles()
                    try await checkSidebar()
                    try await checkSelection(pinned: false, animationsDisabled: false)
                    try await checkSelection(pinned: true, animationsDisabled: false)
                    try await checkSelection(pinned: false, animationsDisabled: true)
                    print("PASS: selected tint slides through rendered intermediate positions while native targets stay fixed, selection is immediate, rapid clicks finish on the final tab, and disabled transactions settle directly")
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private static func checkBackdrops() async throws {
        let fixture = try await Fixture(pinned: false, animationsDisabled: true)
        defer { fixture.close() }
        let host = fixture.host
        for scheme in [ColorScheme.light, .dark] {
            let backdrop = TopTabBackdrop(site: scheme == .light, wallpaper: scheme == .dark, scheme: scheme)
            host.rootView.backdrop = backdrop
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            let slot = try unique("tab-slot-A", in: host)
            let frame = slot.convert(slot.bounds, to: host)
            guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                throw TestFailure(description: "Cannot capture tab backdrop")
            }
            host.cacheDisplay(in: host.bounds, to: image)
            // Sample below the rim and above the label, then beyond all three tabs.
            let y = Int((host.isFlipped ? frame.minY + 5 : host.bounds.maxY - frame.maxY + 5)
                        * CGFloat(image.pixelsHigh) / host.bounds.height)
            let x = Int(frame.midX * CGFloat(image.pixelsWide) / host.bounds.width)
            guard let active = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                  let row = image.colorAt(x: image.pixelsWide * 7 / 8, y: y)?.usingColorSpace(.sRGB) else {
                throw TestFailure(description: "Cannot sample tab backdrop")
            }
            if scheme == .light {
                try require(row.redComponent < 0.95 && active.redComponent > row.redComponent + 0.05,
                            "White sites need a visible row and lighter selection: \(row), \(active)")
            } else {
                try require(active.redComponent < 0.55 && active.redComponent - active.greenComponent < 0.30,
                            "Red wallpaper must not tint the selection pink: \(active)")
            }
        }
    }

    @MainActor private static func checkSiteTitles() async throws {
        let fixture = try await Fixture(pinned: false, animationsDisabled: true)
        defer { fixture.close() }
        let host = fixture.host
        host.rootView.strongInk = true
        for backdrop in [TopTabBackdrop.lightSite, .darkSite] {
            host.rootView.backdrop = backdrop
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            for id in ["A", "B"] {
                // Crop to the active or inactive title, excluding the favicon and close button.
                let title = try unique("tab-title-" + id, in: host)
                let rect = title.convert(title.bounds, to: host).integral
                guard let image = host.bitmapImageRepForCachingDisplay(in: rect) else {
                    throw TestFailure(description: "Cannot capture tab title \(id)")
                }
                host.cacheDisplay(in: rect, to: image)
                var samples = [CGFloat]()
                for y in 0..<image.pixelsHigh {
                    for x in 0..<image.pixelsWide {
                        guard let pixel = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                        let value = (pixel.redComponent + pixel.greenComponent + pixel.blueComponent) / 3
                        samples.append(backdrop == .lightSite ? 1 - value : value)
                    }
                }
                // The median represents the background. Sample several stroke interiors
                // instead of requiring exact colors on antialiased edges or a single pixel.
                samples.sort()
                try require(samples.count >= 16, "Missing rendered title \(id) on \(backdrop)")
                let ink = samples[samples.count - 4], background = samples[samples.count / 2]
                try require(ink > 0.90 && ink - background > 0.50,
                            "Low title contrast for \(id) on \(backdrop): ink=\(ink), background=\(background)")
            }
        }
    }

    @MainActor private static func checkSidebar() async throws {
        let fixture = try await Fixture(pinned: false, animationsDisabled: false)
        defer { fixture.close() }
        let model = fixture.model
        let host = fixture.host
        fixture.window.setContentSize(NSSize(width: 240, height: 280))
        func rect(_ name: String) throws -> CGRect {
            host.layoutSubtreeIfNeeded()
            let view = try unique(name, in: host)
            return view.convert(view.bounds, to: host)
        }
        for layout in [TabLayout.left, .right] {
            var prefs = model.preferences
            prefs.appearance.tabLayout = layout
            prefs.appearance.showTabNumbers = true
            prefs.appearance.interfaceAnimations = layout == .left
            model.updatePreferences(prefs)
            try await Task.sleep(for: .milliseconds(300))
            let id = layout == .left ? "C" : "A"
            let start = try rect("tab-selection")
            let target = try rect("tab-slot-" + id)
            try require(abs(start.midY - target.midY) > 40, "Sidebar needs separate start and end rows")
            try await click(try fixture.selectTarget(id), window: fixture.window)
            try checkActive(id, fixture: fixture)
            var positions = [CGFloat]()
            for _ in 0..<20 {
                try await Task.sleep(for: .milliseconds(12))
                positions.append(try rect("tab-selection").midY)
            }
            let middle = positions.filter { abs($0 - start.midY) > 1 && abs($0 - target.midY) > 1 }
            let end = try rect("tab-selection")
            let stable = try rect("tab-slot-" + id)
            try require(abs(end.midY - target.midY) < 1 && stable == target &&
                        (middle.isEmpty == (layout == .right || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)),
                        "Sidebar selection must respect motion without moving the target: \(positions), \(target)")
        }
        let icon = try rect("tab-icon-A")
        model.commandKeyDown = true
        try await Task.sleep(for: .milliseconds(100))
        try require(findAll("tab-number-A", in: host).isEmpty, "Brief Command chords must not flash numbers")
        try await Task.sleep(for: .milliseconds(450))
        let badge = try rect("tab-number-A")
        let current = try rect("tab-icon-A")
        try require(current == icon && !badge.contains(CGPoint(x: icon.midX, y: icon.midY)),
                    "Shortcut hints must leave the site icon in place and its center visible: \(badge), \(icon)")
        model.commandKeyDown = false
        try await Task.sleep(for: .milliseconds(80))
        try require(findAll("tab-number-A", in: host).isEmpty, "Release should hide shortcut hints")
        print("PASS: sidebar selection motion, disabled animation, stable icons and delayed Command hints")
    }

    @MainActor private static func checkSelection(pinned: Bool, animationsDisabled: Bool) async throws {
        let fixture = try await Fixture(pinned: pinned, animationsDisabled: animationsDisabled)
        defer { fixture.close() }
        let targets = try NativeTargets(in: fixture.host, pinned: pinned)
        func dividers() -> [String] {
            ["A", "B", "C"].filter { !findAll("tab-divider-" + $0, in: fixture.host).isEmpty }
        }
        try require(dividers() == (pinned ? [] : ["B"]), "Only ordinary background tabs B and C share a divider")
        let initial = try tint(in: fixture.host, band: targets.band, capture: "before-\(pinned)-\(animationsDisabled)")
        let initialSlot = try unique("tab-slot-A", in: fixture.host)
        let paintOffset = initial.x - initialSlot.convert(initialSlot.bounds, to: fixture.host).midX
        try await click(try fixture.selectTarget("C"), window: fixture.window)
        // The delivery barrier is the first opportunity after native input.
        // Waiting for decoration must never delay the selected document.
        try checkActive("C", fixture: fixture)
        try targets.check(in: fixture.host)
        var samples = [try tint(in: fixture.host, band: targets.band)]
        for index in 0..<9 {
            try await Task.sleep(for: .milliseconds(10))
            samples.append(try tint(in: fixture.host, band: targets.band,
                                    capture: index == 2 ? "during-\(pinned)-\(animationsDisabled)" : nil))
            try targets.check(in: fixture.host)
            try checkActive("C", fixture: fixture)
        }
        try await Task.sleep(for: .milliseconds(220))
        let settled = try tint(in: fixture.host, band: targets.band, capture: "after-\(pinned)-\(animationsDisabled)")
        try require(settled.x - initial.x > (pinned ? 45 : 250),
                    "Selecting C must move the rendered selected tint from A to C: initial=\(initial), settled=\(settled)")
        print("SELECTION PIXELS: pinned=\(pinned) animationsDisabled=\(animationsDisabled) initial=\(initial) samples=\(samples) settled=\(settled)")
        if animationsDisabled {
            try require(samples.allSatisfy { abs($0.x - settled.x) < 2 },
                        "Disabling animation transactions must settle the selected tint immediately: \(samples), settled=\(settled)")
        } else {
            let clearance: CGFloat = pinned ? 3 : 8
            let compactSpread = max(initial.spread, settled.spread) * 1.25 + 2
            try require(samples.contains { $0.x > initial.x + clearance && $0.x < settled.x - clearance && $0.spread < compactSpread },
                        "Selecting C must slide one compact visible highlight through an intermediate position instead of jumping or crossfading: initial=\(initial), samples=\(samples), settled=\(settled)")
        }
        try targets.check(in: fixture.host)

        // Reverse before the first animation can settle, then redirect again.
        // Each page must become active at its own native input barrier.
        try await click(try fixture.selectTarget("A"), window: fixture.window)
        try checkActive("A", fixture: fixture)
        try targets.check(in: fixture.host)
        try await click(try fixture.selectTarget("B"), window: fixture.window)
        try checkActive("B", fixture: fixture)
        try targets.check(in: fixture.host)
        try await Task.sleep(for: .milliseconds(300))
        let final = try tint(in: fixture.host, band: targets.band, capture: "rapid-final-\(pinned)-\(animationsDisabled)")
        try require(dividers().isEmpty, "No divider should touch selected B or follow the last tab")
        let bSlot = try unique("tab-slot-B", in: fixture.host)
        let bFrame = bSlot.convert(bSlot.bounds, to: fixture.host)
        try require(abs(final.x - (bFrame.midX + paintOffset)) < 2,
                    "Rapid C→A→B input must leave one selected tint centered on B: pixels=\(final), B slot=\(bFrame)")
        try checkActive("B", fixture: fixture)
        try targets.check(in: fixture.host)
    }

    @MainActor private static func checkActive(_ id: String, fixture: Fixture) throws {
        try require(fixture.model.activeID == id && fixture.model.activeTabID == id && fixture.model.activePage?.id == id && fixture.model.pageResourceState(id) == .loaded,
                    "Native tab input must select and prepare document \(id) before the motion settles; active=\(fixture.model.activeID), liveCount=\(fixture.model.livePageCount)")
    }

    @MainActor private struct NativeTargets {
        struct Target {
            let name: String
            let view: NSView
            let frame: CGRect
            let bounds: CGRect
            let scroll: NSScrollView?
        }
        let targets: [Target]
        let band: CGRect

        init(in host: NSView, pinned: Bool) throws {
            var names: [String] = []
            for id in ["A", "B", "C"] {
                names.append("tab-slot-" + id)
                if pinned {
                    names.append("pinned-" + id)
                } else {
                    names.append("tab-select-" + id)
                    names.append("tab-close-" + id)
                }
            }
            targets = try names.map { name in
                let view = try TabSelectionMotionTests.unique(name, in: host)
                return Target(name: name, view: view, frame: view.convert(view.bounds, to: host), bounds: view.bounds, scroll: view.enclosingScrollView)
            }
            let slot = try TabSelectionMotionTests.unique("tab-slot-A", in: host)
            band = slot.convert(slot.bounds, to: host)
        }

        func check(in host: NSView) throws {
            host.layoutSubtreeIfNeeded()
            for target in targets {
                let view = try TabSelectionMotionTests.unique(target.name, in: host)
                let frame = view.convert(view.bounds, to: host)
                try require(view === target.view && view.enclosingScrollView === target.scroll &&
                            same(frame, target.frame) && same(view.bounds, target.bounds),
                            "Selection decoration must keep the native \(target.name) identity, scroll viewport and bounds fixed: before=\(target.frame), now=\(frame)")
            }
        }

        private func same(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
            abs(lhs.minX - rhs.minX) < 0.5 && abs(lhs.minY - rhs.minY) < 0.5 &&
            abs(lhs.width - rhs.width) < 0.5 && abs(lhs.height - rhs.height) < 0.5
        }
    }

    /// Read only the selected pale sage paint in a top band that contains no
    /// favicon, title, or close icon. Neither production animation state nor
    /// tab-width calculations supply the expected intermediate position.
    @MainActor private static func tint(in host: NSView, band: CGRect, capture: String? = nil) throws -> TintSample {
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw TestFailure(description: "Cannot allocate selection bitmap") }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        if let capture, let png = bitmap.representation(using: .png, properties: [:]) {
            let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/tests")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try png.write(to: directory.appendingPathComponent("tab-selection-" + capture + ".png"))
        }
        guard let image = bitmap.cgImage else { throw TestFailure(description: "Cannot read selected tint pixels") }
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue) else {
                throw TestFailure(description: "Cannot decode selected tint pixels")
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        let scaleY = CGFloat(height) / host.bounds.height
        let top = host.isFlipped ? band.minY - host.bounds.minY : host.bounds.maxY - band.maxY
        let first = max(0, Int((top + 2) * scaleY))
        let last = min(height, Int((top + 6) * scaleY))
        // The cached CGImage can expose either native bitmap row direction.
        // Its mirrored band is blank white in this 70pt standalone host.
        var rows = Set(first..<last)
        for row in first..<last { rows.insert(height - row - 1) }
        var totalX = 0.0, totalXX = 0.0, count = 0
        // There is no empty tail anymore. At least one slot center is outside
        // the moving selection, including when the fixture contains only pins.
        let centers = try ["A", "B", "C"].map { id in
            let slot = try unique("tab-slot-" + id, in: host)
            return Int(slot.convert(slot.bounds, to: host).midX * CGFloat(width) / host.bounds.width)
        }
        for y in rows {
            let rowFill = centers.map { Int(pixels[(y * width + $0) * 4]) }.max() ?? 0
            for x in 0..<width {
                let offset = (y * width + x) * 4
                let r = Int(pixels[offset]), g = Int(pixels[offset + 1]), b = Int(pixels[offset + 2])
                // Exclude the row itself, white margins, and darker ink/edge.
                if abs(r - g) <= 2 && abs(r - b) <= 2 && (7...24).contains(rowFill - r) {
                    totalX += Double(x); totalXX += Double(x * x); count += 1
                }
            }
        }
        try require(count > 40, "The neutral selected tint must be visible against its rendered tab row; pixels=\(count), band=\(band), image=\(width)x\(height)")
        let mean = totalX / Double(count)
        let scaleX = host.bounds.width / CGFloat(width)
        return TintSample(x: CGFloat(mean) * scaleX + host.bounds.minX,
                          spread: CGFloat(sqrt(max(0, totalXX / Double(count) - mean * mean))) * scaleX,
                          count: count)
    }

    @MainActor private static func unique(_ name: String, in view: NSView) throws -> NSView {
        let views = findAll(name, in: view)
        try require(views.count == 1, "Expected one native \(name) target, found \(views.count)")
        return views[0]
    }

    @MainActor private static func findAll(_ name: String, in view: NSView) -> [NSView] {
        let own = view.identifier?.rawValue == "aer-layout-" + name ? [view] : []
        return own + view.subviews.flatMap { findAll(name, in: $0) }
    }

    @MainActor private static func click(_ view: NSView, window: NSWindow) async throws {
        let point = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        let ticket = Int(ProcessInfo.processInfo.systemUptime * 1_000_000)
        var delivered = false
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0),
              let barrier = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil, subtype: 0, data1: ticket, data2: 0),
              let monitor = NSEvent.addLocalMonitorForEvents(matching: .applicationDefined, handler: { event in
                  if event.data1 == ticket { delivered = true; return nil }
                  return event
              }) else { throw TestFailure(description: "Cannot create queued native selection input") }
        defer { NSEvent.removeMonitor(monitor) }
        NSApp.postEvent(down, atStart: false)
        NSApp.postEvent(up, atStart: false)
        NSApp.postEvent(barrier, atStart: false)
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        while !delivered && ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(for: .milliseconds(2)) }
        try require(delivered, "Native selection input must reach its delivery barrier")
    }

    @MainActor private final class Fixture {
        let folder: URL
        let model: BrowserModel
        let drag = TabDragState()
        let host: TabSelectionMotionHost
        let window: TabSelectionMotionWindow
        let pinned: Bool

        init(pinned: Bool, animationsDisabled: Bool) async throws {
            self.pinned = pinned
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-tab-selection-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("fixture.sqlite3")), websiteDataStore: .nonPersistent())
            await model.restore()
            model.pages = ["A", "B", "C"].map { PageRecord(id: $0, title: "Page " + $0, url: "about:blank", pinned: pinned) }
            model.activeID = "A"
            host = TabSelectionMotionHost(rootView: TabSelectionMotionRoot(model: model, drag: drag, animationsDisabled: animationsDisabled))
            window = TabSelectionMotionWindow(contentRect: CGRect(x: 150, y: 150, width: 900, height: 70), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            try await Task.sleep(for: .milliseconds(240))
            host.layoutSubtreeIfNeeded()
        }

        func selectTarget(_ id: String) throws -> NSView { try TabSelectionMotionTests.unique((pinned ? "pinned-" : "tab-select-") + id, in: host) }

        func close() {
            model.shutdown()
            window.contentView = nil
            window.close()
            try? FileManager.default.removeItem(at: folder)
        }
    }
}
