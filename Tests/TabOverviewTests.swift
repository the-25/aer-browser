import AppKit
import SwiftUI
import WebKit

@main enum TabOverviewTests {
    @MainActor static func main() {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                try await run()
                print("PASS: reversible pinch tracking, full spread without lifting, ordered drag, and Split View")
                application.terminate(nil)
            } catch { reportTestFailure(error) }
        }
        application.run()
    }

    @MainActor static func run() async throws {
        try TabOverviewSplitPreviewTests.run()
        try require(abs(TabOverviewFramePacing.interval(screenHz: 60) - 1.0 / 60) < 0.0001 &&
                    abs(TabOverviewFramePacing.interval(screenHz: 120) - 1.0 / 120) < 0.0001,
                    "Trackpad motion must use the current screen cadence, not a hard-coded 120 Hz rate")
        try require(TabOverviewWallpaperRaster.targetSize(CGSize(width: 2400, height: 1200)) ==
                    CGSize(width: 896, height: 448),
                    "The cached wallpaper must be bounded and preserve its aspect ratio")
        let chrome = [0.9, 0.55, 0.35, 0.16, 0.0].map { p in
            TabOverviewToolbarMotion.visibility(p) * (1 - TabOverviewToolbarMotion.scrim(p))
        }
        try require(chrome[0] == 0 && chrome[4] == 1 &&
                    chrome[1] > 0 && chrome[1] < chrome[2] && chrome[2] < chrome[3],
                    "The upper chrome must start appearing mid-flight, continuously, not just at the handoff")
        for (header, height) in [(56.0, 520.0), (108.0, 820.0)] {
            let band = TabOverviewToolbarMotion.feather(header: header, height: height)
            let edge = header / height
            try require(band.lowerBound < edge && edge < band.upperBound &&
                        abs((band.lowerBound + band.upperBound) / 2 - edge) < 0.0001 &&
                        (band.upperBound - band.lowerBound) * height >= 26,
                        "The toolbar boundary must blend across the seam instead of snapping at one row")
        }
        var pinch = TabOverviewPinch()
        try require(pinch.update(0.1) == nil, "Outward gestures must not open a closed overview")
        try require((pinch.update(-0.06) ?? 0) > 0 && !pinch.finish(cancelled: false),
                    "An incomplete pinch must animate partway, then return")
        _ = pinch.update(-0.30)
        try require(!pinch.finish(cancelled: true), "A cancelled trackpad gesture must close")
        let small = pinch.update(-0.09) ?? 0
        let large = pinch.update(-0.16) ?? 0
        let reverse = pinch.update(0.02) ?? 0
        try require(small > 0 && small < reverse && reverse < large && pinch.finish(cancelled: false),
                    "The thumbnail flight must track the pinch both ways before settling open")

        var saturated = TabOverviewPinch()
        try require(saturated.update(-1.2) == 1 && (saturated.update(0.02) ?? 1) < 1,
                    "Reversing after a large sample must move immediately, with no hidden overshoot")

        var spread = TabOverviewPinch(direction: .closing)
        try require(spread.update(-0.15) == nil && spread.update(0.24) != nil && spread.finish(cancelled: false),
                    "The reverse recognizer must commit only on spreading two fingers")

        try require(TabOverviewLabels.title(url: URL(string: "https://www.github.com/project/issues/5"),
                                             fallback: "GitHub · Change is constant. GitHub keeps you ahead.") == "GitHub",
                    "Overview must show GitHub, not its page headline")
        try require(TabOverviewLabels.title(url: URL(string: "https://www.example.com:8443/long-path"),
                                             fallback: "An article title") == "example.com",
                    "Unknown websites should use a compact host without port or path")

        let model = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent(),
                                 passwordStore: InMemoryPasswordStore())
        await model.restore()
        var preferences = model.preferences
        preferences.homeBackground = "twilight"
        model.updatePreferences(preferences)
        let first = model.activeID
        model.pages[0].url = "about:blank#overview-first"
        model.pages[0].title = "First test tab"
        model.newPage()
        let second = model.activeID
        guard let index = model.pages.firstIndex(where: { $0.id == second }) else {
            throw TestFailure(description: "Missing second test tab")
        }
        model.pages[index].url = "about:blank#overview-second"
        model.pages[index].title = "Second test tab"
        let pageCount = model.pages.count
        let host = NSHostingView(rootView: BrowserRootView(model: model))
        let window = BrowserWindow(contentRect: NSRect(x: -1800, y: 35, width: 1160, height: 780),
                                   styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { model.shutdown(); window.orderOut(nil); window.contentView = nil; window.close() }
        try await Task.sleep(for: .milliseconds(380))
        model.toggleTabOverview()
        try await wait("Overview didn't open from the same request as View → Tab Overview") {
            probe("tab-overview", in: host) != nil && probe("tab-overview-card-" + first, in: host) != nil
        }
        try await Task.sleep(for: .milliseconds(530))
        guard let a = probe("tab-overview-card-" + first, in: host),
              let b = probe("tab-overview-card-" + second, in: host) else {
            throw TestFailure(description: "The open overlay must display a card for each tab")
        }
        let aRect = a.convert(a.bounds, to: host)
        let bRect = b.convert(b.bounds, to: host)
        try require(aRect.width > 80 && bRect.width > 80 && !aRect.intersects(bRect),
                    "Tab thumbnail cards must occupy distinct layout frames")
        if let path = ProcessInfo.processInfo.environment["AER_TAB_OVERVIEW_SNAPSHOT"],
           let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
        try escape(window)
        try await wait("Escape did not dismiss the overview") { probe("tab-overview", in: host) == nil }
        try require(model.activeID == second && model.pages.count == pageCount,
                    "Escape must leave the original tab and session untouched")

        model.toggleTabOverview()
        try await wait("Overview couldn't reopen") { probe("tab-overview-card-" + first, in: host) != nil }
        try await Task.sleep(for: .milliseconds(540))
        guard let target = probe("tab-overview-card-" + first, in: host) else {
            throw TestFailure(description: "Missing card to click")
        }
        try click(target, in: window)
        try await wait("Selecting the first thumbnail didn't return to the existing tab") {
            model.activeID == first && probe("tab-overview", in: host) == nil
        }
        try require(model.pages.count == pageCount, "Selection must not create or close a tab")

        guard let receiver = overviewReceiver(in: host) else { throw TestFailure(description: "Missing AppKit gesture receiver") }
        let center = CGPoint(x: receiver.bounds.midX, y: receiver.bounds.midY)
        try require(!receiver.simulateMagnification(-0.22, at: center, modifiers: .option),
                    "Option + pinch over a site must bypass the overview recognizer")
        try require(!receiver.simulateMagnification(-0.09, at: center),
                    "A passed-through gesture must not be captured if modifiers change mid-gesture")
        receiver.simulateEnd()
        try require(probe("tab-overview", in: host) == nil, "The zoom bypass must not open a grid")

        try require(receiver.simulateMagnification(-0.06, at: center), "The receiver must see the start of a small inward pinch")
        try await wait("An inward pinch must grab the page immediately, before the release threshold") {
            probe("tab-overview-card-" + first, in: host) != nil
        }
        receiver.simulateEnd()
        try await wait("A short pinch released below the threshold must return to the site") {
            probe("tab-overview", in: host) == nil && model.activeID == first
        }
        try require(receiver.simulateMagnification(-0.55, at: center), "A quick full pinch on the page must open overview")
        try await wait("Pinching on the page did not mount the overview") {
            probe("tab-overview-card-" + first, in: host) != nil
        }
        let fastStartWidth = probe("tab-overview-card-" + first, in: host)?.bounds.width ?? 0
        try await Task.sleep(for: .milliseconds(620))
        let fastEndWidth = probe("tab-overview-card-" + first, in: host)?.bounds.width ?? 0
        try require(fastStartWidth > fastEndWidth + 70 && fastEndWidth > 80,
                    "A full-speed pinch must still start panel-sized, not jump to the thumbnail")
        receiver.simulateEnd()
        guard let secondCard = probe("tab-overview-card-" + second, in: host) else {
            throw TestFailure(description: "Missing reverse gesture target")
        }
        let secondPoint = secondCard.convert(CGPoint(x: secondCard.bounds.midX, y: secondCard.bounds.midY), to: receiver)
        try require(receiver.simulateMagnification(0.24, at: secondPoint),
                    "Spreading over a card must begin closing toward that tab")
        receiver.simulateEnd(cancelled: true)
        try await Task.sleep(for: .milliseconds(620))
        try require(model.activeID == first && probe("tab-overview", in: host) != nil,
                    "Cancelling the spreading gesture must leave the grid open and preserve the original site")
        guard let dragCard = probe("tab-overview-card-" + second, in: host), dragCard.window === window,
              let slotCard = probe("tab-overview-card-" + first, in: host) else {
            throw TestFailure(description: "Settled cards must have attached drag surfaces")
        }
        func midpoint(_ view: NSView) -> CGPoint {
            view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: receiver)
        }
        let beforeDrag = midpoint(dragCard)
        let targetSlot = midpoint(slotCard)
        try await drag(dragCard, by: CGSize(width: targetSlot.x - beforeDrag.x, height: targetSlot.y - beforeDrag.y), in: window)
        try await wait("Cards must trade slots rather than stay stacked, without opening either site") {
            guard let moved = probe("tab-overview-card-" + second, in: host),
                  let neighbour = probe("tab-overview-card-" + first, in: host) else { return false }
            let movedPoint = midpoint(moved), neighbourPoint = midpoint(neighbour)
            let movedFrame = moved.convert(moved.bounds, to: receiver)
            let neighbourFrame = neighbour.convert(neighbour.bounds, to: receiver)
            return model.activeID == first && !movedFrame.intersects(neighbourFrame) &&
                hypot(movedPoint.x - targetSlot.x, movedPoint.y - targetSlot.y) < 12 &&
                hypot(neighbourPoint.x - beforeDrag.x, neighbourPoint.y - beforeDrag.y) < 12
        }
        try require(receiver.simulateMagnification(0.27, at: targetSlot), "The spread must target the moved card")
        try await Task.sleep(for: .milliseconds(205))
        let partialSpread = probe("tab-overview-card-" + second, in: host)?.bounds.width ?? 0
        try require(receiver.simulateMagnification(0.17, at: targetSlot), "A spread near its natural end must still be interactive")
        try await Task.sleep(for: .milliseconds(205))
        let nearEndSpread = probe("tab-overview-card-" + second, in: host)?.bounds.width ?? 0
        try require(nearEndSpread > partialSpread + 20 && model.activeID == first,
                    "The grabbed card must grow near the end without selecting early")
        _ = receiver.simulateMagnification(0.05, at: targetSlot)
        try await wait("Spreading all the way over a card must select it before lifting") {
            model.activeID == second && probe("tab-overview", in: host) == nil
        }
        receiver.simulateEnd()

        try require(receiver.simulateMagnification(-0.08, at: center), "A gradual inward pinch should register")
        try await wait("The overview must appear at intermediate size while fingers are still down") {
            probe("tab-overview-card-" + second, in: host) != nil
        }
        try await Task.sleep(for: .milliseconds(210))
        let initialPinchWidth = probe("tab-overview-card-" + second, in: host)?.bounds.width ?? 0
        _ = receiver.simulateMagnification(-0.12, at: center)
        try await Task.sleep(for: .milliseconds(215))
        let deeperPinchWidth = probe("tab-overview-card-" + second, in: host)?.bounds.width ?? 0
        _ = receiver.simulateMagnification(0.065, at: center)
        try await Task.sleep(for: .milliseconds(215))
        let reversedPinchWidth = probe("tab-overview-card-" + second, in: host)?.bounds.width ?? 0
        try require(initialPinchWidth > deeperPinchWidth + 35 && reversedPinchWidth > deeperPinchWidth + 25 &&
                    reversedPinchWidth < initialPinchWidth, "The view must follow small inputs and reverse without releasing the gesture")
        _ = receiver.simulateMagnification(-0.38, at: center)
        try await wait("A fully closed pinch must reach the grid before lifting") {
            let width = probe("tab-overview-card-" + second, in: host)?.bounds.width ?? 0
            return width > 80 && abs(width - fastEndWidth) < 18
        }
        receiver.simulateEnd()
        try require(receiver.simulateMagnification(0.28, at: CGPoint(x: 15, y: 18)),
                    "Spreading over the background must still close overview without switching")
        receiver.simulateEnd()
        try await wait("Spreading over the background didn't return to the current tab") {
            model.activeID == second && probe("tab-overview", in: host) == nil
        }
        try require(model.pages.count == pageCount, "Neither direction may change the open tab count")

        try require(model.placePage(first, on: .left, fraction: 0.44),
                    "Two existing test pages must be able to form a real Split View")
        let group = model.activeTabID
        let other = group == first ? second : first
        try require(Set(model.visiblePageIDs) == Set([first, second]), "Split View must retain both existing pages")
        model.toggleTabOverview()
        try await wait("Split View must render as one overview card, not two separate tiles") {
            probe("tab-overview-card-" + group, in: host) != nil &&
            probe("tab-overview-card-" + other, in: host) == nil
        }
        try await Task.sleep(for: .milliseconds(590))
        guard let splitCard = probe("tab-overview-card-" + group, in: host) else {
            throw TestFailure(description: "Missing Split View card")
        }
        try click(splitCard, in: window)
        try await wait("Selecting a Split View card must return to the original split") {
            probe("tab-overview", in: host) == nil && Set(model.visiblePageIDs) == Set([first, second])
        }
    }

    @MainActor static func wait(_ failure: String, _ ready: @MainActor () -> Bool) async throws {
        for _ in 0..<100 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(45))
        }
        throw TestFailure(description: failure)
    }

    @MainActor static func probe(_ name: String, in view: NSView) -> NSView? {
        if view.identifier?.rawValue == "aer-layout-" + name { return view }
        return view.subviews.lazy.compactMap { probe(name, in: $0) }.first
    }

    @MainActor static func overviewReceiver(in view: NSView) -> TabOverviewInput.Receiver? {
        if let receiver = view as? TabOverviewInput.Receiver { return receiver }
        return view.subviews.lazy.compactMap { overviewReceiver(in: $0) }.first
    }

    @MainActor static func escape(_ window: NSWindow) throws {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                         context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                         isARepeat: false, keyCode: 53) else {
            throw TestFailure(description: "Could not create Escape")
        }
        NSApp.postEvent(event, atStart: false)
    }

    @MainActor static func drag(_ view: NSView, by delta: CGSize, in window: NSWindow) async throws {
        let start = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        for index in 0...7 {
            let phase: NSEvent.EventType = index == 0 ? .leftMouseDown : index == 7 ? .leftMouseUp : .leftMouseDragged
            let t = min(1, CGFloat(index) / 6)
            let location = CGPoint(x: start.x + delta.width * t, y: start.y - delta.height * t)
            guard let event = NSEvent.mouseEvent(with: phase, location: location, modifierFlags: [],
                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                             context: nil, eventNumber: 440, clickCount: 1, pressure: index == 7 ? 0 : 1) else {
                throw TestFailure(description: "Could not create drag event")
            }
            NSApp.postEvent(event, atStart: false)
            try await Task.sleep(for: .milliseconds(42))
        }
    }

    @MainActor static func click(_ view: NSView, in window: NSWindow) throws {
        let location = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                             context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else {
                throw TestFailure(description: "Could not create click")
            }
            NSApp.postEvent(event, atStart: false)
        }
    }
}
