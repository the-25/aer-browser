import AppKit
import CoreGraphics
import SwiftUI
import WebKit

@MainActor private final class UnifiedMotionWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

// AppKit's bitmap cache omits the root's composited glass layers. Keep the
// whole browser mounted for identity and accessibility assertions, but measure
// the production TabStrip itself in a real, visible, non-glass drawing surface.
@MainActor private struct UnifiedMotionStrip: View {
    @ObservedObject var model: BrowserModel
    @StateObject private var drag = TabDragState()
    @StateObject private var hover = TabHoverState()
    var body: some View {
        TabStrip(model: model, palette: AerPalette(.light, neutral: true), dragState: drag, hoverState: hover)
            .coordinateSpace(name: "aer-tabs")
            .frame(maxHeight: .infinity, alignment: .top)
            .background(Color.white)
    }
}

@main struct UnifiedTabRowTests {
    @MainActor private static func markerX(_ host: NSView) throws -> CGFloat {
        try markerPositions(host).moving
    }

    @MainActor private static func markerPositions(_ host: NSView) throws -> (moving: CGFloat, neighbor: CGFloat?) {
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw TestFailure(description: "No bitmap") }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let whole = bitmap.cgImage else { throw TestFailure(description: "No image") }
        let barHeight = min(110.0, host.bounds.height) * CGFloat(whole.height) / host.bounds.height
        guard let image = whole.cropping(to: CGRect(x: 0, y: 0, width: whole.width, height: Int(barHeight))) else {
            throw TestFailure(description: "No rendered tab strip")
        }
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else {
                throw TestFailure(description: "No image context")
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        var sum = 0.0, count = 0, left = width, right = 0
        var neighborSum = 0.0, neighborCount = 0
        for y in stride(from: 0, to: height, by: 4) { for x in stride(from: 0, to: width, by: 4) {
            let i = (y * width + x) * 4
            if pixels[i] > 180 && pixels[i+1] < 100 && pixels[i+2] > 180 { sum += Double(x); count += 1; left = min(left, x); right = max(right, x) }
            if pixels[i] < 100 && pixels[i+1] > 180 && pixels[i+2] > 180 { neighborSum += Double(x); neighborCount += 1 }
        } }
        if count <= 2, let png = bitmap.representation(using: .png, properties: [:]) {
            try png.write(to: URL(fileURLWithPath: ".build/tests/unified-row-missing-marker.png"))
        }
        try require(count > 2, "Magenta marker not visible in the rendered tab strip (magenta=\(count), cyan=\(neighborCount))")
        try require(CGFloat(right - left) * host.bounds.width / CGFloat(width) < 45, "A duplicate or trail must not remain elsewhere in the row")
        let scale = host.bounds.width / CGFloat(width)
        return (CGFloat(sum / Double(count)) * scale,
                neighborCount > 2 ? CGFloat(neighborSum / Double(neighborCount)) * scale : nil)
    }

    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: folder) }
                let model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("test.sqlite3")), websiteDataStore: .nonPersistent())
                await model.restore()
                model.pages = (0..<4).map { PageRecord(id: "pin-\($0)", title: "Pinned", url: "about:blank", pinned: true) }
                    + (0..<10).map { PageRecord(id: "page-\($0)", title: "Page", url: "about:blank") }
                model.activeID = "page-0"
                let host = NSHostingView(rootView: BrowserRootView(model: model))
                let window = UnifiedMotionWindow(contentRect: NSRect(x: -10000, y: -10000, width: 700, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
                window.contentView = host
                window.orderBack(nil)
                let pixelsHost = NSHostingView(rootView: UnifiedMotionStrip(model: model))
                let pixelsWindow = UnifiedMotionWindow(contentRect: NSRect(x: 150, y: 150, width: 700, height: 70),
                                                      styleMask: [.borderless], backing: .buffered, defer: false)
                pixelsWindow.contentView = pixelsHost
                pixelsWindow.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                defer {
                    pixelsWindow.orderOut(nil); pixelsWindow.contentView = nil
                    window.orderOut(nil); window.contentView = nil; model.shutdown()
                }
                try? await Task.sleep(for: .milliseconds(300))
                host.layoutSubtreeIfNeeded()
                @MainActor func find(_ name: String, _ view: NSView) -> NSView? {
                    if view.identifier?.rawValue == "aer-layout-" + name || view.identifier?.rawValue == name { return view }
                    for child in view.subviews { if let found = find(name, child) { return found } }
                    return nil
                }
                guard let pin = find("pinned-pin-0", host), let active = find("tab-select-page-0", host) else {
                    throw TestFailure(description: "Pinned and active tabs must be visible")
                }
                try require(pin.enclosingScrollView == nil && active.enclosingScrollView == nil,
                            "The tab row must not scroll")
                try require(find("aer-pinned-tabs-resize", host) == nil, "The old divider must be absent")
                try require(find("tab-overflow", host) == nil, "Fourteen tabs must fit in a 700-point window")
                try require(find("tab-select-page-9", host) != nil, "All fourteen tabs should remain visible after compression")
                let marker = NSImage(size: NSSize(width: 16, height: 16))
                marker.lockFocus(); NSColor.magenta.setFill(); NSRect(x: 0, y: 0, width: 16, height: 16).fill(); marker.unlockFocus()
                model.pageIcons["page-8"] = marker
                let neighborMarker = NSImage(size: NSSize(width: 16, height: 16))
                neighborMarker.lockFocus(); NSColor.cyan.setFill(); NSRect(x: 0, y: 0, width: 16, height: 16).fill(); neighborMarker.unlockFocus()
                model.pageIcons["page-1"] = neighborMarker
                try? await Task.sleep(for: .milliseconds(100))
                let before = try markerPositions(pixelsHost)
                let beforeX = before.moving
                model.togglePagePin("page-8")
                let motionStarted = ProcessInfo.processInfo.systemUptime
                var positions: [CGFloat] = []
                var timestamps: [Double] = []
                var neighborPositions: [CGFloat] = []
                for _ in 0..<16 {
                    try? await Task.sleep(for: .milliseconds(16))
                    let sample = try markerPositions(pixelsHost)
                    positions.append(sample.moving)
                    if let neighbor = sample.neighbor { neighborPositions.append(neighbor) }
                    timestamps.append(ProcessInfo.processInfo.systemUptime - motionStarted)
                }
                try? await Task.sleep(for: .milliseconds(180))
                let after = try markerPositions(pixelsHost)
                let afterX = after.moving
                if let first = before.neighbor, let final = after.neighbor {
                    print("NEIGHBOR MOTION: before=\(first), frames=\(neighborPositions), after=\(final)")
                    try require(final - first > 15, "Neighbor fixture must move to make room")
                    try require(neighborPositions.filter { $0 > first + 2 && $0 < final - 2 }.count >= 2,
                                "Neighboring tabs must also move through intermediate positions during pinning")
                } else { throw TestFailure(description: "Neighbor marker must stay visible") }
                print("PIN MOTION: before=\(beforeX), frames=\(positions), times=\(timestamps), after=\(afterX)")
                try require(beforeX - afterX > 80, "The fixture needs a visibly long pin transition")
                let intermediate = positions.filter { $0 < beforeX - 10 && $0 > afterX + 10 }
                try require(intermediate.count >= 3, "Pinning must draw several intermediate positions, not jump")
                try require(zip(positions, positions.dropFirst()).allSatisfy { $1 <= $0 + 8 },
                            "Pinning must not reverse direction or briefly duplicate the icon")
                model.togglePagePin("page-8")
                var returnPositions: [CGFloat] = []
                for _ in 0..<12 {
                    try? await Task.sleep(for: .milliseconds(16))
                    returnPositions.append(try markerX(pixelsHost))
                }
                try? await Task.sleep(for: .milliseconds(100))
                let returnX = try markerX(pixelsHost)
                print("UNPIN MOTION: frames=\(returnPositions), after=\(returnX)")
                try require(returnPositions.filter { $0 > afterX + 10 && $0 < returnX - 10 }.count >= 3,
                            "Unpinning must draw several intermediate positions")
                try require(zip(returnPositions, returnPositions.dropFirst()).allSatisfy { $1 >= $0 - 8 },
                            "Unpinning must not reverse direction or briefly duplicate the icon")
                let activePage = model.webView(for: "page-0")
                let originalSlot = find("tab-slot-page-0", host)
                let originalButton = find("tab-select-page-0", host)
                model.togglePagePin("page-0")
                try? await Task.sleep(for: .milliseconds(30))
                host.layoutSubtreeIfNeeded()
                try require(find("tab-slot-page-0", host) === originalSlot && find("pinned-page-0", host) === originalButton,
                            "Pinning must move the same slot and native button instead of replacing it with a flying copy")
                try require(find("pane-landing-page-0", host) == nil, "Pinning must not need a detached overlay")
                try require(find("pinned-page-0", host) != nil && find("tab-select-page-0", host) == nil,
                            "Pinning must immediately replace the original control with a single pinned control")
                try require(model.activeID == "page-0" && model.webView(for: "page-0") === activePage,
                            "Pin animation must not change or recreate the current page")
                try? await Task.sleep(for: .milliseconds(400))
                host.layoutSubtreeIfNeeded()
                try require(find("pane-landing-page-0", host) == nil, "Pin animation must finish")
                model.togglePagePin("page-0")
                try? await Task.sleep(for: .milliseconds(30))
                host.layoutSubtreeIfNeeded()
                try require(find("tab-slot-page-0", host) === originalSlot && find("tab-select-page-0", host) === originalButton,
                            "Unpinning must return the same slot and native button")
                model.togglePagePin("page-0")
                model.togglePagePin("page-0")
                try? await Task.sleep(for: .milliseconds(400))
                host.layoutSubtreeIfNeeded()
                try require(find("pane-landing-page-0", host) == nil && find("tab-select-page-0", host) != nil,
                            "Rapid pin changes must settle on one correct control without a stuck overlay")
                try require(model.webView(for: "page-0") === activePage, "Rapid pin changes must retain the current page")
                model.pages += (10..<45).map { PageRecord(id: "page-\($0)", title: "Page", url: "about:blank") }
                try? await Task.sleep(for: .milliseconds(200))
                host.layoutSubtreeIfNeeded()
                try require(find("tab-overflow", host) != nil, "Excess tabs need a visible list button")
                model.activateTab("page-44")
                try? await Task.sleep(for: .milliseconds(200))
                host.layoutSubtreeIfNeeded()
                try require(find("tab-select-page-44", host) != nil, "An activated hidden tab must appear in the row")
                model.pages = (0..<6).map { PageRecord(id: "fresh-\($0)", title: "Page", url: "about:blank") }
                model.activeID = "fresh-0"
                model.pageIcons["fresh-4"] = marker
                try? await Task.sleep(for: .milliseconds(300))
                host.layoutSubtreeIfNeeded()
                let freshStart = try markerX(pixelsHost)
                model.togglePagePin("fresh-4")
                var firstPinFrames: [CGFloat] = []
                for _ in 0..<14 {
                    try? await Task.sleep(for: .milliseconds(16))
                    firstPinFrames.append(try markerX(pixelsHost))
                }
                try? await Task.sleep(for: .milliseconds(100))
                let freshEnd = try markerX(pixelsHost)
                print("FIRST PIN: before=\(freshStart), frames=\(firstPinFrames), after=\(freshEnd)")
                try require(freshStart - freshEnd > 80, "First pin fixture must move across the row")
                try require(firstPinFrames.filter { $0 < freshStart - 10 && $0 > freshEnd + 10 }.count >= 3,
                            "The first pinned tab must also move through intermediate positions")
                try require(zip(firstPinFrames, firstPinFrames.dropFirst()).allSatisfy { $1 <= $0 + 8 },
                            "The first pin must not jump backwards or leave another icon")
                print("PASS: tabs compress without scrolling, pin transitions keep one moving icon, excess tabs remain accessible")
                exit(EXIT_SUCCESS)
            } catch { reportTestFailure(error) }
        }
        app.run()
    }
}
