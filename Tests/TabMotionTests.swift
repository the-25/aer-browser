import AppKit
import SwiftUI
import WebKit

@MainActor private struct TabMotionRoot: View {
    @ObservedObject var model: BrowserModel
    @ObservedObject var drag: TabDragState
    @StateObject private var hover = TabHoverState()
    let animationsDisabled: Bool

    var body: some View {
        TabStrip(model: model, palette: AerPalette(.light), dragState: drag, hoverState: hover)
            .coordinateSpace(name: "aer-tabs")
            .frame(maxHeight: .infinity, alignment: .top)
            .background(Color.white)
            // Production tab activation owns down/up through this bridge,
            // rather than the competing SwiftUI Button tracking path.
            .background { TabDragWindowBridge(state: drag, model: model, contentBounds: .zero) }
            .transaction { if animationsDisabled { $0.animation = nil; $0.disablesAnimations = true } }
    }
}

@MainActor private final class TabMotionWindow: NSWindow {
    var forwardedDowns = 0
    override var canBecomeKey: Bool { true }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown { forwardedDowns += 1 }
        super.sendEvent(event)
    }
}

@MainActor private final class TabMotionHost: NSHostingView<TabMotionRoot> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Breaks if ordinary close jumps surviving tabs to their destination, or if
/// animating the row retains a removed native pin/select control.
@main struct TabMotionTests {
    private struct SettledTargets {
        let label: CGRect
        let close: CGRect
    }

    private struct MovingMarker {
        let point: NSPoint
        let elapsed: TimeInterval
    }

    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    if !CommandLine.arguments.contains("--teardown-only") {
                        let settled = try await checkRenderedClose(animationsDisabled: false)
                        _ = try await checkRenderedClose(animationsDisabled: true)
                        _ = try await checkRenderedClose(animationsDisabled: false, overflowingPins: true)
                        try await checkMovingClick(settledLabel: settled.label)
                        try await checkMovingClose(settledClose: settled.close)
                        try await checkMovingClose(settledClose: settled.close, activateDuringMotion: true)
                        try await checkStaleFinalClose(settledClose: settled.close)
                        try await checkMovingDrag(settledLabel: settled.label)
                    }
                    try await checkPinTeardown()
                    print("PASS: ordinary close visibly moves surviving pixels; moving labels, native close buttons and drag starts accept input; animation suppression settles directly; pin/unpin removes old native controls and keeps one immediately usable destination")
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private static func checkRenderedClose(animationsDisabled: Bool, overflowingPins: Bool = false) async throws -> SettledTargets {
        // Leave tabs after C so that its trailing edge also moves as the row expands.
        let ids = overflowingPins ? ["A", "B", "C"] : ["A", "B", "C", "D", "E", "F"]
        let fixture = try await Fixture(animationsDisabled: animationsDisabled, ids: ids, overflowingPins: overflowingPins)
        defer { fixture.close() }
        try seedMarker("C", in: fixture)
        try await Task.sleep(for: .milliseconds(80))
        let initial = try markerX(in: fixture.host, capture: "tab-motion-before-\(animationsDisabled)")
        let remainingIDs = fixture.model.pages.map(\.id).filter { $0 != "B" }
        fixture.model.closeTab("B")
        let started = ProcessInfo.processInfo.systemUptime
        var samples: [CGFloat] = []
        var oldControlRetained = false
        for index in 0..<7 {
            try await Task.sleep(for: .milliseconds(12))
            let x = try markerX(in: fixture.host, capture: index == 2 ? "tab-motion-during-\(animationsDisabled)" : nil)
            samples.append(x)
            oldControlRetained = oldControlRetained || !findAll("tab-select-B", in: fixture.host).isEmpty || !findAll("tab-close-B", in: fixture.host).isEmpty
        }
        try await Task.sleep(for: .milliseconds(260))
        let settled = try markerX(in: fixture.host, capture: "tab-motion-after-\(animationsDisabled)")
        try require(initial - settled > (overflowingPins ? 15 : 85), "The visible C favicon must move into the released space, including the compressed crowded row: initial=\(initial), settled=\(settled)")
        try require(!oldControlRetained, "Closing B must remove its actual native label and close control during the motion interval")
        if animationsDisabled {
            try require(samples.allSatisfy { abs($0 - settled) < 2 }, "Disabling animations must settle tab pixels immediately: \(samples), settled=\(settled)")
        } else {
            try require(samples.contains { $0 < initial - 2 && $0 > settled + 2 },
                        "Ordinary close must visibly move C through an intermediate position instead of jumping: initial=\(initial), samples=\(samples), settled=\(settled), sampling=\(ProcessInfo.processInfo.systemUptime - started)s")
        }
        try require(fixture.model.pages.map(\.id) == remainingIDs && fixture.model.activeID == "A",
                    "Closing inactive B must preserve selection and the other tabs")
        print("PIXELS: animationsDisabled=\(animationsDisabled) overflowingPins=\(overflowingPins) initial=\(initial) samples=\(samples) settled=\(settled)")
        guard let label = findAll("tab-select-C", in: fixture.host).first,
              let close = findAll("tab-close-C", in: fixture.host).first else { throw TestFailure(description: "Settled C targets missing") }
        return SettledTargets(label: label.convert(label.bounds, to: nil), close: close.convert(close.bounds, to: nil))
    }

    @MainActor private static func checkMovingClick(settledLabel: CGRect) async throws {
        let fixture = try await Fixture(animationsDisabled: false, ids: ["A", "B1", "B2", "B3", "C"])
        defer { fixture.close() }
        try seedMarker("C", in: fixture)
        try await Task.sleep(for: .milliseconds(80))
        let initial = try markerX(in: fixture.host)
        let target = try await movingMarker(in: fixture, initial: initial, settledMaxX: settledLabel.maxX)
        let forwarded = fixture.window.forwardedDowns
        try await click(at: target.point, window: fixture.window)
        try require(fixture.model.activeID == "C" && fixture.window.forwardedDowns == forwarded,
                    "Clicking visible moving C pixels must activate C through the production bridge; actual=\(fixture.model.activeID), forwarded=\(fixture.window.forwardedDowns - forwarded)")
        print("MOVING CLICK: x=\(target.point.x) finalMaxX=\(settledLabel.maxX) sampled=\(target.elapsed)s")
    }

    @MainActor private static func checkMovingClose(settledClose: CGRect, activateDuringMotion: Bool = false) async throws {
        let fixture = try await Fixture(animationsDisabled: false, ids: ["A", "B1", "B2", "B3", "C"], activeID: activateDuringMotion ? "A" : "C")
        defer { fixture.close() }
        try seedMarker("C", in: fixture)
        try await Task.sleep(for: .milliseconds(80))
        let initial = try markerX(in: fixture.host)
        guard let close = findAll("tab-close-C", in: fixture.host).first else { throw TestFailure(description: "Active C close target missing") }
        let center = close.convert(NSPoint(x: close.bounds.midX, y: close.bounds.midY), to: nil)
        let markerWindowX = fixture.host.convert(NSPoint(x: initial, y: 0), to: nil).x
        let closeOffset = center.x - markerWindowX
        let target: MovingMarker
        if activateDuringMotion {
            let label = try await movingMarker(in: fixture, initial: initial, settledMaxX: settledClose.maxX)
            try await click(at: label.point, window: fixture.window)
            try require(fixture.model.activeID == "C", "Moving C must activate before testing its newly visible close")
            let x = try markerX(in: fixture.host)
            let marker = fixture.host.convert(NSPoint(x: x, y: fixture.host.convert(label.point, from: nil).y), to: nil)
            target = MovingMarker(point: NSPoint(x: marker.x + closeOffset, y: marker.y), elapsed: label.elapsed)
            try require(target.point.x > settledClose.maxX + 8, "Newly visible close must still be outside its settled hit region")
        } else {
            target = try await movingMarker(in: fixture, initial: initial, settledMaxX: settledClose.maxX, offsetX: closeOffset)
        }
        let forwarded = fixture.window.forwardedDowns
        try await click(at: target.point, window: fixture.window)
        try require(!fixture.model.pages.contains { $0.id == "C" } && fixture.model.activeID == "D",
                    "Clicking the rendered moving close button must close active C and select its right neighbor D; pages=\(fixture.model.pages.map(\.id)), active=\(fixture.model.activeID)")
        try require(fixture.window.forwardedDowns == forwarded,
                    "Only the moving close must use presentation capture; settled native controls are covered separately; forwarded=\(fixture.window.forwardedDowns - forwarded)")
        print("MOVING CLOSE: newlyActive=\(activateDuringMotion) x=\(target.point.x) finalMaxX=\(settledClose.maxX) sampled=\(target.elapsed)s")
    }

    @MainActor private static func checkMovingDrag(settledLabel: CGRect) async throws {
        let fixture = try await Fixture(animationsDisabled: false, ids: ["A", "B1", "B2", "B3", "C"])
        defer { fixture.close() }
        try seedMarker("C", in: fixture)
        try await Task.sleep(for: .milliseconds(80))
        let initial = try markerX(in: fixture.host)
        guard let slot = findAll("tab-slot-C", in: fixture.host).first else { throw TestFailure(description: "Initial C slot missing") }
        let markerInset = initial - slot.convert(slot.bounds, to: fixture.host).minX
        let target = try await movingMarker(in: fixture, initial: initial, settledMaxX: settledLabel.maxX)
        let dragged = NSPoint(x: target.point.x + 10, y: target.point.y)
        let down = try mouseEvent(.leftMouseDown, at: target.point, window: fixture.window)
        let move = try mouseEvent(.leftMouseDragged, at: dragged, window: fixture.window)
        let up = try mouseEvent(.leftMouseUp, at: dragged, window: fixture.window)
        let windowNumber = fixture.window.windowNumber
        var released = false
        // Also release if a regression lets native Button tracking consume
        // down and block the queue barrier before the test can inspect it.
        let release = Timer(timeInterval: 0.5, repeats: false) { _ in
            MainActor.assumeIsolated {
                if !released {
                    guard let releaseEvent = NSEvent.mouseEvent(with: .leftMouseUp, location: dragged, modifierFlags: [],
                                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber,
                                                               context: nil, eventNumber: 1, clickCount: 1, pressure: 0) else {
                        reportTestFailure(TestFailure(description: "Cannot create fallback native drag release"))
                    }
                    released = true
                    NSApp.postEvent(releaseEvent, atStart: false)
                }
            }
        }
        RunLoop.main.add(release, forMode: .common)
        RunLoop.main.add(release, forMode: .eventTracking)
        defer {
            release.invalidate()
            if !released { NSApp.postEvent(up, atStart: false) }
        }
        let forwarded = fixture.window.forwardedDowns
        // Queue both before yielding so the animation cannot advance between
        // separate test waits for down and the first dragged event.
        do { try await post([down, move], window: fixture.window) }
        catch {
            do { try await post([up], window: fixture.window); released = true } catch {}
            throw error
        }
        let expectedX = fixture.host.convert(target.point, from: nil).x - markerInset + 10
        let sourceID = fixture.drag.draggingID
        let liftedFrame = fixture.drag.motion.frame
        let forwardedBeforeUp = fixture.window.forwardedDowns - forwarded
        let releasedEarly = released
        // Inspect while held, then release before reporting any failed check.
        try await post([up], window: fixture.window)
        released = true
        try require(!releasedEarly && forwardedBeforeUp == 0,
                    "The bridge must own the moving drag before its release; forwarded=\(forwardedBeforeUp), released=\(releasedEarly)")
        guard sourceID == "C", let frame = liftedFrame else {
            throw TestFailure(description: "Dragging rendered moving C pixels must start the production drag; source=\(String(describing: sourceID))")
        }
        try require(abs(frame.minX - expectedX) <= 8,
                    "A moving tab drag must lift from its rendered slot instead of its final layout; actual=\(frame.minX), expected=\(expectedX), markerInset=\(markerInset)")
        try require(fixture.drag.draggingID == nil && fixture.drag.motion.frame == nil,
                    "The moving-tab drag must finish and clear its lifted presentation on native release")
        print("MOVING DRAG: minX=\(frame.minX) expected=\(expectedX) sampled=\(target.elapsed)s")
    }

    @MainActor private static func checkStaleFinalClose(settledClose: CGRect) async throws {
        let fixture = try await Fixture(animationsDisabled: false, ids: ["A", "B1", "B2", "B3", "C"], activeID: "C")
        defer { fixture.close() }
        try seedMarker("C", in: fixture)
        try await Task.sleep(for: .milliseconds(80))
        let initial = try markerX(in: fixture.host)
        let marker = try await movingMarker(in: fixture, initial: initial, settledMaxX: settledClose.maxX, clearance: 30)
        let target = NSPoint(x: settledClose.midX, y: settledClose.midY)
        let forwarded = fixture.window.forwardedDowns
        try await click(at: target, window: fixture.window)
        try require(fixture.model.pages.map(\.id) == ["A", "C", "D", "E", "F"] && fixture.model.activeID == "C",
                    "A stale final close target must not close visibly distant C; pages=\(fixture.model.pages.map(\.id)), active=\(fixture.model.activeID)")
        try require(fixture.window.forwardedDowns == forwarded,
                    "A stale final close target must be shielded from native button tracking; forwarded=\(fixture.window.forwardedDowns - forwarded)")
        print("STALE FINAL CLOSE: markerX=\(marker.point.x) finalMaxX=\(settledClose.maxX) clickX=\(target.x) sampled=\(marker.elapsed)s")
    }

    @MainActor private static func movingMarker(in fixture: Fixture, initial: CGFloat, settledMaxX: CGFloat,
                                                 offsetX: CGFloat = 0, clearance: CGFloat = 8) async throws -> MovingMarker {
        let started = ProcessInfo.processInfo.systemUptime
        // Replace the removed neighbors on the right in the same layout pass.
        // Equal slot widths keep the sampled icon-to-close offset constant,
        // while C moves to the same second slot measured by checkRenderedClose.
        for id in ["B1", "B2", "B3"] { fixture.model.closeTab(id) }
        fixture.model.pages += ["D", "E", "F"].map { PageRecord(id: $0, title: "Page " + $0, url: "about:blank") }
        for _ in 0..<8 {
            try await Task.sleep(for: .milliseconds(5))
            let x: CGFloat
            do { x = try markerX(in: fixture.host) }
            catch {
                print("MISSING ICON: active=\(fixture.model.activeID), icon=\(String(describing: fixture.model.tabIcon("C")?.size)), dragging=\(String(describing: fixture.drag.draggingID)), landing=\(String(describing: fixture.drag.landing?.page.id))")
                if let data = fixture.model.tabIcon("C")?.tiffRepresentation {
                    try data.write(to: URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/tests/tab-motion-marker-source.tiff"))
                }
                throw error
            }
            guard let label = findAll("tab-select-C", in: fixture.host).first else { throw TestFailure(description: "Moving C label missing") }
            let center = label.convert(NSPoint(x: label.bounds.midX, y: label.bounds.midY), to: nil)
            let point = fixture.host.convert(NSPoint(x: x, y: fixture.host.convert(center, from: nil).y), to: nil)
            let target = NSPoint(x: point.x + offsetX, y: point.y)
            // Discriminate presentation geometry from the final hit region.
            if x < initial - 2 && target.x > settledMaxX + clearance {
                return MovingMarker(point: target, elapsed: ProcessInfo.processInfo.systemUptime - started)
            }
        }
        throw TestFailure(description: "Could not sample moving C pixels outside their settled hit target")
    }

    @MainActor private static func checkPinTeardown() async throws {
        let fixture = try await Fixture(animationsDisabled: false, pins: true)
        defer { fixture.close() }
        guard let pin = findAll("pinned-P", in: fixture.host).first,
              let regular = findAll("tab-select-A", in: fixture.host).first,
              let slot = findAll("tab-slot-P", in: fixture.host).first else {
            throw TestFailure(description: "Pin transition needs the real tab controls")
        }
        let active = fixture.model.activeID
        try seedMarker("P", in: fixture)
        try await Task.sleep(for: .milliseconds(80))
        fixture.model.togglePagePin("P")
        try await Task.sleep(for: .milliseconds(20))
        render(fixture.host)
        try checkUnique("P", pinned: false, host: fixture.host)
        guard let moved = findAll("tab-select-P", in: fixture.host).first else { throw TestFailure(description: "Unpinned destination missing") }
        try require(moved === pin && findAll("tab-slot-P", in: fixture.host).first === slot &&
                    findAll("tab-select-A", in: fixture.host).first === regular,
                    "Pin changes must keep the same native slot and activation button")
        let x = try markerX(in: fixture.host)
        let band = slot.convert(slot.bounds, to: fixture.host)
        let point = fixture.host.convert(NSPoint(x: x, y: band.midY), to: nil)
        try await click(at: point, window: fixture.window)
        try require(fixture.model.activeID == "P", "The visible moving tab must accept a click during unpinning")
        fixture.model.togglePagePin("P")
        try await Task.sleep(for: .milliseconds(20))
        render(fixture.host)
        try checkUnique("P", pinned: true, host: fixture.host)
        try require(findAll("pinned-P", in: fixture.host).first === pin,
                    "Pinning must return the same native button")
        try await Task.sleep(for: .milliseconds(320))
        guard let other = findAll("tab-select-A", in: fixture.host).first else { throw TestFailure(description: "A must remain available during pinning") }
        try await click(other, window: fixture.window)
        try require(fixture.model.activeID == active, "A subsequent click must still activate its document")
        try require(findAll("tab-select-A", in: fixture.host).first === regular &&
                    findAll("pinned-P", in: fixture.host).first === pin,
                    "Repeated pin changes must preserve controls without extra copies")
    }

    @MainActor private static func checkUnique(_ id: String, pinned: Bool, host: NSView) throws {
        let pinCount = findAll("pinned-" + id, in: host).count
        let ordinaryCount = findAll("tab-select-" + id, in: host).count
        let closeCount = findAll("tab-close-" + id, in: host).count
        try require(pinCount == (pinned ? 1 : 0) && ordinaryCount == (pinned ? 0 : 1) && closeCount == (pinned ? 0 : 1),
                    "Pin/unpin must tear down the old representation immediately and keep exactly one destination: id=\(id), pinned=\(pinCount), ordinary=\(ordinaryCount), close=\(closeCount)")
    }

    // Exercise the normal icon lifecycle: an inactive tab starts with its last
    // cached icon, then WebKit reloads the identical icon from our loopback page.
    @MainActor private static func seedMarker(_ id: String, in fixture: Fixture) throws {
        fixture.model.setPageIcon(id, image: markerImage())
        fixture.model.setPageIcon(id, image: nil)
        try require(fixture.model.tabIcon(id) != nil, "The marked URL must have a cached icon before real navigation")
    }

    @MainActor private static func markerImage() -> NSImage {
        let image = NSImage(size: NSSize(width: 16, height: 16))
        image.lockFocus()
        NSColor.magenta.setFill()
        NSRect(x: 0, y: 0, width: 16, height: 16).fill()
        image.unlockFocus()
        return image
    }

    /// Inspect rendered RGBA pixels. Neither drag/layout probes nor production
    /// width calculations provide the expected intermediate or final positions.
    @MainActor private static func markerX(in host: NSView, capture: String? = nil) throws -> CGFloat {
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw TestFailure(description: "Cannot allocate tab motion bitmap") }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        if let capture, let png = bitmap.representation(using: .png, properties: [:]) {
            let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/tests")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try png.write(to: directory.appendingPathComponent(capture + ".png"))
        }
        guard let image = bitmap.cgImage else { throw TestFailure(description: "Cannot read rendered tab pixels") }
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue) else {
                throw TestFailure(description: "Cannot decode rendered tab pixels")
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        var totalX = 0.0, count = 0
        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                if pixels[offset] > 190 && pixels[offset + 1] < 80 && pixels[offset + 2] > 190 {
                    totalX += Double(x); count += 1
                }
            }
        }
        if count <= 30, let png = bitmap.representation(using: .png, properties: [:]) {
            try png.write(to: URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/tests/tab-motion-missing-marker.png"))
        }
        try require(count > 30, "The hand-drawn C favicon must be visible in the rendered bitmap; magenta pixels=\(count)")
        return CGFloat(totalX / Double(count)) * host.bounds.width / CGFloat(width)
    }

    @MainActor private static func findAll(_ name: String, in view: NSView) -> [NSView] {
        let own = view.identifier?.rawValue == "aer-layout-" + name ? [view] : []
        return own + view.subviews.flatMap { findAll(name, in: $0) }
    }

    @MainActor private static func render(_ host: NSView) {
        host.layoutSubtreeIfNeeded()
        if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: bitmap)
        }
    }

    @MainActor private static func click(_ view: NSView, window: TabMotionWindow) async throws {
        let point = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        try await click(at: point, window: window)
    }

    @MainActor private static func click(at point: NSPoint, window: TabMotionWindow) async throws {
        let before = window.forwardedDowns
        try await post([mouseEvent(.leftMouseDown, at: point, window: window),
                        mouseEvent(.leftMouseUp, at: point, window: window)], window: window)
        print("CLICK: windowPoint=\(point) forwarded=\(window.forwardedDowns - before)")
    }

    @MainActor private static func mouseEvent(_ type: NSEvent.EventType, at point: NSPoint,
                                               window: TabMotionWindow) throws -> NSEvent {
        guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
                                             pressure: type == .leftMouseUp ? 0 : 1) else {
            throw TestFailure(description: "Cannot create native tab input \(type.rawValue)")
        }
        return event
    }

    @MainActor private static func post(_ events: [NSEvent], window: TabMotionWindow) async throws {
        let ticket = Int(ProcessInfo.processInfo.systemUptime * 1_000_000)
        var delivered = false
        guard let barrier = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                               context: nil, subtype: 0, data1: ticket, data2: 0),
              let monitor = NSEvent.addLocalMonitorForEvents(matching: .applicationDefined, handler: { event in
                  if event.data1 == ticket { delivered = true; return nil }
                  return event
              }) else { throw TestFailure(description: "Cannot create native input delivery barrier") }
        defer { NSEvent.removeMonitor(monitor) }
        for event in events { NSApp.postEvent(event, atStart: false) }
        NSApp.postEvent(barrier, atStart: false)
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        while !delivered && ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try require(delivered, "Native input queue must deliver its events before their result is checked")
    }

    @MainActor private final class Fixture {
        let folder: URL
        let model: BrowserModel
        let drag = TabDragState()
        let host: TabMotionHost
        let window: TabMotionWindow

        init(animationsDisabled: Bool, pins: Bool = false, ids: [String] = ["A", "B", "C"], activeID: String = "A", overflowingPins: Bool = false) async throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-tab-motion-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("fixture.sqlite3")), websiteDataStore: .nonPersistent())
            await model.restore()
            let pinIDs = overflowingPins ? ["P", "Q"] + (1...14).map { "pin-\($0)" } : (pins ? ["P", "Q"] : [])
            guard let portText = ProcessInfo.processInfo.environment["AER_MOTION_ICON_PORT"],
                  let port = UInt16(portText), port > 0 else { throw TestFailure(description: "Missing loopback motion-icon server port") }
            let markerID = pins ? "P" : "C"
            func fixtureURL(_ id: String) -> String {
                id == markerID ? "http://127.0.0.1:\(port)/motion/\(id)" : "about:blank"
            }
            model.pages = pinIDs.map { PageRecord(id: $0, title: "Pin " + $0, url: fixtureURL($0), pinned: true) }
                + ids.map { PageRecord(id: $0, title: "Page " + $0, url: fixtureURL($0)) }
            model.activeID = activeID
            host = TabMotionHost(rootView: TabMotionRoot(model: model, drag: drag, animationsDisabled: animationsDisabled))
            window = TabMotionWindow(contentRect: CGRect(x: 150, y: 150, width: 900, height: 70), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            try await Task.sleep(for: .milliseconds(240))
            host.layoutSubtreeIfNeeded()
        }

        func close() {
            model.shutdown()
            window.contentView = nil
            window.close()
            try? FileManager.default.removeItem(at: folder)
        }
    }
}
