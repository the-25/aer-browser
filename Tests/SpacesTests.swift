import AppKit
import Foundation
import WebKit
import SwiftUI
import ScreenCaptureKit

@main enum SpacesTests {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do { try await run(); print("PASS: spaces persist with separate tabs and split groups"); app.terminate(nil) }
            catch { reportTestFailure(error) }
        }
        app.run()
    }

    @MainActor private static func flush(_ store: CoreStore) async {
        await withCheckedContinuation { continuation in store.flush { continuation.resume() } }
    }

    @MainActor private static func checkInactiveBackdrop() async throws {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency else { return }
        let host = NSHostingView(rootView: BrowserWindowBackdrop(
            palette: AerPalette(.light), strength: 1, sidebar: nil, liquidWallpaper: true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        let settings = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 180, height: 120),
                                styleMask: [.titled], backing: .buffered, defer: false)
        settings.isReleasedWhenClosed = false
        defer {
            settings.close()
            window.contentView = nil
            window.close()
        }
        window.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        settings.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(200))
        func backdrop(in view: NSView) -> NSVisualEffectView? {
            if let blur = view as? NSVisualEffectView, blur.material == .hudWindow { return blur }
            return view.subviews.lazy.compactMap { backdrop(in: $0) }.first
        }
        try require(!window.isKeyWindow, "The browser must be in the background")
        guard let blur = backdrop(in: host) else { throw TestFailure(description: "Missing wallpaper backdrop in hosting view") }
        try require(blur.state == .active,
                    "The wallpaper blur must remain active in a background window")
    }

    // Opt in because ScreenCaptureKit requires permission. Capture only this fixture window.
    @MainActor private static func checkPhotoFrames(_ model: BrowserModel, photos: String) async throws {
        let window = BrowserWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
                                   styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.tabModel = model
        window.contentView = NSHostingView(rootView: BrowserRootView(model: model))
        window.center()
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        try await Task.sleep(for: .milliseconds(700))
        let (stream, trace) = try await HomeColorRenderTrace.start(
            window: window, markerRow: nil, previewPatch: CGRect(x: 90, y: 260, width: 80, height: 60),
            label: "space-wallpapers")
        var endpoints: [Double] = []
        var transitions: [[Double]] = []
        let animates = PageReveal.enabled(model.preferences.appearance,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            powerLimited: PageReveal.systemLimitsMotion)
        do {
            for id in [photos, "default", photos, "default"] {
                let start = trace.read().count
                model.previewShortcutRequest = id
                try await Task.sleep(for: .milliseconds(750))
                try require(model.previewSpaceID == id && model.isNewPage, "Space shortcut must select its home tab")
                let samples = trace.read().dropFirst(start).compactMap(\.light)
                transitions.append(samples)
                if let light = samples.last { endpoints.append(light) }
            }
            // Reverse before either the previous photo or the tab row finishes moving.
            for id in [photos, "default", photos, "default"] {
                model.previewShortcutRequest = id
                try await Task.sleep(for: .milliseconds(85))
            }
            try await Task.sleep(for: .milliseconds(600))
            try require(model.previewSpaceID == "default", "Rapid switching must honor the final request")
        } catch {
            try? await stream.stopCapture()
            throw error
        }
        try await stream.stopCapture()
        let frames = trace.read().compactMap(\.light)
        try require(endpoints.count == 4 && abs(endpoints[0] - endpoints[1]) > 15 && frames.count > 12,
                    "Missing distinct photo frames")
        let low = min(endpoints[0], endpoints[1])
        let high = max(endpoints[0], endpoints[1])
        if animates {
            for samples in transitions {
                let steps = Set(samples.filter { $0 > low + 3 && $0 < high - 3 }.map { Int($0.rounded()) })
                try require(steps.count >= 3, "Each photo transition needs intermediate frames, got \(steps)")
            }
        }
        try require(abs((frames.last ?? 255) - endpoints[1]) < 4, "The previous photo must not obscure the final space")
        let peak = frames.max() ?? 255
        try require(peak <= max(endpoints[0], endpoints[1]) + 5,
                    "Wallpaper flash: peak \(peak), settled \(endpoints)")
        print("PASS: no flash across \(frames.count) frames, peak \(peak), settled \(endpoints)")
    }

    @MainActor private static func checkWallpapers(in folder: URL) async throws {
        let store = CoreStore(databaseURL: folder.appendingPathComponent("wallpapers.sqlite3"))
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), automaticallyShowWelcome: false)
        await model.restore()
        model.selectHomeBackground(.frost)
        model.previewCreateSpace(name: "Design", symbol: "", color: 0)
        let design = model.previewSpaceID
        try require(design != "default" && !model.usesSpaceWallpaper &&
                    HomeBackground.selected(in: model.homePreferences) == .frost, "A new space inherits the shared wallpaper")
        let sharedArtwork = WallpaperArtwork(selection: "bird-pearl", onRight: true)
        let silver = WallpaperArtwork(selection: "dive-silver", onRight: false)
        let sunset = WallpaperArtwork(selection: "swallow-sunset", onRight: true)
        model.setUsesSpaceWallpaper(true, sharedArtwork: sharedArtwork)
        try require(model.spaceArtwork == sharedArtwork, "Individual artwork must start with the current shared bird")
        model.setSpaceArtwork(silver)
        model.selectHomeBackground(.gradient)
        var draft = model.displayedHomeColors
        draft.start = 0x0A7899
        draft.direction = .horizontal
        model.previewHomeColors(draft)
        model.previewSwitchSpace("default")
        try require(model.homeColorPreview.draft == nil && HomeBackground.selected(in: model.homePreferences) == .frost &&
                    model.wallpaperPreferences(for: design).appearance.homeColors == draft,
                    "Switching spaces must commit a pending color edit to its original space")
        try require(model.spaceArtwork == nil && model.spaceArtwork(for: design) == silver,
                    "The individual silver palette and bird side must not follow a switch to the shared space")
        let source = folder.appendingPathComponent("photo.tiff")
        func writePhoto(_ color: NSColor) throws {
            let image = NSImage(size: NSSize(width: 120, height: 80), flipped: false) { rect in
                color.setFill()
                NSBezierPath.fill(rect)
                return true
            }
            guard let data = image.tiffRepresentation else { throw TestFailure(description: "Cannot create wallpaper fixture") }
            try data.write(to: source)
        }
        try writePhoto(.white)
        try model.importHomeImage(source)
        let shared = model.selectedHomeWallpaper?.id
        model.previewCreateSpace(name: "Photos", symbol: "", color: 1)
        let photos = model.previewSpaceID
        model.setUsesSpaceWallpaper(true, sharedArtwork: sharedArtwork)
        model.setSpaceArtwork(sunset)
        model.selectHomeBackground(.frost)
        try require(model.spaceArtwork == sunset && model.spaceArtwork(for: design) == silver &&
                    HomeBackground.selected(in: model.homePreferences) == .frost,
                    "A second space must keep its own palette and style independently of the silver space")
        try writePhoto(.black)
        try model.importHomeImage(source)
        guard let photo = model.selectedHomeWallpaper?.id, let shared, shared != photo else {
            throw TestFailure(description: "Individual import must select a distinct library image")
        }
        try require(model.preferences.appearance.homeWallpaperID == shared, "Import must leave the shared image untouched")
        await model.prepareSessionForClosing()
        await flush(store)
        model.shutdown()

        let restored = BrowserModel(store: store, websiteDataStore: .nonPersistent(), automaticallyShowWelcome: false)
        await restored.restore()
        try require(restored.previewSpaceID == photos && restored.usesSpaceWallpaper &&
                    restored.selectedHomeWallpaper?.id == photo && restored.customHomeImage != nil,
                    "Restore the correct image with the active space")
        try require(restored.spaceArtwork == sunset && restored.spaceArtwork(for: design) == silver &&
                    restored.spaceArtwork(for: "default") == nil,
                    "Photo and gradient changes must preserve both individual bird choices across restart")
        let header = CGRect(x: 0, y: 0, width: 120, height: 15)
        for id in ["default", photos, "default", photos] {
            restored.previewSwitchSpace(id)
            let region = restored.homePhotoContrast.sample(header, in: CGSize(width: 120, height: 80))
            try require(restored.customHomeImage != nil && region.usesDarkControls == (id == "default"),
                        "Photo and toolbar contrast must switch together")
        }
        restored.previewSwitchSpace(design)
        try require(restored.displayedHomeColors == draft, "Per-space gradient must survive restart")
        restored.selectHomeBackground(.aer)
        try require(restored.spaceArtwork == silver, "Restoring a branded style must reuse the space's bird and side")
        restored.setSpaceArtwork(WallpaperArtwork(selection: "", onRight: nil))
        try require(restored.spaceArtwork == WallpaperArtwork(selection: "", onRight: nil) &&
                    restored.spaceArtwork(for: photos) == sunset,
                    "Matching the icon and automatic position must affect only the selected space")
        restored.setUsesSpaceWallpaper(false)
        try require(restored.spaceArtwork == nil && restored.spaceArtwork(for: photos) == sunset &&
                    restored.selectedHomeWallpaper?.id == shared,
                    "Returning to the shared wallpaper must remove only this space's artwork")
        restored.previewSwitchSpace("default")
        try require(restored.selectedHomeWallpaper?.id == shared, "The shared photo must be restored on switch")
        if CommandLine.arguments.contains("--photo-trace") {
            // Two dark endpoints make any exposure of the light canvas measurable.
            try writePhoto(NSColor(srgbRed: 0.07, green: 0.26, blue: 0.17, alpha: 1))
            try restored.importHomeImage(source)
            try await checkPhotoFrames(restored, photos: photos)
            try restored.selectHomeWallpaper(shared)
        }
        try restored.removeHomeWallpaper(photo)
        restored.previewSwitchSpace(photos)
        try require(!restored.usesSpaceWallpaper && restored.spaceArtwork == nil && restored.selectedHomeWallpaper?.id == shared,
                    "Deleting a library photo must reset only its dependent spaces")
        restored.setUsesSpaceWallpaper(true)
        restored.selectHomeBackground(.opal)
        restored.setUsesSpaceWallpaper(false)
        try require(restored.selectedHomeWallpaper?.id == shared && HomeBackground.selected(in: restored.homePreferences) == .custom,
                    "Resetting the scope must immediately restore the shared photo")
        restored.previewSwitchSpace(design)
        restored.setUsesSpaceWallpaper(true, sharedArtwork: silver)
        restored.previewSwitchSpace("default")
        restored.removeSpace(design)
        try require(restored.preferences.appearance.spaceWallpapers.isEmpty, "Deleted spaces must not leave wallpaper overrides")
        restored.shutdown()
        await flush(store)

        // Older profiles had a per-space style but no per-space bird or placement.
        var legacy = try await store.execute(["op": "snapshot"]).preferences
        legacy.appearance.spaceWallpapers["default"] = SpaceWallpaper(
            background: "frost", colors: legacy.appearance.homeColors, wallpaperID: nil)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy))
        _ = try await store.execute(["op": "preferences_save", "preferences": encoded])
        let migrated = BrowserModel(store: store, websiteDataStore: .nonPersistent(), automaticallyShowWelcome: false)
        defer { migrated.shutdown() }
        await migrated.restore()
        await flush(store)
        let saved = try await store.execute(["op": "snapshot"]).preferences.appearance.spaceWallpapers["default"]
        try require(saved?.background == "frost" && saved?.artwork == WallpaperArtwork.shared,
                    "Restore must persist the original shared artwork for older per-space styles without another edit")
        var retired = migrated.preferences
        retired.appearance.spaceWallpapers["default"]?.background = "dayCycle"
        migrated.updatePreferences(retired)
        try require(HomeBackground.selected(in: migrated.homePreferences) == .aer,
                    "A retired Space wallpaper must fall back to the subtle bird, not the shared photo")
        print("PASS: shared and individual wallpapers, color drafts, photo library, restart, reset and migration")
    }

    @MainActor private static func run() async throws {
        try require(SpaceMarkers.colors.count == BrowserSpace.colorRange.count &&
                    SpaceMarkers.colorNames.count == SpaceMarkers.colors.count,
                    "All saved colors must have a swatch and an accessible name")
        let icons = SpaceMarkers.icons
        try require(Set(icons.map(\.symbol)).count == icons.count && icons.count >= 18,
                    "Space symbols must be distinct")
        for icon in icons {
            try require(SpaceMarkers.colors.indices.contains(icon.color) &&
                        NSImage(systemSymbolName: icon.symbol, accessibilityDescription: nil) != nil,
                        "A space icon needs a valid tint and available system symbol: \(icon.symbol)")
        }
        guard let custom = SpaceMarkers.customSymbol("  👩‍💻 Work  "), custom == "text:👩‍💻" else {
            throw TestFailure(description: "Custom space icons must keep the first complete grapheme after trimming")
        }
        try require(SpaceMarkers.customSymbol("") == nil && SpaceMarkers.customSymbol(" \t\n ") == nil,
                    "Blank input must not create a custom space icon")
        let accents = String(repeating: "\u{0301}", count: 61)
        try require(SpaceMarkers.customSymbol("a" + accents) == "text:a" + accents &&
                    SpaceMarkers.customSymbol("я" + accents) == nil,
                    "A custom icon must fit within 128 UTF-8 bytes including the text prefix")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-spaces-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await checkInactiveBackdrop()
        try await checkWallpapers(in: folder)
        let store = CoreStore(databaseURL: folder.appendingPathComponent("profile.sqlite3"))
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await model.restore()
        var legacyPreferences = model.preferences
        legacyPreferences.appearance.hiddenHomeItems = [.spaces, .bookmarks]
        model.updatePreferences(legacyPreferences)
        let first = model.activeID
        model.pages[0].url = "about:blank"
        model.newPage()
        let second = model.activeID
        guard let index = model.pages.firstIndex(where: { $0.id == second }) else { throw TestFailure(description: "Missing second tab") }
        model.pages[index].url = "about:blank"
        try require(model.placePage(first, on: .left, fraction: 0.5), "Split group must be created")
        guard let firstView = model.webView(for: first) else { throw TestFailure(description: "Missing live split page") }
        model.previewCreateSpace(name: "Работа", symbol: custom, color: 4)
        guard model.previewSpaces.count == 2 else { throw TestFailure(description: "Space was not created") }
        try require(model.preferences.appearance.hiddenHomeItems == [.bookmarks],
                    "Creating the first custom space must reveal its button even after legacy first-run setup")
        let work = model.previewSpaceID
        let workPage = model.activeID
        model.previewCreateSpace(name: "Чтение", symbol: "book.closed.fill", color: 6, activate: false)
        guard let reading = model.previewSpaces.last?.id else { throw TestFailure(description: "Missing reading space") }
        try require(model.previewSpaces.count == 3 && model.previewSpaceID == work && model.activeID == workPage,
                    "Creating from Settings must preserve the active space and page")
        model.previewCreateSpace(name: "Поездки", symbol: "", color: BrowserSpace.black, activate: false)
        guard let travel = model.previewSpaces.last?.id else { throw TestFailure(description: "Missing travel space") }
        model.moveSpace(reading, by: 1)
        try require(model.moveSpace(reading, to: work), "Dragging must move a space across multiple positions")
        try require(!model.moveSpace(reading, to: "default") && !model.moveSpace("default", to: work),
                    "The main space must stay fixed during reordering")
        try require(model.previewSpaces.map(\.id) == ["default", reading, work, travel],
                    "Moving a space must preserve the relative order of the other spaces")
        try require(model.topLevelPages.count == 1 && model.topLevelPages[0].id == workPage, "Only current space tabs must be visible")
        guard let searchIndex = model.pages.firstIndex(where: { $0.id == first }) else {
            throw TestFailure(description: "Missing tab in the other space")
        }
        model.pages[searchIndex].title = "Research paper"
        model.openSearch()
        try require(!model.filteredPages.contains { $0.id == first },
                    "Opening the island without a query must remain scoped to the current space")
        model.searchText = "  RESEARCH  "
        model.searchEdited = true
        try require(model.filteredPages.map(\.id) == [first],
                    "Typing in the island must find an existing tab in another space")
        try require(model.searchResultSpaceName(for: first) == model.previewSpaces[0].name,
                    "A result from another space must show its space name")
        let pageCount = model.pages.count
        model.activateSearchPage(first)
        try require(model.previewSpaceID == "default" && model.activeID == first && !model.searchExpanded &&
                    model.pages.count == pageCount, "Selecting a result must switch to that existing pane without opening a tab")
        try require(Set(model.visiblePageIDs) == Set([first, second]), "Split group must survive space switching")
        try require(model.webView(for: first) === firstView, "Switching spaces must keep live WebKit pages")
        model.previewSwitchSpace(work)
        model.closeTab(workPage)
        try require(model.previewSpaceID == work && model.activeID != workPage && model.topLevelPages.count == 1, "Closing the last tab must keep the user in the same space")
        let replacement = model.activeID
        await model.prepareSessionForClosing()
        await flush(store)
        try require(model.sessionSaveError == nil, "Session save must succeed")
        model.shutdown()
        let reopened = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await reopened.restore()
        try require(reopened.previewSpaces.map(\.id) == ["default", reading, work, travel] && reopened.previewSpaceID == work,
                    "Space order and active selection must survive restart")
        try require(reopened.previewSpaces.contains { $0.id == work && $0.symbol == "text:👩‍💻" && $0.color == 4 },
                    "A custom space icon and its tint must survive restart")
        try require(reopened.previewSpaces.contains { $0.id == travel && $0.symbol.isEmpty && $0.color == BrowserSpace.black },
                    "A fixed black circle must survive restart without a symbol")
        try require(reopened.previewSpaces.contains { $0.id == reading && $0.color == 6 },
                    "The monochrome icon must survive restart")
        reopened.removeSpace(reading)
        reopened.removeSpace(travel)
        try require(reopened.activeID == replacement && reopened.topLevelPages.count == 1, "Active space must restore its tab")
        reopened.previewSwitchSpace("default")
        try require(Set(reopened.visiblePageIDs) == Set([first, second]), "Split group must survive restart")
        reopened.previewSwitchSpace(work)
        try require(reopened.activeID == replacement, "Each space must remember its active tab")
        reopened.previewSwitchSpace("default")
        let group = reopened.activeTabID
        reopened.moveTab(group, to: work)
        try require(reopened.previewSpaceID == "default" && reopened.topLevelPages.count == 1, "Moving the last tab must leave a blank tab behind")
        reopened.previewSwitchSpace(work)
        try require(Set(reopened.visiblePageIDs) == Set([first, second]), "Moving a split tab must move every pane together")
        await reopened.prepareSessionForClosing()
        await flush(store)
        try require(reopened.sessionSaveError == nil, "Moved split group must save atomically")
        reopened.shutdown()
        let final = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await final.restore()
        try require(final.previewSpaceID == work && Set(final.visiblePageIDs) == Set([first, second]), "Moved split group must survive restart")
        final.updateSpace(work, name: "Учёба", symbol: "book.closed.fill", color: 1)
        try require(final.previewSpaces.first(where: { $0.id == work })?.name == "Учёба", "Space edits must apply")
        final.removeSpace(work)
        try require(final.previewSpaceID == "default" && final.previewSpaces.count == 1, "Removing active space must return to default")
        try require(Set(final.visiblePageIDs) == Set([first, second]), "Removing a space must preserve the active split group")
        await final.prepareSessionForClosing()
        await flush(store)
        try require(final.sessionSaveError == nil, "Removing a space must save")
        final.shutdown()
        let afterRemoval = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await afterRemoval.restore()
        try require(afterRemoval.previewSpaces.count == 1 && Set(afterRemoval.visiblePageIDs) == Set([first, second]), "Removal and retained tabs must survive restart")
        afterRemoval.shutdown()

        let legacyStore = CoreStore(databaseURL: folder.appendingPathComponent("legacy.sqlite3"))
        _ = try await legacyStore.execute(["op": "save_session", "pages": [
            ["id": "old-a", "title": "A", "url": "about:blank", "pinned": true],
            ["id": "old-b", "title": "B", "url": "about:blank", "pinned": false]
        ], "activeID": "old-b", "splitGroups": []])
        let migrated = BrowserModel(store: legacyStore, websiteDataStore: .nonPersistent())
        await migrated.restore()
        try require(migrated.previewSpaces.count == 1 && migrated.previewSpaceID == "default", "Existing session must become the first space")
        try require(Set(migrated.topLevelPages.map(\.id)) == Set(["old-a", "old-b"]) && migrated.activeID == "old-b", "Migration must keep existing tabs and active selection")
        await migrated.prepareSessionForClosing()
        await flush(legacyStore)
        let migratedSnapshot = try await legacyStore.execute(["op": "snapshot"])
        try require(migratedSnapshot.spaces?.membership == ["old-a": "default", "old-b": "default"], "Migrated membership must be saved")
        migrated.shutdown()
    }
}
