import AppKit
import SwiftUI
import WebKit

@MainActor private final class SplitFixtureWindow: NSWindow {
    var lastMouseDown: NSEvent?
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown { lastMouseDown = event }
        super.sendEvent(event)
    }
}

@main struct SplitWebContentTests {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            do { try await run(); exit(EXIT_SUCCESS) }
            catch { reportTestFailure(error) }
        }
        app.run()
    }

    @MainActor private static func run() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-split-host-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        for width in [700.0, 1160.0] {
            let model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("\(Int(width)).sqlite3")),
                                     websiteDataStore: .nonPersistent())
            await model.restore()
            model.pages = ["first", "second", "third"].map { PageRecord(id: $0, title: $0, url: "about:blank") }
            model.activeID = "first"
            let host = NSHostingView(rootView: SplitWebContent(model: model, palette: AerPalette(.light)))
            let window = SplitFixtureWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: 500),
                                            styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            window.orderBack(nil)
            defer { window.orderOut(nil); window.contentView = nil }
            await settle(host)
            guard let first = model.webView(for: "first"), let firstHost = first.superview else {
                throw TestFailure(description: "The initial selected native page must be mounted")
            }
            try require(mountedViews(in: host).count == 1 && first.window === window, "Single mode mounts exactly one native page")
            try checkFrame(first, in: host, x: 0, width: width)
            try await mark(first, "first document")

            // Inserting before the existing ForEach element must move its host,
            // rather than handing its WKWebView to a new, still-empty container.
            try require(model.placePage("second", on: .left, fraction: 1.0 / 3), "A second site should join on the left")
            await settle(host)
            guard let second = model.webView(for: "second"), let secondHost = second.superview else {
                throw TestFailure(description: "The added native page must be mounted")
            }
            try require(mountedViews(in: host).count == 2 && first !== second, "Split mode mounts exactly two distinct native views")
            try require(first.superview === firstHost && first.window === window && second.window === window,
                        "The original host must survive sibling insertion without leaving either pane blank")
            try checkFrame(second, in: host, x: 0, width: (width - 6) / 3)
            try checkFrame(first, in: host, x: (width - 6) / 3 + 6, width: (width - 6) * 2 / 3)
            try await mark(second, "second document")

            // Native event monitoring runs before AppKit sends the event to the
            // same WK descendant. It may focus chrome state but must not eat it.
            try click(second, host: host, window: window)
            try require(model.activeID == "second", "A native click inside the other web pane must focus that page")
            await settle(host)
            try require(first.superview === firstHost && second.superview === secondHost,
                        "Changing focused pane must preserve both native hosts")
            model.resizeSplit(0.62)
            await settle(host)
            try checkFrame(second, in: host, x: 0, width: (width - 6) * 0.62)
            try checkFrame(first, in: host, x: (width - 6) * 0.62 + 6, width: (width - 6) * 0.38)
            try require(first.superview === firstHost && second.superview === secondHost,
                        "Resizing must preserve native host identity")
            try await checkMarker(first, "first document")
            try await checkMarker(second, "second document")

            model.searchExpanded = true
            try click(first, host: host, window: window)
            try require(model.activeID == "second", "Search presentation must block background pane focus")
            model.searchExpanded = false
            model.exitSplit()
            await settle(host)
            try require(mountedViews(in: host).count == 1 && second.superview === secondHost && first.window == nil,
                        "Exit must retain the focused native host as the only full-size page")
            try checkFrame(second, in: host, x: 0, width: width)
            try await checkMarker(second, "second document")

            try require(model.placePage("first", on: .right, fraction: 0.5), "A detached retained page should rejoin")
            await settle(host)
            try require(mountedViews(in: host).count == 2 && first.window === window && second.window === window,
                        "Rejoining must adopt the retained native page without an empty host")
            try await checkMarker(first, "first document")
            model.closePage("second")
            await settle(host)
            try require(model.activeID == "first" && model.splitLayout == nil && mountedViews(in: host).count == 1,
                        "Closing a split participant must leave its companion visible")
            try checkFrame(first, in: host, x: 0, width: width)
            try await checkMarker(first, "first document")
            try require(model.livePageCount == 1 && model.webView(for: "third") == nil,
                        "Neither layout nor focus may instantiate an unrelated inactive page")
            try await checkMultipleNativePages(width: width, folder: folder)
        }
        print("PASS: native single, pair, mixed 3/4 and 12-page splits fit at 700/1160px; hosts and JavaScript survive resize, move, focus and close; focus clicks pass unchanged and respect Search")
    }

    @MainActor private static func checkMultipleNativePages(width: Double, folder: URL) async throws {
        let model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("multi-\(Int(width)).sqlite3")),
                                 websiteDataStore: .nonPersistent())
        await model.restore()
        model.pages = ["first", "second", "third", "fourth", "unrelated"].map {
            PageRecord(id: $0, title: $0, url: "about:blank")
        }
        model.activeID = "first"
        let host = NSHostingView(rootView: SplitWebContent(model: model, palette: AerPalette(.light)))
        let window = SplitFixtureWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: 500),
                                        styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        await settle(host)
        guard let first = model.webView(for: "first"), let firstHost = first.superview else {
            throw TestFailure(description: "The first mixed-layout page must be mounted")
        }
        try await mark(first, "mixed first")
        try require(model.placePage("second", on: .right, fraction: 0.5), "A second native page must join")
        await settle(host)
        guard let second = model.webView(for: "second"), let secondHost = second.superview else {
            throw TestFailure(description: "The second mixed-layout page must be mounted")
        }
        try await mark(second, "mixed second")
        try require(model.placePage("third", on: .bottom, fraction: 0.5, relativeTo: "first"), "A third native page must join below the target")
        await settle(host)
        try require(mountedViews(in: host).count == 3, "Adding a third page must retain all three mounted native pages")
        guard let third = model.webView(for: "third"), let thirdHost = third.superview else {
            throw TestFailure(description: "The third mixed-layout page must be mounted")
        }
        let halfWidth = (width - 6) / 2
        try checkFrame(first, in: host, rect: CGRect(x: 0, y: 0, width: halfWidth, height: 247))
        try checkFrame(third, in: host, rect: CGRect(x: 0, y: 253, width: halfWidth, height: 247))
        try checkFrame(second, in: host, rect: CGRect(x: halfWidth + 6, y: 0, width: halfWidth, height: 500))
        try checkContainedNonoverlappingPages(in: host, expectedCount: 3)
        try await mark(third, "mixed third")

        try require(model.placePage("fourth", on: .top, fraction: 1.0 / 3, relativeTo: "second"),
                    "A fourth native page must join above the other target")
        await settle(host)
        guard let fourth = model.webView(for: "fourth"), let fourthHost = fourth.superview else {
            throw TestFailure(description: "The fourth mixed-layout page must be mounted")
        }
        try await mark(fourth, "mixed fourth")
        try checkFrame(fourth, in: host, rect: CGRect(x: halfWidth + 6, y: 0, width: halfWidth, height: 494 / 3.0))
        try checkFrame(second, in: host, rect: CGRect(x: halfWidth + 6, y: 494 / 3.0 + 6, width: halfWidth, height: 988 / 3.0))
        try checkContainedNonoverlappingPages(in: host, expectedCount: 4)
        let views = [first, second, third, fourth]
        let nativeHosts = [firstHost, secondHost, thirdHost, fourthHost]
        try require(zip(views, nativeHosts).allSatisfy { view, nativeHost in view.superview === nativeHost },
                    "Inserting nested siblings must preserve all existing native hosts")
        let geometry = model.splitGeometry(in: CGRect(x: 0, y: 0, width: width, height: 500))
        guard let rightDivider = geometry.dividers.first(where: { $0.axis == .vertical && $0.container.minX > 0 }) else {
            throw TestFailure(description: "The right stack must expose its own resize divider")
        }
        model.resizeSplit(0.4, dividerID: rightDivider.id)
        model.resizeSplit(0.6)
        await settle(host)
        let leftWidth = (width - 6) * 0.6
        let rightWidth = (width - 6) * 0.4
        try checkFrame(first, in: host, rect: CGRect(x: 0, y: 0, width: leftWidth, height: 247))
        try checkFrame(third, in: host, rect: CGRect(x: 0, y: 253, width: leftWidth, height: 247))
        try checkFrame(fourth, in: host, rect: CGRect(x: leftWidth + 6, y: 0, width: rightWidth, height: 197.6))
        try checkFrame(second, in: host, rect: CGRect(x: leftWidth + 6, y: 203.6, width: rightWidth, height: 296.4))
        try require(zip(views, nativeHosts).allSatisfy { view, nativeHost in view.superview === nativeHost },
                    "Both divider axes must resize existing hosts without replacement")
        window.setContentSize(NSSize(width: width + 140, height: 620))
        await settle(host)
        let expandedLeft = (width + 134) * 0.6
        let expandedRight = (width + 134) * 0.4
        try checkFrame(first, in: host, rect: CGRect(x: 0, y: 0, width: expandedLeft, height: 307))
        try checkFrame(third, in: host, rect: CGRect(x: 0, y: 313, width: expandedLeft, height: 307))
        try checkFrame(fourth, in: host, rect: CGRect(x: expandedLeft + 6, y: 0, width: expandedRight, height: 245.6))
        try checkFrame(second, in: host, rect: CGRect(x: expandedLeft + 6, y: 251.6, width: expandedRight, height: 368.4))
        try checkContainedNonoverlappingPages(in: host, expectedCount: 4)
        try require(zip(views, nativeHosts).allSatisfy { view, nativeHost in view.superview === nativeHost },
                    "Resizing the window must retain all native hosts")
        window.setContentSize(NSSize(width: width, height: 500))
        await settle(host)
        try click(fourth, host: host, window: window)
        try require(model.activeID == "fourth", "Any nested native pane must receive focus through its original mouse event")
        model.searchExpanded = true
        try click(first, host: host, window: window)
        try require(model.activeID == "fourth", "Search must block background focus in a nested layout")
        model.searchExpanded = false

        try require(model.placePage("third", on: .bottom, fraction: 0.5, relativeTo: "second"),
                    "A visible native page must move into a different branch")
        await settle(host)
        try checkFrame(first, in: host, rect: CGRect(x: 0, y: 0, width: leftWidth, height: 500))
        try checkFrame(fourth, in: host, rect: CGRect(x: leftWidth + 6, y: 0, width: rightWidth, height: 197.6))
        try checkFrame(second, in: host, rect: CGRect(x: leftWidth + 6, y: 203.6, width: rightWidth, height: 145.2))
        try checkFrame(third, in: host, rect: CGRect(x: leftWidth + 6, y: 354.8, width: rightWidth, height: 145.2))
        try checkContainedNonoverlappingPages(in: host, expectedCount: 4)
        try require(zip(views, nativeHosts).allSatisfy { view, nativeHost in view.superview === nativeHost },
                    "Moving a visible page between branches must retain every native host")
        for (view, marker) in zip(views, ["mixed first", "mixed second", "mixed third", "mixed fourth"]) {
            try await checkMarker(view, marker)
        }

        model.closePage("fourth")
        await settle(host)
        try checkFrame(first, in: host, rect: CGRect(x: 0, y: 0, width: leftWidth, height: 500))
        try checkFrame(second, in: host, rect: CGRect(x: leftWidth + 6, y: 0, width: rightWidth, height: 247))
        try checkFrame(third, in: host, rect: CGRect(x: leftWidth + 6, y: 253, width: rightWidth, height: 247))
        try require(first.superview === firstHost && second.superview === secondHost && third.superview === thirdHost,
                    "Collapsing a closed nested branch must preserve its surviving native hosts")
        try checkContainedNonoverlappingPages(in: host, expectedCount: 3)
        try require(model.livePageCount == 3 && model.webView(for: "unrelated") == nil,
                    "Mixed layouts must keep unrelated inactive pages lazy")

        // Repeatedly split the smallest target in alternating directions. This
        // catches frame overflow when a recursive cell is smaller than a gutter.
        var target = "third"
        for index in 5...13 {
            let id = "extra-\(index)"
            model.pages.append(PageRecord(id: id, title: id, url: "about:blank"))
            let side: SplitSide = index.isMultiple(of: 2) ? .right : .bottom
            try require(model.placePage(id, on: side, fraction: 0.5, relativeTo: target),
                        "Recursive native splits must continue beyond four pages")
            target = id
        }
        await settle(host)
        try checkContainedNonoverlappingPages(in: host, expectedCount: 12)
        try require(first.superview === firstHost && second.superview === secondHost && third.superview === thirdHost,
                    "Deep recursive insertions must preserve original native hosts")
        for (view, marker) in zip([first, second, third], ["mixed first", "mixed second", "mixed third"]) {
            try await checkMarker(view, marker)
        }
        try click(first, host: host, window: window)
        model.exitSplit()
        await settle(host)
        try require(mountedViews(in: host).count == 1 && first.superview === firstHost,
                    "One global Exit action must leave the focused host from an arbitrary split")
        try checkFrame(first, in: host, rect: CGRect(x: 0, y: 0, width: width, height: 500))
        try await checkMarker(first, "mixed first")
    }

    @MainActor private static func mountedViews(in root: NSView) -> [WKWebView] {
        if let webView = root as? WKWebView { return [webView] }
        return root.subviews.flatMap { mountedViews(in: $0) }
    }

    @MainActor private static func checkFrame(_ view: WKWebView, in host: NSView, x: Double, width: Double) throws {
        let frame = view.convert(view.bounds, to: host)
        try require(abs(frame.minX - x) <= 2 && abs(frame.width - width) <= 2 && abs(frame.height - host.bounds.height) <= 2,
                    "Native pane must occupy its expected rectangle: \(frame); expected x=\(x), width=\(width), height=\(host.bounds.height)")
    }

    @MainActor private static func checkFrame(_ view: WKWebView, in host: NSView, rect expected: CGRect) throws {
        let actual = view.convert(view.bounds, to: host)
        try require(abs(actual.minX - expected.minX) <= 2 && abs(actual.minY - expected.minY) <= 2 &&
                    abs(actual.width - expected.width) <= 2 && abs(actual.height - expected.height) <= 2,
                    "Native pane must occupy its expected rectangle: \(actual); expected \(expected)")
    }

    @MainActor private static func checkContainedNonoverlappingPages(in host: NSView, expectedCount: Int) throws {
        let views = mountedViews(in: host)
        try require(views.count == expectedCount, "The layout must mount exactly \(expectedCount) distinct native pages")
        let frames = views.map { $0.convert($0.bounds, to: host) }
        let tolerance: CGFloat = 2
        for (index, frame) in frames.enumerated() {
            try require(frame.minX >= -tolerance && frame.minY >= -tolerance && frame.maxX <= host.bounds.width + tolerance &&
                        frame.maxY <= host.bounds.height + tolerance && frame.width > 0 && frame.height > 0,
                        "Every recursive native pane must fit inside the content bounds: \(frame)")
            for other in frames.dropFirst(index + 1) {
                let overlap = frame.intersection(other)
                try require(overlap.isNull || overlap.width <= tolerance || overlap.height <= tolerance,
                            "Native recursive panes must not overlap: \(frame) and \(other)")
            }
        }
    }

    @MainActor private static func settle(_ host: NSView) async {
        try? await Task.sleep(for: .milliseconds(70))
        host.layoutSubtreeIfNeeded()
        if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: bitmap)
        }
    }

    @MainActor private static func mark(_ view: WKWebView, _ value: String) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while view.isLoading, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(15)) }
        try require(!view.isLoading, "The isolated about:blank fixture must finish loading")
        _ = try await view.evaluateJavaScript("window.__aerSplitMarker = '\(value)'")
    }

    @MainActor private static func checkMarker(_ view: WKWebView, _ value: String) async throws {
        let result = try await view.evaluateJavaScript("window.__aerSplitMarker") as? String
        try require(result == value, "Layout must preserve the actual JavaScript document, not only the WKWebView instance")
    }

    @MainActor private static func click(_ view: WKWebView, host: NSView, window: SplitFixtureWindow) throws {
        let location = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        // NSView.hitTest takes its parent's coordinate space, which differs
        // vertically from the flipped NSHostingView used by this fixture.
        let point = host.superview?.convert(location, from: nil) ?? location
        let hit = host.hitTest(point)
        guard let hit, hit === view || hit.isDescendant(of: view) else {
            throw TestFailure(description: "The native focus fixture must hit the intended live web descendant: point=\(point), pane=\(view), hit=\(String(describing: hit))")
        }
        let time = ProcessInfo.processInfo.systemUptime
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [], timestamp: time,
                                           windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [], timestamp: time + 0.001,
                                         windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0) else {
            throw TestFailure(description: "Could not create isolated native pane click")
        }
        NSApplication.shared.sendEvent(down)
        NSApplication.shared.sendEvent(up)
        try require(window.lastMouseDown === down, "Focus monitoring must pass the exact original mouse event to AppKit")
    }
}
