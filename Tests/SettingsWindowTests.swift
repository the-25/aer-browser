import AppKit
import Combine
import CoreMedia
import ScreenCaptureKit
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
                    #if AER_TAB_OVERVIEW_TESTING
                    if CommandLine.arguments.contains("--tab-strip-setting") {
                        try await verifyTabStripSetting(delegate)
                        try FileManager.default.removeItem(at: profile)
                        RunLoop.main.perform { app.terminate(nil) }
                        return
                    }
                    #endif
                    if CommandLine.arguments.contains("--home-color-only") {
                        try await verifyHomeColorEntry(delegate, embedded: usesSettingsTab)
                    } else if usesSettingsTab {
                        try await verifySettingsTab(delegate)
                        print("PASS: in-browser Settings follows live tab layout and preserves the selected WebKit page")
                    } else {
                        try verifyAppIcons()
                        try verifyActivity()
                        try verifySettingsSearchIndex()
                        try verifyWebsiteDataPages()
                        try verifyTabPreview()
                        try verifyModifiedSettings()
                        try verifySnowBanks()
                        try await verifySnowTransitions()
                        try verifySnowPlay()
                        try verifyGarland()
                        #if AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
                        try verifyTabOverviewGestureScope()
                        #endif
                        try verifyInterfaceAnimationsPreference()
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

    @MainActor private static func verifyAppIcons() throws {
        let suite = "dev.aer.test.icons." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw TestFailure(description: "Could not isolate icon defaults")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        try require(AppBrand.resolve(nil) == AppBrand() && AppBrand.resolve("unknown") == AppBrand(),
                    "Missing or obsolete icons should use the pearlescent bird")
        for bird in AppBrand.Bird.allCases {
            for palette in AppBrand.Palette.allCases {
                let brand = AppBrand(bird: bird, palette: palette)
                defaults.set(brand.name, forKey: AppBrand.key)
                let restored = AppBrand.resolve(defaults.string(forKey: AppBrand.key))
                try require(restored == brand && restored.image?.isValid == true, "Missing icon " + brand.name)
                let changes = SettingsSearchIndex.modified(for: "dock", preferences: Preferences(),
                                                           isPrivate: false, defaults: defaults)
                try require(changes.contains { $0.id == "app-icon" } == (brand != AppBrand()),
                            "Incorrect modified status for " + brand.name)
            }
        }
        // This fixture has no bundled .icns. Resetting to the system icon would
        // lose the pearl bird when returning from an alternative silhouette.
        AppBrand(bird: .swallow).applyDockIcon()
        let alternate = NSApp.applicationIconImage.tiffRepresentation
        NSApp.applicationIconImage = nil
        let system = NSApp.applicationIconImage.tiffRepresentation
        AppBrand(bird: .swallow).applyDockIcon()
        AppBrand().applyDockIcon()
        let primary = NSApp.applicationIconImage.tiffRepresentation
        try require(primary != nil && primary != alternate && primary != system,
                    "Returning to the pearl bird must explicitly replace the Dock icon")
    }

    @MainActor private static func verifyActivity() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York") ?? .current
        let now = Date(timeIntervalSince1970: 1741622400)
        func visit(_ host: String, days: Int) throws -> Visit {
            guard let date = calendar.date(byAdding: .day, value: -days, to: now) else {
                throw TestFailure(description: "Cannot create a calendar day")
            }
            return Visit(id: UUID().uuidString, title: "", url: "https://" + host, visitedAt: date.timeIntervalSince1970)
        }
        let history = try [visit("a.test", days: 0), visit("A.test", days: 1), visit("b.test", days: 6),
                           visit("c.test", days: 7), visit("d.test", days: -1)]
        let week = ActivitySummary(history: history, span: 7, now: now, calendar: calendar)
        let month = ActivitySummary(history: history, span: 30, now: now, calendar: calendar)
        let empty = ActivitySummary(history: [], span: 7, now: now, calendar: calendar)
        try require(week.days.count == 7 && week.visits == 3 && week.activeDays == 3 && week.sites == 2 &&
                    month.visits == 4 && empty.visits == 0, "Activity must use calendar days and only retained visits")
        try require(week.hours.count == 24 && week.hours.reduce(0, +) == week.visits &&
                    week.days.last?.hours[calendar.component(.hour, from: now)] == 1 &&
                    month.hours.reduce(0, +) == 4 && empty.hours.allSatisfy { $0 == 0 },
                    "Hourly activity must match daily totals in local time across daylight saving changes")
        try require(empty.highlightedDay(nil) == nil &&
                    empty.highlightedDay(empty.days.first?.id)?.id == empty.days.first?.id &&
                    week.highlightedDay(nil)?.id == week.days.last?.id,
                    "Empty charts show a message until a day is chosen, including a day with zero visits")
        try require(!SettingsSection.available(isPrivate: true).contains(.activity) &&
                    SettingsSearchIndex.results(for: "итоги", isPrivate: false).first?.section == .activity,
                    "Only regular profiles should offer activity")
        let card = FlightPostcard(brand: AppBrand(), created: now, locale: Locale(identifier: "ru_RU"))
        guard let png = card.png(), let bitmap = NSBitmapImageRep(data: png) else {
            throw TestFailure(description: "Cannot render the first flight postcard")
        }
        guard let background = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB) else {
            throw TestFailure(description: "Missing certificate background")
        }
        try require(background.alphaComponent > 0.99 && background.redComponent < 0.01 &&
                    background.greenComponent < 0.01 && background.blueComponent < 0.01,
                    "The certificate should have a solid black background")
        try require(bitmap.pixelsWide == 1800 && bitmap.pixelsHigh == 492, "Postcard export should be high resolution")
    }

    private static func verifyModifiedSettings() throws {
        let initial = BrowserModel.preferencesWithFirstRunHomeControls(Preferences())
        var prefs = initial
        func modified(_ text: String = "", isPrivate: Bool = false) -> [SettingsSearchEntry] {
            SettingsSearchIndex.modified(for: text, preferences: prefs, isPrivate: isPrivate, defaults: nil)
        }
        try require(modified().isEmpty, "A clean profile must have no modified settings")
        try require(prefs.appearance.wallpaperTransparency == nil, "Legacy profiles must have no explicit transparency")
        for background in [HomeBackground.aer, .custom, .solid, .gradient] {
            var legacy = prefs
            background.select(in: &legacy)
            try require(legacy.wallpaperTransparency == (background == .aer ? 100 : 0),
                        "Legacy transparency must follow the selected wallpaper: \(background)")
        }
        prefs.appearance.wallpaperTransparency = 45
        try require(modified().map(\.id) == ["wallpaper-transparency"],
                    "Wallpaper transparency must be tracked separately from glass and sidebar settings")
        prefs = initial
        prefs.appearance.moveAddressBarWithTabs = true
        prefs.appearance.moveMusicIslandWithTabs = true
        prefs.appearance.fullHeightPage = false
        prefs.appearance.moveToolbarButtonsWithTabs = true
        try require(modified().isEmpty,
                    "Legacy flags must not surface as modified settings")
        for layout in [TabLayout.left, .right, .top, .icons] {
            let entries = SettingsSearchIndex.settingEntries(hasCustomSpaces: false, shortcutOverrides: nil, tabLayout: layout)
            let ids = entries.compactMap(\.anchor)
            try require(Set(ids).isDisjoint(with: ["toolbar-with-tabs", "full-height-page", "address-with-tabs",
                                                 "music-with-tabs", "fill-window", "tab-press-effect"]) &&
                        ids.contains("navigation-left") == !layout.hasResizableSidebar,
                        "Toolbar options must match the actual controls in \(layout)")
        }
        prefs.appearance.sidebar.material = .liquid
        prefs.appearance.sidebar.autoHide = true
        try require(modified("liquid").map(\.id) == ["sidebar-material"] &&
                    modified("скрывать панель").map(\.id) == ["sidebar-auto-hide"],
                    "Window material and auto-hide must be searchable in both languages")
        prefs = initial
        prefs.appearance.hiddenHomeItems.removeAll()
        try require(modified().map(\.id) == ["home-bookmarks"], "Showing bookmarks should differ from first-run defaults")
        prefs = initial
        prefs.appearance.frostedGlass = true
        try require(modified("матовое").map(\.id) == ["glass-style"], "Frosted must be searchable")
        prefs.appearance.frostedGlass = false
        try require(!prefs.appearance.adaptiveGlass, "Site tint must be opt-in")
        try require(AdaptiveGlassColor.accent(.white) == nil && AdaptiveGlassColor.accent(.black) == nil &&
                    AdaptiveGlassColor.accent(.gray) == nil && AdaptiveGlassColor.accent(.clear) == nil,
                    "Neutral and transparent pages should allow an icon fallback")
        let forest = NSColor(srgbRed: 0.04, green: 0.32, blue: 0.10, alpha: 1)
        guard let accent = AdaptiveGlassColor.accent(forest) else { throw TestFailure(description: "Missing site tint") }
        try require(abs(accent.hueComponent - forest.hueComponent) < 0.01 && accent.brightnessComponent >= 0.71,
                    "A dark site's accent must preserve the hue without darkening the glass")
        prefs.appearance.adaptiveGlass = true
        try require(modified("цвет сайта").map(\.id) == ["adaptive-glass"] &&
                    modified("adaptive").map(\.id) == ["adaptive-glass"], "Find adaptive glass in either language")
        prefs.appearance.adaptiveGlass = false
        prefs.appearance.glassStrength = 45
        prefs.appearance.hiddenHomeItems.append(.downloads)
        prefs.appearance.dimSleepingTabs = true
        try require(modified().map(\.id).sorted() == ["dim-sleeping-tabs", "glass-strength", "home-downloads"],
                    "Modified settings must match defaults once per setting")
        try require(modified("стекла").first?.section == .appearance && modified("dim sleeping").first?.advancedTabOption == true,
                    "Modified settings should retain bilingual search and disclosure routing")
        try require(modified(isPrivate: true).isEmpty, "Private settings must not expose changes from the regular profile")
        prefs = initial
        try require(modified().isEmpty, "Resetting defaults should clear the filter")
    }

    private static func verifyTabPreview() throws {
        var demo = SettingsDemoTabs()
        var behavior = TabBehavior()
        behavior.newTabPosition = .afterCurrent
        demo.add(behavior)
        try require(demo.tabs == [0, 1, 3, 2] && demo.active == 3, "Insert after the current demo tab")
        behavior.closeSelection = .recent
        demo.close(behavior)
        try require(demo.active == 1, "Return to the most recently viewed demo tab")
        behavior.closeSelection = .adjacent
        demo.close(behavior)
        try require(demo.active == 2, "Closing a demo tab should prefer its right neighbor")
        behavior.newTabAfterLast = true
        demo.close(behavior)
        try require(demo.tabs == [0, 4] && demo.active == 4, "Replace the last regular tab when enabled")
        demo.select(0)
        demo.close(behavior)
        try require(demo.tabs.first == 0 && demo.active == 0, "Keep the pinned sample")
        behavior.newTabPosition = .beginning
        demo.add(behavior)
        try require(demo.tabs == [0, 5, 4], "Pinned tabs precede new tabs")
        behavior.newTabPosition = .end
        for _ in 0..<4 { demo.add(behavior) }
        try require(demo.tabs == [0, 5, 4, 6, 7] && !demo.canAdd, "Bound the demo strip to five tabs")
    }

    @MainActor private static func verifyWebsiteDataPages() throws {
        let domains = (1...6).map { "site\($0).example" } + ["other.test"]
        let first = WebsiteDataPage(domains, query: "", page: 0, name: \.self)
        try require(first.items.elementsEqual(domains.prefix(5)) && first.total == 7, "Website data should show five sites at a time")
        let last = WebsiteDataPage(domains, query: "  EXAMPLE ", page: 1, name: \.self)
        try require(last.items.elementsEqual(["site6.example"]) && last.total == 6, "Filter domains before paginating")
        let reduced = WebsiteDataPage(Array(domains.prefix(5)), query: "", page: 1, name: \.self)
        try require(reduced.index == 0 && reduced.items.count == 5, "Deleting the last site on a page should reveal the preceding page")
        let empty = WebsiteDataPage(domains, query: "missing", page: 1, name: \.self)
        try require(empty.index == 0 && empty.items.isEmpty, "An unmatched domain must yield an empty list")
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

    private static func verifyInterfaceAnimationsPreference() throws {
        let defaults = BrowserAppearance()
        let encoded = try JSONEncoder().encode(defaults)
        guard var legacy = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else {
            throw TestFailure(description: "Could not construct legacy appearance settings")
        }
        try require(legacy.removeValue(forKey: "interfaceAnimations") as? Bool == true,
                    "New appearance settings must enable interface animations")
        let decoded = try JSONDecoder().decode(BrowserAppearance.self, from: JSONSerialization.data(withJSONObject: legacy))
        try require(decoded == defaults, "Existing profiles without the new key must retain their appearance settings")

        legacy["interfaceAnimations"] = false
        let disabled = try JSONDecoder().decode(BrowserAppearance.self, from: JSONSerialization.data(withJSONObject: legacy))
        let restored = try JSONDecoder().decode(BrowserAppearance.self, from: JSONEncoder().encode(disabled))
        try require(!restored.interfaceAnimations, "Disabling interface animations must survive a save and reload")
    }

    #if AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
    private static func verifyTabOverviewGestureScope() throws {
        let suite = "dev.aer.test.gesture-scope." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw TestFailure(description: "Could not isolate gesture defaults")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        let preference = TabOverviewGesturePreference.self
        try require(preference.scope(in: defaults) == .window, "New profiles should use the whole window")
        defaults.set(true, forKey: preference.legacyEnabledKey)
        try require(preference.scope(in: defaults) == .window, "Old enabled profiles should use the whole window")
        defaults.set(false, forKey: preference.legacyEnabledKey)
        try require(preference.scope(in: defaults) == .disabled, "Old explicit opt-outs must be preserved")
        for scope in [TabOverviewGesturePreference.Scope.tabStrip, .disabled, .window] {
            defaults.set(scope.rawValue, forKey: preference.scopeKey)
            try require(preference.scope(in: defaults) == scope, "The chosen scope should take precedence")
        }
        defaults.set("invalid", forKey: preference.scopeKey)
        try require(preference.scope(in: defaults) == .disabled, "Invalid values should not discard an opt-out")
    }
    #endif

    @MainActor private static func verifySnowTransitions() async throws {
        let view = SnowView(frame: CGRect(x: 0, y: 0, width: 640, height: 400))
        view.wantsLayer = true
        let edges = ["floor": CGRect(x: 0, y: 400, width: 640, height: 1)]
        view.configure(edges, true, enabled: false)
        view.configure(edges, true, enabled: true)
        guard let dot = view.layer?.sublayers?.first(where: { !($0 is CAShapeLayer) }),
              let arrival = dot.animation(forKey: "winter") as? CAAnimationGroup,
              let drop = arrival.animations?.first as? CABasicAnimation,
              let offset = drop.fromValue as? CGFloat else {
            throw TestFailure(description: "Snow must animate even while Settings has focus")
        }
        try require(drop.isAdditive && dot.position.y + offset < 0, "Snow enters from above the viewport")
        view.configure(edges, true, enabled: false)
        let gust = (dot.animation(forKey: "winter") as? CAAnimationGroup)?.animations?.first as? CAKeyframeAnimation
        try require(gust?.path.map { !view.bounds.contains($0.currentPoint) } == true, "Gust carries flakes off screen")
        view.configure(edges, true, enabled: true)
        try await Task.sleep(for: .milliseconds(620))
        try require(view.layer?.sublayers?.isEmpty == false, "A cancelled exit cannot remove new snow")
        view.configure(edges, true, enabled: false)
        try await Task.sleep(for: .milliseconds(620))
        try require(view.layer?.sublayers?.isEmpty != false, "Finished exit releases the snow layers")
        view.configure(edges, false, enabled: true)
        try require(view.layer?.sublayers?.first?.animation(forKey: "winter") == nil, "Respect reduced motion")
        view.configure(edges, false, enabled: false)
        try require(view.layer?.sublayers?.isEmpty != false, "Reduced motion hides snow immediately")
        print("PASS: snowfall entrance, gust, rapid toggles, cleanup and reduced motion")
    }

    @MainActor private static func verifyGarland() throws {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 450, height: 86),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let view = WinterGarland.GarlandView(frame: window.frame)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        guard let lamp = view.layer?.sublayers?.last, let event = NSEvent.mouseEvent(
            with: .mouseMoved, location: view.convert(CGPoint(x: lamp.position.x, y: lamp.position.y + 12), to: nil),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 0, pressure: 0) else {
            throw TestFailure(description: "Garland lamp and pointer event")
        }
        view.mouseMoved(with: event)
        try require(lamp.animation(forKey: "glow") != nil && lamp.animation(forKey: "swing") != nil,
                    "Passing over a light triggers glow and swing")
        try require(view.layer?.sublayers?.dropLast().last?.animation(forKey: "glow") != nil,
                    "The glow travels to the next bulb")
        view.changePalette(at: CGPoint(x: lamp.position.x, y: lamp.position.y + 12))
        try require(lamp.sublayers?.contains { $0.animation(forKey: "palette") != nil } == true,
                    "A click sends a palette change along the wire")
        let below = view.convert(CGPoint(x: lamp.position.x, y: 100), to: nil)
        let above = view.convert(CGPoint(x: lamp.position.x, y: -10), to: nil)
        try require(WinterGarland.GarlandView.strike(in: window, from: below, to: below, radius: 4) == nil,
                    "A near miss leaves the wire alone")
        try require(WinterGarland.GarlandView.strike(in: window, from: below, to: above, radius: 4) != nil &&
                    lamp.animation(forKey: "bounce") != nil &&
                    lamp.sublayers?.first?.animation(forKey: "halo") != nil,
                    "A fast crossing hits the light, swings the wire and flashes the halo")
        view.animated = false
        try require(lamp.animation(forKey: "swing") == nil && view.hitTest(.zero) == nil,
                    "Reduced motion stops swinging and the garland leaves controls accessible")
    }

    @MainActor private static func verifySnowPlay() throws {
        let size = CGSize(width: 600, height: 420)
        let host = CALayer()
        let visitor = WinterVisitor()
        visitor.show(in: host, size: size, fromLeft: true)
        try require(host.sublayers?.first?.sublayers?.count == 2, "Visitor and gift share a scene")
        visitor.show(in: host, size: size, fromLeft: false)
        try require(host.sublayers?.count == 1, "Repeated visits replace the previous scene")
        visitor.clear()
        try require(host.sublayers?.isEmpty != false, "Visitor cleanup releases all layers")
        let floor = SnowBank(CGRect(x: 0, y: 420, width: 600, height: 1), kind: .floor)
        var banks = ["floor": floor]
        var play = SnowPlay()
        var skim = SnowPlay()
        var thin = floor
        thin.depth = Array(repeating: 3, count: thin.depth.count)
        var thinBanks = ["floor": thin]
        let base = CGPoint(x: 20, y: 419)
        try require(skim.begin(base, time: 0, onSnow: thin.containsSnow(base)), "Press on thin snow")
        _ = skim.drag(CGPoint(x: 190, y: 413), time: 0.09, banks: &thinBanks)
        let rolledY = skim.ball?.point.y
        skim.release(time: 0.09)
        guard let track = thinBanks["floor"] else { throw TestFailure(description: "Missing rolled track") }
        for _ in 0..<30 { _ = skim.advance(1/60, size: size, floor: track) }
        try require(abs((skim.stacks.first?.first?.point.y ?? 0) - (rolledY ?? -100)) < 1, "No hop on release")
        try require(skim.stacks.count == 1, "Rolling along the bottom places the ball even on depleted snow")
        let start = CGPoint(x: 60, y: 414)
        try require(floor.containsSnow(start) && !floor.containsSnow(CGPoint(x: 60, y: 210)),
                    "Only the visible drift starts a roll")
        try require(!play.begin(.zero, time: 0, onSnow: false), "Empty space keeps normal clicks")
        for part in 0...2 {
            let t = Double(part) * 3
            try require(play.begin(start, time: t, onSnow: true), "Begin rolling")
            let changed = play.drag(CGPoint(x: 240, y: 414), time: t+0.5, banks: &banks)
            try require(changed.contains("floor") && (play.ball?.radius ?? 0) > 5, "Collect snow along the drag")
            _ = play.drag(CGPoint(x: part == 2 ? 270 : 260, y: 255), time: t+0.6, banks: &banks)
            play.release(time: t+1)
            for _ in 0..<60 { _ = play.advance(1/60, size: size, floor: floor) }
            try require(play.stacks.first?.last?.part == part, "Set down each part of the snowman")
            try require(SnowballArt.make(part: part).sublayers?.first?.contents != nil, "Render ball artwork")
        }
        let original = play.stacks[0]
        let resized = SnowBank(CGRect(x: 0, y: 560, width: 900, height: 1), kind: .floor)
        play.resize(to: resized)
        let moved = play.stacks[0]
        try require(moved.count == 3 && abs(moved[0].point.x - original[0].point.x * 1.5) < 0.001 &&
                    moved[2].angle == original[2].angle && moved[2].angle > 0 &&
                    moved[2].point.x > moved[1].point.x && moved[0].point.y > original[0].point.y,
                    "Resize keeps the snowman grounded with the same pose")
        play.resize(to: floor)
        guard let head = play.stacks.first?.last else { throw TestFailure(description: "Missing head") }
        try require(play.begin(head.point, time: 10, onSnow: false), "Lift the head back off")
        _ = play.drag(CGPoint(x: 370, y: 240), time: 10.06, banks: &banks)
        play.release(time: 10.06)
        var aimed = play
        let target = CGPoint(x: 380, y: 230)
        let impact = aimed.advance(1/60, size: size, floor: floor) { _, _, _ in target }
        try require(impact?.point == target && aimed.ball == nil, "A light intercepts a throw before the window edge")
        var burst: SnowPlay.Impact?
        for _ in 0..<90 {
            burst = play.advance(1/60, size: size, floor: floor)
            if burst != nil { break }
        }
        try require(burst != nil && play.ball == nil && play.stacks.first?.count == 2,
                    "A fast throw bursts on the boundary and leaves the other parts intact")
    }

    private static func verifySnowBanks() throws {
        let frame = CGRect(x: 70, y: 40, width: 100, height: 36)
        let middle = CGPoint(x: frame.midX, y: frame.minY)
        var bar = SnowBank(frame, kind: .toolbar)
        let center = bar.depth.count / 2
        let original = bar.depth
        try require(bar.base[0] > bar.base[center] && bar.base.last == bar.base.first,
                    "Snow follows both rounded toolbar corners")
        try require(bar.brush(from: middle, to: middle, budget: 8).isEmpty && bar.depth == original,
                    "Hover leaves snow in place")
        try require(!bar.brush(from: CGPoint(x: 114, y: 40), to: middle, budget: 12).isEmpty &&
                    bar.depth[center] < original[center], "Brush lifts powder")
        let startingHeight = bar.height(center)
        var overflow: CGPoint?
        for _ in 0..<500 {
            if case let .spill(point) = bar.land(middle, from: 0) {
                overflow = point
                break
            }
        }
        try require(bar.height(center) > startingHeight && bar.depth.allSatisfy { $0 <= bar.limit },
                    "Snow builds up to a bounded height")
        guard let spill = overflow else { throw TestFailure(description: "Full toolbar should shed snow") }
        try require(abs(spill.x - middle.x) < 12, "Overflow begins sliding near contact instead of teleporting")
        var search = SnowBank(CGRect(x: 20, y: 110, width: 200, height: 64), kind: .search)
        let landing = CGPoint(x: spill.x, y: 110)
        let before = search.depth.indices.map { search.height($0) }.reduce(0, +)
        try require(!search.brush(from: CGPoint(x: 90, y: 110), to: landing, budget: 6).isEmpty, "Brush search snow")
        let after = search.depth.indices.map { search.height($0) }.reduce(0, +)
        try require(after < before && after > before * 0.85, "Only loose powder leaves the search bar")
        guard case .miss = search.land(CGPoint(x: 10, y: 110), from: 80) else {
            throw TestFailure(description: "Snow outside the search bar must miss")
        }
        guard case .settled = search.land(landing, from: spill.y) else {
            throw TestFailure(description: "Snow from the toolbar should land on the search bar")
        }

        var floor = SnowBank(CGRect(x: 0, y: 300, width: 240, height: 1), kind: .floor)
        for _ in 0..<500 {
            if case .spill = floor.land(CGPoint(x: 120, y: 300), from: 230) {
                throw TestFailure(description: "Snow cannot spill below the window")
            }
        }
        try require(floor.depth.allSatisfy { $0 <= floor.limit }, "The bottom drift must stay bounded")
        try verifySnowImpacts()
    }

    private static func verifySnowImpacts() throws {
        let size = CGSize(width: 600, height: 640)
        let floor = SnowBank(CGRect(x: 0, y: 640, width: 600, height: 1), kind: .floor)
        let search = SnowBank(CGRect(x: 100, y: 270, width: 400, height: 64), kind: .search)
        func drop(y: CGFloat, onto ledge: SnowBank? = nil) throws -> SnowPlay.Impact {
            var play = SnowPlay()
            var banks = ["floor": floor]
            try require(play.begin(CGPoint(x: 150, y: 635), time: 0, onSnow: true))
            _ = play.drag(CGPoint(x: 300, y: 635), time: 0.5, banks: &banks)
            _ = play.drag(CGPoint(x: 300, y: y), time: 1, banks: &banks)
            play.release(time: 1.3)
            for _ in 0..<100 {
                if let hit = play.advance(1/60, size: size, floor: floor, search: ledge) {
                    try require((hit.kind == .soft) == !play.stacks.isEmpty, "Only gentle drops stay intact")
                    return hit
                }
            }
            throw TestFailure(description: "Missing impact")
        }
        let soft = try drop(y: 520)
        let hard = try drop(y: 120)
        let ledge = try drop(y: 120, onto: search)
        try require(soft.kind == .soft && hard.kind == .floor && ledge.kind == .search, "Drop height and surface")
        var packed = floor
        packed.compress(soft)
        let shallow = packed.surface(at: 300)
        packed = floor
        packed.compress(hard)
        try require(packed.surface(at: 300) > shallow && shallow > floor.surface(at: 300) &&
                    hard.count > soft.count, "Deeper crater and more powder for harder landings")
        let wall = SnowPlay.Impact(kind: .wall, point: .zero, radius: 24,
                                   velocity: CGPoint(x: -900, y: 350), normal: CGPoint(x: 1, y: 0))
        for t: CGFloat in [0, 0.5, 1] {
            try require(wall.fragment(fraction: t, grain: 0.5).x > 0 &&
                        hard.fragment(fraction: t, grain: 0.5).y < 0, "Debris travels back inside the window")
        }
    }

    private static func verifySettingsSearchIndex() throws {
        func results(_ query: String, privateWindow: Bool = false) -> [SettingsSearchEntry] {
            SettingsSearchIndex.results(for: query, isPrivate: privateWindow)
        }
        try require(results("гирлянда").first?.anchor == "winter-garland" &&
                    results("garland").first?.anchor == "winter-garland" &&
                    results("гирлянда", privateWindow: true).isEmpty, "Garland switch search and privacy")
        try require(results("снег").first?.anchor == "winter-snow" &&
                    results("snow").first?.anchor == "winter-snow" &&
                    results("snow", privateWindow: true).isEmpty, "Seasonal switch search and privacy")
        try require(results("  ПОИСкОВая система  ").first?.anchor == "search-engine",
                    "Russian names must match regardless of case and surrounding whitespace")
        try require(results("Анимации интерфейса").first?.anchor == "interface-animations" &&
                    results("Interface animations").first?.section == .appearance &&
                    results("Interface animations", privateWindow: true).isEmpty,
                    "Interface animations must be searchable in both languages and follow Appearance visibility")
        try require(results("search engine").first?.anchor == "search-engine",
                    "The same setting must be discoverable in English")
        try require(results("обои").first?.section == .appearance &&
                    results("wallpaper").first?.anchor == "home-wallpapers",
                    "Home wallpaper must be searchable under Appearance in both languages")
        try require(results("Wallpaper transparency").first?.anchor == "wallpaper-transparency" &&
                    results("Прозрачность обоев").first?.anchor == "wallpaper-transparency" &&
                    results("Wallpaper transparency", privateWindow: true).isEmpty,
                    "Wallpaper transparency search must target the regular window slider in both languages")
        try require(results("sidebar on custom wallpapers").first?.anchor == "home-photo-sidebar-style" &&
                    results("боковая панель на своих обоях").first?.anchor == "home-photo-sidebar-style",
                    "The custom wallpaper sidebar style must be searchable in both languages")
        try require(results("свой градиент").first?.anchor == "home-colors" &&
                    results("custom color").first?.anchor == "home-colors",
                    "Custom colors must be discoverable through settings search")
        try require(results("settings background").allSatisfy { $0.anchor != "settings-background" } &&
                    results("browser colors").allSatisfy { $0.anchor != "browser-colors" },
                    "Search must not link to removed color controls")
        for query in ["theme", "тема"] {
            try require(results(query).first?.anchor == "theme" &&
                        results(query).first?.section == .appearance &&
                        !results(query, privateWindow: true).contains { $0.anchor == "theme" },
                        "The theme control must be searchable in both languages in regular windows")
        }
        try require(results("новая tab position").first?.anchor == "new-tab-position",
                    "Search terms may combine the two languages")
        try require(results("вкладки").contains { $0.section == .tabs },
                    "A broad query must include the tabs section")
        #if AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
        for query in ["trackpad gestures", "pinch", "жесты трекпада", "сведение двух пальцев", "tab overview", "обзор вкладок"] {
            try require(results(query).contains { $0.anchor == "trackpad-gestures" } &&
                        !results(query, privateWindow: true).contains { $0.anchor == "trackpad-gestures" },
                        "Find the gesture switch in regular Tabs settings only: \(query)")
        }
        #else
        try require(!results("pinch").contains { $0.anchor == "trackpad-gestures" },
                    "The gesture switch must stay out of release settings")
        #endif
        try require(results("домен активной вкладки").first?.anchor == "active-tab-domain" &&
                    results("active tab domain").first?.anchor == "active-tab-domain" &&
                    results("счётчик непрочитанных").first?.anchor == "pinned-unread-count" &&
                    results("unread count").first?.anchor == "pinned-unread-count",
                    "Both tab display options must be searchable in both languages")
        try require(results("открывать загрузки").first?.anchor == "downloads-presentation" &&
                    results("open downloads in").first?.anchor == "downloads-presentation",
                    "The Downloads presentation picker must be searchable in both languages")
        try require(results("показывать кнопку загрузок").first?.anchor == "download-button-visibility" &&
                    results("show the downloads button").first?.anchor == "download-button-visibility" &&
                    results("кнопка загрузок").contains { $0.anchor == "download-button-visibility" },
                    "Search must match the new Downloads button label in both languages")
        try require(results("автозаполнение паролей").first?.anchor == "password-filling" &&
                    results("password save exceptions").first?.anchor == "password-save-exceptions" &&
                    results("touch id").first?.anchor == "password-confirmation" &&
                    results("подтверждать автозаполнение").first?.anchor == "password-confirmation" &&
                    results("touch id", privateWindow: true).isEmpty &&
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
                    results("создать пространство").first?.section == .spaces &&
                    !results("create space", privateWindow: true).contains { $0.anchor == "create-space" },
                    "Regular Settings search must find the creation action before any custom space exists")
        for query in ["spaces", "пространства"] {
            let matches = SettingsSearchIndex.results(for: query, isPrivate: false, hasCustomSpaces: true)
            try require(matches.first?.section == .spaces && matches.first?.anchor == nil &&
                        Set(matches.filter { $0.section == .spaces }.compactMap(\.anchor))
                            .isSuperset(of: ["space-buttons", "spaces-on-new-tabs", "space-link-rules"]),
                        "Settings search must prioritize the Spaces section and find its controls in both languages")
        }
        try require(!SettingsSearchIndex.results(for: "spaces", isPrivate: true, hasCustomSpaces: true)
            .contains { $0.section == .spaces || $0.anchor == "home-spaces" },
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
        try await verifyCreateSpaceFromSettings(in: browser, host: host, model: model)
    }

    #if AER_TAB_OVERVIEW_TESTING
    @MainActor private static func verifyTabStripSetting(_ delegate: AerAppDelegate) async throws {
        for query in ["Show the tab strip", "Показывать полосу вкладок", "Open tabs", "Открытые вкладки"] {
            let results = SettingsSearchIndex.results(for: query, isPrivate: false).filter { $0.anchor == "home-tabs" }
            try require(results.count == 1 && results.first?.titleKey == "Show the tab strip",
                        "Both languages and the previous label must find the same tab strip setting: \(query)")
            try require(!SettingsSearchIndex.results(for: query, isPrivate: true).contains { $0.anchor == "home-tabs" },
                        "Private Settings cannot change the regular tab strip")
        }
        try await wait("The browser loads its isolated profile") { delegate.model?.needsStorageRecovery == false }
        guard let model = delegate.model, let browser = browserWindow(for: model), let webHost = browser.contentView else {
            throw TestFailure(description: "Native browser fixture required")
        }
        model.newPage()
        model.navigate(URL(string: "https://example.test/")!)
        var prefs = model.preferences
        prefs.appearance.interfaceAnimations = false
        prefs.appearance.alwaysShowTabs = true
        model.updatePreferences(prefs)
        try await wait("A normal website starts with visible tabs") {
            !model.isNewPage && layoutView("tab-strip", in: webHost) != nil
        }
        let settings = try await openSettings(delegate, model: model, owner: browser)
        guard let host = settings.contentView else { throw TestFailure(description: "Native settings view required") }
        func tap(_ name: String, x: CGFloat = 0.5) async throws {
            try await wait("Native settings target required: \(name)") { layoutView(name, in: host) != nil }
            guard let probe = layoutView(name, in: host) else { throw TestFailure(description: "Missing target") }
            if let scroll = probe.enclosingScrollView, let document = scroll.documentView {
                let clip = scroll.contentView
                let item = probe.convert(probe.bounds, to: document)
                var bounds = clip.bounds
                bounds.origin.y = item.midY - bounds.height / 2
                clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
                scroll.reflectScrolledClipView(clip)
            }
            try await Task.sleep(for: .milliseconds(100))
            let rect = probe.convert(probe.bounds, to: host)
            try click(CGPoint(x: rect.minX + x * rect.width, y: rect.midY), in: host, window: settings)
        }
        try await tap("settings-nav-tabs")
        try await tap("settings-overview-tab-strip-link")
        try await tap("settings-home-tabs-switch", x: 0.98)
        try await wait("The same Settings toggle hides the tab strip on websites") {
            model.preferences.appearance.hiddenHomeItems.contains(.tabs) && layoutView("tab-strip", in: webHost) == nil
        }
        let request = model.tabOverviewRequest
        model.toggleTabOverview()
        try require(model.tabOverviewRequest == request + 1, "Overview must still open with the tab strip hidden")
        try await tap("settings-home-tabs-switch", x: 0.98)
        try await wait("Re-enabling the same switch restores the tab strip") {
            !model.preferences.appearance.hiddenHomeItems.contains(.tabs) && layoutView("tab-strip", in: webHost) != nil
        }
        print("PASS: Tab Overview opens the single tab strip setting, searchable in both languages; hide/restore works on a website")
    }
    #endif

    @MainActor private static func verifyHomeColorEntry(_ delegate: AerAppDelegate, embedded: Bool) async throws {
        try await wait("The test browser restores with its isolated profile") { delegate.model?.needsStorageRecovery == false }
        guard let model = delegate.model, let browser = browserWindow(for: model) else {
            throw TestFailure(description: "Native browser fixture required")
        }
        NSApp.activate(ignoringOtherApps: true)
        try await focus(browser)
        let settings: NSWindow
        if embedded {
            try require(NSApp.sendAction(NSSelectorFromString("settings"), to: delegate, from: nil))
            try await wait("The real Settings command opens the Settings tab") { model.isSettingsTabSelected }
            settings = browser
        } else {
            settings = try await openSettings(delegate, model: model, owner: browser)
        }
        guard let host = settings.contentView else { throw TestFailure(description: "Native Settings content required") }
        try await verifyHomeColorEditor(in: settings, host: host, model: model)
    }

    @MainActor private static func verifyHomeColorEditor(in window: NSWindow, host: NSView, model: BrowserModel) async throws {
        let original = model.preferences
        let originalAppearance = NSApp.appearance
        let originalFrame = window.frame
        let embedded = window is BrowserWindow
        let scheme: NSAppearance.Name = embedded ? .darkAqua : .aqua
        NSApp.appearance = NSAppearance(named: scheme)
        window.setContentSize(NSSize(width: embedded ? 700 : 760,
                                      height: CommandLine.arguments.contains("--home-color-render") || CommandLine.arguments.contains("--home-color-focus-render") ? 660 : 560))
        defer {
            model.commitHomeColors()
            model.updatePreferences(original)
            NSApp.appearance = originalAppearance
            window.setFrame(originalFrame, display: true)
        }
        var fixture = original
        fixture.theme = "system"
        fixture.appearance.homeColors = HomeBackgroundColors()
        fixture.homeBackground = HomeBackground.none.rawValue
        fixture.appearance.interfaceAnimations = !embedded && ProcessInfo.processInfo.environment["AER_TRACE_MOTION"] != "off"
        model.updatePreferences(fixture)
        NSApp.activate(ignoringOtherApps: true)
        try await focus(window)
        try await wait("The Appearance editor must fit the intended native light/dark fixture") {
            window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == scheme &&
            host.bounds.width <= (embedded ? 702 : 762)
        }
        func target(_ name: String, x: CGFloat = 0.5, y: CGFloat = 0.5) async throws -> CGPoint {
            try await wait("Native Appearance control required: \(name)") { layoutView(name, in: host) != nil }
            guard let probe = layoutView(name, in: host) else { throw TestFailure(description: "Missing native layout: \(name)") }
            if let scroll = probe.enclosingScrollView, let document = scroll.documentView {
                // Center the target in the real clip view, not at the lip of a
                // nested SwiftUI scroll region where native controls can clip.
                let clip = scroll.contentView
                let item = probe.convert(probe.bounds, to: document)
                var proposed = clip.bounds
                proposed.origin.y = item.midY - clip.bounds.height / 2
                clip.scroll(to: clip.constrainBoundsRect(proposed).origin)
                scroll.reflectScrolledClipView(clip)
            }
            try await Task.sleep(for: .milliseconds(150))
            guard let settled = layoutView(name, in: host) else {
                throw TestFailure(description: "Appearance control left the pane: \(name)")
            }
            let frame = settled.convert(settled.bounds, to: host)
            let point = CGPoint(x: frame.minX + frame.width * x, y: frame.minY + frame.height * y)
            let visible = settled.convert(settled.visibleRect, to: host)
            let clipped = settled.enclosingScrollView.map { $0.contentView.convert($0.contentView.bounds, to: host) } ?? host.bounds
            try require(host.bounds.contains(point) && visible.contains(point) && clipped.contains(point),
                        "Appearance control \(name) is clipped at \(point); visible: \(visible); clip: \(clipped)")
            if name == "home-color-adjust-contrast" {
                print("Contrast fixture: embedded=\(embedded) point=\(point) frame=\(frame) viewport=\(clipped) foreground=\(NSApp.isActive && window.isKeyWindow)")
            }
            return point
        }
        func tap(_ name: String, x: CGFloat = 0.5, y: CGFloat = 0.5) async throws {
            try await click(target(name, x: x, y: y), in: host, window: window)
            try await Task.sleep(for: .milliseconds(130))
        }
        struct DragMeasurement {
            let contents: [Int]
            let broadChanges: Int
        }
        func nativeDrag(_ name: String, in owner: NSWindow, host: NSView, from start: CGPoint, to end: CGPoint,
                        sample: @escaping () -> Int) async throws -> DragMeasurement {
            var samples = [Int]()
            var times = [Double]()
            var broadChanges = 0
            var didRelease = false
            var changedStoredValueWhileHeld = false
            let storedBefore = model.preferences.appearance.homeColors
            let observer = model.objectWillChange.sink {
                if !didRelease { broadChanges += 1 }
            }
            // The native monitor sees each event just before SwiftUI receives
            // it. Sampling there exposes the preceding frame's live value.
            let monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { event in
                guard event.window === owner && event.eventNumber == 14 else { return event }
                samples.append(sample())
                times.append(ProcessInfo.processInfo.systemUptime)
                if model.preferences.appearance.homeColors != storedBefore { changedStoredValueWhileHeld = true }
                if event.type == .leftMouseUp { didRelease = true }
                return event
            }
            defer { observer.cancel(); if let monitor { NSEvent.removeMonitor(monitor) } }
            func post(_ type: NSEvent.EventType, _ point: CGPoint) throws {
                guard let event = NSEvent.mouseEvent(with: type, location: host.convert(point, to: nil),
                                                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                    windowNumber: owner.windowNumber, context: nil, eventNumber: 14,
                                                    clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else {
                    throw TestFailure(description: "A native color drag requires a pointer event")
                }
                NSApp.postEvent(event, atStart: false)
            }
            try post(.leftMouseDown, start)
            for step in 1...24 {
                let t = CGFloat(step) / 24
                try post(.leftMouseDragged, CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t))
            }
            try post(.leftMouseUp, end)
            try await wait("The native \(name) drag delivers release and commits its final value") {
                didRelease && model.displayedHomeColors == model.preferences.appearance.homeColors
            }
            let elapsed = ((times.last ?? 0) - (times.first ?? 0)) * 1_000
            print("Color drag \(name): samples=\(samples.count), distinct=\(Set(samples).count), broad=\(broadChanges), elapsed_ms=\(String(format: "%.1f", elapsed)), final=\(sample()), wrote_while_held=\(changedStoredValueWhileHeld)")
            try require(!changedStoredValueWhileHeld && Set(samples).count >= 4 && samples.last == sample(),
                        "A drag must preview intermediate values live without writing preferences until release; release preserves the last preview")
            return DragMeasurement(contents: samples, broadChanges: broadChanges)
        }
        func popupProbe(_ name: String) -> (NSView, NSWindow)? {
            for candidate in NSApp.windows + (window.childWindows ?? []) where candidate.isVisible && candidate !== window {
                if let content = candidate.contentView, let probe = layoutView(name, in: content) {
                    return (probe, candidate)
                }
            }
            return nil
        }
        func popupWindow() async throws -> NSWindow {
            try await wait("Clicking a color chip opens a separate compact native popover") {
                popupProbe("home-color-editor") != nil
            }
            guard let (probe, popup) = popupProbe("home-color-editor") else {
                throw TestFailure(description: "Missing floating native color panel")
            }
            try require((280...295).contains(probe.bounds.width) && (220...258).contains(probe.bounds.height),
                        "The compact panel must be close to 294 by 248 points with only picker controls; got \(probe.bounds.size)")
            let screenRect = popup.convertToScreen(probe.convert(probe.bounds, to: nil))
            if let screen = popup.screen ?? window.screen {
                try require(screen.visibleFrame.insetBy(dx: -2, dy: -2).contains(screenRect),
                            "The popover contents must fit on screen in compact Settings")
            }
            try require(popup.contentView.flatMap { layoutView("home-color-adjust-brightness", in: $0) } == nil,
                        "Global adjustments must remain in the owner pane, not in the popover")
            return popup
        }
        func popupTap(_ name: String, x: CGFloat = 0.5, y: CGFloat = 0.5) async throws {
            try await wait("Visible color panel control required: \(name)") { popupProbe(name) != nil }
            guard let (probe, popup) = popupProbe(name), let content = popup.contentView else {
                throw TestFailure(description: "Missing popover control: \(name)")
            }
            let frame = probe.convert(probe.bounds, to: content)
            try click(CGPoint(x: frame.minX + frame.width * x, y: frame.minY + frame.height * y), in: content, window: popup)
            try await Task.sleep(for: .milliseconds(110))
        }
        func keyboardTarget() -> NSWindow { NSApp.keyWindow ?? window }
        func typeHex(_ text: String) async throws {
            try await popupTap("home-color-hex")
            try await wait("HEX in the floating panel must be a native editable field") { keyboardTarget().firstResponder is NSTextView }
            try await key(keyboardTarget(), code: 0, text: "a", flags: .command)
            for character in text { try await key(keyboardTarget(), code: 0, text: String(character), flags: []) }
        }
        func hex(_ text: String, resulting value: UInt32, keyPath: KeyPath<HomeBackgroundColors, UInt32>) async throws {
            try await typeHex(text)
            try await key(keyboardTarget(), code: 36, text: "\r", flags: [])
            try await wait("The floating color picker must accept the HEX edit") {
                model.displayedHomeColors[keyPath: keyPath] == value
            }
        }
        func dismissColorWithEscape() async throws {
            try await key(keyboardTarget(), code: 53, text: "\u{1b}", flags: [])
            try await wait("Escape must dismiss just the color popover") {
                popupProbe("home-color-editor") == nil && window.isVisible
            }
        }
        try await tap("settings-search-field")
        for character in "custom color" { try await key(window, code: 0, text: String(character), flags: []) }
        try await key(window, code: 36, text: "\r", flags: [])
        try await wait("Settings search must dismiss before clicking the underlying Appearance pane") {
            layoutView("settings-search-results", in: host) == nil
        }
        try await tap("home-color-mode-solid")
        try await wait("The actual Appearance pane selects the solid mode") {
            model.preferences.appearance.homeColors.mode == .solid &&
            layoutView("home-color-adjust-brightness", in: host) != nil
        }
        try require(layoutView("home-color-sv", in: host) == nil && popupProbe("home-color-editor") == nil,
                    "Selecting the custom mode must leave the SV panel closed and outside the Settings pane")
        try require(layoutView("home-color-adjust-contrast", in: host) == nil, "Gradient contrast must not appear in solid mode")
        if CommandLine.arguments.contains("--home-color-render") {
            NSApp.activate(ignoringOtherApps: true)
            try await focus(window)
            try await Task.sleep(for: .milliseconds(140))
        }
        if CommandLine.arguments.contains("--home-color-focus-render") {
            _ = try await target("home-color-adjust-saturation")
            guard let slider = layoutView("home-color-adjust-saturation", in: host) else {
                throw TestFailure(description: "Visible saturation slider required")
            }
            try await verifyColorSliderFocusRender(slider, window: window, model: model)
            return
        }
        try await tap("home-color-endpoint-solid")
        _ = try await popupWindow()
        if CommandLine.arguments.contains("--home-color-render") {
            try await popupTap("home-color-swatch-3")
            try await Task.sleep(for: .milliseconds(700))
            guard let (hue, panel) = popupProbe("home-color-hue") else { throw TestFailure(description: "Visible hue rail required") }
            try await traceColorRender("hue", control: hue, window: panel, captureOwner: window, useWhiteMarker: true)
            guard let (plane, _) = popupProbe("home-color-sv") else { throw TestFailure(description: "Visible SV plane required") }
            try await traceColorRender("SV", control: plane, window: panel, captureOwner: window, useWhiteMarker: true)
            try await dismissColorWithEscape()
            try await tap("home-color-mode-gradient")
            var trial = model.displayedHomeColors
            trial.start = 0x171938
            trial.end = 0xF8EDC1
            trial.direction = .horizontal
            model.previewHomeColors(trial)
            model.commitHomeColors()
            _ = try await target("home-color-adjust-contrast")
            guard let contrast = layoutView("home-color-adjust-contrast", in: host) else { throw TestFailure(description: "Visible contrast slider required") }
            let tile = layoutView("home-color-mode-gradient", in: host)
            try await traceColorRender("contrast", control: contrast, window: window, captureOwner: window, useWhiteMarker: true, preview: tile)
            return
        }
        try await hex("aB3", resulting: 0xAABB33, keyPath: \.solid)
        try await hex("xyz", resulting: 0xAABB33, keyPath: \.solid)
        try await wait("Invalid HEX gives feedback and keeps the saved RGB") {
            popupProbe("home-color-invalid") != nil && model.preferences.appearance.homeColors.solid == 0xAABB33
        }
        try await popupTap("home-color-swatch-2")
        try await wait("A swatch writes its exact original value") { model.displayedHomeColors.solid == 0x16C784 }
        let beforeSV = model.displayedHomeColors.solid
        guard let (plane, planeWindow) = popupProbe("home-color-sv"), let planeHost = planeWindow.contentView else {
            throw TestFailure(description: "Native popup SV field required for input profiling")
        }
        let planeBounds = plane.convert(plane.bounds, to: planeHost)
        let planeDrag = try await nativeDrag("HSV plane", in: planeWindow, host: planeHost,
                                             from: CGPoint(x: planeBounds.minX + planeBounds.width * 0.12,
                                                           y: planeBounds.minY + planeBounds.height * 0.74),
                                             to: CGPoint(x: planeBounds.minX + planeBounds.width * 0.56,
                                                         y: planeBounds.minY + planeBounds.height * 0.49),
                                             sample: { Int(model.displayedHomeColors.solid) })
        try await wait("The native SV field picks a different original color") { model.displayedHomeColors.solid != beforeSV }
        let afterSV = model.displayedHomeColors.solid
        try await key(keyboardTarget(), code: 124, text: "\u{f703}", flags: .shift)
        try await wait("The focused SV handle is keyboard-adjustable") { model.displayedHomeColors.solid != afterSV }
        let finalSolid = model.displayedHomeColors.solid
        try await typeHex("abc")
        try await dismissColorWithEscape()
        try require(model.preferences.appearance.homeColors.solid == finalSolid,
                    "Escape must discard a pending short HEX without overwriting the saved color")
        try await wait("The owner window regains native keyboard focus after closing the popover") { NSApp.keyWindow === window }
        try await Task.sleep(for: .milliseconds(120))
        try await key(window, code: 49, text: " ", flags: [])
        _ = try await popupWindow()
        try await popupTap("home-color-hex")
        try await wait("Keyboard reopening must show the stored endpoint HEX") {
            (keyboardTarget().firstResponder as? NSTextView)?.string == String(format: "%06X", finalSolid)
        }
        try await typeHex("123")
        try await tap("settings-search-field")
        try await wait("An outside click must dismiss the popover without applying a pending short HEX") {
            popupProbe("home-color-editor") == nil && model.preferences.appearance.homeColors.solid == finalSolid
        }
        try await tap("home-color-adjust-brightness", x: 0.78)
        try await wait("Brightness has a live effect but keeps the original HEX") {
            model.displayedHomeColors.resolvedSolid != finalSolid && model.displayedHomeColors.solid == finalSolid
        }
        try await tap("home-color-adjust-saturation", x: 0.20)
        try await wait("Saturation can also be adjusted in solid mode") { model.displayedHomeColors.saturation < 0 }
        try await tap("home-color-mode-gradient")
        try await tap("home-color-endpoint-start")
        _ = try await popupWindow()
        try await hex("#112233", resulting: 0x112233, keyPath: \.start)
        try await dismissColorWithEscape()
        try await tap("home-color-endpoint-end")
        _ = try await popupWindow()
        try await hex("BBDDEE", resulting: 0xBBDDEE, keyPath: \.end)
        try await dismissColorWithEscape()
        try require(model.displayedHomeColors.start == 0x112233, "Editing the end must not overwrite the start")
        try await wait("Submitting valid HEX must release the native field editor") { !(window.firstResponder is NSTextView) }
        let contrastStart = try await target("home-color-adjust-contrast", x: 0.5)
        let contrastEnd = try await target("home-color-adjust-contrast", x: 0.20)
        let contrastDrag = try await nativeDrag("gradient contrast", in: window, host: host, from: contrastStart, to: contrastEnd,
                                                sample: { model.displayedHomeColors.contrast })
        try await wait("Dragging endpoint contrast changes the active gradient") { model.displayedHomeColors.contrast < 0 }
        let draggedContrast = model.displayedHomeColors.contrast
        try await key(window, code: 124, text: "\u{f703}", flags: [])
        try await wait("A focused slider must still move exactly one percentage point with the right arrow") {
            model.displayedHomeColors.contrast == draggedContrast + 1
        }
        try await tap("home-color-reset")
        try await wait("Reset clears adjustments but does not overwrite original colors") {
            let value = model.preferences.appearance.homeColors
            return !value.hasAdjustments && value.solid == finalSolid && value.start == 0x112233 && value.end == 0xBBDDEE
        }
        try await tap("home-color-mode-solid")
        try await wait("Returning to solid retains its independent edited HEX") {
            model.displayedHomeColors.mode == .solid && model.displayedHomeColors.solid == finalSolid
        }
        try require(planeDrag.broadChanges <= 2 && contrastDrag.broadChanges <= 2,
                    "Live color drafts must not invalidate browser and Settings roots at pointer frequency (HSV: \(planeDrag.broadChanges); contrast: \(contrastDrag.broadChanges))")
        print("PASS: compact separate native popover, short/long/invalid HEX, swatches, keyboard/reopen, Escape/outside cancellation, inline adjustments and reset")
    }

    @MainActor private static func verifyColorSliderFocusRender(_ slider: NSView, window: NSWindow, model: BrowserModel) async throws {
        let bounds = slider.convert(slider.bounds, to: nil)
        let screen = window.convertToScreen(bounds)
        let area = CGRect(x: screen.minX - window.frame.minX,
                          y: window.frame.maxY - screen.maxY - 6,
                          width: screen.width, height: screen.height + 12)
        let (stream, recorder) = try await HomeColorRenderTrace.start(window: window, markerRow: nil,
                                                                      previewPatch: nil, label: "slider-focus", focusArea: area)
        func maximumAccent(since start: Double) -> Int {
            recorder.read().filter { $0.time >= start }.compactMap(\.accentPixels).max() ?? 0
        }
        let clock = CMClockGetHostTimeClock()
        func time() -> Double { CMClockGetTime(clock).seconds }
        func post(_ type: NSEvent.EventType, x: Double) throws {
            guard let event = NSEvent.mouseEvent(with: type,
                                                location: CGPoint(x: bounds.minX + bounds.width * x, y: bounds.midY),
                                                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil, eventNumber: 81, clickCount: 1,
                                                pressure: type == .leftMouseUp ? 0 : 1) else {
                throw TestFailure(description: "Cannot post a native focus pointer event")
            }
            NSApp.postEvent(event, atStart: false)
        }
        try await Task.sleep(for: .milliseconds(350))
        let idle = maximumAccent(since: 0)
        try require(!recorder.read().isEmpty, "Focus rendering needs live compositor frames from Settings")
        let click = time()
        try post(.leftMouseDown, x: 0.26)
        try await Task.sleep(for: .milliseconds(160))
        try post(.leftMouseUp, x: 0.26)
        try await wait("A direct track click updates the native slider") { model.displayedHomeColors.saturation < -25 }
        try await Task.sleep(for: .milliseconds(300))
        let clicked = maximumAccent(since: click)
        let drag = time()
        try post(.leftMouseDown, x: 0.26)
        for step in 1...12 {
            try post(.leftMouseDragged, x: 0.26 + Double(step) * 0.44 / 12)
            try await Task.sleep(for: .milliseconds(18))
        }
        try post(.leftMouseUp, x: 0.70)
        try await wait("Dragging the native slider changes and commits its value") {
            model.displayedHomeColors.saturation > 20 && model.displayedHomeColors == model.preferences.appearance.homeColors
        }
        try await Task.sleep(for: .milliseconds(260))
        let dragged = maximumAccent(since: drag)
        let previous = model.displayedHomeColors.saturation
        let keyboard = time()
        try await key(window, code: 124, text: "\u{f703}", flags: [])
        try await wait("Keyboard input remains an exact one-percentage-point step") { model.displayedHomeColors.saturation == previous + 1 }
        try await Task.sleep(for: .milliseconds(260))
        let keyboardFocus = maximumAccent(since: keyboard)
        let backToPointer = time()
        try post(.leftMouseDown, x: 0.38)
        try await Task.sleep(for: .milliseconds(140))
        try post(.leftMouseUp, x: 0.38)
        try await wait("A pointer click takes over after keyboard adjustment") { model.displayedHomeColors.saturation < -15 }
        try await Task.sleep(for: .milliseconds(240))
        let pointerSettled = maximumAccent(since: backToPointer + 0.08)
        try await stream.stopCapture()
        print("FOCUS RENDER idle=\(idle) click=\(clicked) drag=\(dragged) keyboard=\(keyboardFocus) pointerAgain=\(pointerSettled)")
        try require(clicked <= idle + 10 && dragged <= idle + 10 && pointerSettled <= idle + 10,
                    "Pointer track clicks and held drags must not paint a colored slider focus halo (idle \(idle), clicked \(clicked), dragged \(dragged), after keyboard \(pointerSettled))")
        try require(keyboardFocus > idle + 25, "Keyboard adjustment must retain a visually clear focus indicator")
    }

    @MainActor private static func traceColorRender(_ label: String, control: NSView, window: NSWindow,
                                                   captureOwner: NSWindow, useWhiteMarker: Bool, preview: NSView? = nil) async throws {
        let windowBounds = control.convert(control.bounds, to: nil)
        func topOrigin(_ view: NSView) -> CGRect {
            let screen = view.window?.convertToScreen(view.convert(view.bounds, to: nil)) ?? .zero
            return CGRect(x: screen.minX - captureOwner.frame.minX, y: captureOwner.frame.maxY - screen.maxY,
                          width: screen.width, height: screen.height)
        }
        let track = topOrigin(control)
        var patch: CGRect?
        if let preview {
            let tile = topOrigin(preview)
            if tile.minY + 20 > 0 {
                patch = CGRect(x: tile.minX + tile.width * 0.14, y: tile.minY + 16, width: 8, height: 8)
            }
        }
        let (stream, recorder) = try await HomeColorRenderTrace.start(window: captureOwner, markerRow: useWhiteMarker ? track : nil,
                                                                      previewPatch: patch, label: label)
        try await Task.sleep(for: .milliseconds(290))
        let clock = CMClockGetHostTimeClock()
        struct Input {
            let time: Double
            let x: Double
        }
        func post(_ eventType: NSEvent.EventType, x: Double) throws -> Input {
            let point = CGPoint(x: windowBounds.minX + windowBounds.width * x, y: windowBounds.midY)
            guard let event = NSEvent.mouseEvent(with: eventType, location: point, modifierFlags: [],
                                                timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil, eventNumber: 73,
                                                clickCount: 1, pressure: eventType == .leftMouseUp ? 0 : 1) else {
                throw TestFailure(description: "Cannot post a native fixture pointer event")
            }
            let time = CMClockGetTime(clock).seconds
            NSApp.postEvent(event, atStart: false)
            return Input(time: time, x: track.minX + track.width * x)
        }
        var inputs = [try post(.leftMouseDown, x: 0.28)]
        for x in [0.74, 0.35, 0.82, 0.42] {
            try await Task.sleep(for: .milliseconds(235))
            inputs.append(try post(.leftMouseDragged, x: x))
        }
        try await Task.sleep(for: .milliseconds(235))
        let rampStart = CMClockGetTime(clock).seconds
        var ramp: [Input] = []
        for i in 0...42 {
            ramp.append(try post(.leftMouseDragged, x: 0.42 + Double(i) * 0.38 / 42))
            try await Task.sleep(for: .milliseconds(12))
        }
        let release = try post(.leftMouseUp, x: 0.80)
        try await Task.sleep(for: .milliseconds(450))
        try await stream.stopCapture()
        let frames = recorder.read()
        try require(frames.count >= 8, "\(label) failed to receive compositor frames for the fixture window")
        print("RENDER \(label) frames=\(frames.count), marker=\(frames.compactMap(\.whiteX).count), pixels=\(frames.compactMap(\.light).count), track=\(track)")
        for i in inputs.indices {
            let input = inputs[i]
            let until = i + 1 < inputs.count ? inputs[i + 1].time : rampStart
            let segment = frames.filter { $0.time >= input.time && $0.time < until }
            let settled = segment.last
            let match = segment.first { frame in
                if useWhiteMarker, let x = frame.whiteX { return abs(x - input.x) < 5 }
                if let at = frame.light, let goal = settled?.light { return abs(at - goal) < 2.5 }
                return false
            }
            let preview = segment.first { frame in
                if let at = frame.light, let goal = settled?.light { return abs(at - goal) < 2.5 }
                return false
            }
            print("RENDER \(label) step=\(i) target=\(Int(input.x)) frames=\(segment.count) first_ms=\(HomeColorRenderTrace.milliseconds(segment.first.map { $0.time - input.time })) settled_ms=\(HomeColorRenderTrace.milliseconds(match.map { $0.time - input.time })) preview_ms=\(HomeColorRenderTrace.milliseconds(preview.map { $0.time - input.time })) tail_x=\(settled?.whiteX.map { Int($0) } ?? -1) tail_l=\(settled?.light ?? -1)")
        }
        if label == "hue" || label == "SV" {
            let first = inputs[0]
            let settledOnPress = frames.first { frame in
                guard first.time <= frame.time, frame.time < inputs[1].time, let marker = frame.whiteX else { return false }
                return abs(marker - first.x) < 5
            }
            try require(settledOnPress.map { $0.time - first.time < 0.16 } == true,
                        "\(label) marker must follow a held pointer without waiting for a position spring")
        }
        let renderedRamp = frames.filter { $0.time >= rampStart && $0.time <= release.time }
        let errors = renderedRamp.compactMap { frame -> Double? in
            guard let x = frame.whiteX, let target = ramp.last(where: { $0.time <= frame.time }) else { return nil }
            return abs(x - target.x)
        }
        let gaps = zip(renderedRamp, renderedRamp.dropFirst()).map { $1.time - $0.time }
        let inputGaps = zip(ramp, ramp.dropFirst()).map { $1.time - $0.time }
        print("RENDER \(label) rampMs=\(HomeColorRenderTrace.milliseconds(release.time-rampStart)) input_p50_ms=\(HomeColorRenderTrace.milliseconds(HomeColorRenderTrace.quantile(inputGaps, 0.50))) input_p95_ms=\(HomeColorRenderTrace.milliseconds(HomeColorRenderTrace.quantile(inputGaps, 0.95))) rampFrames=\(renderedRamp.count) p95_error_pt=\(HomeColorRenderTrace.quantile(errors, 0.95) ?? -1) p95_frame_gap_ms=\(HomeColorRenderTrace.milliseconds(HomeColorRenderTrace.quantile(gaps, 0.95)))")
    }

    @MainActor private static func layoutFrame(_ name: String, in host: NSView) -> CGRect? {
        layoutView(name, in: host).map { $0.convert($0.bounds, to: host) }
    }

    @MainActor private static func layoutView(_ name: String, in host: NSView) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("aer-layout-" + name)
        func find(in view: NSView) -> NSView? {
            if view.identifier == identifier { return view }
            return view.subviews.lazy.compactMap { find(in: $0) }.first
        }
        return find(in: host)
    }

    @MainActor private static func verifySectionMotion(in window: NSWindow, model: BrowserModel) async throws {
        let view = try host(window)
        let original = model.preferences
        defer { model.updatePreferences(original) }
        for section in [SettingsSection.shortcuts, .general] {
            var prefs = original
            prefs.appearance.interfaceAnimations = section == .shortcuts
            model.updatePreferences(prefs)
            try await Task.sleep(for: .milliseconds(80))
            guard let button = layoutFrame("settings-nav-" + section.rawValue, in: view),
                  let start = layoutFrame("settings-selection", in: view)?.midY else {
                throw TestFailure(description: "Missing sidebar selection or button for " + section.rawValue)
            }
            try click(CGPoint(x: button.midX, y: button.midY), in: view, window: window)
            var samples: [CGFloat] = []
            for _ in 0..<30 {
                try await Task.sleep(for: .milliseconds(12))
                if let frame = layoutFrame("settings-selection", in: view) { samples.append(frame.midY) }
            }
            let animated = prefs.appearance.interfaceAnimations && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            let intermediate = samples.contains { $0 > min(start, button.midY) + 1 && $0 < max(start, button.midY) - 1 }
            try require(view.rootView.navigation.selection == section && abs((samples.last ?? start) - button.midY) < 1 &&
                        intermediate == animated, "Sidebar selection must slide only with motion enabled: \(samples)")
        }
    }

    @MainActor private static func verifySettingsBackdrop(in window: NSWindow, model: BrowserModel) async throws {
        guard #available(macOS 26, *), CGPreflightScreenCaptureAccess(),
              !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency else {
            print("Skipping settings backdrop sampling")
            return
        }
        let original = model.preferences
        let background = NSWindow(contentRect: window.frame, styleMask: .borderless, backing: .buffered, defer: false)
        defer {
            background.orderOut(nil)
            model.updatePreferences(original)
        }
        background.order(.below, relativeTo: window.windowNumber)
        try await Task.sleep(for: .milliseconds(150))
        // Include only the two fixture windows, even if another app covers them.
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let windows = content.windows.filter {
            [background.windowNumber, window.windowNumber].contains(Int($0.windowID)) &&
                $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier
        }
        guard windows.count == 2, let bounds = windows.first?.frame,
              let display = content.displays.first(where: { $0.frame.contains(bounds) }) else {
            print("Skipping settings backdrop sampling outside a single display")
            return
        }
        let filter = SCContentFilter(display: display, including: windows)
        let config = SCStreamConfiguration()
        config.showsCursor = false
        config.width = 4
        config.height = 4
        config.sourceRect = CGRect(x: bounds.minX - display.frame.minX + 5,
                                   y: bounds.minY - display.frame.minY + 250, width: 4, height: 4)
        func sample() async throws -> CGFloat {
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            guard let pixel = NSBitmapImageRep(cgImage: image).colorAt(x: 2, y: 2)?.usingColorSpace(.sRGB) else {
                throw TestFailure(description: "Cannot sample the settings sidebar")
            }
            return pixel.greenComponent
        }
        var liquidDelta: CGFloat = 0
        var liquidBlack: CGFloat = 0
        for (enabled, frosted) in [(true, false), (true, true), (false, true)] {
            var prefs = original
            prefs.appearance.frostedGlass = frosted
            prefs.appearance.settingsGlass = enabled
            prefs.appearance.glassStrength = 100
            var intermediate: [CGFloat] = []
            if enabled && frosted {
                background.backgroundColor = .black
                try await Task.sleep(for: .milliseconds(200))
            }
            model.updatePreferences(prefs)
            if enabled && frosted {
                for _ in 0..<5 {
                    try await Task.sleep(for: .milliseconds(35))
                    intermediate.append(try await sample())
                }
            }
            var values: [CGFloat] = []
            for color in [NSColor.black, .white] {
                background.backgroundColor = color
                try await Task.sleep(for: .milliseconds(500))
                values.append(try await sample())
            }
            let delta = values[1] - values[0]
            print("Settings glass \(enabled), frosted \(frosted), black/white samples \(values)")
            if !enabled {
                try require(abs(delta) < 0.02, "Disabled glass must hide the backdrop")
            } else if frosted {
                try require(delta > 0.02 && delta < liquidDelta * 0.8, "Frosted should soften the backdrop")
                let animated = prefs.appearance.interfaceAnimations && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                let between = intermediate.contains { $0 > liquidBlack + 0.025 && $0 < values[0] - 0.025 }
                try require(between == animated, "Glass transition should respect motion settings: \(intermediate)")
            } else {
                liquidBlack = values[0]
                liquidDelta = delta
                try require(delta > 0.06, "Liquid should reveal the backdrop")
            }
        }
    }

    @MainActor private static func verifySearchDismissal(in window: NSWindow, host: NSView) async throws {
        try await wait("Settings search field is laid out") { layoutFrame("settings-search-field", in: host) != nil }
        guard let field = layoutFrame("settings-search-field", in: host) else {
            throw TestFailure(description: "Settings search field bounds required")
        }
        let point = NSPoint(x: field.midX, y: field.midY)
        try click(point, in: host, window: window)
        try await wait("Clicking Settings search focuses its own editor") {
            guard let editor = window.firstResponder as? NSTextView else { return false }
            return !((editor.delegate as AnyObject?) is AerTextField)
        }
        try await key(window, code: 13, text: "w", flags: [])
        try await wait("Settings search results appear to the right of the sidebar search field") {
            guard let results = layoutFrame("settings-search-results", in: host) else { return false }
            return results.minX > field.maxX
        }
        try click(point, in: host, window: window)
        try await Task.sleep(for: .milliseconds(80))
        try require(layoutFrame("settings-search-results", in: host) != nil, "Clicking in search must preserve its results")
        let outside = NSPoint(x: field.midX, y: field.midY < host.bounds.midY ? host.bounds.maxY - 20 : host.bounds.minY + 20)
        try click(outside, in: host, window: window)
        try await wait("Clicking blank Settings space clears the results and releases focus") {
            layoutFrame("settings-search-results", in: host) == nil && !(window.firstResponder is NSTextView)
        }
    }

    @MainActor private static func findSetting(_ text: String, in window: NSWindow) async throws {
        let view = try host(window)
        guard let field = layoutFrame("settings-search-field", in: view) else {
            throw TestFailure(description: "Missing settings search")
        }
        try click(NSPoint(x: field.midX, y: field.midY), in: view, window: window)
        try await wait("Search should focus") { window.firstResponder is NSTextView }
        for ch in text { try await key(window, code: 0, text: String(ch), flags: []) }
        try await key(window, code: 36, text: "\r", flags: [])
    }

    @MainActor private static func verifyHomePreview(in window: NSWindow, model: BrowserModel) async throws {
        let view = try host(window)
        let original = model.preferences
        let pages = model.pages
        view.rootView.navigation.selection = .search
        try await wait("Interactive home sample should appear") {
            layoutFrame("settings-home-preview-logo", in: view) != nil
        }
        guard let field = layoutFrame("settings-home-search-field", in: view),
              let target = layoutFrame("settings-home-preview-logo", in: view) else {
            throw TestFailure(description: "Home preview needs a search field and logo target")
        }
        try require(field.width >= 150 && field.height >= 23, "Keep the preview search field readable")
        guard let header = layoutFrame("settings-home-controls-header", in: view) else {
            throw TestFailure(description: "Browser controls header required")
        }
        for expanded in [true, false] {
            try click(NSPoint(x: header.midX, y: header.midY), in: view, window: window)
            try await wait("Browser controls disclosure should toggle") {
                (layoutView("settings-home-logo-switch", in: view) != nil) == expanded
            }
            try require(layoutFrame("settings-home-controls-header", in: view) == header &&
                        layoutFrame("settings-home-search-field", in: view) == field,
                        "Disclosure must preserve the preview and header frames")
        }
        for hidden in [true, false] {
            guard let logo = layoutFrame("settings-home-preview-logo", in: view) else {
                throw TestFailure(description: "Hidden logo must keep its target")
            }
            try require(logo == target && layoutFrame("settings-home-search-field", in: view) == field,
                        "Hiding the logo must leave its target and search field in place")
            try click(NSPoint(x: logo.midX, y: logo.midY), in: view, window: window)
            try await wait("Clicking the sample logo should toggle visibility") {
                model.preferences.appearance.showHomeLogo == (original.appearance.showHomeLogo != hidden)
            }
        }
        try require(model.preferences == original && model.pages == pages, "Restore the logo without changing other preferences or pages")
        defer { model.updatePreferences(original) }
        for item in HomeChromeItem.available(hasCustomSpaces: model.hasCustomSpaces) {
            let name = "settings-home-preview-" + item.rawValue
            guard let frame = layoutFrame(name, in: view) else {
                throw TestFailure(description: "Missing preview button " + name)
            }
            func visible() -> Bool {
                let appearance = model.preferences.appearance
                return !appearance.hiddenHomeItems.contains(item) && (item != .bookmarksBar || appearance.showBookmarksBar)
            }
            let initial = visible()
            for expected in [!initial, initial] {
                try click(NSPoint(x: frame.midX, y: frame.midY), in: view, window: window)
                try await wait("Preview click should change " + name) { visible() == expected }
                try require(layoutFrame(name, in: view) == frame && model.pages == pages,
                            "Preview click should preserve the target and live pages for " + name)
            }
        }
    }

    @MainActor private static func waitForAppearanceControl(_ name: String, in settingsHost: NSHostingView<SettingsRootView>) async throws {
        // Search can expose a control before the scroll position settles.
        var previousFrame: CGRect?
        var stableSince = ProcessInfo.processInfo.systemUptime
        try await wait("Appearance control scrolls into view: \(name)") {
            guard let control = layoutView(name, in: settingsHost),
                  let scroll = control.enclosingScrollView, !control.bounds.isEmpty else { return false }
            // The window also includes the titlebar and the clipped portion of the document.
            let frame = control.convert(control.bounds, to: scroll.contentView)
            let position = control.convert(control.bounds, to: settingsHost)
            if previousFrame != position {
                previousFrame = position
                stableSince = ProcessInfo.processInfo.systemUptime
            }
            return ProcessInfo.processInfo.systemUptime - stableSince > 0.25 &&
                settingsHost.rootView.navigation.selection == .appearance &&
                scroll.contentView.bounds.contains(frame) && layoutFrame("settings-search-results", in: settingsHost) == nil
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
        let settingsHost = try host(window)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            var builtIn = originalPreferences
            HomeBackground.aer.select(in: &builtIn)
            model.updatePreferences(builtIn)
            try await findSetting("Wallpaper transparency", in: window)
            try await wait("Wallpaper transparency must be reachable through Settings search") {
                guard let control = layoutFrame("settings-wallpaper-transparency", in: settingsHost) else { return false }
                return settingsHost.bounds.contains(control)
            }
            guard let control = layoutFrame("settings-wallpaper-transparency", in: settingsHost) else {
                throw TestFailure(description: "Wallpaper transparency slider required")
            }
            let before = model.preferences.appearance
            let initialTransparency = model.preferences.wallpaperTransparency
            try click(NSPoint(x: control.midX, y: control.midY), in: settingsHost, window: window)
            try await wait("The wallpaper slider must change transparency") {
                model.preferences.wallpaperTransparency != initialTransparency
            }
            let transparency = model.preferences.wallpaperTransparency
            try require(model.preferences.appearance.glassStrength == before.glassStrength &&
                        model.preferences.appearance.sidebar == before.sidebar,
                        "Changing wallpaper transparency must preserve glass and sidebar settings")
            var changed = model.preferences
            changed.appearance.glassStrength = before.glassStrength == 0 ? 50 : 0
            model.updatePreferences(changed)
            try require(model.preferences.wallpaperTransparency == transparency &&
                        model.preferences.appearance.sidebar == before.sidebar,
                        "Changing glass intensity must preserve wallpaper transparency and the sidebar")
            model.updatePreferences(originalPreferences)
        }
        try model.importHomeImage(wallpaper)
        try await findSetting("Liquid Glass", in: window)
        try await waitForAppearanceControl("settings-settings-glass", in: settingsHost)
        try await wait("Glass controls are laid out") {
            guard let toggle = layoutFrame("settings-settings-glass", in: settingsHost),
                  let slider = layoutFrame("settings-glass-strength", in: settingsHost) else { return false }
            return settingsHost.rootView.navigation.selection == .appearance &&
                settingsHost.bounds.contains(toggle) && settingsHost.bounds.contains(slider)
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
            guard let adaptive = layoutFrame("settings-adaptive-glass", in: settingsHost) else {
                throw TestFailure(description: "Missing adaptive glass switch")
            }
            try click(NSPoint(x: adaptive.midX, y: adaptive.midY), in: settingsHost, window: window)
            try await wait("Adaptive glass must toggle independently of intensity") {
                model.preferences.appearance.adaptiveGlass != originalPreferences.appearance.adaptiveGlass &&
                    model.preferences.appearance.glassStrength == previousStrength
            }
            guard let style = layoutFrame("settings-glass-style", in: settingsHost) else {
                throw TestFailure(description: "Glass style picker required")
            }
            for frosted in [true, false] {
                let x = style.minX + style.width * (frosted ? 0.75 : 0.25)
                try click(NSPoint(x: x, y: style.midY), in: settingsHost, window: window)
                try await wait("Switching glass style preserves intensity") {
                    model.preferences.appearance.frostedGlass == frosted &&
                        model.preferences.appearance.glassStrength == previousStrength
                }
            }
            let x = previousStrength > 50 ? slider.minX + 12 : slider.maxX - 12
            try click(NSPoint(x: x, y: slider.midY), in: settingsHost, window: window)
            try await wait("A custom wallpaper preview must not block the glass intensity slider") {
                model.preferences.appearance.glassStrength != previousStrength
            }

            var positions: [(slider: CGFloat, toggle: CGFloat)] = []
            for strength in [5, 0, 5] {
                var preferences = model.preferences
                preferences.appearance.glassStrength = strength
                model.updatePreferences(preferences)
                try await Task.sleep(for: .milliseconds(350))
                settingsHost.layoutSubtreeIfNeeded()
                guard let slider = layoutFrame("settings-glass-strength", in: settingsHost),
                      let toggle = layoutFrame("settings-settings-glass", in: settingsHost) else {
                    throw TestFailure(description: "Glass controls must stay visible at \(strength)%")
                }
                positions.append((slider.midY, toggle.midY))
            }
            let initial = positions[0]
            try require(positions.dropFirst().allSatisfy {
                abs($0.slider - initial.slider) < 1 && abs($0.toggle - initial.toggle) < 1
            }, "Crossing 0% must keep the glass controls at the same height: \(positions)")
        }
    }

    @MainActor private static func verifyAdvancedTabs(in window: NSWindow, model: BrowserModel) async throws {
        let view = try host(window)
        let pages = model.pages
        view.rootView.navigation.selection = .tabs
        try await wait("Tabs should start with a preview and compact options") {
            layoutFrame("settings-tab-preview", in: view) != nil &&
            layoutFrame("settings-tabs-advanced", in: view) != nil &&
            layoutFrame("settings-dim-sleeping-tabs", in: view) == nil
        }
        let original = model.preferences
        for (layout, address, buttons, fullHeight, wallpaper) in [
            (TabLayout.left, true, false, true, HomeBackground.solid),
            (.left, false, true, true, .gradient),
            (.right, false, true, true, .gradient),
            (.right, false, true, false, .solid),
            (.left, true, true, true, .opal),
            (.right, true, true, true, .frost),
            (.right, true, true, false, .frost)
        ] {
            var prefs = original
            wallpaper.select(in: &prefs)
            prefs.appearance.interfaceAnimations = false
            prefs.appearance.tabLayout = layout
            prefs.appearance.moveAddressBarWithTabs = address
            prefs.appearance.moveToolbarButtonsWithTabs = buttons
            prefs.appearance.fullHeightPage = fullHeight
            prefs.appearance.showBookmarksBar = false
            prefs.appearance.sidebar.autoHide = false
            prefs.appearance.tabSidebarWidth = buttons ? 240 : 156
            prefs.appearance.fillWindow = layout == .right && address
            prefs.appearance.sidebar.material = fullHeight ? .standard : .liquid
            model.updatePreferences(prefs)
            try await wait("Tab preview must keep controls in the sidebar for \(layout), address=\(address), fullHeight=\(fullHeight)") {
                guard layoutFrame("settings-music-with-tabs", in: view) == nil,
                      layoutFrame("settings-fill-window", in: view) == nil,
                      layoutFrame("settings-full-height-page", in: view) == nil,
                      layoutFrame("settings-toolbar-with-tabs", in: view) == nil,
                      layoutFrame("settings-address-with-tabs", in: view) == nil,
                      let actions = layoutFrame("settings-preview-actions", in: view),
                      let page = layoutFrame("settings-preview-wallpaper-" + wallpaper.rawValue, in: view),
                      let field = layoutFrame("settings-preview-address", in: view),
                      let navigation = layoutFrame("settings-preview-navigation", in: view) else { return false }
                func alongside(_ frame: CGRect) -> Bool {
                    layout == .left ? frame.maxX <= page.minX : frame.minX >= page.maxX
                }
                let ordered = view.isFlipped ? navigation.maxY <= actions.minY : navigation.minY >= actions.maxY
                guard alongside(navigation), alongside(actions), ordered else { return false }
                return alongside(field) && !field.intersects(navigation) && !field.intersects(actions) &&
                    abs(page.height - 140) <= 1
            }
        }
        model.updatePreferences(original)
        guard let search = layoutFrame("settings-search-field", in: view) else {
            throw TestFailure(description: "Missing settings search")
        }
        try click(NSPoint(x: search.midX, y: search.midY), in: view, window: window)
        try await wait("Search field is focused") { window.firstResponder is NSTextView }
        for character in "dim sleeping tabs" {
            try await key(window, code: 0, text: String(character), flags: [])
        }
        try await key(window, code: 36, text: "\r", flags: [])
        try await wait("Search should expand Advanced and scroll below the fixed preview") {
            guard let target = layoutFrame("settings-dim-sleeping-tabs", in: view),
                  let preview = layoutFrame("settings-tab-preview", in: view) else { return false }
            return view.bounds.contains(target) && target.minY >= preview.maxY
        }
        try require(layoutFrame("settings-toolbar-with-tabs", in: view) == nil &&
                    layoutFrame("settings-address-with-tabs", in: view) == nil &&
                    layoutFrame("settings-music-with-tabs", in: view) == nil &&
                    layoutFrame("settings-full-height-page", in: view) == nil &&
                    layoutFrame("settings-fill-window", in: view) == nil &&
                    layoutFrame("settings-always-show-tabs", in: view) != nil, "Top tabs should hide sidebar-only options")
        try require(model.pages == pages, "Preview and search must preserve browser tabs")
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
        try await waitForAppearanceControl("settings-home-photo-sidebar-style", in: settingsHost)
        guard let picker = layoutFrame("settings-home-photo-sidebar-style", in: settingsHost) else {
            throw TestFailure(description: "Wallpaper sidebar picker bounds required")
        }
        try click(NSPoint(x: picker.minX + picker.width * 0.75, y: picker.midY), in: settingsHost, window: window)
        try await wait("Choosing Liquid Glass updates the wallpaper sidebar preference at \(picker), key=\(window.isKeyWindow)") {
            model.preferences.appearance.homePhotoSidebarLiquidGlass
        }
        try click(NSPoint(x: picker.minX + picker.width * 0.25, y: picker.midY), in: settingsHost, window: window)
        try await wait("Choosing Transparent restores the wallpaper sidebar preference") {
            !model.preferences.appearance.homePhotoSidebarLiquidGlass
        }
    }

    @MainActor private static func verifyCreateSpaceFromSettings(in window: NSWindow, host: NSView,
                                                                model: BrowserModel) async throws {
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
        try await wait("Create Space opens inside Settings without a system sheet") {
            window.attachedSheet == nil && layoutFrame("settings-space-editor", in: host) != nil
        }
        try await wait("The space name field receives focus instead of Settings search") {
            guard let editor = window.firstResponder as? NSTextView,
                  let field = editor.delegate as? NSTextField else { return false }
            return field.placeholderString == AerL10n.string("Name")
        }
        guard let title = layoutFrame("settings-space-title", in: host),
              let mode = layoutFrame("settings-space-mode", in: host),
              let expanded = layoutFrame("settings-space-editor", in: host) else {
            throw TestFailure(description: "Space editor title, mode picker and panel bounds required")
        }
        // New spaces start with an icon. Switching to Dot removes the entire grid.
        try click(NSPoint(x: mode.minX + mode.width / 6, y: mode.midY), in: host, window: window)
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(12))
            guard let current = layoutFrame("settings-space-title", in: host),
                  let panel = layoutFrame("settings-space-editor", in: host) else {
                throw TestFailure(description: "The space editor must stay visible during collapse")
            }
            try require(abs(current.midY - title.midY) < 1 && panel.contains(current),
                        "The title must stay anchored inside the panel throughout Icon → Dot: \(title), \(current), \(panel)")
        }
        try require((layoutFrame("settings-space-editor", in: host)?.height ?? expanded.height) < expanded.height - 30,
                    "Choosing Dot must collapse the icon grid")
        try await key(window, code: 53, text: "\u{1b}", flags: [])
        try await wait("Escape closes the space editor without leaving Settings") {
            layoutFrame("settings-space-editor", in: host) == nil && window.attachedSheet == nil && window.isVisible
        }
        try require(!model.hasCustomSpaces && model.pages == originalPages && model.activeID == originalPageID,
                    "Cancelling the space creator must preserve the owner's tabs")
        model.previewCreateSpace(name: "Wallpaper test", symbol: "", color: 1, activate: false)
        guard let other = model.previewSpaces.last?.id, other != "default" else {
            throw TestFailure(description: "Wallpaper settings require a second space")
        }
        func clickWallpaperControl(_ id: String) async throws {
            // The destination is laid out once before ScrollViewReader scrolls to it.
            var last: CGRect?
            try await wait("Wallpaper control must be visible and stationary: \(id)") {
                guard let view = layoutView(id, in: host) else { return false }
                let rect = view.convert(view.bounds, to: host)
                defer { last = rect }
                return rect == last && !rect.isEmpty && host.bounds.contains(rect) &&
                    view.visibleRect.contains(CGPoint(x: view.bounds.midX, y: view.bounds.midY))
            }
            guard let rect = layoutFrame(id, in: host) else { throw TestFailure(description: "Missing \(id)") }
            try click(NSPoint(x: rect.midX, y: rect.midY), in: host, window: window)
        }
        try await clickWallpaperControl("settings-active-space-wallpaper")
        try await clickWallpaperControl("settings-space-wallpaper-individual")
        try await wait("Select individual wallpaper for the active space") { model.usesSpaceWallpaper }
        try await clickWallpaperControl("settings-space-wallpaper-shared")
        try await wait("Return to the shared wallpaper") { !model.usesSpaceWallpaper }
        model.removeSpace(other)
        try require(model.pages == originalPages && model.activeID == originalPageID, "Changing wallpaper scope must preserve tabs")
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
        try require(settings.styleMask.contains(.fullSizeContentView) && settings.titlebarAppearsTransparent &&
                    settings.titlebarSeparatorStyle == .none, "Settings background should extend through the titlebar without a divider")
        let appearances: [NSAppearance.Name] = [.aqua, .darkAqua]
        func waitForTheme(_ expected: NSAppearance.Name, _ message: String) async throws {
            try await wait(message) {
                settings.effectiveAppearance.bestMatch(from: appearances) == expected &&
                    browser.effectiveAppearance.bestMatch(from: appearances) == expected
            }
        }
        try await waitForTheme(.darkAqua, "Dark must override a light system in both windows")
        let settingsContent = settings.contentView
        regularPreferences.theme = "system"
        regular.updatePreferences(regularPreferences)
        try await waitForTheme(.aqua, "Returning to System must immediately restore the light appearance")
        NSApp.appearance = NSAppearance(named: .darkAqua)
        try await waitForTheme(.darkAqua, "Settings and browser follow a live change to dark system appearance")
        regularPreferences.theme = "light"
        regular.updatePreferences(regularPreferences)
        try await waitForTheme(.aqua, "Light must override a dark system in both windows")
        regularPreferences.theme = "system"
        regular.updatePreferences(regularPreferences)
        try await waitForTheme(.darkAqua, "Returning to System must immediately restore the dark appearance")
        NSApp.appearance = NSAppearance(named: .aqua)
        try await waitForTheme(.aqua, "Settings and browser follow a live change back to light system appearance")
        try require(settings.contentView === settingsContent && settingsWindows(for: regular).first === settings,
                    "Appearance changes must update the existing Settings window and content")
        try require(browser.attachedSheet == nil && regular.panel == nil && regular.pages == originalPages,
                    "Opening Settings must leave browsing available without a panel or sheet")
        try require(try host(settings).rootView.navigation.selection == .general, "Settings starts in General")
        try await verifySectionMotion(in: settings, model: regular)
        try await verifySettingsBackdrop(in: settings, model: regular)
        try await verifySearchDismissal(in: settings, host: try host(settings))
        let initialHost = try host(settings)
        try require(layoutFrame("settings-downloads-presentation", in: initialHost) == nil,
                    "Download controls should be collapsed initially")
        try await findSetting("open downloads in", in: settings)
        try await wait("Search must expand download controls") {
            guard let picker = layoutFrame("settings-downloads-presentation", in: initialHost) else { return false }
            return initialHost.bounds.contains(picker)
        }
        try await verifyGlassControls(in: settings, model: regular, profile: profile)
        try await verifyPhotoSidebarStyle(in: settings, model: regular)
        try await verifyAdvancedTabs(in: settings, model: regular)
        try await verifyHomePreview(in: settings, model: regular)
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
        try await wait("Reopening Settings must restore keyboard focus") { NSApp.keyWindow === settings }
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
        try require(!regular.preferences.appearance.showBookmarksBar &&
                    regular.preferences.appearance.hiddenHomeItems.contains(.bookmarksBar),
                    "Hiding the bar should also hide it on websites")
        reopenedNavigation.setHomeControlsVisible(true, in: regular)
        try require(regular.preferences.appearance.isControlVisible(.bookmarksBar), "Show All includes the bookmarks bar")
        reopenedNavigation.undoHomeVisibility(in: regular)
        try require(!regular.preferences.appearance.showBookmarksBar, "Undo restores the bar preference")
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
        try await verifyCreateSpaceFromSettings(in: spaceSettings, host: try host(spaceSettings), model: regular)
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
            regular.selectedTabID == regular.activeTabID && !regular.welcomePresented && !regular.hasImportTab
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
        let regularHost = try host(regularSettings)
        regularHost.rootView.navigation.selection = .tabs
        try await wait("Russian tab position must fit a single row without breaking words") {
            guard let row = layoutFrame("settings-tab-position-row", in: regularHost) else { return false }
            return row.height >= 44 && row.height <= 48 && regularHost.bounds.contains(row)
        }
        regularHost.rootView.navigation.selection = .appearance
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
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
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
