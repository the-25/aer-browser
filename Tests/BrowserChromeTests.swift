import AppKit
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import SwiftUI
import WebKit

@MainActor private final class ChromeHost: NSHostingView<BrowserRootView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Compositor-only verification, restricted to one synthetic fixture window.
private final class ToolbarFadePixels: NSObject, SCStreamOutput {
    struct Sample { let top: Double; let sidebar: Double; let middle: Double }

    private let lock = NSLock()
    private var frames: [Sample] = []
    private let points: [CGPoint]
    private let size: CGSize

    private init(top: CGRect, sidebar: CGRect, size: CGSize) {
        points = [CGPoint(x: top.midX, y: top.midY), CGPoint(x: sidebar.midX, y: sidebar.midY),
                  CGPoint(x: (top.midX + sidebar.midX) / 2, y: (top.midY + sidebar.midY) / 2)]
        self.size = size
    }

    @MainActor static func begin(in window: NSWindow, top: CGRect, sidebar: CGRect) async throws -> (SCStream, ToolbarFadePixels)? {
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
        config.minimumFrameInterval = CMTime(value: 1, timescale: 120)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        let filter = SCContentFilter(desktopIndependentWindow: own)
        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        let trace = ToolbarFadePixels(top: top, sidebar: sidebar, size: size)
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
        func contrast(at point: CGPoint) -> Double {
            let x = Int((point.x * Double(w) / size.width).rounded())
            let y = Int((point.y * Double(h) / size.height).rounded())
            let border = max(7, Int(7 * scale))
            guard x > border, x < w - border, y > border, y < h - border else { return 0 }
            func luma(_ x: Int, _ y: Int) -> Double {
                let i = y * stride + x * 4
                return Double(pixels[i+2]) * 0.21 + Double(pixels[i+1]) * 0.72 + Double(pixels[i]) * 0.07
            }
            let background = (luma(x-border, y-border) + luma(x+border, y-border) +
                              luma(x-border, y+border) + luma(x+border, y+border)) / 4
            let arm = max(2, Int(3 * scale))
            var total = 0.0
            for delta in -arm...arm {
                total += abs(luma(x + delta, y) - background) + abs(luma(x, y + delta) - background)
            }
            return total / Double(4 * arm + 2)
        }
        let values = points.map(contrast(at:))
        let frame = Sample(top: values[0], sidebar: values[1], middle: values[2])
        lock.lock()
        frames.append(frame)
        lock.unlock()
    }

    static func verify(_ samples: [Sample], fromTop: Bool, label: String) throws {
        let source: KeyPath<Sample, Double> = fromTop ? \.top : \.sidebar
        let target: KeyPath<Sample, Double> = fromTop ? \.sidebar : \.top
        let sourcePeak = samples.map { $0[keyPath: source] }.max() ?? 0
        let targetPeak = samples.map { $0[keyPath: target] }.max() ?? 0
        try require(sourcePeak > 28 && targetPeak > 28, "\(label): the compositor must see both fixed-endpoint plus icons (\(sourcePeak), \(targetPeak))")
        let sourceFades = samples.contains { (0.12...0.82).contains($0[keyPath: source] / sourcePeak) }
        let targetFades = samples.contains { (0.12...0.82).contains($0[keyPath: target] / targetPeak) }
        let overlap = samples.contains { $0[keyPath: source] > sourcePeak * 0.12 &&
                                         $0[keyPath: target] > targetPeak * 0.12 }
        let bothStrong = samples.contains { $0[keyPath: source] > sourcePeak * 0.38 &&
                                            $0[keyPath: target] > targetPeak * 0.38 }
        let dark = samples.filter { $0[keyPath: source] < sourcePeak * 0.15 && $0[keyPath: target] < targetPeak * 0.15 }
        try require(sourceFades && targetFades && overlap && !bothStrong && dark.count <= 1,
                    "\(label): compositor must crossfade the fixed positions without a dark gap (\(samples))")
        let middle = samples.map(\.middle).max() ?? 0
        try require(middle < min(sourcePeak, targetPeak) * 0.28, "\(label): no mid-path rendered icon (\(middle))")
        print("PASS: \(label): \(samples.count) compositor frames, overlapping fades, fixed endpoints and no painted midpoint")
    }
}

@main enum BrowserChromeTests {
    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do { try await run(); app.terminate(nil) }
            catch { reportTestFailure(error) }
        }
        app.run()
    }

    @MainActor private static func checkUpdateButton(in host: ChromeHost, window: NSWindow, layout: TabLayout) async throws {
        guard let update = probe("toolbar-update", in: host), let menu = probe("toolbar-menu", in: host) else {
            throw TestFailure(description: "The \(layout) layout must show the update button and the toolbar menu")
        }
        let updateFrame = update.convert(update.bounds, to: host)
        let menuFrame = menu.convert(menu.bounds, to: host)
        try require(abs(updateFrame.midY - menuFrame.midY) < 1 &&
                    updateFrame.maxX < menuFrame.minX &&
                    host.bounds.maxX - updateFrame.maxX < 220 &&
                    updateFrame.height == 26,
                    "The compact update pill must sit with the toolbar actions at the top right in the \(layout) layout")
        try await click(NSPoint(x: updateFrame.midX, y: updateFrame.midY), in: host, window: window)
        await settle(260)
        host.layoutSubtreeIfNeeded()
        guard let progress = probe("toolbar-update-progress", in: host), let cancel = probe("toolbar-update-cancel", in: host) else {
            throw TestFailure(description: "The \(layout) layout must show progress and cancellation in the toolbar")
        }
        try require(abs(progress.convert(progress.bounds, to: host).midY - menuFrame.midY) < 1 &&
                    probe("toolbar-update", in: host) == nil,
                    "Inline progress must replace the ready update pill in the \(layout) layout")
        try await click(cancel, host: host, window: window)
        await settle(450)
        host.layoutSubtreeIfNeeded()
        try require(probe("toolbar-update", in: host) != nil && probe("toolbar-update-cancel", in: host) == nil,
                    "Cancelling must restore the ready pill in the \(layout) layout")
    }

    private static func verifyTabLabels() throws {
        var page = PageRecord(id: "mail", title: "(42) Inbox", url: "https://mail.example.test/inbox", pinned: true)
        try require(page.tabStripTitle(showDomain: true, paneCount: 1) == "mail.example.test" &&
                    page.tabStripTitle(showDomain: false, paneCount: 1) == "(42) Inbox" &&
                    page.leadingUnreadCount == 42,
                    "An active site can show its host while the full title and unread count remain available")
        for title in ["Inbox (12)", "(0) Inbox", "(2026 update) Inbox", "(٣) Inbox"] {
            page.title = title
            try require(page.leadingUnreadCount == nil, "Only a positive parenthesized decimal title prefix is a count")
        }
        page.title = "Local document"
        page.url = "file:///tmp/document.html"
        try require(page.tabStripTitle(showDomain: true, paneCount: 1) == "Local document",
                    "Hostless pages must keep their title")
    }

    @MainActor private static func verifySharedToolbarVisibility() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-toolbar-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = folder.appendingPathComponent("fixture.sqlite3")
        let store = CoreStore(databaseURL: database)
        let fixtureBase = ProcessInfo.processInfo.environment["AER_TOOLBAR_FIXTURE_URL"].flatMap(URL.init(string:))
        let page = fixtureBase?.appendingPathComponent("toolbar-regression") ?? URL(string: "about:blank#toolbar-fixture")!
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent(),
                                 automaticallyShowWelcome: false, passwordStore: InMemoryPasswordStore())
        await model.restore()
        model.pages = [PageRecord(id: "home", title: "", url: ""),
                       PageRecord(id: "fixture", title: "Toolbar fixture", url: page.absoluteString),
                       PageRecord(id: "other", title: "Second pane", url: "about:blank#second")]
        model.activeID = "home"
        let host = ChromeHost(rootView: BrowserRootView(model: model))
        let window = BrowserWindow(contentRect: NSRect(x: -1800, y: 40, width: 1140, height: 760),
                                   styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { model.shutdown(); window.orderOut(nil); window.contentView = nil; window.close() }

        let settings = SettingsNavigationState()
        var prefs = model.preferences
        prefs.appearance.showHomeLogo = false
        model.updatePreferences(prefs)
        let shared = ["bookmarks-button", "download-button", "toolbar-reload"]
        func refresh() async {
            await settle(400)
            host.layoutSubtreeIfNeeded()
        }
        settings.setHomeItemVisible(true, item: .bookmarksBar, in: model)
        await refresh()
        try require(probe("bookmarks-bar", in: host) != nil, "Enabling the Settings switch must reveal the real bar on Home")
        for item in [HomeChromeItem.bookmarks, .downloads, .reload, .bookmarksBar] {
            settings.setHomeItemVisible(false, item: item, in: model)
        }
        await refresh()
        try require(shared.allSatisfy { probe($0, in: host) == nil } && probe("bookmarks-bar", in: host) == nil,
                    "The Settings switches must hide the buttons and the actual bookmarks bar on Home")
        model.activateTab("fixture")
        await refresh()
        try require(probe("bookmarks-bar", in: host) == nil,
                    "A bookmarks bar disabled in Settings must stay absent when switching from Home to a website")
        try require(shared.allSatisfy { probe($0, in: host) == nil } &&
                    probe("toolbar-menu", in: host) != nil && field(in: host) != nil, "An unselected control must not change")
        settings.setHomeItemVisible(true, item: .bookmarksBar, in: model)
        await refresh()
        try require(probe("bookmarks-bar", in: host) != nil && probe("bookmarks-button", in: host) == nil,
                    "Enabling only the bar on an open website must reveal it without the bookmarks button")
        settings.setHomeItemVisible(false, item: .bookmarksBar, in: model)
        for item in [HomeChromeItem.bookmarks, .downloads, .reload] { settings.setHomeItemVisible(true, item: item, in: model) }
        settings.setHomeItemVisible(false, item: .menu, in: model)
        await refresh()
        try require(probe("bookmarks-bar", in: host) == nil && shared.allSatisfy { probe($0, in: host) != nil } &&
                    probe("toolbar-menu", in: host) == nil,
                    "Changing each control must update the active website without navigating")
        model.activateTab("home")
        await refresh()
        try require(shared.allSatisfy { probe($0, in: host) != nil } && probe("bookmarks-bar", in: host) == nil &&
                    probe("toolbar-menu", in: host) == nil && probe("home-logo", in: host) == nil,
                    "Returning Home must retain the same settings without bringing back the bar or the logo")
        model.activateTab("fixture")
        await refresh()
        let web = model.webView(for: "fixture")
        if fixtureBase == nil {
            // The focused binary also works standalone, with no external HTTP server.
            web?.loadSimulatedRequest(URLRequest(url: page), responseHTML: "<title>Toolbar navigation fixture</title>")
        }
        for _ in 0..<150 {
            if web?.title == "Toolbar navigation fixture" && web?.isLoading == false { break }
            await settle(30)
        }
        let marker = try await web?.evaluateJavaScript("document.title") as? String
        try require(marker == "Toolbar navigation fixture", "The toolbar regression must cover a rendered document, not just a model URL")
        try require(model.placePage("other", on: .right, fraction: 0.5) && model.visiblePageIDs.count == 2,
                    "Both fixture panes must be visible in Split View")
        for layout in TabLayout.allCases {
            var p = model.preferences
            p.appearance.tabLayout = layout
            p.appearance.moveToolbarButtonsWithTabs = true
            model.updatePreferences(p)
            for enabled in [false, true, false] {
                settings.setHomeItemVisible(enabled, item: .bookmarksBar, in: model)
                await refresh()
                try require((probe("bookmarks-bar", in: host) != nil) == enabled &&
                            probe("home-settings-recovery", in: host) == nil && probe("home-logo", in: host) == nil &&
                            model.webView(for: "fixture") === web && model.visiblePageIDs.count == 2,
                            "Split View must respect the live bar setting without replacing either pane: \(layout), \(enabled)")
            }
        }
        model.exitSplit()
        model.previewCreateSpace(name: "Toolbar QA", symbol: "briefcase.fill", color: 0)
        model.previewSwitchSpace("default")
        model.activateTab("fixture")
        var top = model.preferences
        top.appearance.tabLayout = .top
        top.appearance.alwaysShowTabs = true
        model.updatePreferences(top)
        let controls: [(HomeChromeItem, String)] = [(.tabs, "tab-strip"), (.back, "toolbar-back"),
            (.forward, "toolbar-forward"), (.reload, "toolbar-reload"), (.spaces, "spaces-button"),
            (.bookmarks, "bookmarks-button"), (.downloads, "download-button"), (.newTab, "add-tab"),
            (.menu, "toolbar-menu"), (.bookmarksBar, "bookmarks-bar")]
        try require(Set(controls.map { $0.0 }) == Set(HomeChromeItem.allCases), "Every configurable toolbar control must have a UI probe")
        for id in ["fixture", "home"] {
            model.activateTab(id)
            for enabled in [true, false] {
                settings.setHomeControlsVisible(enabled, in: model)
                await refresh()
                for (_, name) in controls {
                    try require((probe(name, in: host) != nil) == enabled, "\(name) must follow bulk visibility on \(id): \(enabled)")
                }
                try require(field(in: host) != nil, "The address must always remain accessible")
            }
        }
        let saved = try await store.execute(["op": "snapshot"])
        try require(!saved.preferences.appearance.isToolbarItemEnabled(.bookmarksBar), "Settings must persist the hidden bar")
        let restored = BrowserModel(store: CoreStore(databaseURL: database), websiteDataStore: .nonPersistent(),
                                    automaticallyShowWelcome: false, passwordStore: InMemoryPasswordStore())
        await restored.restore()
        defer { restored.shutdown() }
        host.rootView = BrowserRootView(model: restored)
        for id in ["fixture", "home"] {
            restored.activateTab(id)
            await refresh()
            try require(restored.activeID == id && probe("bookmarks-bar", in: host) == nil &&
                        controls.allSatisfy { probe($0.1, in: host) == nil },
                        "Restoring the isolated SQLite profile must keep the actual controls hidden on \(id)")
        }
        var regular = restored.preferences
        regular.appearance.showBookmarksBar = true
        regular.appearance.hiddenHomeItems = []
        let privateModel = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent(),
                                        isPrivate: true, initialPreferences: regular, passwordStore: InMemoryPasswordStore())
        await privateModel.restore()
        defer { privateModel.shutdown() }
        privateModel.pages = [PageRecord(id: "private-home", title: "", url: ""),
                              PageRecord(id: "private-site", title: "Fixture", url: page.absoluteString)]
        host.rootView = BrowserRootView(model: privateModel)
        for id in ["private-home", "private-site"] {
            privateModel.activateTab(id)
            await refresh()
            try require(privateModel.activeID == id && field(in: host) != nil && probe("bookmarks-bar", in: host) == nil &&
                        probe("bookmarks-button", in: host) == nil, "Regular bookmarks must not appear in private browsing")
        }
        print("PASS: all ten toolbar controls, individual and bulk changes, Home ↔ rendered WebKit page, four Split View layouts, isolated profile reopen and private windows")

    }

    @MainActor private static func run() async throws {
        if CommandLine.arguments.contains("--toolbar-visibility-only") {
            try await verifySharedToolbarVisibility()
            return
        }
        if CommandLine.arguments.contains("--sidebar-toolbar-only") {
            try await verifySidebarToolbar(privateMode: CommandLine.arguments.contains("--private-window"))
            return
        }
        try verifySidebarGlass()
        if !CommandLine.arguments.contains("--capture-only") {
            try await verifySharedToolbarVisibility()
            try await verifyHomeTabEntrance()
            try await verifySetupGuide()
            try await verifyPersistentAddressBar()
            try await verifyDeferredBackgroundLinks()
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-chrome-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = CoreStore(databaseURL: folder.appendingPathComponent("test.sqlite3"))
        let model = BrowserModel(store: store,
                                 websiteDataStore: .nonPersistent(), automaticallyShowWelcome: false)
        await model.restore()
        model.preferences = Preferences(theme: "light", palette: "sage", language: "ru")
        model.pages = [PageRecord(id: "home", title: "", url: ""),
                       PageRecord(id: "alpha", title: "(3) Alpha", url: "about:blank", pinned: true),
                       PageRecord(id: "beta", title: "Beta", url: "about:blank", pinned: true),
                       PageRecord(id: "recent", title: "Recent", url: "about:blank")]
        model.activeID = "home"
        try await model.addHomeSite(address: "example.test", title: "Alpha")
        guard let siteID = model.homeSites.first?.id else { throw TestFailure(description: "Home site was not saved") }
        var updateChecks = 0
        var updateCancellations = 0
        let updateStatus = BrowserRootView.UpdateControl.Status()
        let updateControl = BrowserRootView.UpdateControl(status: updateStatus, action: {
            updateChecks += 1
            updateStatus.phase = .downloading(42)
        }, cancel: {
            updateCancellations += 1
            updateStatus.phase = .ready
        })
        let host = ChromeHost(rootView: BrowserRootView(model: model, updateControl: updateControl))
        let window = BrowserWindow(contentRect: NSRect(x: -1800, y: 40, width: 1160, height: 780),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { model.shutdown(); window.orderOut(nil); window.contentView = nil; window.close(); try? FileManager.default.removeItem(at: folder) }
        await settle(450)
        host.layoutSubtreeIfNeeded()

        if let capture = ProcessInfo.processInfo.environment["AER_CHROME_CAPTURE"] {
            try snapshot(host, to: URL(fileURLWithPath: capture))
        }
        if CommandLine.arguments.contains("--capture-only") { return }

        guard let originalField = field(in: host) else { throw TestFailure(description: "Native address input is missing") }
        try require(probe("pinned-alpha", in: host) != nil, "Pinned tabs must remain visible in the top bar on the home page")
        try require(probe("tab-unread-alpha", in: host) == nil, "Unread badges must be opt-in")
        try verifyTabLabels()
        try require(probe("toolbar-update", in: host) == nil, "The update pill must be hidden until an update is available")
        updateStatus.phase = .ready
        await settle(260)
        host.layoutSubtreeIfNeeded()
        try await checkUpdateButton(in: host, window: window, layout: .top)
        try require(updateChecks == 1, "The top toolbar update button must request a check")
        for size in [NSSize(width: 1160, height: 780), NSSize(width: 700, height: 500)] {
            window.setContentSize(size)
            await settle(420)
            host.layoutSubtreeIfNeeded()
            guard let shell = probe("search-shell", in: host) else {
                throw TestFailure(description: "The new tab must show its native search field")
            }
            let shellFrame = shell.convert(shell.bounds, to: host)
            try require(host.bounds.insetBy(dx: -1, dy: -1).contains(shellFrame), "Search must fit at \(size)")
            try require(probe("start-site-" + siteID, in: host) == nil && probe("floating-dock", in: host) == nil,
                        "The desktop design must not show site cards or a floating dock on the start page")
            try require(field(in: host) === originalField, "Window resizing must preserve the same native input")
        }
        try require(model.homeSites.contains(where: { $0.id == siteID }) && model.activeID == "home",
                    "Hiding the rejected home design must preserve stored data and the active page")
        try require(probe("bookmarks-bar", in: host) == nil && probe("bookmarks-button", in: host) != nil,
                    "The bookmarks bar must be off by default while the button remains visible")
        model.openSearch()
        await settle(350)
        try await verifySearchSurface(in: host, window: window, field: originalField)
        try require(model.searchExpanded && originalField.currentEditor() != nil,
                    "Clicking the address field must leave home search open")
        try await click(NSPoint(x: 115, y: host.bounds.height - 25), in: host, window: window)
        try require(!model.searchExpanded && originalField.currentEditor() == nil && model.isNewPage,
                    "Clicking the top bar must dismiss suggestions and release address focus on the new tab")
        let initialPreferences = model.preferences
        var bookmarkOptions = initialPreferences
        bookmarkOptions.appearance.showBookmarksBar = true
        bookmarkOptions.appearance.hiddenHomeItems = [.bookmarks]
        model.updatePreferences(bookmarkOptions)
        await settle(300)
        host.layoutSubtreeIfNeeded()
        try require(probe("bookmarks-bar", in: host)?.bounds.height == 33 &&
                    probe("bookmarks-button", in: host) == nil && field(in: host) === originalField,
                    "The bar must fit below the header and remain visible when the new-tab button is hidden")
        bookmarkOptions.appearance.hiddenHomeItems = [.bookmarks, .bookmarksBar]
        model.updatePreferences(bookmarkOptions)
        await settle(300)
        host.layoutSubtreeIfNeeded()
        try require(probe("bookmarks-bar", in: host) == nil, "The new-tab preference must hide the bar")
        model.activateTab("recent")
        await settle(450)
        host.layoutSubtreeIfNeeded()
        try require(probe("bookmarks-bar", in: host) == nil && probe("bookmarks-button", in: host) == nil,
                    "A website respects a legacy profile with a hidden bar and a hidden bookmarks button")
        guard let reload = probe("toolbar-reload", in: host) else {
            throw TestFailure(description: "The browser toolbar must expose its reload control")
        }
        let toolbarY = reload.convert(NSPoint(x: reload.bounds.midX, y: reload.bounds.midY), to: host).y
        model.openSearch()
        await settle(350)
        try await click(NSPoint(x: host.bounds.midX, y: toolbarY), in: host, window: window)
        try require(!model.searchExpanded && originalField.currentEditor() == nil && model.activeID == "recent",
                    "Clicking empty toolbar space must close expanded search over a website")
        guard let collapsedSearch = probe("search-shell", in: host) else {
            throw TestFailure(description: "The collapsed address surface is missing")
        }
        let collapsedFrame = collapsedSearch.convert(collapsedSearch.bounds, to: host)
        try await click(NSPoint(x: collapsedFrame.midX, y: collapsedFrame.midY), in: host, window: window)
        try require(model.searchExpanded && originalField.currentEditor() != nil,
                    "Clicking the collapsed feedback surface must still focus the same native editor")
        model.dismissSearch()
        await settle(350)
        try await verifyDarkPageLayout(model, store: store, host: host, window: window)
        model.updatePreferences(initialPreferences)
        model.activatePage("home")

        var compact = model.preferences
        compact.appearance.tabDensity = .compact
        compact.appearance.showTabNumbers = true
        compact.appearance.showPinnedUnreadCount = true
        compact.appearance.downloadButtonVisibility = .whileDownloading
        model.updatePreferences(compact)
        model.commandKeyDown = true
        await settle(300)
        host.layoutSubtreeIfNeeded()
        try require(probe("tab-strip", in: host)?.bounds.height == TabDensity.compact.stripHeight &&
                    probe("tab-slot-alpha", in: host)?.bounds.height == TabDensity.compact.rowHeight,
                    "Compact tabs must shrink the top strip and its hit targets together")
        try require(probe("tab-number-alpha", in: host) != nil && probe("download-button", in: host) == nil,
                    "Holding Command must show the tab badge while an idle download button stays hidden")
        try require(probe("tab-unread-alpha", in: host) == nil, "Shortcut numbers take precedence over unread badges")
        model.commandKeyDown = false
        model.openDownloads()
        await settle(300)
        host.layoutSubtreeIfNeeded()
        try require(probe("tab-number-alpha", in: host) == nil && probe("download-button", in: host) != nil,
                    "Releasing Command must remove badges, and opening Downloads can reveal its toolbar anchor")
        try require(probe("tab-unread-alpha", in: host) != nil && probe("tab-unread-beta", in: host) == nil,
                    "Releasing Command must restore unread badges only where the title supplies a count")
        model.panel = nil
        try require(field(in: host) === originalField, "Live chrome changes must preserve the native address field")

        let browsingPages = model.pages
        var tabDownloads = compact
        tabDownloads.appearance.downloadsPresentation = .tab
        model.updatePreferences(tabDownloads)
        model.openDownloads()
        model.openDownloads()
        await settle(300)
        try require(model.panel == nil && model.isDownloadsTabSelected && model.pages == browsingPages &&
                    model.selectableTabCount == browsingPages.count + 1 &&
                    probe("downloads-tab", in: host) != nil && probe("downloads-page", in: host) != nil,
                    "Downloads must select a single native tab without touching browsing pages")
        model.selectAdjacentPage(1)
        try require(!model.isDownloadsTabSelected, "Next Tab must leave Downloads")
        model.selectNumberedPage(9)
        try require(model.isDownloadsTabSelected, "Select Last Tab must return to Downloads")
        model.updatePreferences(compact)
        try require(!model.isDownloadsTabSelected && model.selectableTabCount == browsingPages.count,
                    "Selecting compact presentation must close the Downloads tab")
        model.activatePage("home")

        var colorOptions = model.preferences
        colorOptions.appearance.tabLayout = .left
        colorOptions.appearance.homeColors.mode = .solid
        colorOptions.appearance.homeColors.solid = 0x101010
        model.updatePreferences(colorOptions)
        await settle(300)
        try require(HomeBackground.selected(in: model.preferences) == .solid &&
                    HomeBackground.solid.colorScheme(for: model.preferences.appearance.homeColors, at: 0.5) == .dark &&
                    probe("tab-sidebar-card", in: host) != nil,
                    "A solid wallpaper must keep the separate sidebar card")
        colorOptions.appearance.homeColors.mode = .gradient
        model.updatePreferences(colorOptions)
        await settle(300)
        try require(HomeBackground.selected(in: model.preferences) == .gradient &&
                    HomeBackground.gradient.colorScheme(for: model.preferences.appearance.homeColors, at: 0.5) == .light &&
                    field(in: host) === originalField,
                    "The gradient must select controls for its colors and keep the native address field")

        let photo = NSImage(size: NSSize(width: 640, height: 480), flipped: false) { rect in
            NSColor.systemOrange.setFill()
            NSBezierPath.fill(rect)
            return true
        }
        guard let data = photo.tiffRepresentation else {
            throw TestFailure(description: "Cannot create a custom wallpaper fixture")
        }
        let photoURL = folder.appendingPathComponent("wallpaper.tiff")
        try data.write(to: photoURL)
        let legacy = HomeWallpaper.load(directory: nil, legacy: photoURL)
        try require(legacy.count == 1 && legacy.first?.id == nil && legacy.first?.url == photoURL,
                    "The original single-wallpaper file must appear in the library without migration")
        try model.importHomeImage(photoURL)
        try require(HomeBackground.selected(in: model.preferences) == .custom &&
                    model.preferences.appearance.homeColors.solid == 0x101010,
                    "Image import must select the image and preserve custom colors")
        try model.importHomeImage(photoURL)
        try require(model.homeWallpapers.count == 2, "Adding a wallpaper must keep previous images")
        guard let latest = model.selectedHomeWallpaper, let other = model.homeWallpapers.first(where: { $0.id != latest.id }) else {
            throw TestFailure(description: "Both saved wallpapers must be selectable")
        }
        try model.selectHomeWallpaper(other.id)
        try require(model.selectedHomeWallpaper?.id == other.id, "The selected wallpaper must use the requested image")
        await withCheckedContinuation { continuation in store.flush { continuation.resume() } }
        let reopened = BrowserModel(store: store, websiteDataStore: .nonPersistent(), automaticallyShowWelcome: false)
        await reopened.restore()
        try require(reopened.homeWallpapers.count == 2 && reopened.selectedHomeWallpaper?.id == other.id,
                    "The saved wallpapers and selection must survive reopening")
        reopened.shutdown()
        try model.removeHomeWallpaper(other.id)
        try require(model.homeWallpapers.count == 1 && model.selectedHomeWallpaper?.id == latest.id &&
                    FileManager.default.fileExists(atPath: photoURL.path),
                    "Removing the selected copy must choose the remaining image and keep the original file")
        var appearance = model.preferences
        for layout in [TabLayout.left, .right, .icons] {
            appearance.appearance.tabLayout = layout
            model.updatePreferences(appearance)
            await settle(450)
            host.layoutSubtreeIfNeeded()
            let card = probe("tab-sidebar-card", in: host)
            try require(abs((card?.bounds.width ?? 0) - (layout.sidebarWidth - 12)) < 2,
                        "The \(layout) sidebar must keep an inset card on imported wallpaper")
            try require(probe("tab-slot-alpha", in: host)?.bounds.height == TabDensity.compact.rowHeight,
                        "Compact density must also size the tab hit targets in the \(layout) sidebar")
            try await checkUpdateButton(in: host, window: window, layout: layout)
        }
        try require(updateChecks == 4 && updateCancellations == 4, "Each tab layout must support starting and cancelling in the toolbar")
        print("PASS: Update pill, inline progress and cancellation with top, left, right and icon tabs")
        try require(!appearance.appearance.homePhotoSidebarLiquidGlass && probe("photo-sidebar-liquid-glass", in: host) == nil,
                    "Custom wallpapers must initially use the transparent sidebar")
        var glassOptions = appearance
        glassOptions.appearance.homePhotoSidebarLiquidGlass = true
        model.updatePreferences(glassOptions)
        await settle(300)
        let reducesTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        try require((probe("photo-sidebar-liquid-glass", in: host) != nil) == !reducesTransparency,
                    "Enabling the style must mount glass on the custom wallpaper unless transparency is reduced")
        let savedGlassOptions = try await store.execute(["op": "snapshot"])
        try require(savedGlassOptions.preferences.appearance.homePhotoSidebarLiquidGlass,
                    "The chosen custom wallpaper sidebar style must persist")
        glassOptions.homeBackground = "mist"
        model.updatePreferences(glassOptions)
        await settle(300)
        try require(probe("photo-sidebar-liquid-glass", in: host) == nil,
                    "The custom wallpaper style must leave built-in wallpapers alone")
        appearance.appearance.hiddenHomeItems = [.reload, .menu]
        model.updatePreferences(appearance)
        await settle(300)
        host.layoutSubtreeIfNeeded()
        try require(probe("toolbar-reload", in: host) == nil && probe("toolbar-menu", in: host) == nil &&
                    probe("toolbar-forward", in: host) != nil && probe("add-tab", in: host) != nil &&
                    probe("pinned-alpha", in: host) != nil && probe("home-logo", in: host) != nil &&
                    probe("home-settings-recovery", in: host) == nil,
                    "Hiding individual controls must preserve other controls, the tabs and the logo")
        appearance.appearance.hiddenHomeItems = HomeChromeItem.allCases
        appearance.appearance.showHomeLogo = false
        model.updatePreferences(appearance)
        await settle(300)
        host.layoutSubtreeIfNeeded()
        guard let centered = probe("search-shell", in: host) else { throw TestFailure(description: "A customized new tab must always show the address field") }
        let centeredFrame = centered.convert(centered.bounds, to: host)
        try require(abs(centeredFrame.midX - host.bounds.midX) < 2 && abs(centeredFrame.midY - host.bounds.midY) < 2 &&
                    probe("add-tab", in: host) == nil && probe("tab-sidebar-card", in: host) == nil &&
                    probe("home-logo", in: host) == nil && field(in: host) === originalField,
                    "Hiding every optional element must center the same address field")
        guard let settingsButton = probe("home-settings-recovery", in: host) else {
            throw TestFailure(description: "An empty new tab must offer a visible way to open Settings")
        }
        if let capture = ProcessInfo.processInfo.environment["AER_CHROME_CAPTURE"] {
            let url = URL(fileURLWithPath: capture)
            try snapshot(host, to: url.deletingPathExtension().appendingPathExtension("hidden.png"))
        }
        var settingsOpened = false
        model.onOpenSettings = { settingsOpened = true }
        try await click(settingsButton, host: host, window: window)
        try require(settingsOpened, "Clicking the new tab Settings button must open Settings")
        appearance.appearance.showHomeSettingsButton = false
        model.updatePreferences(appearance)
        await settle(300)
        host.layoutSubtreeIfNeeded()
        try require(probe("home-settings-recovery", in: host) == nil && field(in: host) === originalField,
                    "Disabling the Settings button must leave the same native search input")
        let persistedAppearance = try JSONDecoder().decode(BrowserAppearance.self,
                                                            from: JSONEncoder().encode(model.preferences.appearance))
        try require(!persistedAppearance.showHomeSettingsButton, "The disabled button must survive a preferences round trip")
        appearance.appearance.showHomeSettingsButton = true
        model.updatePreferences(appearance)
        await settle(300)
        host.layoutSubtreeIfNeeded()
        try require(probe("home-settings-recovery", in: host) != nil,
                    "Enabling the Settings button must restore it on the empty new tab")
        model.toggleTabs()
        await settle(300)
        host.layoutSubtreeIfNeeded()
        try require(probe("popup", in: host) != nil && probe("add-tab", in: host) == nil,
                    "The tab list shortcut must work without revealing a hidden tab button")
        model.dismissTabs()
        model.activateTab("recent")
        await settle(450)
        host.layoutSubtreeIfNeeded()
        try require(probe("tab-sidebar-card", in: host) == nil && probe("add-tab", in: host) == nil &&
                    probe("toolbar-reload", in: host) == nil && probe("toolbar-menu", in: host) == nil &&
                    probe("home-settings-recovery", in: host) == nil && field(in: host) === originalField,
                    "A website must keep hidden toolbar controls hidden without affecting address input")
        appearance.appearance.hiddenHomeItems = []
        model.updatePreferences(appearance)
        await settle(350)
        host.layoutSubtreeIfNeeded()
        try model.removeHomeWallpaper(latest.id)
        try require(model.homeWallpapers.isEmpty && model.customHomeImage == nil &&
                    HomeBackground.selected(in: model.preferences) == .none &&
                    FileManager.default.fileExists(atPath: photoURL.path),
                    "Removing the last saved copy must clear the custom background and keep the original file")
        try require(probe("spaces-button", in: host) == nil,
                    "The built-in space alone must leave the button hidden even on websites")
        model.activateTab("home")
        model.previewCreateSpace(name: "Work", symbol: "briefcase.fill", color: 0)
        let workID = model.previewSpaceID
        await settle(300)
        host.layoutSubtreeIfNeeded()
        try require(model.isNewPage && probe("spaces-button", in: host) != nil,
                    "Creating the first space must show its button on the new tab")
        try require(probe("space-shortcut-default", in: host) == nil,
                    "The compact space menu must be the default")
        var preferencesWithSpaceButtons = model.preferences
        preferencesWithSpaceButtons.appearance.showSpaceButtons = true
        model.updatePreferences(preferencesWithSpaceButtons)
        await settle(300)
        host.layoutSubtreeIfNeeded()
        try require(probe("space-shortcut-default", in: host) != nil && probe("spaces-button", in: host) != nil,
                    "Space shortcuts must appear alongside the active space menu")
        let navigation = SettingsNavigationState()
        navigation.setHomeItemVisible(false, item: .spaces, in: model)
        await settle(300)
        host.layoutSubtreeIfNeeded()
        try require(probe("spaces-button", in: host) == nil && probe("space-shortcut-default", in: host) == nil,
                    "The new-tab setting must hide the menu and direct space buttons")
        model.previewSwitchSpace("default")
        model.activateTab("recent")
        await settle(300)
        host.layoutSubtreeIfNeeded()
        try require(probe("spaces-button", in: host) == nil && probe("space-shortcut-default", in: host) == nil,
                    "A site must respect the same space-button preference as the new tab")
        navigation.setHomeItemVisible(true, item: .spaces, in: model)
        await settle(300)
        host.layoutSubtreeIfNeeded()
        try require(probe("spaces-button", in: host) != nil, "Showing the space controls must restore the website button")
        model.removeSpace(workID)
        await settle(300)
        host.layoutSubtreeIfNeeded()
        try require(!model.hasCustomSpaces && probe("spaces-button", in: host) == nil,
                    "Removing the last custom space must hide the button again")
        try await verifyToolbarNavigation(model, host: host, window: window)
        print("PASS: start page, minimum-size layout, persistent input and custom wallpaper in all sidebars")
    }

    @MainActor private static func verifySearchSurface(in host: NSView, window: NSWindow, field: AerTextField) async throws {
        guard let shell = probe("search-shell", in: host) else {
            throw TestFailure(description: "The central search surface is missing")
        }
        let frame = shell.convert(shell.bounds, to: host)
        func findObserver(in view: NSView) -> AerToolbarPointerView? {
            if let pointer = view as? AerToolbarPointerView,
               pointer.convert(pointer.bounds, to: host) == frame { return pointer }
            return view.subviews.lazy.compactMap(findObserver).first
        }
        guard let pointer = findObserver(in: host) else {
            throw TestFailure(description: "Search feedback must cover the existing search frame")
        }
        let point = field.convert(NSPoint(x: 12, y: field.bounds.midY), to: host)
        let location = host.convert(point, to: nil)
        let corner = host.convert(NSPoint(x: frame.minX + 1, y: frame.minY + 1), to: nil)
        try require(pointer.hitTest(pointer.convert(point, from: host)) == nil &&
                    pointer.containsWindowPoint(location) && !pointer.containsWindowPoint(corner),
                    "Search feedback must follow the rounded surface without accepting input")
        try await click(point, in: host, window: window)
        try require(!pointer.state.pressed && field.currentEditor() != nil &&
                    pointer.convert(pointer.bounds, to: host) == frame,
                    "Search feedback must release and leave the editor focused in the original field")
    }

    @MainActor private static func verifyToolbarNavigation(_ model: BrowserModel, host: NSView,
                                                          window: NSWindow) async throws {
        guard let view = model.webView(for: model.activeID),
              let back = probe("toolbar-back", in: host), let forward = probe("toolbar-forward", in: host),
              let menu = probe("toolbar-menu", in: host), let newTab = probe("add-tab", in: host),
              let fixtureAddress = ProcessInfo.processInfo.environment["AER_TOOLBAR_FIXTURE_URL"],
              let fixtureURL = URL(string: fixtureAddress) else {
            throw TestFailure(description: "A live page, toolbar keys and the loopback fixture are required")
        }
        let backFrame = back.convert(back.bounds, to: host)
        let forwardFrame = forward.convert(forward.bounds, to: host)
        let menuFrame = menu.convert(menu.bounds, to: host)
        let newTabFrame = newTab.convert(newTab.bounds, to: host)
        try require(abs(forwardFrame.minX - backFrame.maxX - 2) < 0.5 &&
                    abs(menuFrame.minX - newTabFrame.maxX - 2) < 0.5 &&
                    abs(backFrame.midY - menuFrame.midY) < 1 && abs(forwardFrame.midY - menuFrame.midY) < 1,
                    "Toolbar button groups must keep their original 2-point spacing and alignment")

        func waitForNavigation(_ message: String, _ predicate: () -> Bool) async throws {
            for _ in 0..<100 {
                if predicate() { return }
                await settle(30)
            }
            throw TestFailure(description: message)
        }

        let first = fixtureURL.appendingPathComponent("first")
        let second = fixtureURL.appendingPathComponent("second")
        model.navigate(first)
        try await waitForNavigation("The first loopback page must load") {
            view.url == first && !view.isLoading
        }
        model.navigate(second)
        try await waitForNavigation("The second page must create native Back history") {
            view.url == second && !view.isLoading && model.canGoBack
        }
        try await click(NSPoint(x: backFrame.midX, y: backFrame.midY), in: host, window: window)
        try await waitForNavigation("Clicking Back must load the previous entry and enable Forward") {
            view.url == first && model.canGoForward
        }
        try await click(NSPoint(x: forwardFrame.midX, y: forwardFrame.midY), in: host, window: window)
        try await waitForNavigation("Clicking Forward must return to the next entry") {
            view.url == second && model.canGoBack && !model.canGoForward
        }
        try await verifySharedToolbarFeedback(back: backFrame, forward: forwardFrame, host: host, window: window)
        try require(view.url == second && !model.canGoForward,
                    "Presses on disabled controls and empty toolbar space must leave history unchanged")
        print("PASS: original toolbar layout, native history clicks and shared feedback on disabled controls and gaps")
    }

    @MainActor private static func verifySharedToolbarFeedback(back: CGRect, forward: CGRect,
                                                               host: NSView, window: NSWindow) async throws {
        func reader(in view: NSView) -> AerToolbarPointerView? {
            if let pointer = view as? AerToolbarPointerView {
                let frame = pointer.convert(pointer.bounds, to: host)
                if frame.contains(NSPoint(x: back.midX, y: back.midY)) { return pointer }
            }
            return view.subviews.lazy.compactMap(reader).first
        }

        guard let pointer = reader(in: host) else {
            throw TestFailure(description: "The navigation group must have a shared pointer observer")
        }
        let frame = pointer.convert(pointer.bounds, to: host)
        try require(abs(frame.minX - (back.minX - 4)) < 0.5,
                    "Shared feedback must cover the original padding outside the controls")

        func event(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
            guard let event = NSEvent.mouseEvent(with: type, location: host.convert(point, to: nil),
                                                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                                                clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else {
                throw TestFailure(description: "Could not create a shared-toolbar click")
            }
            return event
        }

        let gapX = (back.maxX + forward.minX) / 2
        let heights = [back.minY + 3, back.midY, back.maxY - 3]
        let points = heights.flatMap { y in [CGPoint(x: forward.midX, y: y), CGPoint(x: gapX, y: y)] } +
            [CGPoint(x: back.minX - 2, y: back.midY)]
        let outside = CGPoint(x: frame.minX - 3, y: frame.midY)
        let windowFrame = window.frame
        window.sendEvent(try event(.mouseMoved, at: outside))
        try require(window.isMovable, "The fixture window must allow dragging outside the group")
        // Sample the actual application queue immediately after each native event,
        // not an arbitrary wall-clock delay later when AppKit may have delivered
        // unrelated tracking updates (the integration fixture window is offscreen).
        for (index, point) in points.enumerated() {
            window.sendEvent(try event(.mouseMoved, at: point))
            try require(!window.isMovable, "The title bar must block dragging before mouse-down at \(point)")
            let dragged = CGPoint(x: point.x + 8, y: point.y + 6)
            let token = Int(ProcessInfo.processInfo.systemUptime * 1_000_000)
            func barrier(_ phase: Int) throws -> NSEvent {
                guard let marker = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                                      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                      context: nil, subtype: 0, data1: token, data2: phase) else {
                    throw TestFailure(description: "Cannot create shared-toolbar delivery barrier")
                }
                return marker
            }
            var pressed = AerToolbarPointerState()
            var blockedWindowDrag = false
            var released = false
            var sampled: [Int] = []
            guard let monitor = NSEvent.addLocalMonitorForEvents(matching: .applicationDefined, handler: { received in
                guard received.data1 == token else { return received }
                sampled.append(received.data2)
                if received.data2 == 1 { pressed = pointer.state; blockedWindowDrag = !window.isMovable }
                if received.data2 == 3 { released = !pointer.state.pressed }
                return nil
            }) else { throw TestFailure(description: "Cannot observe the shared-toolbar event queue") }
            defer { NSEvent.removeMonitor(monitor) }
            for (phase, e) in [try event(.leftMouseDown, at: point), try event(.leftMouseDragged, at: dragged), try event(.leftMouseUp, at: dragged)].enumerated() {
                NSApp.postEvent(e, atStart: false)
                NSApp.postEvent(try barrier(phase + 1), atStart: false)
            }
            let deadline = ProcessInfo.processInfo.systemUptime + 1
            while sampled.count < 3 && ProcessInfo.processInfo.systemUptime < deadline { await settle(5) }
            try require(sampled == [1, 2, 3] && released,
                        "Native mouse-down, drag and up must all be delivered and release the shared surface: sample \(index), phases \(sampled)")
            let expected = pointer.convert(point, from: host)
            try require(pressed.pressed,
                        "The shared surface must press at \(point), key window: \(window.isKeyWindow), surface attached: \(pointer.window === window), same surface: \(reader(in: host) === pointer), location: \(String(describing: pressed.location))")
            try require(pressed.location.map { hypot($0.x - expected.x, $0.y - expected.y) < 1 } == true,
                        "Pressed location \(String(describing: pressed.location)) must match pointer \(expected)")
            try require(!pointer.state.pressed && pointer.convert(pointer.bounds, to: host) == frame,
                        "Mouse-up must release the shared surface while its native bounds stay fixed")
            window.sendEvent(try event(.mouseMoved, at: outside))
            try require(blockedWindowDrag && window.frame == windowFrame && window.isMovable,
                        "Dragging inside the capsule must keep the window fixed and restore dragging outside it")
        }
    }

    @MainActor private static func verifyDarkPageLayout(_ model: BrowserModel, store: CoreStore, host: NSView,
                                                      window: NSWindow) async throws {
        let id = model.activeID
        guard let view = model.webView(for: id) else { throw TestFailure(description: "A live website is required") }
        view.loadHTMLString("""
            <!doctype html><meta name="theme-color" content="#ffffff">
            <style>html, body { margin: 0; background: #14221d; color: white; }</style>
            <title>Dark sidebar fixture</title><p>Local dark page</p>
            """, baseURL: nil)
        for _ in 0..<100 {
            if model.pageBackgroundColor.map(SearchPageColor.isDark) == true { break }
            await settle(25)
        }
        try require(model.pageBackgroundColor.map(SearchPageColor.isDark) == true &&
                    model.pageThemeColor.map(SearchPageColor.isDark) == false,
                    "The viewport backdrop must follow the dark document even with a light theme-color")
        let darkBackdrop = NSColor(srgbRed: 0.10, green: 0.16, blue: 0.13, alpha: 1)
        view.underPageBackgroundColor = darkBackdrop

        for layout in [TabLayout.left, .right, .icons, .top] {
            var preferences = model.preferences
            preferences.appearance.tabLayout = layout
            model.updatePreferences(preferences)
            await settle(360)
            host.layoutSubtreeIfNeeded()
            let frame = view.convert(view.bounds, to: host)
            let left = layout == .left || layout == .icons ? layout.sidebarWidth : 0
            let right = layout == .right ? layout.sidebarWidth : 0
            let inset: CGFloat = layout.isVertical ? 10 : 0
            let color = view.underPageBackgroundColor?.usingColorSpace(.sRGB)
            try require(model.webView(for: id) === view && view.window === window &&
                        abs((color?.greenComponent ?? 0) - darkBackdrop.greenComponent) < 0.005 &&
                        abs(frame.minX - host.bounds.minX - left - inset) < 2 &&
                        abs(frame.maxX - host.bounds.maxX + right + inset) < 2,
                        "Changing to \(layout) must fit the existing WebKit view without resetting its background: page=\(frame), host=\(host.bounds), color=\(String(describing: color))")

            let handle = resizeHandle(in: host)
            try require((handle != nil) == layout.hasResizableSidebar, "Only full sidebars must expose a resize handle")
            guard let handle else { continue }
            try verifyResizeCursor(handle, host: host, window: window)
            let dragOut: CGFloat = layout == .right ? -1_000 : 1_000
            try resize(handle, dx: dragOut)
            await settle(90)
            let maximum = Int(TabSidebarWidth.maximum(in: host.bounds.width))
            try require(model.preferences.appearance.tabSidebarWidth == maximum,
                        "Dragging out must stop at the window's maximum width")
            let saved = try await store.execute(["op": "snapshot"])
            try require(saved.preferences.appearance.tabSidebarWidth == maximum, "The chosen width must persist in the profile")
            try resize(handle, dx: -dragOut)
            await settle(90)
            try require(model.preferences.appearance.tabSidebarWidth == TabSidebarWidth.minimum,
                        "Dragging in must stop at the minimum width")
            try resize(handle, dx: 0, clicks: 2)
            await settle(90)
            try require(model.preferences.appearance.tabSidebarWidth == nil, "Double-click must restore the default width")
        }
    }

    @MainActor private static func verifySidebarGlass() throws {
        func greenComponent(over color: Color, glass: Double, opaque: Bool, photo: Bool = false,
                            drawsCard: Bool = true) throws -> CGFloat {
            let renderer = ImageRenderer(content: ZStack {
                color
                if drawsCard {
                    SidebarCardSurface(palette: AerPalette(.light, neutral: true), dark: false,
                                       wallpaperGlass: glass, reduceTransparency: opaque, photoGlass: photo)
                }
            }.frame(width: 100, height: 100))
            guard let image = renderer.cgImage,
                  let pixel = NSBitmapImageRep(cgImage: image).colorAt(x: 50, y: 50)?.usingColorSpace(.sRGB) else {
                throw TestFailure(description: "Could not render and sample the tab sidebar card")
            }
            return pixel.greenComponent
        }
        let green = Color(red: 0, green: 1, blue: 0)
        let red = Color(red: 1, green: 0, blue: 0)
        let homeDifference = try greenComponent(over: green, glass: 1, opaque: false)
            - greenComponent(over: red, glass: 1, opaque: false)
        let siteDifference = try greenComponent(over: green, glass: 0, opaque: false)
            - greenComponent(over: red, glass: 0, opaque: false)
        let opaqueDifference = try greenComponent(over: green, glass: 0, opaque: true)
            - greenComponent(over: red, glass: 0, opaque: true)
        try require(homeDifference > 0.15 && homeDifference > siteDifference + 0.10 && abs(opaqueDifference) < 0.02,
                    "Wallpaper color must show through home glass while Reduce Transparency stays opaque: home=\(homeDifference), site=\(siteDifference), opaque=\(opaqueDifference)")
        let greenPhoto = try greenComponent(over: green, glass: 1, opaque: false, photo: true)
        let redPhoto = try greenComponent(over: red, glass: 1, opaque: false, photo: true)
        let greenWallpaper = try greenComponent(over: green, glass: 0, opaque: false, drawsCard: false)
        let redWallpaper = try greenComponent(over: red, glass: 0, opaque: false, drawsCard: false)
        try require(abs(greenPhoto - greenWallpaper) < 0.01 && abs(redPhoto - redWallpaper) < 0.01,
                    "The custom photo sidebar must match unobstructed wallpaper: green=\(greenPhoto)/\(greenWallpaper), red=\(redPhoto)/\(redWallpaper)")
    }

    @MainActor private static func verifyResizeCursor(_ handle: PinnedTabsResizeView, host: NSView,
                                                      window: NSWindow) throws {
        let point = handle.convert(NSPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil)
        let hit = host.hitTest(host.superview?.convert(point, from: nil) ?? point)
        try require(hit === handle, "The inner edge must hit the native resize handle")
        guard let event = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                            clickCount: 0, pressure: 0) else {
            throw TestFailure(description: "Could not create a native resize cursor event")
        }
        let previous = NSCursor.current
        defer { previous.set() }
        NSCursor.arrow.set()
        handle.cursorUpdate(with: event)
        try require(NSCursor.current == .resizeLeftRight, "Hovering the resize handle must select the horizontal resize cursor")
        handle.mouseExited(with: event)
        try require(NSCursor.current == .arrow, "Leaving the resize handle must release the horizontal resize cursor")
    }

    @MainActor private static func resizeHandle(in view: NSView) -> PinnedTabsResizeView? {
        if let handle = view as? PinnedTabsResizeView, view.identifier?.rawValue == "aer-tab-sidebar-resize" { return handle }
        return view.subviews.lazy.compactMap { resizeHandle(in: $0) }.first
    }

    @MainActor private static func resize(_ handle: PinnedTabsResizeView, dx: CGFloat, clicks: Int = 1) throws {
        guard let window = handle.window else { throw TestFailure(description: "Resize handle must be attached") }
        let start = handle.convert(NSPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil)
        func event(_ type: NSEvent.EventType, offset: CGFloat) throws -> NSEvent {
            guard let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: start.x + offset, y: start.y),
                                                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                clickCount: clicks, pressure: type == .leftMouseUp ? 0 : 1) else {
                throw TestFailure(description: "Could not create a native sidebar resize event")
            }
            return event
        }
        handle.mouseDown(with: try event(.leftMouseDown, offset: 0))
        if clicks == 1 { handle.mouseDragged(with: try event(.leftMouseDragged, offset: dx)) }
        handle.mouseUp(with: try event(.leftMouseUp, offset: dx))
    }

    @MainActor private static func verifyHomeTabEntrance() async throws {
        let model = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent(),
                                 automaticallyShowWelcome: false)
        await model.restore()
        let host = ChromeHost(rootView: BrowserRootView(model: model))
        let window = BrowserWindow(contentRect: NSRect(x: -1800, y: 40, width: 800, height: 540),
                                   styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { model.shutdown(); window.orderOut(nil); window.contentView = nil; window.close() }
        await settle(250)
        host.layoutSubtreeIfNeeded()
        guard model.isNewPage, model.pages.count == 1,
              probe("tab-strip", in: host) == nil, let plus = probe("add-tab", in: host) else {
            throw TestFailure(description: "The fixture needs one home tab and a visible New Tab command")
        }

        func sample(_ name: () -> String) async -> [CGFloat] {
            var positions: [CGFloat] = []
            for _ in 0..<28 {
                await settle(12)
                host.layoutSubtreeIfNeeded()
                if let view = probe(name(), in: host) {
                    positions.append(view.convert(view.bounds, to: host).midY)
                }
            }
            return positions
        }

        let plusFrame = plus.convert(plus.bounds, to: host)
        try postClick(NSPoint(x: plusFrame.midX, y: plusFrame.midY), in: host, window: window)
        let rowPositions = await sample { "tab-strip" }
        let motionAllowed = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        try require(model.isNewPage && model.pages.count == 2 && !rowPositions.isEmpty,
                    "Clicking New Tab must create and immediately select a blank tab and reveal the row")
        if motionAllowed, let final = rowPositions.last {
            try require(rowPositions.contains { abs($0 - final) > 1 },
                        "The initially hidden tab row must travel through intermediate positions: \(rowPositions)")
        }

        // Both the native menu shortcut and the toolbar dispatch this command.
        model.newPage()
        let tabPositions = await sample { "tab-slot-" + model.activeTabID }
        try require(model.isNewPage && model.pages.count == 3 && !tabPositions.isEmpty,
                    "Opening another blank tab must add it to the existing row")
        if motionAllowed, let final = tabPositions.last {
            try require(tabPositions.contains { abs($0 - final) > 1 },
                        "The new tab must travel through intermediate positions: \(tabPositions)")
        }
        var preferences = model.preferences
        preferences.appearance.interfaceAnimations = false
        model.updatePreferences(preferences)
        await settle(150)
        model.newPage()
        let disabledPositions = await sample { "tab-slot-" + model.activeTabID }
        try require(!disabledPositions.isEmpty && disabledPositions.allSatisfy { abs($0 - disabledPositions[0]) < 1 },
                    "The interface animation setting must skip the new-tab reveal: \(disabledPositions)")

        let extraTabs = (0..<28).map { PageRecord(id: "extra-\($0)", title: "", url: "") }
        model.pages += extraTabs
        await settle(220)
        try require(probe("tab-overflow", in: host) != nil,
                    "A crowded top row must show the overflow button")
        if let last = extraTabs.last {
            model.activateTab(last.id)
            await settle(220)
            try require(probe("tab-select-" + last.id, in: host) != nil,
                        "An activated overflow tab must come into view in the glass row")
        }
        print("PASS: revealing the home tab row, inserting new tabs, animation settings and overflow")
    }

    @MainActor private static func verifySetupGuide() async throws {
        let model = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent(),
                                 automaticallyShowWelcome: true)
        await model.restore()
        let host = ChromeHost(rootView: BrowserRootView(model: model))
        let window = NSWindow(contentRect: NSRect(x: -1800, y: 40, width: 800, height: 540),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { model.shutdown(); window.orderOut(nil); window.contentView = nil; window.close() }
        var openedSettings = false
        model.onOpenSettings = { openedSettings = true }
        func welcomeInkSamples() throws -> Int {
            host.layoutSubtreeIfNeeded()
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                throw TestFailure(description: "Cannot sample the first-run window")
            }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let canvas = bitmap.colorAt(x: 20, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB)
            guard let canvas else { throw TestFailure(description: "Cannot sample the Welcome canvas") }
            var marks = 0
            for y in stride(from: bitmap.pixelsHigh / 4, to: bitmap.pixelsHigh * 3 / 4, by: 5) {
                for x in stride(from: bitmap.pixelsWide / 4, to: bitmap.pixelsWide * 3 / 4, by: 5) {
                    guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if abs(pixel.greenComponent - canvas.greenComponent) > 0.23 { marks += 1 }
                }
            }
            return marks
        }
        await settle(45)
        let initialInk = try welcomeInkSamples()
        await settle(620)
        let settledInk = try welcomeInkSamples()
        try require(settledInk > 20, "The first-run Welcome content must become visible")
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            try require(initialInk * 3 > settledInk * 2,
                        "Reduce Motion must show Welcome immediately: \(initialInk) → \(settledInk)")
        } else {
            try require(initialInk * 3 < settledInk,
                        "On first launch the canvas must settle before Welcome content fades in: \(initialInk) → \(settledInk)")
        }
        try require(model.welcomePresented, "A fresh profile must show Welcome")
        for _ in 0..<3 {
            try pressReturn(in: window)
            await settle(350)
        }
        await settle(500)
        guard let sheet = window.attachedSheet else { throw TestFailure(description: "First-run guide must attach to the browser window") }
        try require(probe("bookmarks-button", in: host) == nil,
                    "The first new tab must hide the bookmarks button")
        try pressReturn(in: sheet)
        await settle(600)
        try require(window.attachedSheet == nil && !model.setupGuidePresented && openedSettings,
                    "The guide's default action must dismiss the sheet and open settings")
    }


    @MainActor private static func verifySidebarToolbar(privateMode: Bool) async throws {
        guard let fixture = ProcessInfo.processInfo.environment["AER_TOOLBAR_FIXTURE_URL"],
              let first = URL(string: fixture + "/dock-first"),
              let address = URL(string: fixture + "/" + String(repeating: "long-address-", count: 13) + "?q=tab#end") else {
            throw TestFailure(description: "Docked toolbar verification needs its local fixture pages")
        }
        let store = CoreStore(inMemory: ())
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent(),
                                 automaticallyShowWelcome: false, isPrivate: privateMode)
        await model.restore()
        var settings = model.preferences
        settings.appearance.alwaysShowAddressBar = true
        settings.appearance.tabLayout = .left
        settings.appearance.tabSidebarWidth = 156
        settings.appearance.interfaceAnimations = false
        try require(!settings.appearance.moveToolbarButtonsWithTabs, "The restored profile must default to the original toolbar")
        model.updatePreferences(settings)
        let navigation = SettingsNavigationState()
        let embedded = SettingsRootView(model: model, navigation: navigation, embedded: true,
                                        showDownloads: {}, showImport: {})
        let host = ChromeHost(rootView: BrowserRootView(model: model, settings: embedded))
        let window = BrowserWindow(contentRect: NSRect(x: 90, y: 90, width: 700, height: 500),
                                   styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.tabModel = model
        window.contentView = host
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        defer { model.shutdown(); window.orderOut(nil); window.contentView = nil; window.close() }
        func wait(_ message: String, _ predicate: () -> Bool) async throws {
            for _ in 0..<95 {
                host.layoutSubtreeIfNeeded()
                if predicate() { return }
                await settle(28)
            }
            throw TestFailure(description: message)
        }
        func rawFrame(_ view: NSView) -> CGRect { view.convert(view.bounds, to: host) }
        func topFrame(_ rect: CGRect) -> CGRect {
            host.isFlipped ? rect : CGRect(x: rect.minX, y: host.bounds.height - rect.maxY, width: rect.width, height: rect.height)
        }
        func rect(_ name: String) throws -> CGRect {
            guard let view = probe(name, in: host) else { throw TestFailure(description: "Missing visible control: " + name) }
            return topFrame(rawFrame(view))
        }
        func count(_ name: String, in view: NSView) -> Int {
            (view.identifier?.rawValue == "aer-layout-" + name ? 1 : 0) + view.subviews.reduce(0) { $0 + count(name, in: $1) }
        }
        func checkTopButtons() throws {
            let address = try rect("search-shell"), navigation = try rect("toolbar-reload"), menu = try rect("toolbar-menu")
            try require(abs(address.midY - navigation.midY) < 5 && abs(menu.midY - navigation.midY) < 5 &&
                        probe("toolbar-sidebar-navigation", in: host) == nil,
                        "Disabled, Top and Icons modes must preserve the original top strip")
        }
        model.navigate(first)
        let selected = model.activeID
        guard let web = model.webView(for: selected) else { throw TestFailure(description: "Visible WebKit page required") }
        do {
            try await wait("First document and actual native window must be ready") {
                NSApp.isActive && window.isKeyWindow && web.url == first && !web.isLoading && probe("toolbar-menu", in: host) != nil
            }
        } catch {
            throw TestFailure(description: "First document not ready (private=\(privateMode), appActive=\(NSApp.isActive), key=\(window.isKeyWindow), loaded=\(web.url == first), loading=\(web.isLoading), menu=\(probe("toolbar-menu", in: host) != nil))")
        }
        model.navigate(address)
        try await wait("Second document must be loaded with real window history") { web.url == address && !web.isLoading && model.canGoBack }
        _ = try await web.evaluateJavaScript("document.body.style.minHeight='2200px'; window.scrollTo(0,180); window.dockFixture=717;")
        await settle(360)
        guard let originalField = field(in: host), let traffic = window.standardWindowButton(.closeButton) else {
            throw TestFailure(description: "The native field and traffic lights are required")
        }
        try checkTopButtons()
        if !privateMode {
            var motionSettings = settings
            let allowMotion = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            let controlNames = ["toolbar-reload", "add-tab"]
            func frames() throws -> [CGRect] { try controlNames.map { try rect($0) } }
            func setDocked(_ docked: Bool) {
                motionSettings.appearance.moveToolbarButtonsWithTabs = docked
                model.updatePreferences(motionSettings)
            }
            func sample(_ docked: Bool) async throws -> [[CGRect]] {
                setDocked(docked)
                var positions: [[CGRect]] = []
                for _ in 0..<18 {
                    await settle(13)
                    host.layoutSubtreeIfNeeded()
                    positions.append(try frames())
                    for name in controlNames {
                        try require(count(name, in: host) == 1, "The compositor's artwork must not duplicate any native controls")
                    }
                }
                return positions
            }
            func at(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
                abs(lhs.midX - rhs.midX) < 2 && abs(lhs.midY - rhs.midY) < 2
            }
            func check(_ positions: [[CGRect]], from start: [CGRect], to end: [CGRect], immediate: Bool = false) throws {
                for (index, button) in controlNames.enumerated() {
                    try require(!at(start[index], end[index]), "The fixture needs two distinct endpoints")
                    let path = positions.map { $0[index] }
                    try require(!path.isEmpty && path.allSatisfy { at($0, start[index]) || at($0, end[index]) },
                                "\(button) must stay at its fixed endpoints, never move through the page: \(path.map { CGPoint(x: $0.midX, y: $0.midY) })")
                    try require(path.suffix(3).allSatisfy { at($0, end[index]) }, "The toolbar must settle at its requested endpoint")
                    if immediate {
                        try require(path.dropFirst(2).allSatisfy { at($0, end[index]) }, "Motion disabled must switch without a fade")
                    }
                }
            }
            var rightDocked: [CGRect] = []
            for (layout, width) in [(TabLayout.left, 700), (.right, 1040)] {
                window.setContentSize(NSSize(width: width, height: 500))
                motionSettings.appearance.tabLayout = layout
                motionSettings.appearance.interfaceAnimations = false
                setDocked(false)
                await settle(380)
                let top = try frames(), restingAddress = try rect("search-shell")
                let instant = try await sample(true), sidebar = try frames()
                try check(instant, from: top, to: sidebar, immediate: true)
                let dockedAddress = try rect("search-shell")
                try require(dockedAddress == restingAddress, "Resting address must not move or change width on docking")
                setDocked(false)
                await settle(130)
                motionSettings.appearance.interfaceAnimations = true
                model.updatePreferences(motionSettings)
                let trace = allowMotion ? try await ToolbarFadePixels.begin(in: window, top: top[1], sidebar: sidebar[1]) : nil
                await settle(95)
                let incoming = try await sample(true)
                await settle(125)
                let fadeIn = trace?.1.drain() ?? []
                let outgoing = try await sample(false)
                await settle(125)
                let fadeOut = trace?.1.drain() ?? []
                if let (stream, _) = trace { try await stream.stopCapture() }
                try check(incoming, from: top, to: sidebar, immediate: !allowMotion)
                try check(outgoing, from: sidebar, to: top, immediate: !allowMotion)
                if trace != nil {
                    try ToolbarFadePixels.verify(fadeIn, fromTop: true, label: "\(layout) into sidebar")
                    try ToolbarFadePixels.verify(fadeOut, fromTop: false, label: "\(layout) back to toolbar")
                }
                if layout == .right { rightDocked = sidebar }
            }
            if allowMotion {
                model.openSearch()
                try await wait("Focusing the native address before rapid reversal") { originalField.currentEditor() != nil }
                await settle(355)
                let top = try frames(), search = try rect("search-shell")
                let editor = originalField.currentEditor()
                setDocked(true)
                await settle(35)
                let reversal = try await sample(false)
                try check(reversal, from: rightDocked, to: top)
                let restoredSearch = try rect("search-shell")
                try require(originalField.currentEditor() === editor && model.searchExpanded && search == restoredSearch,
                            "Rapid reversal must not move the native address editor or lose focus")
                model.dismissSearch()
                await settle(355)
            }
            model.updatePreferences(settings)
            await settle(390)
            print("PASS: bidirectional toolbar fades at fixed endpoints, rapid reversal, stable native address and instant motion-disabled path")
        }
        settings.appearance.moveToolbarButtonsWithTabs = true
        model.updatePreferences(settings)
        try await wait("Opting in must actually mount the toolbar groups in an ordinary sidebar") { probe("toolbar-sidebar-navigation", in: host) != nil }
        for (layout, width, preferred) in [(TabLayout.left, 700, 156), (.right, 700, 156), (.left, 1040, 244), (.right, 1040, 244)] {
            window.setContentSize(NSSize(width: width, height: 500))
            settings.appearance.tabLayout = layout
            settings.appearance.tabSidebarWidth = preferred
            model.updatePreferences(settings)
            await settle(400)
            let rail = try rect("tab-sidebar-card"), navigation = try rect("toolbar-sidebar-navigation")
            let list = try rect("tab-strip"), actions = try rect("toolbar-sidebar-actions"), shell = try rect("search-shell")
            let expectedLeft = layout == .left
            try require((rail.midX < host.bounds.midX) == expectedLeft &&
                        navigation.maxY <= list.minY + 1 && list.maxY <= actions.minY + 1 &&
                        rail.insetBy(dx: -2, dy: -2).contains(navigation) && rail.insetBy(dx: -2, dy: -2).contains(actions),
                        "Navigation, tabs and actions must fit the actual rail, in that order: \(rail), \(navigation), \(list), \(actions)")
            try require(shell.maxY <= navigation.minY && shell.width > 0 && field(in: host) === originalField &&
                        window.standardWindowButton(.closeButton) === traffic && topFrame(rawFrame(traffic)).midX < 60,
                        "Docking must leave collapsed search and macOS traffic lights in the original header")
            let buttons = ["download-button", "add-tab", "toolbar-menu"] + (privateMode ? [] : ["bookmarks-button"])
            for name in buttons {
                let button = try rect(name)
                let outer = expectedLeft ? button.maxX : button.minX
                let contentBoundary = expectedLeft ? CGFloat(preferred) - 12 : CGFloat(width - preferred) + 12
                try require(actions.insetBy(dx: -2, dy: -2).contains(button) && count(name, in: host) == 1 &&
                            (expectedLeft ? outer <= contentBoundary + 1 : outer >= contentBoundary - 1),
                            "Each toolbar action owns one visible, unclipped target outside its resize handle: \(name) \(button)")
            }
            try require(count("toolbar-back", in: host) == 1 && count("toolbar-forward", in: host) == 1 &&
                        count("toolbar-reload", in: host) == 1, "Moving controls must not duplicate their native targets")
        }
        try require(model.activeID == selected && model.webView(for: selected) === web && web.url == address,
                    "Changing placement must not replace or reselect the WebKit page")
        let docState = try await web.evaluateJavaScript("window.dockFixture + ':' + window.scrollY") as? String
        try require(docState == "717:180", "Docking must preserve live JS and the page's scroll position, got \(docState ?? "missing")")
        // Exercise the live button only after checking WebKit scroll.
        // Opening/closing an actual tab is a separate navigation event.
        if !privateMode && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let destination = try rect("add-tab")
            var flying = settings
            flying.appearance.moveToolbarButtonsWithTabs = false
            model.updatePreferences(flying)
            await settle(145)
            let source = try rect("add-tab")
            flying.appearance.interfaceAnimations = true
            model.updatePreferences(flying)
            await settle(60)
            let beforeClick = model.pages.count
            flying.appearance.moveToolbarButtonsWithTabs = true
            model.updatePreferences(flying)
            await settle(48)
            let current = try rect("add-tab")
            try require(abs(destination.midX - current.midX) < 1 && abs(destination.midY - current.midY) < 1,
                        "Only the incoming native button must already be at its target")
            let oldPoint = topFrame(source)
            try postClick(CGPoint(x: oldPoint.midX, y: oldPoint.midY), in: host, window: window)
            await settle(33)
            try require(model.pages.count == beforeClick, "Retiring artwork must not handle native pointer events")
            let newPoint = topFrame(destination)
            try postClick(CGPoint(x: newPoint.midX, y: newPoint.midY), in: host, window: window)
            try await wait("The new live control handles a click while the artwork fades") {
                model.pages.count == beforeClick + 1
            }
            model.closeTab(model.activeTabID)
            model.updatePreferences(settings)
            await settle(210)
        }
        model.openSearch()
        try await wait("The existing native editor still focuses with search in the main page area") {
            model.searchExpanded && originalField.currentEditor() != nil
        }
        guard let editor = originalField.currentEditor() as? NSTextView else { throw TestFailure(description: "The native address editor is missing") }
        if !privateMode { try require(editor.string == address.absoluteString, "The dock must preserve the complete long URL on expansion") }
        let expanded = try rect("search-shell"), rail = try rect("tab-sidebar-card")
        try require(expanded.maxX <= rail.minX + 2, "Expanded search must stay in the page area, not inside the right rail")
        settings.appearance.moveToolbarButtonsWithTabs = false
        model.updatePreferences(settings)
        await settle(350)
        try require(field(in: host) === originalField && originalField.currentEditor() === editor && model.searchExpanded,
                    "Turning docking off while typing must keep editor identity and focus")
        model.dismissSearch()
        await settle(320)
        try checkTopButtons()
        settings.appearance.moveToolbarButtonsWithTabs = true
        for layout in [TabLayout.icons, .top] {
            settings.appearance.tabLayout = layout
            model.updatePreferences(settings)
            await settle(360)
            try checkTopButtons()
            try require(model.preferences.appearance.moveToolbarButtonsWithTabs,
                        "Inapplicable layouts remember the opt-in")
        }
        settings.appearance.tabLayout = .left
        model.updatePreferences(settings)
        await settle(360)
        model.toggleTabs()
        try await wait("The tab shortcut's drawer still opens from the docked plus anchor") { probe("popup", in: host) != nil }
        let popup = try rect("popup"), plus = try rect("add-tab")
        try require(popup.height >= 120 && popup.maxY < plus.minY && popup.minY > 0,
                    "The existing tab drawer must open above the docked bottom anchor and stay in the window")
        model.dismissTabs()
        await settle(300)
        guard let back = probe("toolbar-back", in: host), let add = probe("add-tab", in: host) else {
            throw TestFailure(description: "Mounted side toolbar controls are not present")
        }
        let backFrame = rawFrame(back)
        try await click(CGPoint(x: backFrame.midX, y: backFrame.midY), in: host, window: window)
        try await wait("Native sidebar Back must navigate the selected document") { web.url == first && !web.isLoading }
        guard let downloads = probe("download-button", in: host) else {
            throw TestFailure(description: "Downloads must not be lost when moved")
        }
        try await click(downloads, host: host, window: window)
        try await wait("Docked Downloads must invoke its real action") { model.panel == .downloads || model.isDownloadsTabSelected }
        if model.isDownloadsTabSelected { model.closeTab(BrowserModel.UtilityTab.downloads.rawValue) }
        else { model.panel = nil }
        await settle(350)
        let before = model.pages.count
        let addFrame = rawFrame(add)
        try await click(CGPoint(x: addFrame.midX, y: addFrame.midY), in: host, window: window)
        try await wait("Native sidebar plus must open exactly one tab") { model.pages.count == before + 1 }
        if !privateMode {
            model.previewCreateSpace(name: "Fixture space", symbol: "folder", color: 0, activate: false)
            settings.appearance.showSpaceButtons = true
            model.updatePreferences(settings)
            try await wait("The Space switcher must share the rail while it is visible") { probe("spaces-button", in: host) != nil }
            let space = try rect("spaces-button"), list = try rect("tab-strip"), rail = try rect("tab-sidebar-card")
            try require(space.maxY <= list.minY + 1 && rail.contains(space), "Docked Spaces remain reachable above tabs")
            window.setContentSize(NSSize(width: 1040, height: 700))
            model.showSettingsTab()
            try await wait("Actual embedded Settings search must mount") { probe("settings-search-field", in: host) != nil }
            guard let search = probe("settings-search-field", in: host) else {
                throw TestFailure(description: "No Settings search field")
            }
            try await click(search, host: host, window: window)
            try await wait("The native Settings search editor receives focus") { window.firstResponder is NSTextView }
            for char in ["Move toolbar buttons with tabs", "\r"] {
                guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: char, charactersIgnoringModifiers: char, isARepeat: false,
                    keyCode: char == "\r" ? 36 : 0) else {
                    throw TestFailure(description: "Cannot create the Settings search event")
                }
                window.sendEvent(event)
                await settle(160)
            }
            try await wait("Settings search must reveal the actual toggle in Tabs and toolbar") {
                guard let toggle = probe("settings-toolbar-with-tabs", in: host) else { return false }
                let frame = rawFrame(toggle)
                return navigation.selection == .tabs && host.bounds.contains(CGPoint(x: frame.midX, y: frame.midY))
            }
            guard let toggle = probe("settings-toolbar-with-tabs", in: host) else {
                throw TestFailure(description: "No Settings toggle")
            }
            try await click(toggle, host: host, window: window)
            try await wait("Actual Settings click disables docking") {
                !model.preferences.appearance.moveToolbarButtonsWithTabs && probe("toolbar-sidebar-navigation", in: host) == nil
            }
            try await click(toggle, host: host, window: window)
            try await wait("Actual Settings click enables docking") {
                model.preferences.appearance.moveToolbarButtonsWithTabs && probe("toolbar-sidebar-navigation", in: host) != nil
            }
            let snapshot = try await store.execute(["op": "snapshot"])
            try require(snapshot.preferences.appearance.moveToolbarButtonsWithTabs, "The Swift/CoreStore round-trip must retain the toggle")
            for title in ["Move toolbar buttons with tabs", "Переносить кнопки вместе с вкладками"] {
                try require(SettingsSearchIndex.results(for: title, isPrivate: false).first?.anchor == "toolbar-with-tabs",
                            "The toggle must be findable in both Settings languages")
            }
        }
        print("PASS: sidebar toolbar geometry/action/focus/live WebKit and layout exclusions, private=\(privateMode)")
    }

    @MainActor private static func verifyPersistentAddressBar() async throws {
        guard let fixture = ProcessInfo.processInfo.environment["AER_TOOLBAR_FIXTURE_URL"],
              let first = URL(string: fixture + "/"),
              let second = URL(string: fixture + "/address/" + String(repeating: "long-path-", count: 20) + "?from=toolbar#section") else {
            throw TestFailure(description: "Persistent address checks need the local toolbar fixture")
        }
        let store = CoreStore(inMemory: ())
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), automaticallyShowWelcome: false)
        await model.restore()
        let host = ChromeHost(rootView: BrowserRootView(model: model))
        let window = NSWindow(contentRect: NSRect(x: -1800, y: 40, width: 720, height: 540),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { model.shutdown(); window.orderOut(nil); window.contentView = nil; window.close() }
        await settle(250)
        guard let originalField = field(in: host) else {
            throw TestFailure(description: "Persistent mode must reuse the native address field")
        }
        model.navigate(first)
        await settle(420)
        var stored = try JSONSerialization.jsonObject(with: JSONEncoder().encode(model.preferences)) as? [String: Any] ?? [:]
        var appearance = stored["appearance"] as? [String: Any] ?? [:]
        appearance["alwaysShowAddressBar"] = true
        stored["appearance"] = appearance
        var preferences = try JSONDecoder().decode(Preferences.self,
                                                  from: JSONSerialization.data(withJSONObject: stored))
        model.updatePreferences(preferences)

        func addressFrame() throws -> CGRect {
            host.layoutSubtreeIfNeeded()
            guard let shell = probe("search-shell", in: host) else {
                throw TestFailure(description: "The address pill is missing")
            }
            return shell.convert(shell.bounds, to: host)
        }
        func restingAddressFrame() throws -> CGRect {
            let shell = try addressFrame()
            guard let reload = probe("toolbar-reload", in: host),
                  let menu = probe("toolbar-menu", in: host) else {
                throw TestFailure(description: "The address pill and toolbar controls must coexist")
            }
            let nav = reload.convert(reload.bounds, to: host)
            let actions = menu.convert(menu.bounds, to: host)
            let clearsNav = preferences.appearance.navigationOnLeft ? shell.minX >= nav.maxX : shell.maxX <= nav.minX
            try require(abs(shell.midY - nav.midY) < 3 && clearsNav && shell.maxX <= actions.minX && host.bounds.contains(shell),
                        "Resting address pill must stay between toolbar controls: \(shell), \(nav), \(actions)")
            return shell
        }

        await settle(450)
        let restingFrame = try restingAddressFrame()
        let firstURLWidth = (first.absoluteString as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width
        try require((39...61).contains(restingFrame.width - firstURLWidth),
                    "A short address must have only icon and normal edge padding: pill=\(restingFrame.width), text=\(firstURLWidth)")
        try require(field(in: host) === originalField && originalField.currentEditor() == nil && !model.searchExpanded,
                    "Enabling the setting must not focus or replace the native editor")

        try postClick(NSPoint(x: restingFrame.midX, y: restingFrame.midY), in: host, window: window)
        var openingFrames: [CGRect] = []
        for _ in 0..<12 {
            await settle(25)
            openingFrames.append(try addressFrame())
        }
        await settle(130)
        let openedFrame = try addressFrame()
        try require(model.searchExpanded && openedFrame.width > restingFrame.width + 100 &&
                    abs(openedFrame.midY - restingFrame.midY) > 45 && openedFrame.height > restingFrame.height,
                    "Clicking the toolbar must morph into the original expanded search")
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            try require(openingFrames.contains { frame in
                abs(frame.midY - restingFrame.midY) > 3 && abs(frame.midY - openedFrame.midY) > 3
            }, "The shell must travel through intermediate positions when movement is enabled: \(openingFrames)")
        }
        guard let editor = originalField.currentEditor() as? NSTextView else {
            throw TestFailure(description: "The animated search must focus its existing native editor")
        }
        try require(editor.string == first.absoluteString && field(in: host) === originalField,
                    "The clicked editor must already contain the current full URL")
        editor.selectAll(nil)
        editor.insertText(second.absoluteString, replacementRange: editor.selectedRange())
        await settle(300)
        let editingFrame = try addressFrame()
        try require(editingFrame == openedFrame && model.searchText == second.absoluteString &&
                    model.searchEdited && originalField.currentEditor() === editor,
                    "Typing a longer URL must keep the expanded frame and its native draft")
        model.openSearch()
        await settle(160)
        try require(model.searchEdited && (originalField.currentEditor() as? NSTextView)?.string == second.absoluteString,
                    "A repeated find-address shortcut must select the draft without discarding it")
        guard let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil,
                                           characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                           isARepeat: false, keyCode: 53) else {
            throw TestFailure(description: "Could not construct Escape for the persistent edit")
        }
        NSApp.postEvent(escape, atStart: false)
        await settle(420)
        let restoredFrame = try restingAddressFrame()
        try require(originalField.stringValue == first.absoluteString && originalField.currentEditor() == nil &&
                    !model.searchExpanded && abs(restoredFrame.width - restingFrame.width) < 2,
                    "Escape must restore the current URL, page focus and compact width")

        model.openSearch()
        await settle(360)
        guard let shortcutEditor = originalField.currentEditor() as? NSTextView else {
            throw TestFailure(description: "The existing shortcut must focus the persistent field")
        }
        try require(shortcutEditor.string == first.absoluteString, "The shortcut must retain the full current address")
        shortcutEditor.selectAll(nil)
        shortcutEditor.insertText(second.absoluteString, replacementRange: shortcutEditor.selectedRange())
        try pressReturn(in: window)
        await settle(480)
        try require(model.currentPageLink == second.absoluteString && originalField.currentEditor() == nil,
                    "Return must navigate and then restore the resting address pill")
        let longFrame = try restingAddressFrame()
        let fullTextWidth = (second.absoluteString as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width
        try require(longFrame.width > restingFrame.width + 60 && longFrame.width < fullTextWidth,
                    "A long URL must grow only into the available toolbar gap")
        model.openSearch()
        await settle(360)
        try require((originalField.currentEditor() as? NSTextView)?.string == second.absoluteString,
                    "An address clipped in the toolbar must still be complete in the reopened editor")
        model.dismissSearch()
        await settle(400)

        for layout in [TabLayout.left, .right, .icons] {
            preferences.appearance.tabLayout = layout
            preferences.appearance.navigationOnLeft = layout != .right
            model.updatePreferences(preferences)
            await settle(400)
            _ = try restingAddressFrame()
        }
        let snapshot = try await store.execute(["op": "snapshot"])
        let persisted = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot.preferences))
            as? [String: Any]
        try require((persisted?["appearance"] as? [String: Any])?["alwaysShowAddressBar"] as? Bool == true,
                    "The Rust profile must persist the opted-in address bar")
        for query in ["Always show the address bar", "Всегда показывать адресную строку"] {
            let matches = SettingsSearchIndex.results(for: query, isPrivate: false)
            try require(matches.first?.anchor == "always-show-address-bar" &&
                        !SettingsSearchIndex.results(for: query, isPrivate: true).contains { $0.anchor == "always-show-address-bar" },
                        "The regular-window setting must be discoverable in both languages")
        }
        preferences.appearance.animateSearchField = false
        preferences.appearance.interfaceAnimations = false
        preferences.appearance.tabLayout = .top
        preferences.appearance.navigationOnLeft = true
        model.updatePreferences(preferences)
        model.navigate(first)
        await settle(420)
        let stillFrame = try restingAddressFrame()
        model.openSearch()
        await settle(45)
        let immediateFrame = try addressFrame()
        try require(abs(immediateFrame.midY - stillFrame.midY) > 45 && immediateFrame.height > stillFrame.height,
                    "Turning off movement must reveal the expanded address in the first frame")
        guard let stillEditor = originalField.currentEditor() as? NSTextView else {
            throw TestFailure(description: "Turning off movement must still provide a native editor")
        }
        stillEditor.selectAll(nil)
        stillEditor.insertText(second.absoluteString, replacementRange: stillEditor.selectedRange())
        try pressReturn(in: window)
        var submittedFrames: [CGRect] = []
        for _ in 0..<8 {
            await settle(16)
            if !model.searchExpanded { submittedFrames.append(try addressFrame()) }
        }
        await settle(350)
        let submittedFrame = try restingAddressFrame()
        try require(model.currentPageLink == second.absoluteString && originalField.currentEditor() == nil,
                    "Return without movement must still navigate and release address focus")
        try require(!submittedFrames.isEmpty && submittedFrames.allSatisfy {
            abs($0.width - submittedFrame.width) < 1 && abs($0.midY - submittedFrame.midY) < 1
        }, "Return without movement must immediately position the destination address: \(submittedFrames), final: \(submittedFrame)")

        model.newPage()
        await settle(420)
        guard let home = probe("search-shell", in: host) else { throw TestFailure(description: "New-tab search is missing") }
        let homeFrame = home.convert(home.bounds, to: host)
        try require(field(in: host) === originalField && originalField.stringValue.isEmpty && homeFrame.height > restingFrame.height,
                    "New tabs must keep their existing expanded search even when the persistent address bar is enabled")
        print("PASS: persistent address bar, native editing, layout, settings search and persistence")
    }


    @MainActor private static func verifyDeferredBackgroundLinks() async throws {
        guard let fixture = ProcessInfo.processInfo.environment["AER_TOOLBAR_FIXTURE_URL"],
              let guide = URL(string: fixture + "/background-guide"),
              let counters = URL(string: fixture + "/background-counts") else {
            throw TestFailure(description: "Background tab checks need the local browser fixture")
        }
        let store = CoreStore(inMemory: ())
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), automaticallyShowWelcome: false)
        await model.restore()
        let host = ChromeHost(rootView: BrowserRootView(model: model))
        let window = NSWindow(contentRect: NSRect(x: 90, y: 90, width: 800, height: 550),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { model.shutdown(); window.orderOut(nil); window.contentView = nil; window.close() }

        func wait(_ message: String, _ condition: () -> Bool) async throws {
            for _ in 0..<80 {
                if condition() { return }
                await settle(40)
            }
            throw TestFailure(description: message)
        }

        var mouseEventNumber = 50
        func clickLink(_ id: String, in view: WKWebView, modifiers: NSEvent.ModifierFlags = []) async throws {
            try await wait("Link source did not join its browser window") { view.window === window && view.bounds.width > 0 }
            await settle(180)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            window.makeFirstResponder(view)
            try await wait("Link window must be key before a trusted native click") { window.isKeyWindow }
            let position = try await view.evaluateJavaScript("""
                (() => { const r = document.getElementById('\(id)').getBoundingClientRect();
                         return {x: r.left + r.width / 2, y: r.top + r.height / 2}; })()
                """)
            guard let point = position as? [String: Double], let x = point["x"], let y = point["y"] else {
                throw TestFailure(description: "Could not locate the local link \(id)")
            }
            let contentPoint = NSPoint(x: x, y: view.isFlipped ? y : view.bounds.height - y)
            let location = view.convert(contentPoint, to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                mouseEventNumber += 1
                guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: modifiers,
                                                    timestamp: ProcessInfo.processInfo.systemUptime,
                                                    windowNumber: window.windowNumber, context: nil, eventNumber: mouseEventNumber,
                                                    clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) else {
                    throw TestFailure(description: "Could not create a native link click")
                }
                NSApp.sendEvent(event)
            }
        }

        func hits() async throws -> [String: Int] {
            let (data, _) = try await URLSession.shared.data(from: counters)
            return try JSONDecoder().decode([String: Int].self, from: data)
        }

        var prefs = model.preferences
        prefs.appearance.tabBehavior.newTabPosition = .afterCurrent
        var encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(prefs)) as? [String: Any] ?? [:]
        var encodedAppearance = encoded["appearance"] as? [String: Any] ?? [:]
        encodedAppearance["loadBackgroundTabsOnSelection"] = true
        encoded["appearance"] = encodedAppearance
        prefs = try JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: encoded))
        model.updatePreferences(prefs)

        let openerID = model.activeID
        model.navigate(guide)
        guard let opener = model.webView(for: openerID) else { throw TestFailure(description: "Missing link source WebView") }
        try await wait("Fixture guide did not load") { opener.url == guide && opener.title == "Background link fixture" && !opener.isLoading }
        await settle(220)
        func assertRelatedPopup() async throws {
            try await clickLink("popup", in: opener)
            do {
                try await wait("A normal linked popup must still create and select a live related view") {
                    model.activeID != openerID && model.activePage?.url.hasSuffix("/background-popup") == true &&
                        model.pageResourceState(model.activeID) == .loaded
                }
            } catch {
                let requests = try await hits()
                throw TestFailure(description: "\(error); tabs=\(model.pages.map(\.url)), active=\(model.activePage?.url ?? "none"), requests=\(requests)")
            }
            let popupID = model.activeID
            guard let popup = model.webView(for: popupID) else { throw TestFailure(description: "Missing popup WebView") }
            try await wait("A normal target-blank link with rel=opener lost its live opener") {
                popup.title == "Related popup" && !popup.isLoading
            }
            model.closeTab(popupID)
            try require(model.activeID == openerID, "Closing a real popup must return to its opener")
        }

        // Establish the same real-related-window behavior before and after opt-in.
        var initial = prefs
        var offJSON = encoded
        encodedAppearance.removeValue(forKey: "loadBackgroundTabsOnSelection")
        offJSON["appearance"] = encodedAppearance
        initial = try JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: offJSON))
        model.updatePreferences(initial)
        try await assertRelatedPopup()
        model.updatePreferences(prefs)

        try await clickLink("first", in: opener, modifiers: .command)
        do {
            try await wait("A normal ⌘-click must create a tab through WebKit") { model.pages.count == 2 }
        } catch {
            throw TestFailure(description: "\(error); source=\(opener.url?.absoluteString ?? "none")")
        }
        guard let first = model.pages.first(where: { $0.id != openerID }) else { throw TestFailure(description: "Missing background link tab") }
        await settle(350)
        let before = try await hits()
        try require(model.activeID == openerID && model.livePageCount == 1 &&
                    model.pageResourceState(first.id) == .unloaded && first.url == fixture + "/background-first" &&
                    (before["/background-first"] ?? 0) == 0 && (before["/background-icon"] ?? 0) == 0,
                    "With the option enabled, ⌘-click must leave a URL-only background tab and send no page or favicon request; got \(before), active=\(model.activeID == openerID), views=\(model.livePageCount)")
        model.activatePage(first.id)
        guard let firstView = model.webView(for: first.id) else { throw TestFailure(description: "Selecting tab did not create WebView") }
        try await wait("Selected background tab did not finish loading") {
            firstView.title == "Deferred tab loaded" && !firstView.isLoading
        }
        model.activatePage(openerID)
        model.activatePage(first.id)
        await settle(250)
        let after = try await hits()
        try require(after["/background-first"] == 1 && model.webView(for: first.id) === firstView,
                    "First selection must request the page once; later switching must reuse its document: \(after)")
        model.activatePage(openerID)
        await settle(180)

        try await clickLink("second", in: opener, modifiers: .command)
        try await wait("Second ⌘-click did not create a tab") { model.pages.count == 3 }
        guard let second = model.pages.last else { throw TestFailure(description: "Missing second background link") }
        try require(model.topLevelPages.map(\.id) == [openerID, first.id, second.id] && model.activeID == openerID,
                    "Tabs from one source must stay in click order without leaving that source")
        model.closeTab(second.id)
        await settle(190)
        let closed = try await hits()
        try require(model.activeID == openerID && (closed["/background-second"] ?? 0) == 0,
                    "Closing an untouched background tab must not load it")
        try require(model.reopenClosedPage() && model.activeID == second.id, "Reopening must select the same tab and URL")
        guard let reopened = model.webView(for: second.id) else { throw TestFailure(description: "Missing reopened WebView") }
        try await wait("Reopened tab did not finish loading") { reopened.title == "Deferred tab loaded" && !reopened.isLoading }
        let reopenedHits = try await hits()
        try require(reopenedHits["/background-second"] == 1,
                    "Reopen should load the restored background URL only once")

        model.activatePage(openerID)
        await settle(180)
        try await assertRelatedPopup()
        try await clickLink("split", in: opener, modifiers: .command)
        try await wait("Missing the deferred link for split placement") { model.pages.count == 4 }
        guard let split = model.pages.first(where: { $0.url.hasSuffix("/background-split") }) else {
            throw TestFailure(description: "Missing the split target")
        }
        try require(model.pageResourceState(split.id) == .unloaded && model.placePage(split.id, on: .right, fraction: 0.5) &&
                    model.activeID == openerID && model.visiblePageIDs.contains(split.id),
                    "Putting a deferred tab into a visible split must keep the source pane selected")
        guard let splitView = model.webView(for: split.id) else { throw TestFailure(description: "Missing split WebView") }
        try await wait("Revealing a deferred tab in split did not load its document") { splitView.title == "Deferred tab loaded" && !splitView.isLoading }
        let splitHits = try await hits()
        try require(splitHits["/background-split"] == 1 && model.webView(for: openerID) === opener,
                    "Split activation must load once without replacing the existing source")
        model.exitSplit()
        await settle(180)
        try await clickLink("foreground", in: opener)
        try await wait("A normal click must still navigate the foreground document") {
            model.activeID == openerID && opener.url?.path == "/background-foreground" && !opener.isLoading
        }
        let snapshot = try await store.execute(["op": "snapshot"])
        let persisted = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot.preferences)) as? [String: Any] ?? [:]
        try require((persisted["appearance"] as? [String: Any])?["loadBackgroundTabsOnSelection"] as? Bool == true,
                    "Background loading preference must round-trip through Rust")
        for query in ["Load background tabs on selection", "Загружать фоновые вкладки при переключении"] {
            let entries = SettingsSearchIndex.results(for: query, isPrivate: false)
            try require(entries.first?.anchor == "load-background-tabs-on-selection",
                        "Background loading preference must be searchable in both languages")
        }
        var defaults = model.preferences
        var serialized = try JSONSerialization.jsonObject(with: JSONEncoder().encode(defaults)) as? [String: Any] ?? [:]
        var appearance = serialized["appearance"] as? [String: Any] ?? [:]
        appearance.removeValue(forKey: "loadBackgroundTabsOnSelection")
        serialized["appearance"] = appearance
        defaults = try JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: serialized))
        model.updatePreferences(defaults)
        model.navigate(guide)
        try await wait("Guide did not return before checking the default") {
            opener.url == guide && opener.title == "Background link fixture" && !opener.isLoading
        }
        await settle(150)
        try await clickLink("default", in: opener, modifiers: .command)
        try await wait("A missing preference must preserve the original foreground link behavior") {
            model.pages.count == 4 && model.activeID == openerID && opener.url?.path == "/background-default" && !opener.isLoading
        }
        print("PASS: deferred link tabs, zero initial network, ordered metadata, first selection and reopen, split, popup, foreground and default off")
    }

    @MainActor private static func pressReturn(in window: NSWindow) throws {
        guard let enter = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                          timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: window.windowNumber, context: nil,
                                          characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) else {
            throw TestFailure(description: "Could not construct Return for the setup flow")
        }
        NSApp.postEvent(enter, atStart: false)
    }

    @MainActor private static func click(_ point: NSPoint, in host: NSView, window: NSWindow) async throws {
        try postClick(point, in: host, window: window)
        await settle(350)
    }

    @MainActor private static func postClick(_ point: NSPoint, in host: NSView, window: NSWindow) throws {
        for (type, pressure) in [(NSEvent.EventType.leftMouseDown, Float(1)), (.leftMouseUp, 0)] {
            guard let event = NSEvent.mouseEvent(with: type, location: host.convert(point, to: nil),
                                                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                clickCount: 1, pressure: pressure) else {
                throw TestFailure(description: "Could not construct a browser search click")
            }
            NSApp.postEvent(event, atStart: false)
        }
    }

    @MainActor private static func probe(_ name: String, in view: NSView) -> NSView? {
        if view.identifier?.rawValue == "aer-layout-" + name { return view }
        return view.subviews.lazy.compactMap { probe(name, in: $0) }.first
    }
    @MainActor private static func field(in view: NSView) -> AerTextField? {
        if let field = view as? AerTextField { return field }
        return view.subviews.lazy.compactMap { field(in: $0) }.first
    }
    @MainActor private static func click(_ view: NSView, host: NSView, window: NSWindow) async throws {
        let frame = view.convert(view.bounds, to: host)
        let point = host.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else {
                throw TestFailure(description: "Cannot build a native click")
            }
            window.sendEvent(event)
        }
        await settle(350)
    }
    @MainActor private static func snapshot(_ view: NSView, to url: URL) throws {
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw TestFailure(description: "Cannot create native screenshot") }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw TestFailure(description: "Cannot encode screenshot") }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }
    @MainActor private static func settle(_ milliseconds: Int) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
        await Task.yield()
    }
}
