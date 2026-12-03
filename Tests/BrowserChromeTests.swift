import AppKit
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

    @MainActor private static func run() async throws {
        try verifySidebarGlass()
        if !CommandLine.arguments.contains("--capture-only") { try await verifySetupGuide() }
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
        let window = NSWindow(contentRect: NSRect(x: -1800, y: 40, width: 1160, height: 780),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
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
        try await click(originalField.convert(NSPoint(x: 12, y: originalField.bounds.midY), to: host), in: host, window: window)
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
        try require(probe("bookmarks-bar", in: host) != nil && probe("bookmarks-button", in: host) != nil,
                    "A website must show both bookmark controls despite new-tab visibility preferences")
        guard let reload = probe("toolbar-reload", in: host) else {
            throw TestFailure(description: "The browser toolbar must expose its reload control")
        }
        let toolbarY = reload.convert(NSPoint(x: reload.bounds.midX, y: reload.bounds.midY), to: host).y
        model.openSearch()
        await settle(350)
        try await click(NSPoint(x: host.bounds.midX, y: toolbarY), in: host, window: window)
        try require(!model.searchExpanded && originalField.currentEditor() == nil && model.activeID == "recent",
                    "Clicking empty toolbar space must close expanded search over a website")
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
        try require(probe("tab-sidebar-card", in: host) != nil && probe("add-tab", in: host) != nil &&
                    probe("toolbar-reload", in: host) != nil && probe("toolbar-menu", in: host) != nil &&
                    probe("home-settings-recovery", in: host) == nil,
                    "A website must restore the normal browser controls and sidebar background")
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
        try require(probe("spaces-button", in: host) != nil, "The new-tab setting must leave the website button visible")
        model.removeSpace(workID)
        await settle(300)
        host.layoutSubtreeIfNeeded()
        try require(!model.hasCustomSpaces && probe("spaces-button", in: host) == nil,
                    "Removing the last custom space must hide the button again")
        print("PASS: start page, minimum-size layout, persistent input and custom wallpaper in all sidebars")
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
        await settle(300)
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
        for (type, pressure) in [(NSEvent.EventType.leftMouseDown, Float(1)), (.leftMouseUp, 0)] {
            guard let event = NSEvent.mouseEvent(with: type, location: host.convert(point, to: nil),
                                                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                clickCount: 1, pressure: pressure) else {
                throw TestFailure(description: "Could not construct a browser search click")
            }
            NSApp.postEvent(event, atStart: false)
        }
        await settle(350)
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
