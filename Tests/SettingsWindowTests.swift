import AppKit
import Combine
import SwiftUI
import WebKit
import Darwin

@main struct SettingsWindowTests {
    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let usesSettingsTab = CommandLine.arguments.contains("--settings-tab")
        let profile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = usesSettingsTab ? CoreStore(inMemory: ()) : CoreStore(databaseURL: profile.appendingPathComponent("aer.sqlite3"))
        let delegate = AerAppDelegate(store: store, websiteDataStore: .nonPersistent(),
                                      automaticallyShowWelcome: false, usesSettingsTab: usesSettingsTab)
        app.delegate = delegate
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    if usesSettingsTab {
                        try await verifySettingsTab(delegate)
                        print("PASS: in-browser Settings follows live tab layout and preserves the selected WebKit page")
                    } else {
                        try verifySettingsSearchIndex()
                        try verifyShortcutValidation()
                        try await run(delegate, profile: profile)
                        print("PASS: standalone Settings windows preserve browser commands, follow their regular/private owner and release private content")
                    }
                    if !usesSettingsTab { try FileManager.default.removeItem(at: profile) }
                    RunLoop.main.perform { app.terminate(nil) }
                } catch {
                    try? FileManager.default.removeItem(at: profile)
                    reportTestFailure(error)
                }
            }
        }
        withExtendedLifetime((delegate, observer)) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private static func verifyShortcutValidation() throws {
        guard let custom = AerKeyBinding("⌥⌘k"), let used = AerKeyBinding("⌘w"),
              let spaceSwitch = AerKeyBinding("⌥⌘2"), let freeAfterChange = AerKeyBinding("⌘l") else {
            throw TestFailure(description: "Could not construct shortcut fixtures")
        }
        let overrides = try AerKeyboardShortcuts.changing("search", to: custom, overrides: nil).get()
        try require(overrides == ["search": "⌥⌘k"], "Recording must store the canonical shortcut")
        let result = SettingsSearchIndex.results(for: "search", isPrivate: false, shortcutOverrides: overrides)
            .first { $0.anchor == "search" && $0.shortcutKeys != nil }
        try require(result?.shortcutKeys == "⌥⌘K", "Settings search must show the effective shortcut")
        for binding in [used, spaceSwitch] {
            if case .success = AerKeyboardShortcuts.changing("search", to: binding, overrides: overrides) {
                throw TestFailure(description: "Fixed shortcuts and existing commands must report conflicts")
            }
        }
        let reused = try AerKeyboardShortcuts.changing("history", to: freeAfterChange, overrides: overrides).get()
        if case .success = AerKeyboardShortcuts.changing("search", to: nil, overrides: reused) {
            throw TestFailure(description: "Restoring the default must not overwrite a different command")
        }
        let restored = try AerKeyboardShortcuts.changing("search", to: nil, overrides: overrides).get()
        try require(restored.isEmpty && AerKeyboardShortcuts.displayKeys(for: "search", overrides: restored) == "⌘L",
                    "Reset must restore exactly one default")
    }

    @MainActor private static func verifyLiveShortcut(for model: BrowserModel, browser: NSWindow) async throws {
        func newTabEntry(in menu: NSMenu?) -> NSMenuItem? {
            for item in menu?.items ?? [] {
                if item.action == NSSelectorFromString("newPage") { return item }
                if let result = newTabEntry(in: item.submenu) { return result }
            }
            return nil
        }
        try await focus(browser)
        let original = model.preferences
        defer { model.updatePreferences(original) }
        var preferences = original
        preferences.appearance.shortcutOverrides = ["new-page": "⌥⌘k"]
        model.updatePreferences(preferences)
        try await wait("The modified shortcut appears in the native menu") {
            guard let item = newTabEntry(in: NSApp.mainMenu) else { return false }
            return item.keyEquivalent == "k" && item.keyEquivalentModifierMask == [.command, .option]
        }
        let originalCount = model.pages.count
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .option],
                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: browser.windowNumber,
                                             context: nil, characters: "k", charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40),
              NSApp.mainMenu?.performKeyEquivalent(with: event) == true else {
            throw TestFailure(description: "The native menu must dispatch the new combination")
        }
        try await wait("New shortcut invokes New Tab") { model.pages.count == originalCount + 1 }
        model.closeTab(model.activeTabID)
        model.updatePreferences(original)
        try await wait("Reset restores the native menu shortcut") {
            newTabEntry(in: NSApp.mainMenu)?.keyEquivalent == "t"
        }
    }

    private static func verifySettingsSearchIndex() throws {
        func results(_ query: String, privateWindow: Bool = false) -> [SettingsSearchEntry] {
            SettingsSearchIndex.results(for: query, isPrivate: privateWindow)
        }
        try require(results("  ПОИСкОВая система  ").first?.anchor == "search-engine",
                    "Russian names must match regardless of case and surrounding whitespace")
        try require(results("search engine").first?.anchor == "search-engine",
                    "The same setting must be discoverable in English")
        try require(results("обои").first?.section == .appearance &&
                    results("wallpaper").first?.anchor == "home-wallpapers",
                    "Home wallpaper must be searchable under Appearance in both languages")
        try require(results("sidebar on custom wallpapers").first?.anchor == "home-photo-sidebar-style" &&
                    results("боковая панель на своих обоях").first?.anchor == "home-photo-sidebar-style",
                    "The custom wallpaper sidebar style must be searchable in both languages")
        try require(results("свой градиент").first?.anchor == "home-colors" &&
                    results("custom color").first?.anchor == "home-colors",
                    "Custom colors must be discoverable through settings search")
        try require(results("settings background").allSatisfy { $0.anchor != "settings-background" } &&
                    results("browser colors").allSatisfy { $0.anchor != "browser-colors" } &&
                    results("theme").allSatisfy { $0.anchor != "theme" },
                    "Search must not link to removed color controls")
        try require(results("новая tab position").first?.anchor == "new-tab-position",
                    "Search terms may combine the two languages")
        try require(results("вкладки").contains { $0.section == .tabs },
                    "A broad query must include the tabs section")
        try require(results("домен активной вкладки").first?.anchor == "active-tab-domain" &&
                    results("active tab domain").first?.anchor == "active-tab-domain" &&
                    results("счётчик непрочитанных").first?.anchor == "pinned-unread-count" &&
                    results("unread count").first?.anchor == "pinned-unread-count",
                    "Both tab display options must be searchable in both languages")
        try require(results("открывать загрузки").first?.anchor == "downloads-presentation" &&
                    results("open downloads in").first?.anchor == "downloads-presentation",
                    "The Downloads presentation picker must be searchable in both languages")
        try require(results("автозаполнение паролей").first?.anchor == "password-filling" &&
                    results("password save exceptions").first?.anchor == "password-save-exceptions" &&
                    results("saved logins").first?.anchor == "saved-logins" &&
                    results("сохранённые аккаунты").first?.anchor == "saved-logins" &&
                    results("saved logins", privateWindow: true).isEmpty &&
                    results("autofill", privateWindow: true).isEmpty,
                    "Search must find password controls only in regular windows")
        try require(results("импорт").first?.anchor == "import" && results("import").first?.anchor == "import" &&
                    results("импорт", privateWindow: true).isEmpty && results("import", privateWindow: true).isEmpty &&
                    SettingsSection.allCases.allSatisfy { $0.rawValue != "importing" },
                    "Settings search must find the import row in General only for regular windows")
        try require(results("cache").first?.anchor == "website-data", "Search must find website data by its cache alias")
        try require(!results("show bookmarks bar").contains { $0.anchor == "bookmarks-bar" } &&
                    results("панель закладок").first?.anchor == "home-bookmarksBar",
                    "Search must omit the removed toolbar setting and still find the new-tab bookmarks bar")
        try require(results("панель закладок на новой вкладке").first?.anchor == "home-bookmarksBar" &&
                    results("bookmarks button").first?.anchor == "home-bookmarks" &&
                    results("bookmarks bar", privateWindow: true).isEmpty,
                    "Search must distinguish the regular browser's new-tab bookmarks bar and toolbar button")
        for query in ["spaces", "пространства", "external links", "внешние ссылки"] {
            try require(!results(query).contains { ["home-spaces", "space-buttons", "space-link-rules"].contains($0.anchor) },
                        "Settings search must hide Spaces controls until a custom space exists")
        }
        try require(results("create space").first?.anchor == "create-space" &&
                    results("создать пространство").first?.section == .tabs &&
                    !results("create space", privateWindow: true).contains { $0.anchor == "create-space" },
                    "Regular Settings search must find the creation action before any custom space exists")
        for query in ["spaces", "пространства"] {
            let matches = SettingsSearchIndex.results(for: query, isPrivate: false, hasCustomSpaces: true)
            try require(matches.first?.anchor == "home-spaces" &&
                        Set(matches.filter { $0.section == .tabs }.compactMap(\.anchor))
                            .isSuperset(of: ["space-buttons", "space-link-rules"]),
                        "Settings search must find both controls in Tabs and toolbar in both languages")
        }
        try require(!SettingsSearchIndex.results(for: "spaces", isPrivate: true, hasCustomSpaces: true)
            .contains { ["home-spaces", "space-buttons", "space-link-rules"].contains($0.anchor) },
            "The regular Spaces settings must stay hidden in private windows")
        let encodedAppearance = try JSONEncoder().encode(BrowserAppearance())
        var legacyAppearance = try JSONSerialization.jsonObject(with: encodedAppearance) as? [String: Any] ?? [:]
        legacyAppearance["showBookmarksBar"] = true
        legacyAppearance["hiddenHomeItems"] = ["bookmarksBar", "bookmarks"]
        legacyAppearance.removeValue(forKey: "showSiteInformationInAddress")
        legacyAppearance.removeValue(forKey: "showSpaceButtons")
        let decoded = try JSONDecoder().decode(BrowserAppearance.self, from: JSONSerialization.data(withJSONObject: legacyAppearance))
        try require(!decoded.showSpaceButtons, "Older profiles must keep the compact space menu")
        try require(decoded.showBookmarksBar && decoded.hiddenHomeItems == [.bookmarksBar, .bookmarks],
                    "Loading legacy appearance must preserve the bar and both new-tab visibility preferences")
        legacyAppearance.removeValue(forKey: "showBookmarksBar")
        let withoutBar = try JSONDecoder().decode(BrowserAppearance.self, from: JSONSerialization.data(withJSONObject: legacyAppearance))
        try require(!withoutBar.showBookmarksBar && withoutBar.hiddenHomeItems == decoded.hiddenHomeItems,
                    "An absent bar setting must default off and retain both new-tab visibility preferences")
        try require(!decoded.showSiteInformationInAddress, "Older profiles must keep site information in the toolbar menu by default")
        try require(results("site information button").first?.anchor == "address-site-information" &&
                    results("кнопка информации о сайте").first?.anchor == "address-site-information",
                    "The site information address control must be discoverable in both languages")
        try require(results("кнопка настроек").first?.anchor == "home-settings-button" &&
                    results("settings button").first?.anchor == "home-settings-button",
                    "The new tab Settings button toggle must be discoverable in both languages")
        try require(results("восстановить закрытую вкладку").first?.anchor == "reopen-page" &&
                    results("reopen closed tab").first?.section == .shortcuts,
                    "Searching for reopening a tab must lead to its shortcut in both languages")
        try require(results("закрыть вкладку").first?.anchor == "close-page" &&
                    results("find on page").first?.anchor == "find-page" &&
                    results("переключить вкладку").contains { $0.anchor == "tabs-activate" },
                    "Settings search must index ordinary and contextual shortcuts in both languages")
        let downloadMatches = results("downloads")
        try require(downloadMatches.contains { $0.section == .shortcuts && $0.anchor == "downloads" } &&
                    Set(downloadMatches.map(\.id)).count == downloadMatches.count,
                    "Settings and shortcut results with the same anchor must coexist")
        try require(results("downloads", privateWindow: true).allSatisfy { $0.section == .shortcuts } &&
                    results("history", privateWindow: true).isEmpty &&
                    results("logo", privateWindow: true).isEmpty &&
                    results("search engine", privateWindow: true).first?.anchor == "search-engine",
                    "Private search must hide settings unavailable in its window")
        try require(results("settingsxyz").isEmpty && results(" \n ").isEmpty,
                    "Unmatched and blank queries must return no entries")
    }

    @MainActor private static func verifySettingsTab(_ delegate: AerAppDelegate) async throws {
        try await wait("Preview browser restore") { delegate.model?.needsStorageRecovery == false }
        guard let model = delegate.model, let browser = browserWindow(for: model), let host = browser.contentView else {
            throw TestFailure(description: "Preview browser window required")
        }
        model.pages[0].url = "about:blank"
        let pageID = model.pages[0].id
        model.activatePage(pageID)
        guard let webView = model.webView(for: pageID) else { throw TestFailure(description: "Live preview page required") }
        try await focus(browser)
        try await wait("WebKit page is mounted") { webView.window === browser }
        let pages = model.pages
        try require(NSApp.sendAction(NSSelectorFromString("settings"), to: delegate, from: nil))
        try await wait("Settings is shown in its browser window with a tab") {
            NSApp.keyWindow === browser && layoutFrame("settings-page", in: host) != nil && layoutFrame("settings-tab", in: host) != nil
        }
        try require(settingsWindows(for: model).isEmpty && model.pages == pages && model.activeID == pageID,
                    "The Settings tab must leave the browser's saved pages and selection intact")
        try await verifySearchDismissal(in: browser, host: host)

        for layout in [TabLayout.left, .right, .icons, .top] {
            var preferences = model.preferences
            preferences.appearance.tabLayout = layout
            model.updatePreferences(preferences)
            try await wait("Settings stays visible as the real tab strip moves to \(layout)") {
                guard let tab = layoutFrame("settings-tab", in: host), let page = layoutFrame("settings-page", in: host) else { return false }
                switch layout {
                case .left, .icons: return tab.maxX <= page.minX && abs(page.minX - layout.sidebarWidth) < 2
                case .right: return tab.minX >= page.maxX
                case .top: return tab.minX >= page.minX && tab.maxX <= page.maxX && !tab.intersects(page) && page.width > host.bounds.width - 2
                }
            }
        }
        try require(webView.window === browser && model.webView(for: pageID) === webView, "Tab layout changes must keep the original WebKit page mounted")

        try await key(browser, code: 48, text: "\t", flags: .control)
        try await wait("Selecting a site backgrounds Settings and keeps its tab visible") {
            layoutFrame("settings-page", in: host) == nil && layoutFrame("settings-tab", in: host) != nil
        }
        try await key(browser, code: 48, text: "\t", flags: .control)
        try await wait("Control-Tab returns to Settings") { layoutFrame("settings-page", in: host) != nil }
        try require(NSApp.sendAction(NSSelectorFromString("settings"), to: delegate, from: nil))
        try await wait("Command-comma returns to Settings") { layoutFrame("settings-page", in: host) != nil }
        try await key(browser, code: 13, text: "w", flags: .command)
        try await wait("Command-W removes only the Settings tab") { layoutFrame("settings-tab", in: host) == nil }
        try require(model.pages == pages && model.activeID == pageID && webView.window === browser,
                    "Closing Settings must return to the original live page")
        try require(NSApp.sendAction(NSSelectorFromString("settings"), to: delegate, from: nil))
        try await verifyCreateSpaceFromSettings(in: browser, host: host, owner: browser, model: model)
    }

    @MainActor private static func layoutFrame(_ name: String, in host: NSView) -> CGRect? {
        let identifier = NSUserInterfaceItemIdentifier("aer-layout-" + name)
        func find(in view: NSView) -> NSView? {
            if view.identifier == identifier { return view }
            return view.subviews.lazy.compactMap { find(in: $0) }.first
        }
        return find(in: host).map { $0.convert($0.bounds, to: host) }
    }

    @MainActor private static func verifySearchDismissal(in window: NSWindow, host: NSView) async throws {
        try await wait("Settings search field is laid out") { layoutFrame("settings-search-field", in: host) != nil }
        guard let field = layoutFrame("settings-search-field", in: host) else {
            throw TestFailure(description: "Settings search field bounds required")
        }
        let point = NSPoint(x: field.midX, y: field.midY)
        try click(point, in: host, window: window)
        try await wait("Clicking Settings search focuses its editor") { window.firstResponder is NSTextView }
        try await key(window, code: 13, text: "w", flags: [])
        try await wait("Typing shows Settings search results") { layoutFrame("settings-search-results", in: host) != nil }
        try click(point, in: host, window: window)
        try await Task.sleep(for: .milliseconds(80))
        try require(layoutFrame("settings-search-results", in: host) != nil, "Clicking in search must preserve its results")
        let outside = NSPoint(x: field.midX, y: field.midY < host.bounds.midY ? host.bounds.maxY - 20 : host.bounds.minY + 20)
        try click(outside, in: host, window: window)
        try await wait("Clicking blank Settings space clears the results and releases focus") {
            layoutFrame("settings-search-results", in: host) == nil && !(window.firstResponder is NSTextView)
        }
    }

    @MainActor private static func verifyGlassControls(in window: NSWindow, model: BrowserModel, profile: URL) async throws {
        let originalPreferences = model.preferences
        defer { model.updatePreferences(originalPreferences) }
        let image = NSImage(size: NSSize(width: 200, height: 360), flipped: false) { rect in
            NSColor.systemBlue.setFill()
            rect.fill()
            return true
        }
        guard let data = image.tiffRepresentation else { throw TestFailure(description: "Test wallpaper required") }
        let wallpaper = profile.appendingPathComponent("wallpaper.tiff")
        try data.write(to: wallpaper)
        try model.importHomeImage(wallpaper)
        let settingsHost = try host(window)
        settingsHost.rootView.navigation.selection = .glass
        try await wait("Glass controls are laid out") {
            layoutFrame("settings-settings-glass", in: settingsHost) != nil &&
                layoutFrame("settings-glass-strength", in: settingsHost) != nil
        }
        guard let toggle = layoutFrame("settings-settings-glass", in: settingsHost),
              let slider = layoutFrame("settings-glass-strength", in: settingsHost) else {
            throw TestFailure(description: "Glass control bounds required")
        }
        try click(NSPoint(x: toggle.midX, y: toggle.midY), in: settingsHost, window: window)
        try await wait("A custom wallpaper preview must not block the Glass in Settings toggle") {
            model.preferences.appearance.settingsGlass != originalPreferences.appearance.settingsGlass
        }
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            let previousStrength = model.preferences.appearance.glassStrength
            let x = previousStrength > 50 ? slider.minX + 12 : slider.maxX - 12
            try click(NSPoint(x: x, y: slider.midY), in: settingsHost, window: window)
            try await wait("A custom wallpaper preview must not block the glass intensity slider") {
                model.preferences.appearance.glassStrength != previousStrength
            }
        }
    }

    @MainActor private static func verifyPhotoSidebarStyle(in window: NSWindow, model: BrowserModel) async throws {
        let settingsHost = try host(window)
        guard let search = layoutFrame("settings-search-field", in: settingsHost) else {
            throw TestFailure(description: "Settings search is required to reveal the wallpaper sidebar picker")
        }
        try click(NSPoint(x: search.midX, y: search.midY), in: settingsHost, window: window)
        try await wait("Settings search is ready") { window.firstResponder is NSTextView }
        for character in "sidebar on custom wallpapers" {
            try await key(window, code: 0, text: String(character), flags: [])
        }
        try await key(window, code: 36, text: "\r", flags: [])
        try await wait("The wallpaper sidebar picker scrolls into view") {
            guard let frame = layoutFrame("settings-home-photo-sidebar-style", in: settingsHost) else { return false }
            return settingsHost.rootView.navigation.selection == .appearance &&
                settingsHost.bounds.contains(NSPoint(x: frame.midX, y: frame.midY))
        }
        guard let picker = layoutFrame("settings-home-photo-sidebar-style", in: settingsHost) else {
            throw TestFailure(description: "Wallpaper sidebar picker bounds required")
        }
        try click(NSPoint(x: picker.minX + picker.width * 0.75, y: picker.midY), in: settingsHost, window: window)
        try await wait("Choosing Liquid Glass updates the wallpaper sidebar preference") {
            model.preferences.appearance.homePhotoSidebarLiquidGlass
        }
        try click(NSPoint(x: picker.minX + picker.width * 0.25, y: picker.midY), in: settingsHost, window: window)
        try await wait("Choosing Transparent restores the wallpaper sidebar preference") {
            !model.preferences.appearance.homePhotoSidebarLiquidGlass
        }
    }

    @MainActor private static func verifyCreateSpaceFromSettings(in window: NSWindow, host: NSView,
                                                                owner: NSWindow, model: BrowserModel) async throws {
        try await wait("Settings search is available") { layoutFrame("settings-search-field", in: host) != nil }
        guard let search = layoutFrame("settings-search-field", in: host) else {
            throw TestFailure(description: "Settings search bounds required")
        }
        try click(NSPoint(x: search.midX, y: search.midY), in: host, window: window)
        try await wait("Settings search receives focus") { window.firstResponder is NSTextView }
        for character in "create space" {
            try await key(window, code: 0, text: String(character), flags: [])
        }
        try await key(window, code: 36, text: "\r", flags: [])
        try await wait("Create Space is visible before a custom space exists") {
            guard let frame = layoutFrame("settings-create-space", in: host) else { return false }
            return host.bounds.contains(NSPoint(x: frame.midX, y: frame.midY))
        }
        guard let button = layoutFrame("settings-create-space", in: host) else {
            throw TestFailure(description: "Create Space button bounds required")
        }
        let originalPages = model.pages
        let originalPageID = model.activeID
        try click(NSPoint(x: button.midX, y: button.midY), in: host, window: window)
        try await wait("Create Space opens a sheet over the owning browser") {
            let settingsClosed = window === owner ? !model.isSettingsTabSelected : !window.isVisible
            return settingsClosed && model.panel == .createSpace && owner.attachedSheet != nil
        }
        model.panel = nil
        try await wait("Cancel closes the space creator") { owner.attachedSheet == nil }
        try require(!model.hasCustomSpaces && model.pages == originalPages && model.activeID == originalPageID,
                    "Cancelling the space creator must preserve the owner's tabs")
    }

    @MainActor private static func click(_ point: NSPoint, in host: NSView, window: NSWindow) throws {
        for (type, pressure) in [(NSEvent.EventType.leftMouseDown, Float(1)), (.leftMouseUp, 0)] {
            guard let event = NSEvent.mouseEvent(with: type, location: host.convert(point, to: nil),
                                                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                clickCount: 1, pressure: pressure) else {
                throw TestFailure(description: "Could not construct a Settings mouse event")
            }
            NSApp.postEvent(event, atStart: false)
        }
    }

    @MainActor private static func run(_ delegate: AerAppDelegate, profile: URL) async throws {
        try await wait("Regular browser restore") { delegate.model?.needsStorageRecovery == false }
        guard let regular = delegate.model, let browser = browserWindow(for: regular) else {
            throw TestFailure(description: "Regular browser window required")
        }
        try await verifyLiveShortcut(for: regular, browser: browser)
        regular.newPage(); regular.newPage()
        let originalPages = regular.pages
        let selected = regular.activeID
        let originalAppearance = NSApp.appearance
        defer { NSApp.appearance = originalAppearance }
        NSApp.appearance = NSAppearance(named: .aqua)
        var regularPreferences = regular.preferences
        regularPreferences.theme = "dark"
        regularPreferences.palette = "graphite"
        regularPreferences.appearance.settingsBackground = 0x000000
        regularPreferences.language = "en"
        regular.updatePreferences(regularPreferences)
        let settings = try await openSettings(delegate, model: regular, owner: browser)
        try require(settings !== browser && settings.styleMask.contains([.titled, .closable, .resizable]),
                    "Settings must be a separate titled, closable, resizable native window")
        let appearances: [NSAppearance.Name] = [.aqua, .darkAqua]
        try await wait("A legacy dark override must not override the light system appearance") {
            settings.effectiveAppearance.bestMatch(from: appearances) == .aqua &&
                browser.effectiveAppearance.bestMatch(from: appearances) == .aqua
        }
        let settingsContent = settings.contentView
        NSApp.appearance = NSAppearance(named: .darkAqua)
        try await wait("Settings and browser follow a live change to dark system appearance") {
            settings.effectiveAppearance.bestMatch(from: appearances) == .darkAqua &&
                browser.effectiveAppearance.bestMatch(from: appearances) == .darkAqua
        }
        NSApp.appearance = NSAppearance(named: .aqua)
        try await wait("Settings and browser follow a live change back to light system appearance") {
            settings.effectiveAppearance.bestMatch(from: appearances) == .aqua &&
                browser.effectiveAppearance.bestMatch(from: appearances) == .aqua
        }
        regularPreferences.theme = "light"
        regular.updatePreferences(regularPreferences)
        try require(settings.contentView === settingsContent && settingsWindows(for: regular).first === settings,
                    "Appearance changes must update the existing Settings window and content")
        try require(browser.attachedSheet == nil && regular.panel == nil && regular.pages == originalPages,
                    "Opening Settings must leave browsing available without a panel or sheet")
        try require(try host(settings).rootView.navigation.selection == .general, "Settings starts in General")
        try await verifySearchDismissal(in: settings, host: try host(settings))
        try await verifyGlassControls(in: settings, model: regular, profile: profile)
        try await verifyPhotoSidebarStyle(in: settings, model: regular)
        try host(settings).rootView.navigation.selection = .search
        let navigation = try host(settings).rootView.navigation
        var mixed = regular.preferences
        mixed.appearance.showHomeLogo = true
        mixed.appearance.hiddenHomeItems = [.reload, .bookmarks]
        regular.updatePreferences(mixed)
        navigation.setHomeControlsVisible(false, in: regular)
        navigation.setHomeControlsVisible(false, in: regular)
        try require(navigation.canUndoHomeVisibility && !regular.preferences.appearance.showHomeLogo &&
                    Set(regular.preferences.appearance.hiddenHomeItems) == Set(HomeChromeItem.allCases),
                    "Hide All must hide every control without replacing undo on a repeated no-op")
        var intervening = regular.preferences
        intervening.confirmBeforeQuitting.toggle()
        intervening.appearance.showHomeSettingsButton = false
        regular.updatePreferences(intervening)
        try require(NSApp.sendAction(NSSelectorFromString("settings"), to: delegate, from: nil))
        try require(settingsWindows(for: regular).count == 1 && settingsWindows(for: regular).first === settings,
                    "Repeated Settings actions must reuse the same window")
        try require(try host(settings).rootView.navigation.selection == .search, "Reopening must preserve the selected category")
        let next = NSMenuItem(title: "Next Tab", action: NSSelectorFromString("nextPage"), keyEquivalent: "\t")
        try require(!delegate.validateMenuItem(next), "Browser tab commands must be disabled while Settings has focus")
        try await key(settings, code: 48, text: "\t", flags: .control)
        _ = NSApp.sendAction(NSSelectorFromString("newPage"), to: delegate, from: nil)
        try require(regular.activeID == selected && regular.pages == originalPages,
                    "Settings keyboard events and browser actions must not mutate its owner's tabs")
        try await focus(browser)
        try require(delegate.validateMenuItem(next), "An open Settings window must not block its browser's tab commands")
        try await key(browser, code: 48, text: "\t", flags: .control)
        try require(regular.activeID == originalPages[0].id, "Control-Tab must cycle the browser while Settings remains open")
        try await focus(settings)
        try await key(settings, code: 13, text: "w", flags: .command)
        try await wait("Command-W closes Settings") { !settings.isVisible }
        try require(browser.isVisible && regular.pages == originalPages && regular.panel == nil,
                    "Command-W in Settings must preserve the live browser and its tabs")
        let downloadsSettings = try await openSettings(delegate, model: regular, owner: browser)
        let reopenedNavigation = try host(downloadsSettings).rootView.navigation
        try require(reopenedNavigation.canUndoHomeVisibility, "Undo must remain available when Settings is reopened")
        reopenedNavigation.undoHomeVisibility(in: regular)
        var restoredAppearance = mixed.appearance
        restoredAppearance.showHomeSettingsButton = false
        try require(!reopenedNavigation.canUndoHomeVisibility && regular.preferences.appearance == restoredAppearance &&
                    regular.preferences.confirmBeforeQuitting == intervening.confirmBeforeQuitting,
                    "Undo must restore the exact mixed visibility and preserve other edits")
        reopenedNavigation.setHomeItemVisible(true, item: .bookmarksBar, in: regular)
        try require(regular.preferences.appearance.showBookmarksBar &&
                    !regular.preferences.appearance.hiddenHomeItems.contains(.bookmarksBar) &&
                    regular.preferences.appearance.hiddenHomeItems.contains(.bookmarks),
                    "Enabling the new-tab bar must enable the global bar and preserve the separate button preference")
        reopenedNavigation.setHomeItemVisible(false, item: .bookmarksBar, in: regular)
        try require(regular.preferences.appearance.showBookmarksBar &&
                    regular.preferences.appearance.hiddenHomeItems.contains(.bookmarksBar),
                    "Hiding the bar on the new tab must leave it available on websites")
        reopenedNavigation.setHomeItemVisible(false, item: .downloads, in: regular)
        try require(regular.preferences.appearance.hiddenHomeItems.contains(.downloads),
                    "The Downloads control must use the shared new-tab visibility preference")
        reopenedNavigation.setHomeItemVisible(true, item: .downloads, in: regular)
        try require(!regular.preferences.appearance.hiddenHomeItems.contains(.downloads) &&
                    regular.preferences.appearance.downloadButtonVisibility == restoredAppearance.downloadButtonVisibility,
                    "Showing Downloads on the new tab must preserve its selected display mode")
        try host(downloadsSettings).rootView.showDownloads()
        try await wait("Opening Downloads from Settings shows the browser's downloads panel") {
            !downloadsSettings.isVisible && regular.panel == .downloads
        }
        try require(browser.isVisible && regular.pages == originalPages,
                    "Opening Downloads from Settings must preserve the owner's tabs")
        regular.panel = nil
        let pageBeforeDownloads = regular.activeID
        let panelPreferences = regular.preferences
        var tabPreferences = panelPreferences
        tabPreferences.appearance.downloadsPresentation = .tab
        regular.updatePreferences(tabPreferences)
        try await focus(browser)
        guard let downloadKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .option],
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: browser.windowNumber,
                                                 context: nil, characters: "l", charactersIgnoringModifiers: "l", isARepeat: false, keyCode: 37),
              NSApp.mainMenu?.performKeyEquivalent(with: downloadKey) == true else {
            throw TestFailure(description: "The native Downloads shortcut must dispatch")
        }
        try await wait("The shortcut opens the selected Downloads tab") {
            regular.isDownloadsTabSelected && regular.panel == nil
        }
        try await key(browser, code: 13, text: "w", flags: .command)
        try await wait("Close Tab returns to the original page") {
            !regular.isDownloadsTabSelected && regular.pages == originalPages && regular.activeID == pageBeforeDownloads
        }
        regular.updatePreferences(panelPreferences)
        let spaceSettings = try await openSettings(delegate, model: regular, owner: browser)
        try await verifyCreateSpaceFromSettings(in: spaceSettings, host: try host(spaceSettings), owner: browser, model: regular)
        let importSettings = try await openSettings(delegate, model: regular, owner: browser)
        let pagesBeforeImport = regular.pages
        let pageBeforeImport = regular.activeID
        try host(importSettings).rootView.showImport()
        try await wait("Import opens as a tab in the owning browser") {
            !importSettings.isVisible && NSApp.keyWindow === browser &&
                regular.isImportTabSelected && !regular.welcomePresented &&
                browser.contentView.map { layoutFrame("import-page", in: $0) != nil && layoutFrame("import-tab", in: $0) != nil } == true
        }
        try require(regular.pages == pagesBeforeImport && regular.activeID == pageBeforeImport,
                    "Opening the Import tab must preserve the browsing session")
        regular.showImport()
        try require(regular.openUtilityTabs.filter { $0 == .browserImport }.count == 1,
                    "Opening Import again must reuse its tab")
        try await key(browser, code: 13, text: "w", flags: .command)
        try await wait("Command-W closes Import and returns to the previous tab") {
            regular.selectedTabID == regular.activeTabID && !regular.setupGuidePresented &&
                !regular.hasImportTab
        }
        let regularSettings = try await openSettings(delegate, model: regular, owner: browser)
        try host(regularSettings).rootView.navigation.selection = .appearance

        let downloadFolder = FileManager.default.temporaryDirectory.standardizedFileURL
        regularPreferences.downloadDirectory = downloadFolder.path
        regularPreferences.askDownloadLocation = false
        regular.updatePreferences(regularPreferences)
        delegate.newPrivateWindow()
        guard let privateWindow = NSApp.windows.first(where: { browserModel(in: $0)?.isPrivate == true }),
              let privateModel = browserModel(in: privateWindow) else {
            throw TestFailure(description: "Private browser window required")
        }
        try await wait("Private browser restore") { !privateModel.needsStorageRecovery }
        try require(privateModel.downloads.downloadDirectory?.standardizedFileURL.path == downloadFolder.path &&
                    !privateModel.downloads.askDownloadLocation,
                    "A new private window must apply the inherited download preferences")
        let privatePages = privateModel.pages
        let privateSettings = try await openSettings(delegate, model: privateModel, owner: privateWindow)
        weak var privateContent = privateSettings.contentView
        try await wait("Private Settings titlebar always starts in dark appearance") {
            privateSettings.appearance?.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        }
        try require(privateSettings !== regularSettings && settingsWindows(for: regular).count == 1,
                    "Regular and private browsers must own independent Settings windows")
        try require(try host(privateSettings).rootView.navigation.selection == .general,
                    "Private Settings must not inherit the regular window's selected category")
        try host(privateSettings).rootView.navigation.selection = .shortcuts
        try require(try host(regularSettings).rootView.navigation.selection == .appearance,
                    "Changing a private Settings category must not change regular Settings")
        var preferences = privateModel.preferences
        preferences.theme = "light"
        privateModel.updatePreferences(preferences)
        try require(privateModel.preferences.theme == "dark" && regular.preferences.theme != "dark",
                    "Private Settings must keep the private appearance without changing regular preferences")
        try await wait("Private Settings titlebar rejects a light appearance preference") {
            privateSettings.appearance?.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        }
        let privatePreferences = privateModel.preferences
        var privateInvalidationCount = 0
        let privateLanguageObservation = privateModel.objectWillChange.sink { _ in privateInvalidationCount += 1 }
        defer { privateLanguageObservation.cancel() }
        regularPreferences.language = "ru"
        regular.updatePreferences(regularPreferences)
        try await wait("Changing the regular language updates both live native Settings titles") {
            regularSettings.title == "Настройки" && privateSettings.title == "Приватные настройки"
        }
        try await wait("Global language changes must invalidate private Settings content as well as its title") {
            privateInvalidationCount > 0
        }
        try require(privateModel.preferences == privatePreferences,
                    "Global language changes must not write into private preferences")
        regularPreferences.language = "en"
        regular.updatePreferences(regularPreferences)
        try await wait("Both native Settings titles switch back to English") {
            regularSettings.title == "Settings" && privateSettings.title == "Private Settings"
        }
        try require(privateModel.preferences == privatePreferences &&
                    privateSettings.appearance?.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua,
                    "Language changes must preserve private preferences and the fixed dark titlebar")
        try await key(privateSettings, code: 13, text: "w", flags: .command)
        try await wait("Private Settings closes independently") { !privateSettings.isVisible }
        try require(privateWindow.isVisible && privateModel.pages == privatePages,
                    "Closing private Settings must keep its private browser alive")
        let reopenedPrivateSettings = try await openSettings(delegate, model: privateModel, owner: privateWindow)
        weak var reopenedPrivateContent = reopenedPrivateSettings.contentView
        privateWindow.close()
        try await wait("Closing the last private browser releases its Settings content") {
            !reopenedPrivateSettings.isVisible && reopenedPrivateSettings.contentView == nil &&
            reopenedPrivateContent == nil && privateContent == nil
        }
        try require(privateWindow.contentView == nil && privateModel.pages.isEmpty && regular.pages == originalPages,
                    "Closing private browsing must tear down only its own browser data")
        delegate.newPrivateWindow()
        try await wait("A fresh private browser remains available for owner-close verification") {
            NSApp.windows.contains { browserModel(in: $0)?.isPrivate == true }
        }
        browser.close()
        try await wait("Closing the regular owner closes its Settings") {
            !regularSettings.isVisible && regularSettings.contentView == nil && settingsWindows(for: regular).isEmpty
        }
    }

    @MainActor private static func browserModel(in window: NSWindow) -> BrowserModel? {
        (window.contentView as? NSHostingView<BrowserRootView>)?.rootView.model
    }
    @MainActor private static func browserWindow(for model: BrowserModel) -> NSWindow? {
        NSApp.windows.first { browserModel(in: $0) === model }
    }
    @MainActor private static func settingsWindows(for model: BrowserModel) -> [NSWindow] {
        NSApp.windows.filter { ($0.contentView as? NSHostingView<SettingsRootView>)?.rootView.model === model }
    }
    @MainActor private static func host(_ window: NSWindow) throws -> NSHostingView<SettingsRootView> {
        guard let host = window.contentView as? NSHostingView<SettingsRootView> else {
            throw TestFailure(description: "Production SettingsRootView must be hosted by the Settings window")
        }
        return host
    }
    @MainActor private static func openSettings(_ delegate: AerAppDelegate, model: BrowserModel, owner: NSWindow) async throws -> NSWindow {
        try await focus(owner)
        try require(NSApp.sendAction(NSSelectorFromString("settings"), to: delegate, from: nil), "Settings menu action required")
        try await wait("Settings opens for its focused browser") { settingsWindows(for: model).count == 1 }
        guard let settings = settingsWindows(for: model).first else { throw TestFailure(description: "Settings window missing") }
        try await focus(settings)
        return settings
    }
    @MainActor private static func focus(_ window: NSWindow) async throws {
        window.makeKeyAndOrderFront(nil)
        try await wait("Native window receives keyboard focus") { NSApp.keyWindow === window }
    }
    @MainActor private static func key(_ window: NSWindow, code: UInt16, text: String, flags: NSEvent.ModifierFlags) async throws {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) else {
            throw TestFailure(description: "Native fixture key event required")
        }
        NSApp.sendEvent(event)
        try await Task.sleep(for: .milliseconds(25))
    }
    @MainActor private static func wait(_ message: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TestFailure(description: message)
    }
}
