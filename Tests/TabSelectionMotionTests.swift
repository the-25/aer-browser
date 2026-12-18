import AppKit
import SwiftUI
import WebKit

@MainActor private struct TabSelectionMotionRoot: View {
    @ObservedObject var model: BrowserModel
    @ObservedObject var drag: TabDragState
    @StateObject private var hover = TabHoverState()
    let animationsDisabled: Bool

    var body: some View {
        TabStrip(model: model, palette: AerPalette(.light), dragState: drag, hoverState: hover)
            .coordinateSpace(name: "aer-tabs")
            .frame(maxHeight: .infinity, alignment: .top)
            .background(Color.white)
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

    @MainActor private static func checkSelection(pinned: Bool, animationsDisabled: Bool) async throws {
        let fixture = try await Fixture(pinned: pinned, animationsDisabled: animationsDisabled)
        defer { fixture.close() }
        let targets = try NativeTargets(in: fixture.host, pinned: pinned)
        var reference: FillReference?
        let initial = try tint(in: fixture.host, band: targets.band, reference: &reference, capture: "before-\(pinned)-\(animationsDisabled)")
        let initialSlot = try unique("tab-slot-A", in: fixture.host)
        let aMidX = initialSlot.convert(initialSlot.bounds, to: fixture.host).midX
        try require(abs(initial.x - aMidX) < 2, "Initial selection must be centered on A: pixels=\(initial), expected=\(aMidX)")
        try await click(try fixture.selectTarget("C"), window: fixture.window)
        // The delivery barrier is the first opportunity after native input.
        // Waiting for decoration must never delay the selected document.
        try checkActive("C", fixture: fixture)
        try targets.check(in: fixture.host)
        var samples = [try tint(in: fixture.host, band: targets.band, reference: &reference)]
        for index in 0..<9 {
            try await Task.sleep(for: .milliseconds(10))
            samples.append(try tint(in: fixture.host, band: targets.band, reference: &reference,
                                    capture: index == 2 ? "during-\(pinned)-\(animationsDisabled)" : nil))
            try targets.check(in: fixture.host)
            try checkActive("C", fixture: fixture)
        }
        try await Task.sleep(for: .milliseconds(220))
        let settled = try tint(in: fixture.host, band: targets.band, reference: &reference, capture: "after-\(pinned)-\(animationsDisabled)")
        try require(settled.x - initial.x > (pinned ? 45 : 250),
                    "Selecting C must move the rendered selected tint from A to C: initial=\(initial), settled=\(settled)")
        let cSlot = try unique("tab-slot-C", in: fixture.host)
        let cMidX = cSlot.convert(cSlot.bounds, to: fixture.host).midX
        try require(abs(settled.x - cMidX) < 2, "Settled selection must be centered on C: pixels=\(settled), expected=\(cMidX)")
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
        let final = try tint(in: fixture.host, band: targets.band, reference: &reference, capture: "rapid-final-\(pinned)-\(animationsDisabled)")
        let bSlot = try unique("tab-slot-B", in: fixture.host)
        let bFrame = bSlot.convert(bSlot.bounds, to: fixture.host)
        try require(abs(final.x - bFrame.midX) < 2,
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

    /// Calibrate once from the first rendered frame, not from production color
    /// or motion state. This light fixture has empty trailing row space; the
    /// upper band of a slot has no text, icon, divider or close button.
    private struct FillReference {
        let rows: Range<Int>
        let maximumLightness: Double // Upper cutoff; darker selected/stroke pixels are included.
    }

    @MainActor private static func tint(in host: NSView, band: CGRect, reference: inout FillReference?,
                                       capture: String? = nil) throws -> TintSample {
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
        let scaleX = CGFloat(width) / host.bounds.width
        func lightness(x: Int, y: Int) -> Double {
            let i = (y * width + x) * 4
            return (Double(pixels[i]) + 2 * Double(pixels[i + 1]) + Double(pixels[i + 2])) / 4
        }
        if reference == nil {
            // A starts selected. Compare its flat interior with the bare row,
            // trying both CGImage row orders (the other band is white canvas).
            let selectedX = Int((band.midX - host.bounds.minX) * scaleX)
            let bareX = width * 9 / 10
            let bands = [first..<last, (height - last)..<(height - first)]
            for rows in bands where !rows.isEmpty {
                let y = (rows.lowerBound + rows.upperBound) / 2
                let background = lightness(x: bareX, y: y)
                let contrast = background - lightness(x: selectedX, y: y)
                guard contrast >= 8 else { continue }
                // Hover is about half the strength of selection. Only count
                // near-full fill (or its darker outline), not hover/crossfades.
                reference = FillReference(rows: rows, maximumLightness: background - 0.8 * contrast)
                break
            }
        }
        guard let fill = reference else {
            throw TestFailure(description: "No visibly contrasting selected fill on A in its empty upper band: slot=\(band), image=\(width)x\(height)")
        }
        var totalX = 0.0, totalXX = 0.0, count = 0
        for y in fill.rows {
            for x in 0..<width where lightness(x: x, y: y) <= fill.maximumLightness {
                totalX += Double(x); totalXX += Double(x * x); count += 1
            }
        }
        let coverage = Double(count) / (band.width * scaleX * CGFloat(fill.rows.count))
        try require(coverage >= 0.75 && coverage <= 1.10,
                    "Expected one slot's worth of selected fill in its empty top band: coverage=\(coverage), pixels=\(count), slot=\(band)")
        let mean = totalX / Double(count)
        return TintSample(x: (CGFloat(mean) + 0.5) / scaleX + host.bounds.minX,
                          spread: CGFloat(sqrt(max(0, totalXX / Double(count) - mean * mean))) / scaleX,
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
