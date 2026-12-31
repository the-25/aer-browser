import AppKit
import ScreenCaptureKit
import SwiftUI
import WebKit

@MainActor private final class ChromeHost: NSHostingView<BrowserRootView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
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
        func besideActions(_ frame: CGRect) -> Bool {
            if layout.hasResizableSidebar {
                guard let card = probe("tab-sidebar-card", in: host) else { return false }
                let rail = card.convert(card.bounds, to: host)
                return rail.contains(frame) && rail.contains(menuFrame) && !frame.intersects(menuFrame) &&
                    (host.isFlipped ? frame.minY > rail.midY : frame.maxY < rail.midY) &&
                    (host.isFlipped ? frame.midY < menuFrame.midY : frame.midY > menuFrame.midY)
            }
            return abs(frame.midY - menuFrame.midY) < 1 && frame.maxX < menuFrame.minX &&
                host.bounds.maxX - frame.maxX < 220
        }
        try require(besideActions(updateFrame) && updateFrame.height == 26,
                    "The update pill must stay beside the actions in \(layout): \(updateFrame), \(menuFrame)")
        try await click(NSPoint(x: updateFrame.midX, y: updateFrame.midY), in: host, window: window)
        await settle(260)
        host.layoutSubtreeIfNeeded()
        guard let progress = probe("toolbar-update-progress", in: host), let cancel = probe("toolbar-update-cancel", in: host) else {
            throw TestFailure(description: "The \(layout) layout must show progress and cancellation in the toolbar")
        }
        try require(besideActions(progress.convert(progress.bounds, to: host)) &&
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
        for _ in 0..<100 where model.hasUnsavedSession && model.sessionSaveError == nil { await settle(20) }
        try require(!model.hasUnsavedSession && model.sessionSaveError == nil, "Wait for the fixture session before restoring")
        let saved = try await store.execute(["op": "snapshot"])
        try require(!saved.preferences.appearance.isControlVisible(.bookmarksBar), "Settings must persist the hidden bar")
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
        if CommandLine.arguments.contains("--welcome-only") {
            try await verifyWelcomeCompletion()
            print("PASS: Welcome opens a focused new tab without a guide or Settings")
            return
        }
        if ProcessInfo.processInfo.environment["AER_TAB_INTERACTIONS_ONLY"] == "1" {
            if !CommandLine.arguments.contains("--sidebar-toolbar-only") {
                try await verifyUndoTabClose()
                print("PASS: Command-Z keeps editing priority and reopens a closed tab on a page")
                try await verifyHomeTabEntrance()
                try await verifyDeferredBackgroundLinks()
            }
            return
        }
        if CommandLine.arguments.contains("--sidebar-toolbar-only") {
            try await verifySidebarToolbar(privateMode: CommandLine.arguments.contains("--private-window"))
            return
        }
        try verifySidebarGlass()
        if !CommandLine.arguments.contains("--capture-only") && !CommandLine.arguments.contains("--panels-only") {
            try await verifySharedToolbarVisibility()
            try await verifyUndoTabClose()
            try await verifyBackHistoryGesture()
            try await verifyHomeTabEntrance()
            try await verifyWelcomeCompletion()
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
            try require(abs(shellFrame.width - 400) < 1 && abs(shellFrame.height - 44) < 1,
                        "Home search should be a compact capsule at both window sizes")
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
                    "Switching to a website must preserve hidden bookmark controls")
        let visibility = SettingsNavigationState()
        let livePage = model.webView(for: "recent")
        for visible in [true, false, true] {
            visibility.setHomeItemVisible(visible, item: .bookmarks, in: model)
            visibility.setHomeItemVisible(visible, item: .bookmarksBar, in: model)
            visibility.setHomeItemVisible(visible, item: .reload, in: model)
            await settle(300)
            host.layoutSubtreeIfNeeded()
            try require(["bookmarks-bar", "bookmarks-button", "toolbar-reload"].allSatisfy {
                (probe($0, in: host) != nil) == visible
            } && livePage != nil && model.webView(for: "recent") === livePage,
                        "Repeated visibility changes on a website must preserve its live WebKit view")
        }
        guard let livePage else { throw TestFailure(description: "Missing website for tab motion") }
        for visible in [false, true] {
            let start = livePage.bounds.height
            visibility.setHomeItemVisible(visible, item: .tabs, in: model)
            var heights: [CGFloat] = []
            for _ in 0..<32 {
                await settle(13)
                host.layoutSubtreeIfNeeded()
                heights.append(livePage.bounds.height)
            }
            let end = livePage.bounds.height
            let lower = min(start, end), upper = max(start, end)
            try require(abs(upper - lower - model.preferences.appearance.tabDensity.stripHeight) < 2,
                        "Web viewport must gain or release exactly one tab row: \(start) → \(end)")
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                try require(heights.contains { $0 > lower + 1 && $0 < upper - 1 } &&
                            heights.allSatisfy { $0 >= lower - 1 && $0 <= upper + 1 },
                            "Website must resize through intermediate heights without overshoot: \(heights)")
            }
            try require((probe("tab-strip", in: host) != nil) == visible && model.webView(for: "recent") === livePage,
                        "Tab visibility on websites must keep the same page mounted")
        }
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
        await settle(550)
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
        try require(window.attachedSheet == nil && probe("action-panel-downloads", in: host) != nil,
                    "Compact downloads must stay inside the browser")
        let visits = [
            Visit(id: "a", title: "Alpha", url: "https://example.org", visitedAt: 200000),
            Visit(id: "b", title: "Beta", url: "https://alpha.example.org", visitedAt: 200000),
            Visit(id: "c", title: "Beta", url: "https://example.org", visitedAt: 10000)
        ]
        let groups = HistoryPanel.sections(visits, query: "")
        try require(groups.count == 2 && groups.first?.visits.map(\.id) == ["a", "b"],
                    "History groups by local day and preserves visit order")
        try require(HistoryPanel.sections(visits, query: " ALPHA ").flatMap(\.visits).map(\.id) == ["a", "b"],
                    "History search matches titles and URLs")
        let now = Date(timeIntervalSince1970: 200000)
        try require(HistoryPanel.sections(visits, query: "Beta", period: .today, now: now).flatMap(\.visits).map(\.id) == ["b"],
                    "History must combine date and text filters")
        try require(HistoryPanel.sections(visits, query: "Beta", period: .week, now: now).flatMap(\.visits).map(\.id) == ["b", "c"],
                    "The week filter must include prior days in visit order")
        let previousHistory = model.history
        model.history = visits
        func capturePanel(_ name: String) async throws {
            guard let path = ProcessInfo.processInfo.environment["AER_PANEL_CAPTURE"] else { return }
            let url = URL(fileURLWithPath: path).appendingPathComponent(name + ".png")
            // The NSView bitmap excludes composited glass. Prefer the fixture's own window.
            if CGPreflightScreenCaptureAccess(),
               let own = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
                .windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) &&
                    $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier }) {
                let config = SCStreamConfiguration()
                config.width = Int(window.frame.width)
                config.height = Int(window.frame.height)
                config.showsCursor = false
                config.ignoreShadowsSingleWindow = true
                let image = try await SCScreenshotManager.captureImage(
                    contentFilter: SCContentFilter(desktopIndependentWindow: own), configuration: config)
                guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                    throw TestFailure(description: "Cannot encode the panel screenshot")
                }
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url)
            } else {
                try snapshot(host, to: url)
            }
        }
        for panel in [BrowserPanel.downloads, .history, .createSpace] {
            model.panel = panel
            await settle(250)
            host.layoutSubtreeIfNeeded()
            try require(window.attachedSheet == nil && probe("action-panel-\(panel.rawValue)", in: host) != nil,
                        "Menu panels must open in place without a window sheet")
            try require(!originalField.isEnabled && originalField.currentEditor() == nil,
                        "The underlying address editor must be inactive while a panel owns input")
            if panel == .downloads || panel == .createSpace {
                guard let shell = probe("search-shell", in: host),
                      let card = probe("action-panel-\(panel.rawValue)", in: host) else {
                    throw TestFailure(description: "Missing address or action panel geometry")
                }
                let overlap = shell.convert(shell.bounds, to: host).intersection(card.convert(card.bounds, to: host))
                try require(!overlap.isEmpty, "Exercise an actual overlap with the home search field")
                try await click(NSPoint(x: overlap.midX, y: overlap.midY), in: host, window: window)
                try require(model.panel == panel && !model.searchExpanded && originalField.currentEditor() == nil,
                            "A click inside the panel must not reach the search field or dismiss the panel")
            }
            if panel == .downloads {
                guard let toggle = probe("downloads-filter", in: host) else {
                    throw TestFailure(description: "Missing filter button")
                }
                try await click(toggle, host: host, window: window)
                guard let query = probe("downloads-query", in: host),
                      let status = probe("downloads-status", in: host) else {
                    throw TestFailure(description: "Missing download search field or status menu")
                }
                let queryFrame = query.convert(query.bounds, to: host)
                let statusFrame = status.convert(status.bounds, to: host)
                try require(!queryFrame.isEmpty && !statusFrame.isEmpty && queryFrame.maxX <= statusFrame.minX &&
                            abs(queryFrame.midY - statusFrame.midY) < 1,
                            "The status menu must sit beside the filename search field")
                try require(model.panel == .downloads && !model.searchExpanded,
                            "Opening filters must keep Downloads open")
                try await capturePanel("downloads")
                try await click(toggle, host: host, window: window)
                try require(model.panel == .downloads && probe("downloads-query", in: host) == nil &&
                            probe("downloads-status", in: host) == nil,
                            "Closing filters must hide both controls and keep Downloads open")
            }
            if panel == .createSpace { try await capturePanel("space") }
            if panel == .createSpace {
                guard let editor = window.firstResponder as? NSTextView,
                      let name = editor.delegate as? NSTextField,
                      name.identifier?.rawValue == "aer-space-name" else {
                    throw TestFailure(description: "The space name must receive focus on opening")
                }
                try require(name.placeholderString == nil && editor.insertionPointColor.alphaComponent > 0,
                            "An empty name must display only the blinking caret")
                editor.insertText("A", replacementRange: editor.selectedRange())
                await settle(80)
                try require(editor.string == "A" && editor.insertionPointColor.alphaComponent == 0,
                            "Typing a name must hide the empty-field caret")
                editor.deleteBackward(nil)
                await settle(80)
                try require(editor.string.isEmpty && editor.insertionPointColor.alphaComponent > 0,
                            "Clearing a name must restore its caret")
            }
            guard let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil,
                                                characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                                isARepeat: false, keyCode: 53) else {
                throw TestFailure(description: "Could not construct Escape for the action panel")
            }
            window.sendEvent(escape)
            await settle(200)
            try require(model.panel == nil, "Escape must dismiss \(panel) without a preliminary click")
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        await settle(300)
        func menuControl(in view: NSView) -> AerToolbarMenuButton? {
            if let button = view as? AerToolbarMenuButton, !button.isHiddenOrHasHiddenAncestor { return button }
            return view.subviews.lazy.compactMap { menuControl(in: $0) }.first
        }
        guard let menuButton = menuControl(in: host) else {
            throw TestFailure(description: "Missing toolbar menu button")
        }
        menuButton.performClick(nil)
        await settle(350)
        try require(probe("toolbar-command-panel", in: host) != nil, "Toolbar commands must open in a custom panel")
        guard let row = probe("toolbar-command-clock", in: host),
              let tab = probe("tab-slot-recent", in: host) else {
            throw TestFailure(description: "Missing History command or background tab")
        }
        let rowRect = row.convert(row.bounds, to: host)
        let tabRect = tab.convert(tab.bounds, to: host)
        let overlap = rowRect.intersection(tabRect)
        try require(!overlap.isEmpty && model.activeID != "recent",
                    "History must overlap the inactive tab in this fixture: \(rowRect), \(tabRect)")
        let active = model.activeID
        try await click(NSPoint(x: overlap.midX, y: overlap.midY), in: host, window: window)
        try require(model.activeID == active && model.panel == .history,
                    "Clicking History must not activate the tab beneath the menu")
        model.panel = nil
        await settle(450)
        menuButton.performClick(nil)
        await settle(350)
        guard let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad],
                                          timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: window.windowNumber, context: nil,
                                          characters: "\u{f701}", charactersIgnoringModifiers: "\u{f701}",
                                          isARepeat: false, keyCode: 125) else {
            throw TestFailure(description: "Cannot create Down Arrow")
        }
        window.sendEvent(down)
        try pressReturn(in: window)
        await settle(500)
        try require(model.panel == .history && probe("toolbar-command-panel", in: host) == nil,
                    "Choosing History must replace the command panel")
        guard let history = probe("action-panel-history", in: host) else {
            throw TestFailure(description: "Missing history panel")
        }
        let center = history.convert(history.bounds, to: host)
        try require(abs(center.midX - host.bounds.midX) < 3 && abs(center.midY - host.bounds.midY) < 3,
                    "History must open in the center of the window")
        guard let filter = probe("history-filter", in: host) else {
            throw TestFailure(description: "History must expose its date filter")
        }
        try await click(filter, host: host, window: window)
        guard let month = probe("history-period-30", in: host) else {
            throw TestFailure(description: "The date filter must reveal a custom month button")
        }
        try require(probe("history-clear", in: host) != nil, "The initial period must include all history")
        try await click(month, host: host, window: window)
        try require(probe("history-clear", in: host) == nil, "Filtered history must hide Clear All")
        try await click(filter, host: host, window: window)
        try require(probe("history-period-30", in: host) == nil && probe("history-clear", in: host) != nil,
                    "Hiding the date filter must reset the period")
        model.panel = nil
        model.history = previousHistory
        await settle(250)
        try require(field(in: host) === originalField, "Live chrome changes must preserve the native address field")

        try require(originalField.isEnabled, "Dismissing a panel must re-enable address input")
        if CommandLine.arguments.contains("--panels-only") {
            #if AER_SAVED_TAB_SETS_TESTING
            for (id, host) in [("alpha", "apple"), ("beta", "books"), ("recent", "code")] {
                if let index = model.pages.firstIndex(where: { $0.id == id }) {
                    model.pages[index].url = "https://\(host).invalid/"
                }
            }
            try model.saveTabSet(named: "Research")
            model.panel = .savedTabSets
            await settle(500)
            guard let sets = probe("action-panel-savedTabSets", in: host) else {
                throw TestFailure(description: "Saved sets must appear in the floating surface")
            }
            try require((180...320).contains(sets.bounds.height), "One saved set should fit a compact panel: \(sets.bounds)")
            try await capturePanel("sets")
            model.panel = nil
            #endif
            print("PASS: in-window commands, centered history, filter selection, reset and Escape")
            return
        }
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
                    "A solid wallpaper must keep the sidebar")
        colorOptions.appearance.homeColors.mode = .gradient
        model.updatePreferences(colorOptions)
        await settle(300)
        try require(HomeBackground.selected(in: model.preferences) == .gradient &&
                    HomeBackground.gradient.colorScheme(for: model.preferences.appearance.homeColors, at: 0.5) == .light &&
                    field(in: host) === originalField,
                    "The gradient must select controls for its colors and keep the native address field")

        let photo = NSImage(size: NSSize(width: 640, height: 480), flipped: false) { rect in
            NSColor(srgbRed: 1, green: 0.5, blue: 0, alpha: 1).setFill()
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
        // NSView.cacheDisplay omits composited layers. Render the wallpaper on a
        // known neutral surface and check the actual window geometry separately.
        let renderer = ImageRenderer(content:
            HomeBackgroundView(background: .custom, palette: AerPalette(.light, neutral: true),
                               dark: false, customImage: model.customHomeImage, windowTransmission: 1)
                .frame(width: 160, height: 100).background(Color.gray))
        guard let linear = CGColorSpace(name: CGColorSpace.linearSRGB), let space = NSColorSpace(cgColorSpace: linear),
              let rendered = renderer.cgImage,
              let edge = NSBitmapImageRep(cgImage: rendered).colorAt(x: 80, y: 99)?.usingColorSpace(space) else {
            throw TestFailure(description: "Cannot sample the wallpaper")
        }
        try require(edge.redComponent - edge.blueComponent > 0.85,
                    "The orange photo must retain its saturation at maximum transparency: \(edge)")
        for layout in [TabLayout.left, .right, .icons] {
            appearance.appearance.tabLayout = layout
            model.updatePreferences(appearance)
            await settle(450)
            host.layoutSubtreeIfNeeded()
            guard let photo = probe("window-photo", in: host) else {
                throw TestFailure(description: "Imported wallpaper must cover the window")
            }
            try require(photo.convert(photo.bounds, to: host).insetBy(dx: -1, dy: -1).contains(host.bounds),
                        "The photo must cover the sidebar and all page margins in \(layout)")
            let card = probe("tab-sidebar-card", in: host)
            try require(abs((card?.bounds.width ?? 0) - (layout.sidebarWidth - (layout == .icons ? 12 : 0))) < 2,
                        "The \(layout) sidebar must fit its full layout on imported wallpaper")
            try require(probe("tab-slot-alpha", in: host)?.bounds.height == TabDensity.compact.rowHeight,
                        "Compact density must also size the tab hit targets in the \(layout) sidebar")
            try await checkUpdateButton(in: host, window: window, layout: layout)
        }
        for right in [true, false] {
            appearance.appearance.iconsOnRight = right
            model.updatePreferences(appearance)
            await settle(450)
            host.layoutSubtreeIfNeeded()
            guard let strip = probe("tab-strip", in: host) else {
                throw TestFailure(description: "Icon strip must stay mounted after switching sides")
            }
            let frame = strip.convert(strip.bounds, to: host)
            try require((right ? host.bounds.maxX - frame.maxX : frame.minX) < 12 &&
                        frame.width <= TabLayout.icons.sidebarWidth && field(in: host) === originalField,
                        "Icons must move to the selected edge without replacing search")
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
        try require(probe("photo-sidebar-liquid-glass", in: host) == nil && probe("window-photo", in: host) == nil,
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
        guard let search = probe("search-shell", in: host) else { throw TestFailure(description: "Missing home search") }
        let withLogo = search.convert(search.bounds, to: host)
        appearance.appearance.showHomeLogo = false
        model.updatePreferences(appearance)
        await settle(350)
        host.layoutSubtreeIfNeeded()
        guard let withoutLogo = probe("search-shell", in: host) else { throw TestFailure(description: "Missing logo-free search") }
        try require(withoutLogo.convert(withoutLogo.bounds, to: host) == withLogo &&
                    probe("home-logo", in: host) == nil && field(in: host) === originalField,
                    "Hiding only the logo must preserve the search frame and editor")
        appearance.appearance.hiddenHomeItems = HomeChromeItem.allCases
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
                    probe("home-settings-recovery", in: host) == nil,
                    "A website must preserve Hide All without showing the home recovery button")
        appearance.appearance.hiddenHomeItems = []
        model.updatePreferences(appearance)
        await settle(300)
        try require(probe("toolbar-reload", in: host) != nil && probe("toolbar-menu", in: host) != nil &&
                    probe("tab-sidebar-card", in: host) != nil, "Controls must return on the current website")
        try model.removeHomeWallpaper(latest.id)
        try require(model.homeWallpapers.isEmpty && model.customHomeImage == nil &&
                    HomeBackground.selected(in: model.preferences) == .aer &&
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

    @MainActor private static func verifyUndoTabClose() async throws {
        let model = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent(),
                                 automaticallyShowWelcome: false)
        await model.restore()
        let window = BrowserWindow(contentRect: NSRect(x: -1800, y: 38, width: 700, height: 450),
                                   styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.tabModel = model
        window.isReleasedWhenClosed = false
        defer { window.orderOut(nil); window.contentView = nil; window.close(); model.shutdown() }
        model.newPage()
        let closedID = model.activeID
        model.closePage(closedID)
        let editor = NSTextView(frame: window.contentView?.bounds ?? .zero)
        editor.allowsUndo = true
        window.contentView = editor
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        for _ in 0..<100 where !window.isKeyWindow { await settle(30) }
        try require(window.isKeyWindow && window.makeFirstResponder(editor) && model.canReopenClosedPage,
                    "Undo fixture needs a key window, focused editor and a closed tab")
        func undoKey() throws -> NSEvent {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                               context: nil, characters: "z", charactersIgnoringModifiers: "z",
                                               isARepeat: false, keyCode: 6) else {
                throw TestFailure(description: "Cannot create Command-Z")
            }
            return event
        }
        editor.insertText("draft", replacementRange: NSRange(location: 0, length: 0))
        _ = window.performKeyEquivalent(with: try undoKey())
        try require(model.canReopenClosedPage, "Text editing must retain Command-Z")
        editor.undoManager?.removeAllActions()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let page = WKWebView(frame: editor.bounds, configuration: configuration)
        window.contentView = page
        page.loadHTMLString("<p>Read only</p>", baseURL: nil)
        for _ in 0..<100 where page.isLoading { await settle(30) }
        try require(!page.isLoading && window.makeFirstResponder(page), "The web page must have keyboard focus")
        NSApp.sendEvent(try undoKey())
        try require(model.activeID == closedID && !model.canReopenClosedPage,
                    "Command-Z on a focused page with no edits must reopen the last closed tab")
    }

    @MainActor private static func verifyBackHistoryGesture() async throws {
        guard let fixtureAddress = ProcessInfo.processInfo.environment["AER_TOOLBAR_FIXTURE_URL"],
              let base = URL(string: fixtureAddress) else {
            throw TestFailure(description: "A loopback fixture is required to create real WebKit history")
        }
        let model = BrowserModel(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent(),
                                 automaticallyShowWelcome: false)
        await model.restore()
        let host = ChromeHost(rootView: BrowserRootView(model: model))
        let window = BrowserWindow(contentRect: NSRect(x: -1800, y: 38, width: 1000, height: 680),
                                   styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { model.shutdown(); window.orderOut(nil); window.contentView = nil; window.close() }
        if ProcessInfo.processInfo.environment["AER_TRACE_BACK_HISTORY"] != nil {
            print("Back fixture initial active=\(NSApp.isActive) key=\(window.isKeyWindow)")
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)

        let pages = (1...5).map { number in
            if number == 2 { return base.appendingPathComponent("gesture-unmarked") }
            return base.appendingPathComponent("aer-preview/history/\(number)")
        }
        model.navigate(pages[0])
        guard let view = model.webView(for: model.activeID) else {
            throw TestFailure(description: "The browser must show its active WebKit page")
        }
        func wait(_ message: String, _ check: () -> Bool) async throws {
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                if check() { return }
                await settle(30)
            }
            throw TestFailure(description: message)
        }
        func bounds(_ name: String) -> CGRect? {
            probe(name, in: host).map { $0.convert($0.bounds, to: host) }
        }
        func pointer(_ type: NSEvent.EventType, _ point: CGPoint) throws {
            guard let event = NSEvent.mouseEvent(with: type, location: host.convert(point, to: nil), modifierFlags: [],
                                                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                context: nil, eventNumber: 51, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else {
                throw TestFailure(description: "Cannot construct the native Back gesture")
            }
            NSApp.postEvent(event, atStart: false)
        }
        try await wait("The native gesture requires an active application and key fixture window") {
            NSApp.isActive && window.isKeyWindow
        }
        try await wait("The first page must load without Back history") { view.url == pages[0] && !view.isLoading && !model.canGoBack }
        guard let frame = bounds("toolbar-back"), let forward = bounds("toolbar-forward") else {
            throw TestFailure(description: "The Back and Forward controls must remain in the toolbar")
        }
        let down: CGFloat = host.isFlipped ? 1 : -1
        let start = CGPoint(x: frame.midX, y: frame.midY)
        let reveal = CGPoint(x: start.x, y: start.y + down * 25)
        func openDrag() async throws {
            try pointer(.leftMouseDown, start)
            await settle(35)
            try pointer(.leftMouseDragged, reveal)
            await settle(130)
        }
        try await openDrag()
        try pointer(.leftMouseUp, reveal)
        await settle(90)
        try require(bounds("back-history-0") == nil && view.url == pages[0], "Dragging an empty Back history must do nothing")

        for (index, url) in pages.enumerated() where index > 0 {
            model.navigate(url)
            try await wait("Each page must join real WebKit history") { view.url == url && !view.isLoading && model.canGoBack }
            if index != 1 {
                try await wait("The visible opt-in loopback demo must provide a real WebKit snapshot") {
                    view.backForwardList.currentItem.flatMap { model.backHistorySnapshots.image(for: $0, in: view) } != nil
                }
            }
        }
        try await click(start, in: host, window: window)
        try await wait("A normal click must navigate exactly one entry back") { view.url == pages[3] && !view.isLoading }
        try await click(CGPoint(x: forward.midX, y: forward.midY), in: host, window: window)
        try await wait("A normal Forward click must return") { view.url == pages[4] && !view.isLoading }

        try await openDrag()
        try await wait("A downward drag from Back must reveal real recent entries before release") {
            (0..<3).allSatisfy { bounds("back-history-\($0)") != nil }
        }
        guard let first = bounds("back-history-0"), let second = bounds("back-history-1"),
              let third = bounds("back-history-2") else {
            throw TestFailure(description: "Three recent Back history cards are required")
        }
        try require(bounds("back-history-3") == nil && host.bounds.contains(first) && host.bounds.contains(third) &&
                    (first.midY - start.y) * down > 0 && (third.midY - first.midY) * down > 0,
                    "Show only the three newest history entries below Back, contained in the window")
        try require(view.url == pages[4] && !model.canGoForward, "Opening the history cards cannot navigate")
        try require(bounds("back-history-thumbnail-0") != nil && bounds("back-history-thumbnail-1") != nil &&
                    bounds("back-history-thumbnail-2") == nil,
                    "Only deliberately opted-in loopback demo entries may display captured thumbnails")
        let recent = Array(view.backForwardList.backList.suffix(3).reversed())
        func sample(_ item: WKBackForwardListItem) -> NSColor? {
            guard let image = model.backHistorySnapshots.image(for: item, in: view),
                  let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
            let bitmap = NSBitmapImageRep(cgImage: cgImage)
            return bitmap.colorAt(x: bitmap.pixelsWide / 20, y: bitmap.pixelsHigh / 20)?.usingColorSpace(.sRGB)
        }
        guard recent.count == 3, let mint = sample(recent[0]), let peach = sample(recent[1]) else {
            throw TestFailure(description: "The native thumbnail previews must contain readable local pixels")
        }
        try require(mint.greenComponent > mint.redComponent + 0.06 && peach.redComponent > peach.greenComponent + 0.22,
                    "Rendered snapshots must identify the two different prior pages by their color, not a generic fallback")
        let target = CGPoint(x: second.midX, y: second.midY)
        try pointer(.leftMouseDragged, target)
        try await wait("The card under the pointer must highlight without navigation") {
            bounds("back-history-highlight-1") != nil && view.url == pages[4]
        }
        try pointer(.leftMouseUp, target)
        try await wait("Releasing the second card must navigate to the exact WebKit item once") {
            bounds("back-history-0") == nil && view.url == pages[2] && !view.isLoading && view.backForwardList.forwardList.count == 2
        }
        await settle(170)
        try require(view.url == pages[2], "A committed gesture must not also trigger the native Back click")

        try await openDrag()
        try await wait("History should reopen after the previous selection") { bounds("back-history-0") != nil }
        try pointer(.leftMouseDragged, start)
        try pointer(.leftMouseUp, start)
        try await wait("Releasing outside the cards, even on Back, must cancel without navigation") {
            bounds("back-history-0") == nil && view.url == pages[2]
        }

        try await openDrag()
        try await wait("The history gesture should work again after cancellation") { bounds("back-history-0") != nil }
        guard let cancelCard = bounds("back-history-0"),
              let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                            isARepeat: false, keyCode: 53) else {
            throw TestFailure(description: "Could not construct Escape for the Back history gesture")
        }
        NSApp.postEvent(escape, atStart: false)
        await settle(65)
        try pointer(.leftMouseUp, CGPoint(x: cancelCard.midX, y: cancelCard.midY))
        try await wait("Escape must cancel and a subsequent release may not navigate") {
            bounds("back-history-0") == nil && view.url == pages[2]
        }
        try await openDrag()
        try await wait("A final drag should reveal the active tab history") { bounds("back-history-0") != nil }
        let tabID = model.activeID
        model.newPage()
        try await wait("Changing tabs cancels the old entry preview") { model.activeID != tabID && bounds("back-history-0") == nil }
        try pointer(.leftMouseUp, CGPoint(x: cancelCard.midX, y: cancelCard.midY))
        await settle(160)
        try require(model.isNewPage && view.url == pages[2], "A stale gesture cannot navigate either tab")
        print("PASS: real Back drag, rendered loopback thumbnails and fallback, hover, exact WebKit selection, release, Escape and tab-change cancellation, empty history and normal clicks")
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
            view.url == second && !view.isLoading && model.canGoBack && !model.canGoForward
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
                        "The shared surface must press at \(point), key window: \(window.isKeyWindow), mounted: \(pointer.window === window), current: \(reader(in: host) === pointer), location: \(String(describing: pressed.location))")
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
            let inset: CGFloat = layout == .icons ? 10 : (layout == .top ? 0 : 8)
            let color = view.underPageBackgroundColor?.usingColorSpace(.sRGB)
            try require(model.webView(for: id) === view && view.window === window &&
                        abs((color?.greenComponent ?? 0) - darkBackdrop.greenComponent) < 0.005 &&
                        abs(frame.minX - host.bounds.minX - left - (layout == .left ? 0 : inset)) < 2 &&
                        abs(frame.maxX - host.bounds.maxX + right + (layout == .right ? 0 : inset)) < 2,
                        "Changing to \(layout) must fit the existing WebKit view without resetting its background: page=\(frame), host=\(host.bounds), color=\(String(describing: color))")

            // During a side change SwiftUI can briefly retain the outgoing rail.
            // Hit-test the new rail at its real edge, not the first native subview.
            let expectedX = layout == .right ? frame.maxX + 6 : frame.minX - 6
            var handle: PinnedTabsResizeView?
            for _ in 0..<30 {
                handle = resizeHandle(in: host, host: host)
                if layout.hasResizableSidebar {
                    if let handle, abs(handle.convert(handle.bounds, to: host).midX - expectedX) < 1 { break }
                } else if handle == nil { break }
                await settle(16)
            }
            try require((handle != nil) == layout.hasResizableSidebar,
                        "Only full sidebars must expose a resize handle in \(layout), found \(String(describing: handle))")
            if let handle {
                try require(abs(handle.convert(handle.bounds, to: host).midX - expectedX) < 1,
                            "Resize handle must follow the active \(layout) rail at \(expectedX)")
            }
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
        try require(hit === handle, "The inner edge at \(point) must hit the native resize handle, got \(String(describing: hit))")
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

    @MainActor private static func resizeHandle(in view: NSView, host: NSView) -> PinnedTabsResizeView? {
        if let handle = view as? PinnedTabsResizeView, handle.isSidebar, !handle.isHiddenOrHasHiddenAncestor {
            let point = handle.convert(NSPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: host.superview)
            if host.hitTest(point) === handle { return handle }
        }
        return view.subviews.lazy.compactMap { resizeHandle(in: $0, host: host) }.first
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
                    let frame = view.convert(view.bounds, to: host)
                    positions.append(name() == "tab-strip" ? frame.midY : frame.midX)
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

        let previousID = model.activeTabID
        model.newPage()
        func bounds(_ name: String) -> CGRect? {
            guard let view = probe(name, in: host) else { return nil }
            return view.convert(view.bounds, to: host)
        }
        var positions: [(title: CGFloat, slot: CGFloat, selection: CGFloat, gap: CGFloat)] = []
        for _ in 0..<28 {
            await settle(12)
            host.layoutSubtreeIfNeeded()
            guard let title = bounds("tab-title-" + model.activeTabID),
                  let slot = bounds("tab-slot-" + model.activeTabID),
                  let selection = bounds("tab-selection"),
                  let previous = bounds("tab-slot-" + previousID) else { continue }
            positions.append((title.midX, slot.midX, selection.midX, slot.minX - previous.maxX))
        }
        try require(model.isNewPage && model.pages.count == 3 && !positions.isEmpty,
                    "Opening another blank tab must add it to the existing row")
        if motionAllowed, let final = positions.last {
            try require(positions.contains { $0.title > final.title + 20 && $0.title < host.bounds.maxX },
                        "The title must slide into view from the right: \(positions)")
            try require(zip(positions, positions.dropFirst()).allSatisfy { $1.title <= $0.title + 1 },
                        "The new title must not reverse direction: \(positions)")
            try require(positions.allSatisfy {
                abs($0.title - $0.slot - (final.title - final.slot)) < 2 &&
                abs($0.slot - $0.selection) < 2 && abs($0.gap - final.gap) < 2
            }, "Title, selection and neighbour must travel together: \(positions)")
        }
        var preferences = model.preferences
        preferences.appearance.interfaceAnimations = false
        model.updatePreferences(preferences)
        await settle(150)
        model.newPage()
        let disabledPositions = await sample { "tab-title-" + model.activeTabID }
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

    @MainActor private static func verifyWelcomeCompletion() async throws {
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
        try require(!model.welcomePresented && model.isNewPage && model.panel == nil &&
                    window.attachedSheet == nil && !openedSettings,
                    "Completing Welcome must go directly to the new tab without opening settings or a sheet")
        try require(probe("bookmarks-button", in: host) == nil,
                    "The first new tab must hide the bookmarks button")
        try require(field(in: host)?.currentEditor() != nil && !model.searchExpanded,
                    "Search must receive keyboard focus after Welcome")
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
        settings.appearance.tabLayout = .top
        settings.appearance.tabSidebarWidth = 156
        settings.appearance.interfaceAnimations = false
        settings.appearance.moveAddressBarWithTabs = false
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
                        "Top and Icons modes must preserve the original top strip")
        }
        window.setContentSize(NSSize(width: 1040, height: 500))
        var home = settings
        for layout in [TabLayout.left, .right] {
            home.appearance.selectTabLayout(layout)
            home.appearance.sidebar = SidebarStyle(material: layout == .left ? .liquid : .frosted)
            for width in [156, 209, 267, 320] {
                home.appearance.tabSidebarWidth = width
                home.appearance.moveAddressBarWithTabs = width == 156 || width == 320
                for (buttons, full) in [(false, false), (true, false), (false, true), (true, true)] {
                    home.appearance.moveToolbarButtonsWithTabs = buttons
                    home.appearance.fullHeightPage = full
                    model.updatePreferences(home)
                    try await wait("New Tab sidebar must settle on the selected side") {
                        guard let card = try? rect("tab-sidebar-card") else { return false }
                        let edge = layout == .left ? card.minX : host.bounds.width - card.maxX
                        return abs(edge) < 0.5 && abs(card.width - CGFloat(width)) < 0.5
                    }
                    await settle(150)
                    let rail = try rect("tab-sidebar-card"), nav = try rect("toolbar-sidebar-navigation")
                    let actions = try rect("toolbar-sidebar-actions"), list = try rect("tab-strip")
                    let lights = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
                        .compactMap { window.standardWindowButton($0) }.map { topFrame(rawFrame($0)) }
                    let artwork = try rect("home-card")
                    if !privateMode {
                        let search = try rect("search-shell")
                        try require(rail.contains(search) && nav.maxY <= search.minY + 1 && search.maxY <= list.minY + 1 &&
                                    count("search-shell", in: host) == 1 && probe("home-logo", in: host) == nil,
                                    "New Tab must leave the wallpaper clear and fit search between navigation and tabs: \(rail), \(nav), \(search), \(list)")
                    }
                    try require(abs(artwork.minY - 8) < 1 && abs(artwork.maxY + 8 - host.bounds.height) < 1 &&
                                abs(artwork.width + rail.width + 8 - host.bounds.width) < 1 && !rail.intersects(artwork),
                                "New Tab must keep a separate inset card beside the sidebar: \(artwork), \(rail)")
                    try require(model.isNewPage && abs(rail.minY) < 1 && abs(rail.maxY - host.bounds.height) < 1 &&
                                abs(rail.width - CGFloat(width)) < 1 && (rail.midX < host.bounds.midX) == (layout == .left) &&
                                !lights.isEmpty && lights.allSatisfy { rail.contains($0) && !nav.intersects($0) } &&
                                rail.contains(nav) && rail.contains(actions) && nav.minY <= 36 &&
                                nav.maxY <= list.minY + 1 && list.maxY <= actions.minY + 1,
                                "New Tab \(layout) \(width) legacy=(\(buttons),\(full)) must fit the entire sidebar: \(rail), \(nav), \(actions), \(lights)")
                }
            }
            if !privateMode {
                window.makeFirstResponder(nil)
                model.newPage()
                try await wait("New Tab must autofocus the \(layout) sidebar editor") {
                    field(in: host)?.currentEditor() != nil && !model.searchExpanded
                }
                guard let input = field(in: host), let editor = input.currentEditor() as? NSTextView else {
                    throw TestFailure(description: "Missing native sidebar editor")
                }
                let compact = try rect("search-shell"), rail = try rect("tab-sidebar-card")
                func expandedSearch() -> Bool {
                    guard let expanded = try? rect("search-shell") else { return false }
                    return model.searchExpanded && !rail.intersects(expanded) && expanded.width > compact.width &&
                        field(in: host) === input && input.currentEditor() != nil
                }
                editor.insertText("aer draft", replacementRange: editor.selectedRange())
                try await wait("Typing in the sidebar must expand search without losing input") {
                    expandedSearch() && model.searchText == "aer draft" && input.stringValue == "aer draft"
                }
                guard let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                   timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: window.windowNumber, context: nil,
                                                   characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                                   isARepeat: false, keyCode: 53) else {
                    throw TestFailure(description: "Could not create Escape for New Tab search")
                }
                window.sendEvent(escape)
                try await wait("Escape must return search to the sidebar") {
                    !model.searchExpanded && model.searchText == "aer draft" && (try? rect("search-shell")) == compact
                }
                model.openSearch()
                try await wait("Command-L must expand the same New Tab editor over the wallpaper", expandedSearch)
                model.dismissSearch()
                var floating = home
                floating.appearance.sidebar.autoHide = true
                model.updatePreferences(floating)
                window.makeFirstResponder(nil)
                model.newPage()
                try await wait("Autofocus must reveal the floating sidebar on New Tab") {
                    guard let card = try? rect("tab-sidebar-card"), let search = try? rect("search-shell") else { return false }
                    return input.currentEditor() != nil && host.bounds.contains(card) && card.contains(search)
                }
                model.closeTab(model.activeTabID)
                model.closeTab(model.activeTabID)
                model.updatePreferences(home)
                await settle(400)
            }
        }
        window.setContentSize(NSSize(width: 700, height: 500))
        model.updatePreferences(settings)
        await settle(400)
        if !privateMode {
            let search = try rect("search-shell")
            try require(abs(search.midX - host.bounds.midX) < 1 && probe("home-logo", in: host) != nil,
                        "Switching back to top tabs must restore the centered New Tab search and logo")
        }
        var animatedSite = settings
        animatedSite.appearance.interfaceAnimations = true
        model.updatePreferences(animatedSite)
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
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            try await wait("The visible document must animate at first paint") {
                web.layer?.animation(forKey: PageReveal.animationKey) != nil ||
                    web.superview?.layer?.animation(forKey: PageReveal.transitionKey) is CATransition
            }
            await settle(260)
            guard let surface = web.superview else { throw TestFailure(description: "Missing mounted site") }
            model.newPage()
            try await wait("Home should blend out the site after detaching its WebKit view") {
                model.isNewPage && web.superview == nil && surface.window === window &&
                    surface.layer?.animation(forKey: PageReveal.transitionKey) is CATransition
            }
            await settle(260)
            model.closeTab(model.activeTabID)
            try await wait("Returning from Home must blend in the same live site") {
                model.activeID == selected && web.superview === surface &&
                    surface.layer?.animation(forKey: PageReveal.transitionKey) is CATransition
            }
            print("PASS: first paint and both Home transitions preserve the WebKit instance")
        }
        model.updatePreferences(settings)
        model.navigate(address)
        try await wait("Second document must be loaded with real window history") { web.url == address && !web.isLoading && model.canGoBack }
        _ = try await web.evaluateJavaScript("document.body.style.minHeight='2200px'; window.scrollTo(0,180); window.dockFixture=717;")
        await settle(360)
        guard let originalField = field(in: host), let traffic = window.standardWindowButton(.closeButton) else {
            throw TestFailure(description: "The native field and traffic lights are required")
        }
        try checkTopButtons()
        if !privateMode {
            for (layout, width, hidden) in [(TabLayout.left, 156, false), (.right, 320, false),
                                            (.icons, 156, false), (.left, 244, true), (.right, 244, true)] {
                var prefs = settings
                prefs.appearance.tabLayout = layout
                prefs.appearance.tabSidebarWidth = width
                prefs.appearance.sidebar = SidebarStyle(material: .liquid, autoHide: hidden)
                prefs.appearance.moveAddressBarWithTabs = width == 320
                window.setContentSize(NSSize(width: width == 320 ? 700 : 1040, height: 500))
                model.updatePreferences(prefs)
                await settle(300)
                let viewport = try rect("web-viewport")
                for panel in [BrowserPanel.history, .downloads] {
                    model.panel = panel
                    await settle(250)
                    let card = try rect("action-panel-\(panel.rawValue)")
                    try require(abs(card.midX - viewport.midX) < 1 && abs(card.midY - viewport.midY) < 1 &&
                                viewport.contains(card) && model.webView(for: selected) === web,
                                "\(panel) should center on \(layout) page \(viewport), got \(card)")
                    model.panel = nil
                    await settle(100)
                }
            }
            print("PASS: History and Downloads centered on left, right, icon and auto-hide page viewports")
            window.setContentSize(NSSize(width: 700, height: 500))
            model.updatePreferences(settings)
            await settle(300)
        }
        var placement = settings
        placement.appearance.moveAddressBarWithTabs = true
        for (layout, full) in [(TabLayout.left, false), (.left, true), (.right, false), (.right, true), (.icons, false), (.top, false)] {
            placement.appearance.tabLayout = layout
            placement.appearance.moveToolbarButtonsWithTabs = full
            placement.appearance.fullHeightPage = full
            placement.appearance.tabSidebarWidth = layout == .right ? 244 : 156
            model.updatePreferences(placement)
            await settle(450)
            if layout.hasResizableSidebar {
                try await wait("Sidebar and address must settle on the selected side") {
                    guard let card = try? rect("tab-sidebar-card"), let shell = try? rect("search-shell") else { return false }
                    return (card.midX < host.bounds.midX) == (layout == .left) && abs(card.midX - shell.midX) < 1
                }
                let card = try rect("tab-sidebar-card"), shell = try rect("search-shell")
                let next = try rect("tab-strip")
                let viewport = try rect("web-viewport")
                let close = topFrame(rawFrame(traffic))
                try require(abs(viewport.minY - 8) < 1 && abs(host.bounds.height - viewport.maxY - 8) < 1,
                            "The sidebar address must release the top 56 points regardless of legacy flags: \(viewport)")
                try require(card.minX <= close.midX && close.midX <= card.maxX && close.maxY < shell.minY,
                            "Native window buttons must stay above the address, outside the site: \(close), \(card)")
                let nav = try rect("toolbar-sidebar-navigation")
                let lights = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
                    .compactMap { window.standardWindowButton($0) }.map { topFrame(rawFrame($0)) }
                try require(lights.allSatisfy { !nav.intersects($0) && card.contains($0) } &&
                            nav.maxY <= shell.minY && (layout == .left ? nav.minY >= close.maxY : abs(nav.midY - close.midY) < 10),
                            "Narrow sidebars must wrap navigation and wide ones share the title row: \(lights), \(nav)")
                var filled = placement
                filled.appearance.fillWindow = true
                model.updatePreferences(filled)
                await settle(160)
                let edge = try rect("web-viewport")
                try require(edge == viewport && abs(edge.height + 16 - host.bounds.height) < 1 &&
                            abs(edge.width + card.width + 8 - host.bounds.width) < 1 && model.webView(for: selected) === web,
                            "Legacy fill flags must preserve card margins without replacing WebKit: \(edge)")
                model.updatePreferences(placement)
                await settle(160)
                if layout == .right {
                    window.setContentSize(NSSize(width: 820, height: 500))
                    await settle(160)
                    let resized = try rect("tab-sidebar-card")
                    try require(resized.contains(topFrame(rawFrame(traffic))),
                                "Window buttons must follow the right sidebar on resize")
                    window.setContentSize(NSSize(width: 700, height: 500))
                    await settle(240)
                }
                try require(card.contains(shell) && shell.maxY <= next.minY && abs(card.midX - shell.midX) < 1 &&
                            shell.width >= card.width - 25 && count("search-shell", in: host) == 1,
                            "The address must fit above the controls and tabs: \(card), \(shell), \(next)")
                model.openSearch()
                try await wait("The original address editor must retain keyboard input") { originalField.currentEditor() != nil }
                let editor = try rect("search-shell")
                try require(!editor.intersects(card) && field(in: host) === originalField,
                            "The existing editor should expand over the page")
                model.dismissSearch()
                await settle(150)
                let restored = try rect("search-shell")
                try require(restored == shell, "Dismiss should restore the same sidebar address")
            } else {
                try checkTopButtons()
            }
        }
        func edgeObserver(_ view: NSView) -> SidebarEdgeObserver.Observer? {
            if let observer = view as? SidebarEdgeObserver.Observer { return observer }
            return view.subviews.lazy.compactMap(edgeObserver).first
        }
        func checkSearchRoundTrip(viewport: CGRect, reveal: SidebarReveal? = nil) async throws {
            model.openSearch()
            try await wait("Opening search must close the overlay and focus the original editor") {
                model.searchExpanded && originalField.currentEditor() != nil && reveal?.visible != true
            }
            let expanded = try rect("search-shell"), during = try rect("web-viewport")
            try require(during == viewport && viewport.insetBy(dx: -1, dy: -1).contains(expanded) &&
                        field(in: host) === originalField && count("search-shell", in: host) == 1,
                        "Search must expand inside the unchanged page: \(viewport), \(during), \(expanded)")
            model.dismissSearch()
            await settle(150)
            let after = try rect("web-viewport")
            try require(after == viewport && model.webView(for: selected) === web && !model.searchExpanded,
                        "Dismissing search must preserve the viewport and WebKit: \(viewport), \(after)")
        }
        let originalOpaque = window.isOpaque
        let originalBackground = window.backgroundColor
        for (layout, width, preferred, addressInSidebar) in [
            (TabLayout.left, 700, 156, true), (.right, 1040, 244, true),
            (.right, 700, 156, false), (.left, 1040, 244, false)
        ] {
            window.setContentSize(NSSize(width: width, height: 500))
            var overlay = settings
            overlay.appearance.tabLayout = layout
            overlay.appearance.moveToolbarButtonsWithTabs = addressInSidebar
            overlay.appearance.fullHeightPage = addressInSidebar
            overlay.appearance.moveAddressBarWithTabs = addressInSidebar
            overlay.appearance.alwaysShowAddressBar = addressInSidebar
            overlay.appearance.tabSidebarWidth = preferred
            overlay.appearance.sidebar = SidebarStyle(material: layout == .left ? .liquid : .frosted,
                                                      intensity: 70, autoHide: true, revealDelay: 80, hideDelay: 100)
            model.updatePreferences(overlay)
            await settle(400)
            guard let observer = edgeObserver(host), let reveal = observer.settings?.reveal,
                  let button = probe("sidebar-reveal", in: host) else {
                throw TestFailure(description: "Missing auto-hide edge observer or reveal button")
            }
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
                try require(!window.isOpaque && window.backgroundColor == .clear, "Glass must enable the window backdrop")
            }
            let before = try rect("web-viewport"), toggle = try rect("sidebar-reveal")
            let lights = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
                .compactMap { window.standardWindowButton($0) }.map { topFrame(rawFrame($0)) }
            try require(toggle.maxY <= before.minY && lights.allSatisfy { $0.maxX <= toggle.minX } &&
                        probe("sidebar-pin", in: host) == nil, "Leave the traffic lights and reveal control unobstructed: \(lights), \(toggle)")
            let edge = CGPoint(x: layout == .left ? 24 : observer.bounds.width - 24, y: 140)
            // The physical pointer can enter the edge while we resize the window.
            // Establish a closed sidebar before probing the 28-point trigger.
            observer.track(CGPoint(x: observer.bounds.midX, y: 140))
            try await wait("The sidebar must close away from the edge") { !reveal.visible }
            observer.track(CGPoint(x: layout == .left ? 36 : observer.bounds.width - 36, y: 140))
            await settle(110)
            try require(!reveal.visible, "Moving over page content outside the edge band must not open tabs")
            let outside = CGPoint(x: observer.bounds.midX, y: 140)
            observer.track(edge)
            observer.track(CGPoint(x: observer.bounds.width - edge.x, y: edge.y))
            await settle(140)
            try require(!reveal.visible && before.width >= host.bounds.width - 17, "Brief or opposite edge visits should leave the page wide")
            observer.track(edge)
            try await wait("The correct edge must open the floating sidebar") { reveal.visible }
            await settle(120)
            let card = try rect("tab-sidebar-card"), open = try rect("web-viewport"), fieldRect = try rect("search-shell")
            let nav = try rect("toolbar-sidebar-navigation"), actions = try rect("toolbar-sidebar-actions")
            let tabs = try rect("tab-strip")
            try require(before == open && card.intersects(open) && (card.midX < host.bounds.midX) == (layout == .left) &&
                        card.minY > toggle.maxY && card.minX > 0 && card.maxX < host.bounds.width &&
                        card.insetBy(dx: -1, dy: -1).contains(nav) && card.insetBy(dx: -1, dy: -1).contains(actions) &&
                        nav.maxY <= tabs.minY + 1 && tabs.maxY <= actions.minY + 1,
                        "Floating controls must fit the inset card without moving WebKit: \(card), \(nav), \(tabs), \(actions), \(open)")
            try require(card.contains(fieldRect) && fieldRect.maxY <= nav.minY + 1,
                        "Docked address must not overlap navigation: \(fieldRect), \(nav)")
            observer.track(outside)
            observer.track(edge)
            await settle(140)
            try require(reveal.visible, "Returning to the panel must cancel delayed dismissal")
            observer.track(outside)
            try await wait("The floating sidebar must close on exit") { !reveal.visible }
            let revealFrame = rawFrame(button)
            try postClick(NSPoint(x: revealFrame.midX, y: revealFrame.midY), in: host, window: window)
            try await wait("Click must explicitly reveal the sidebar") { reveal.visible }
            try await checkSearchRoundTrip(viewport: before, reveal: reveal)
            if addressInSidebar && !privateMode && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                overlay.appearance.interfaceAnimations = true
                overlay.appearance.sidebar.revealDelay = 0
                overlay.appearance.sidebar.hideDelay = 0
                model.updatePreferences(overlay)
                await settle(420)
                func movePointer(_ point: CGPoint) throws {
                    guard let event = NSEvent.mouseEvent(with: .mouseMoved, location: observer.convert(point, to: nil),
                        modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)
                    else { throw TestFailure(description: "Unable to create edge movement") }
                    NSApp.postEvent(event, atStart: false)
                }
                try movePointer(CGPoint(x: edge.x, y: 12))
                await settle(60)
                try require(!reveal.visible, "Traffic lights must never trigger a reveal")
                for opening in [true, false] {
                    try movePointer(opening ? edge : outside)
                    try await wait("Window movement should reach the sidebar over WebKit") { reveal.visible == opening }
                    var distances: [CGFloat] = []
                    for _ in 0..<22 {
                        await settle(16)
                        let panel = try rect("tab-sidebar-card"), shell = try rect("search-shell")
                        let viewport = try rect("web-viewport")
                        let distance = abs(panel.midX - card.midX)
                        if distance > 2 && distance < card.width - 2 { distances.append(distance) }
                        try require(viewport == before && abs(shell.midX - panel.midX) < 4,
                                    "Address and panel must travel together over stable content: \(panel), \(shell), \(viewport)")
                    }
                    try require(distances.count >= 3 && zip(distances, distances.dropFirst()).allSatisfy {
                        opening ? $1 <= $0 + 1 : $1 >= $0 - 1
                    }, "The sidebar must travel smoothly without bouncing: \(distances)")
                }
                observer.track(edge)
                await settle(85)
                observer.track(outside)
                await settle(55)
                observer.track(edge)
                await settle(550)
                let reopened = try rect("tab-sidebar-card")
                try require(reveal.visible && abs(reopened.midX - card.midX) < 0.5 &&
                            abs(reopened.width - card.width) < 0.001 && reopened.height == card.height &&
                            reopened.minY == card.minY, "Rapid reversal must return to the open position: \(reopened), \(card), visible=\(reveal.visible)")
                guard let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)
                else { throw TestFailure(description: "Unable to create Escape") }
                NSApp.postEvent(escape, atStart: false)
                try await wait("Escape should hide the overlay") { !reveal.visible }
                observer.track(edge)
                await settle(280)
                try require(!reveal.visible, "Escape must suppress the active edge until the pointer leaves")
                observer.track(outside)
                for hiding in [false, true] {
                    overlay.appearance.sidebar.autoHide = hiding
                    model.updatePreferences(overlay)
                    var widths: [CGFloat] = []
                    for _ in 0..<24 {
                        await settle(16)
                        widths.append(try rect("web-viewport").width)
                    }
                    let middle = widths.filter { $0 < before.width - 2 && $0 > before.width - CGFloat(preferred) + 6 }
                    try require(middle.count >= 2 && zip(widths, widths.dropFirst()).allSatisfy {
                        hiding ? $1 >= $0 - 1 : $1 <= $0 + 1
                    } && model.webView(for: selected) === web, "Auto-hide must resize the same page smoothly: \(widths)")
                }
                overlay.appearance.interfaceAnimations = false
                print("PASS: \(layout) window events, synchronized motion, reversal and Escape")
            }
            overlay.appearance.sidebar.autoHide = false
            overlay.appearance.moveAddressBarWithTabs = false
            overlay.appearance.alwaysShowAddressBar = false
            model.updatePreferences(overlay)
            await settle(350)
            let page = try rect("web-viewport"), compact = try rect("search-shell")
            let rim: CGFloat = 8
            try require(probe("sidebar-pin", in: host) == nil && probe("sidebar-reveal", in: host) == nil &&
                        abs(page.width + CGFloat(preferred) + rim - host.bounds.width) < 1 &&
                        !page.intersects(compact),
                        "Compact address must clear the site: \(compact), \(page)")
            let rail = try rect("tab-sidebar-card"), navigation = try rect("toolbar-sidebar-navigation")
            let currentLights = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
                .compactMap { window.standardWindowButton($0) }.map { topFrame(rawFrame($0)) }
            try require(currentLights.allSatisfy { rail.contains($0) && !navigation.intersects($0) } &&
                        rail.contains(navigation) && rail.contains(compact) && navigation.maxY <= compact.minY && abs(page.minY - rim) < 1,
                        "The full-height rail must keep window controls and navigation clear of sidebar search: \(rail), \(navigation), \(currentLights), \(compact)")
            try await checkSearchRoundTrip(viewport: page)
            for held in [true, false] {
                guard let event = NSEvent.keyEvent(with: .flagsChanged, location: .zero,
                    modifierFlags: held ? .option : [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
                    isARepeat: false, keyCode: 58) else { throw TestFailure(description: "Missing Option event") }
                window.sendEvent(event)
                await settle(80)
                try require(model.optionKeyDown == held && model.webView(for: selected) === web,
                            "Holding Option must preserve the page under the island")
            }
            let restored = try rect("search-shell")
            try require(restored == compact, "Dismiss must restore the compact sidebar address: \(compact), \(restored)")
            if !privateMode {
                overlay.appearance.alwaysShowAddressBar = true
                model.updatePreferences(overlay)
                await settle(350)
                let long = try rect("search-shell"), samePage = try rect("web-viewport")
                try require(samePage == page && rail.contains(long) && long == compact,
                            "Long URLs must retain the sidebar field geometry: \(long), \(compact)")
                try await checkSearchRoundTrip(viewport: page)
            }
        }
        window.setContentSize(NSSize(width: 700, height: 500))
        model.updatePreferences(settings)
        await settle(450)
        try require(window.isOpaque == originalOpaque && window.backgroundColor == originalBackground,
                    "Standard appearance must restore the original window")
        print("PASS: left/right glass, edge cancellation, inset overlay, search geometry, stable WebKit and window restoration")
        try checkTopButtons()
        try require(topFrame(rawFrame(traffic)).midX < 60, "Window buttons must return to the left")
        if !privateMode && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            var moving = settings
            moving.appearance.interfaceAnimations = true
            moving.appearance.tabLayout = .left
            model.updatePreferences(moving)
            await settle(500)
            let start = try rect("search-shell")
            for dock in [true, false] {
                moving.appearance.moveAddressBarWithTabs = dock
                model.updatePreferences(moving)
                await settle(100)
                let current = try rect("search-shell")
                try require(current == start, "Legacy placement flags must not move the address")
            }
            model.updatePreferences(settings)
            await settle(450)
        }
        if !privateMode {
            var motion = settings
            let names = ["toolbar-reload", "add-tab"]
            func checkTransition(to layout: TabLayout) async throws {
                let initial = try rect("web-viewport")
                var samples = [CGRect]()
                motion.appearance.tabLayout = layout
                model.updatePreferences(motion)
                var margins = [CGFloat]()
                for _ in 0..<(motion.appearance.interfaceAnimations ? 24 : 3) {
                    await settle(18)
                    host.layoutSubtreeIfNeeded()
                    let viewport = try rect("web-viewport")
                    samples.append(viewport)
                    margins.append(host.bounds.height - viewport.maxY)
                    for name in names {
                        let targets = count(name, in: host)
                        try require(targets == 1, "Switching to \(layout) must keep a single \(name) target, got \(targets), animated=\(motion.appearance.interfaceAnimations)")
                    }
                    try require(field(in: host) === originalField && model.webView(for: selected) === web,
                                "Switching to \(layout) must preserve the editor and live page")
                }
                let target: CGFloat = layout.hasResizableSidebar ? 8 : 0
                try require(abs((margins.last ?? -10) - target) < 1, "Incorrect page margin for \(layout): \(margins)")
                if motion.appearance.interfaceAnimations && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion &&
                   !model.searchExpanded {
                    let final = try rect("web-viewport")
                    let middle = samples.filter { abs($0.width - initial.width) > 10 && abs($0.width - final.width) > 10 &&
                        abs($0.minY - initial.minY) > 2 && abs($0.minY - final.minY) > 2 }
                    try require(middle.count >= 2, "Both viewport axes must interpolate together: \(samples)")
                    try require(margins.contains { $0 > 0.5 && $0 < 7.5 },
                                "The card should ease between flush and inset layouts: \(margins)")
                }
                if layout.hasResizableSidebar {
                    let rail = try rect("tab-sidebar-card"), reload = try rect("toolbar-reload"), add = try rect("add-tab")
                    try require((rail.midX < host.bounds.midX) == (layout == .left) &&
                                rail.contains(reload) && rail.contains(add) && reload.maxY < add.minY,
                                "Controls must settle inside \(layout): \(rail), \(reload), \(add)")
                } else if !model.searchExpanded {
                    try checkTopButtons()
                }
            }
            for (layout, width) in [(TabLayout.left, 700), (.right, 1040)] {
                window.setContentSize(NSSize(width: width, height: 500))
                for animated in [false, true] {
                    motion.appearance.interfaceAnimations = animated
                    model.updatePreferences(motion)
                    await settle(140)
                    try await checkTransition(to: layout)
                    try await checkTransition(to: .top)
                }
            }
            model.openSearch()
            try await wait("Focusing the native address before rapid reversal") { originalField.currentEditor() != nil }
            await settle(400)
            let search = try rect("search-shell"), editor = originalField.currentEditor()
            motion.appearance.tabLayout = .right
            model.updatePreferences(motion)
            await settle(35)
            try await checkTransition(to: .top)
            let restoredSearch = try rect("search-shell")
            try require(originalField.currentEditor() === editor && model.searchExpanded && search == restoredSearch,
                        "Rapid reversal must restore the address editor without losing focus")
            model.dismissSearch()
            model.updatePreferences(settings)
            await settle(390)
            print("PASS: animated and immediate Top ↔ Left/Right transitions, rapid reversal and native focus")
        }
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
            let page = try rect("web-viewport")
            try require(abs(page.minY - 8) < 1 && rail.contains(shell) && !shell.intersects(page) &&
                        shell.width > 0 && field(in: host) === originalField &&
                        window.standardWindowButton(.closeButton) === traffic && rail.contains(topFrame(rawFrame(traffic))),
                        "Search and traffic lights stay in the sidebar: \(shell), \(rail), \(page)")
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
        window.setContentSize(NSSize(width: 700, height: 500))
        for layout in [TabLayout.left, .right] {
            var edge = settings
            edge.appearance.tabLayout = layout
            edge.appearance.tabSidebarWidth = 156
            edge.appearance.fillWindow = true
            for material in [SidebarMaterial.standard, .liquid] {
                edge.appearance.sidebar = SidebarStyle(material: material)
                model.updatePreferences(edge)
                await settle(300)
                let page = try rect("web-viewport"), shell = try rect("search-shell"), rail = try rect("tab-sidebar-card")
                let rim: CGFloat = 8
                try require(abs(page.minY - rim) < 1 && abs(page.maxY + rim - host.bounds.height) < 1 &&
                            abs(page.width + rail.width + rim - host.bounds.width) < 1 &&
                            rail.contains(shell) && !page.intersects(shell) && abs(shell.midX - rail.midX) <= 1,
                            "Compact address must stay inside the sidebar: \(page), \(rail), \(shell)")
            }
            model.findInPage()
            try await wait("Find on Page opens") { probe("page-find-accessory", in: host) != nil }
            await settle(300)
            let find = try rect("page-find-accessory"), page = try rect("web-viewport")
            try require(page.contains(find), "Find on Page must clear the sidebar: \(page), \(find)")
            model.pageFind.close()
        }
        window.setContentSize(NSSize(width: 1040, height: 500))
        model.updatePreferences(settings)
        await settle(400)
        try require(model.activeID == selected && model.webView(for: selected) === web && web.url == address,
                    "Changing placement must not replace or reselect the WebKit page")
        let docState = try await web.evaluateJavaScript("window.dockFixture + ':' + window.scrollY") as? String
        try require(docState == "717:180", "Docking must preserve live JS and the page's scroll position, got \(docState ?? "missing")")
        // Exercise the live button only after checking WebKit scroll.
        // Opening/closing an actual tab is a separate navigation event.
        if !privateMode && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let destination = try rect("add-tab")
            var flying = settings
            flying.appearance.tabLayout = .top
            model.updatePreferences(flying)
            await settle(400)
            flying.appearance.interfaceAnimations = true
            model.updatePreferences(flying)
            await settle(60)
            let beforeClick = model.pages.count
            flying.appearance.tabLayout = .right
            model.updatePreferences(flying)
            await settle(480)
            let current = try rect("add-tab")
            try require(abs(destination.midX - current.midX) < 1 && abs(destination.midY - current.midY) < 1 &&
                        count("add-tab", in: host) == 1, "The live button must reach its target: \(destination) vs \(current)")
            let newPoint = topFrame(destination)
            try postClick(CGPoint(x: newPoint.midX, y: newPoint.midY), in: host, window: window)
            try await wait("The live control must handle exactly one click after switching to Right") {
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
        settings.appearance.tabLayout = .top
        model.updatePreferences(settings)
        await settle(350)
        try require(field(in: host) === originalField && originalField.currentEditor() === editor && model.searchExpanded,
                    "Moving tabs to Top while typing must keep editor identity and focus")
        model.dismissSearch()
        await settle(320)
        try checkTopButtons()
        for layout in [TabLayout.icons, .top] {
            settings.appearance.tabLayout = layout
            model.updatePreferences(settings)
            await settle(360)
            try checkTopButtons()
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
            for side in [TabLayout.left, .right] {
                for width in [156, 244] {
                    settings.appearance.tabLayout = side
                    settings.appearance.tabSidebarWidth = width
                    model.updatePreferences(settings)
                    await settle(300)
                    let space = try rect("spaces-button"), list = try rect("tab-strip"), rail = try rect("tab-sidebar-card")
                    let actions = try rect("toolbar-sidebar-actions")
                    try require(list.maxY <= space.minY + 1 && rail.contains(space) && rail.contains(actions) &&
                                abs(actions.midY - space.midY) < 1 && space.maxX <= actions.minX + 1,
                                "Spaces and actions must share the footer: \(space), \(actions), \(rail)")
                }
            }
            let snapshot = try await store.execute(["op": "snapshot"])
            try require(snapshot.preferences.appearance.tabLayout == .right &&
                        snapshot.preferences.appearance.docksToolbarButtons,
                        "The persisted tab layout must restore the sidebar controls")
            for title in ["Address bar in the sidebar", "Адресная строка в боковой панели"] {
                try require(!SettingsSearchIndex.results(for: title, isPrivate: false).contains { $0.anchor == "address-with-tabs" },
                            "Retired placement controls must stay out of Settings search")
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
            if preferences.appearance.tabLayout.hasResizableSidebar {
                guard let card = probe("tab-sidebar-card", in: host) else { throw TestFailure(description: "Missing sidebar") }
                let rail = card.convert(card.bounds, to: host)
                try require(rail.contains(nav) && rail.contains(actions) && rail.contains(shell) && !nav.intersects(shell) && !actions.intersects(shell),
                            "Persistent address must fit between sidebar controls: \(shell), \(rail), \(nav), \(actions)")
                return shell
            }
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
        try require(field(in: host) === originalField, "Persistent address must reuse its native field")
        try require(!model.searchExpanded, "Enabling the address bar must not open search")
        try require(!originalField.isEnabled && originalField.currentEditor() == nil,
                    "The collapsed address editor must be inactive until opened")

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
        preferences.appearance.animateSearchField = true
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
        let window = BrowserWindow(contentRect: NSRect(x: 90, y: 90, width: 800, height: 550),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.tabModel = model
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
        @discardableResult
        func clickLink(_ id: String, in view: WKWebView, modifiers: NSEvent.ModifierFlags = [], middle: Bool = false) async throws -> CGPoint {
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
            let events: [NSEvent.EventType] = middle ? [.otherMouseDown, .otherMouseUp] : [.leftMouseDown, .leftMouseUp]
            for type in events {
                mouseEventNumber += 1
                guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: modifiers,
                                                    timestamp: ProcessInfo.processInfo.systemUptime,
                                                    windowNumber: window.windowNumber, context: nil, eventNumber: mouseEventNumber,
                                                    clickCount: 1, pressure: type == events.first ? 1 : 0) else {
                    throw TestFailure(description: "Could not create a native link click")
                }
                if middle {
                    guard let cg = event.cgEvent else { throw TestFailure(description: "Missing mouse event") }
                    cg.setIntegerValueField(.mouseEventButtonNumber, value: 2)
                    guard let click = NSEvent(cgEvent: cg), click.window === window, click.buttonNumber == 2 else {
                        throw TestFailure(description: "A native middle click must use button index 2 in the fixture")
                    }
                    NSApp.sendEvent(click)
                } else {
                    NSApp.sendEvent(event)
                }
            }
            let local = host.convert(location, from: nil)
            return CGPoint(x: local.x, y: host.isFlipped ? local.y : host.bounds.maxY - local.y)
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
        func preview(in root: NSView) -> WKWebView? {
            if let view = root as? WKWebView { return view === opener ? nil : view }
            for child in root.subviews {
                if let result = preview(in: child) { return result }
            }
            return nil
        }
        for raw in ["file:///tmp/peek", "javascript:void(0)", "https://name:pass@example.org/"] {
            if let url = URL(string: raw) { model.showLinkPeek(url) }
            try require(model.linkPeekURL == nil, "Peek must reject unsupported URLs and credentials")
        }
        let linkPoint = try await clickLink("foreground", in: opener, modifiers: .shift)
        try await wait("Shift-click must preview a link over the original tab") {
            model.linkPeekURL?.path == "/background-foreground" &&
            preview(in: host)?.title == "Toolbar navigation fixture"
        }
        guard let origin = model.linkPeekOrigin else { throw TestFailure(description: "Missing Peek link origin") }
        try require(abs(origin.x - linkPoint.x) < 1 && abs(origin.y - linkPoint.y) < 1,
                    "Peek must expand from the clicked link at \(linkPoint), got \(origin)")
        try require(model.pages.count == 1 && model.activeID == openerID && opener.url == guide &&
                    preview(in: host)?.configuration.websiteDataStore !== opener.configuration.websiteDataStore &&
                    preview(in: host)?.configuration.websiteDataStore.isPersistent == false,
                    "Peek must isolate its data and preserve the source")
        guard let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53)
        else { throw TestFailure(description: "Cannot create Escape event") }
        window.sendEvent(escape)
        try await wait("Escape must remove the preview") { model.linkPeekURL == nil && preview(in: host) == nil }
        try await clickLink("foreground", in: opener, modifiers: .shift)
        try await wait("Peek must reopen") { preview(in: host)?.title == "Toolbar navigation fixture" }
        await settle(250)
        try await click(NSPoint(x: 32, y: host.bounds.midY), in: host, window: window)
        try await wait("Click outside must dismiss Peek without navigating") {
            model.linkPeekURL == nil && opener.url == guide && preview(in: host) == nil
        }
        func dragPeek(to targetAfterLift: () throws -> CGPoint) async throws {
            guard let handle = probe("peek-handle", in: host) else { throw TestFailure(description: "Missing Peek handle") }
            let frame = handle.convert(handle.bounds, to: host)
            let start = CGPoint(x: frame.midX, y: frame.midY)
            func send(_ type: NSEvent.EventType, _ point: CGPoint) throws {
                mouseEventNumber += 1
                guard let event = NSEvent.mouseEvent(with: type, location: host.convert(point, to: nil), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: mouseEventNumber, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else {
                    throw TestFailure(description: "Cannot construct Peek drag event")
                }
                NSApp.postEvent(event, atStart: false)
            }
            try send(.leftMouseDown, start)
            let lifted = CGPoint(x: start.x, y: start.y + (host.isFlipped ? 32 : -32))
            await settle(35)
            try send(.leftMouseDragged, lifted)
            await settle(250)
            let target: CGPoint
            do { target = try targetAfterLift() }
            catch {
                try send(.leftMouseUp, lifted)
                throw error
            }
            for step in 1...6 {
                await settle(35)
                let t = CGFloat(step) / 6
                try send(.leftMouseDragged, CGPoint(x: lifted.x + (target.x - lifted.x) * t,
                                                    y: lifted.y + (target.y - lifted.y) * t))
            }
            await settle(140)
            try send(.leftMouseUp, target)
            await settle(350)
        }
        func reopenPeek() async throws {
            try await clickLink("foreground", in: opener, modifiers: .shift)
            try await wait("Peek must load before dragging") { preview(in: host)?.title == "Toolbar navigation fixture" }
            await settle(400)
        }
        try await reopenPeek()
        let originalPreview = preview(in: host)
        try await dragPeek { CGPoint(x: host.bounds.midX, y: host.bounds.midY) }
        try require(model.linkPeekURL != nil && preview(in: host) === originalPreview && model.pages.count == 1,
                    "Releasing outside a target must keep the same live Peek")
        #if AER_MUSIC_TESTING || AER_BUILD_PREVIEW
        try await dragPeek {
            guard let pocket = probe("peek-pocket", in: host) else { throw TestFailure(description: "Missing Peek Pocket target") }
            let frame = pocket.convert(pocket.bounds, to: host)
            return CGPoint(x: frame.midX, y: frame.midY)
        }
        try await wait("Dropping on Pocket must save exactly one link and close Peek") {
            model.linkPeekURL == nil && model.islandPocket.items.count == 1 && preview(in: host) == nil
        }
        try require(model.islandPocket.items.first?.link?.path == "/background-foreground" &&
                    model.pages.count == 1 && model.activeID == openerID && opener.url == guide,
                    "Saving Peek in Pocket must not navigate or open another tab")
        print("PASS: Peek drag to Pocket")
        try await reopenPeek()
        #endif
        for side in [SplitSide.right, .left] {
            if side == .left { try await reopenPeek() }
            try await dragPeek {
                CGPoint(x: side == .right ? host.bounds.maxX - 12 : 12, y: host.bounds.midY)
            }
            try await wait("Dropping Peek at the \(side) edge must create a split") {
                model.linkPeekURL == nil && model.visiblePageIDs.count == 2 && model.pages.count == 2
            }
            let pane = side == .right ? model.visiblePageIDs.last : model.visiblePageIDs.first
            guard let id = pane, id != openerID, let view = model.webView(for: id) else {
                throw TestFailure(description: "Missing \(side) Peek pane")
            }
            try await wait("The new pane must load the previewed URL") {
                view.url?.path == "/background-foreground" && !view.isLoading
            }
            try require(model.activeID == openerID && model.webView(for: openerID) === opener && opener.url == guide,
                        "Dropping Peek into a split must preserve the original live source")
            model.closePage(id)
            try await wait("Closing the split target must restore the source") {
                model.splitLayout == nil && preview(in: host) == nil && opener.window === window
            }
        }
        print("PASS: Peek origin, cancelled drag and both split edges")
        try await clickLink("popup", in: opener, modifiers: .shift)
        try await wait("Shift-click on target blank must preview without a popup") {
            preview(in: host)?.title == "Detached popup" && model.pages.count == 1
        }
        await settle(250)
        guard let open = probe("peek-open", in: host) else { throw TestFailure(description: "Missing Peek action") }
        try await click(open, host: host, window: window)
        try await wait("Open in New Tab must promote the preview exactly once") {
            model.linkPeekURL == nil && model.pages.count == 2 && model.activeID != openerID &&
            model.activePage?.url.hasSuffix("/background-popup") == true
        }
        model.closeTab(model.activeID)
        try require(model.activeID == openerID && model.webView(for: openerID) === opener && opener.url == guide,
                    "Peek must preserve the original live WebView")
        print("PASS: Shift-click Peek, isolated storage, Escape, reopen and promotion to a new tab")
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

        try await clickLink("second", in: opener, middle: true)
        try await wait("Middle click did not create a deferred tab") { model.pages.count == 3 }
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
        for (link, path, middle) in [("default", "/background-default", false), ("popup", "/background-popup", true)] {
            let previous = try await hits()
            let ids = Set(model.pages.map(\.id))
            try await clickLink(link, in: opener, modifiers: middle ? [] : .command, middle: middle)
            try await wait("A modified link should load immediately in the background: \(link)") {
                guard let new = model.pages.first(where: { !ids.contains($0.id) }), new.url == fixture + path,
                      let view = model.webView(for: new.id) else { return false }
                return view.title != nil && !view.isLoading
            }
            let requests = try await hits()
            try require(model.pages.count == ids.count + 1 && model.activeID == openerID &&
                        model.webView(for: openerID) === opener && opener.url == guide &&
                        requests[path] == (previous[path] ?? 0) + 1,
                        "An immediate background tab must request the URL once without replacing or selecting over the opener")
        }
        print("PASS: ⌘ and middle clicks, immediate and deferred background tabs, zero initial network, ordered metadata, reopen, split, popup and foreground")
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
