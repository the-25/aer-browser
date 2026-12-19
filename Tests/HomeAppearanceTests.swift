import AppKit
import Combine
import WebKit
import SwiftUI

@main enum HomeAppearanceTests {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do { try await run(); print("PASS: home image import, persistence and active page color"); app.terminate(nil) }
            catch { reportTestFailure(error) }
        }
        app.run()
    }

    @MainActor private static func run() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-appearance-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = folder.appendingPathComponent("profile.sqlite3")
        let store = CoreStore(databaseURL: database)
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent())
        await model.restore()
        defer { model.shutdown() }

        let adjusted = try JSONDecoder().decode(HomeBackgroundColors.self, from: Data("""
            {"mode":"solid","solid":16777215,"start":0,"end":16777215,"direction":"vertical","brightness":-100}
            """.utf8))
        try require(HomeBackground.solid.colorScheme(for: adjusted, at: 0.5) == .dark,
                    "Darkening the original white must update the New Tab's contrasting ink, not only the picker")

        var colors = try JSONDecoder().decode(HomeBackgroundColors.self, from: Data("""
            {"mode":"gradient","solid":3368618,"start":4401216,"end":11038848,"direction":"horizontal"}
            """.utf8))
        let sources = [colors.solid, colors.start, colors.end]
        let original = colors.resolvedGradient
        try require(!colors.hasAdjustments && colors.resolvedSolid == sources[0] &&
                    original.start == sources[1] && original.end == sources[2],
                    "Old preferences and the neutral midpoint must render original RGB exactly")
        colors.brightness = -50
        let darker = HomeColorRGB(colors.resolvedSolid).luminance
        colors.brightness = 50
        let brighter = HomeColorRGB(colors.resolvedSolid).luminance
        try require(darker < HomeColorRGB(sources[0]).luminance && brighter > HomeColorRGB(sources[0]).luminance,
                    "Brightness must monotonically darken or lighten the original color")
        colors.brightness = 150
        try require(colors.resolvedSolid == 0xFFFFFF, "Over-range positive brightness must clamp to white")
        colors.brightness = -150
        try require(colors.resolvedSolid == 0, "Over-range negative brightness must clamp to black")
        colors.brightness = 0
        colors.saturation = -100
        let gray = HomeColorRGB(colors.resolvedSolid)
        colors.saturation = 90
        let richer = HomeColorRGB(colors.resolvedSolid)
        try require(gray.red == gray.green && gray.green == gray.blue &&
                    richer.blue - richer.red > HomeColorRGB(sources[0]).blue - HomeColorRGB(sources[0]).red,
                    "Saturation must move toward grayscale or away from it")
        colors.saturation = 0
        func distance(_ pair: (start: UInt32, end: UInt32)) -> Double {
            let a = HomeColorRGB(pair.start), b = HomeColorRGB(pair.end)
            return abs(a.red - b.red) + abs(a.green - b.green) + abs(a.blue - b.blue)
        }
        colors.contrast = -50
        let closer = distance(colors.resolvedGradient)
        colors.contrast = 75
        let further = distance(colors.resolvedGradient)
        colors.contrast = -100
        try require(closer < distance(original) && further > distance(original) && distance(colors.resolvedGradient) == 0,
                    "Gradient contrast must close or widen the endpoint distance")
        try require(colors.resolvedSolid == sources[0] && [colors.solid, colors.start, colors.end] == sources &&
                    colors.direction == .horizontal, "Adjustments must not mutate the saved HEX values or direction")
        colors.resetAdjustments()
        try require(colors.resolvedGradient == original && colors.resolvedSolid == sources[0],
                    "Reset restores both original endpoints exactly")
        try require(HomeColorRGB.parseHex(" #aB3 ") == 0xAABB33 && HomeColorRGB.parseHex("2f80ed") == 0x2F80ED &&
                    ["g00","abcdef00","##f00","12","1234","+fff","１２３"].allSatisfy { HomeColorRGB.parseHex($0) == nil },
                    "Input supports exact short and long ASCII HEX without accepting alpha, signs or malformed text")
        var options = model.preferences
        for wallpaper in [HomeBackground.polarNight, .satinRibbon, .pearl] {
            wallpaper.select(in: &options)
            model.updatePreferences(options)
            let restored = try await store.execute(["op": "snapshot"]).preferences
            try require(HomeBackground.selected(in: restored) == wallpaper &&
                        wallpaper.colorScheme(for: restored.appearance.homeColors, at: 0.5) == (wallpaper == .pearl ? .light : .dark),
                        "Winter artwork must persist with contrasting controls")
        }
        HomeBackground.none.select(in: &options)
        try require(HomeBackground.selected(in: options) == .none && options.appearance.winterWallpaper == nil,
                    "Plain must clear the seasonal selection")
        colors.brightness = -28
        colors.saturation = 38
        colors.contrast = 69
        options.appearance.homeColors = colors
        model.updatePreferences(options)
        let savedColors = try await store.execute(["op": "snapshot"]).preferences.appearance.homeColors
        try require(savedColors == colors, "Swift and the real Rust store must round-trip all three signed adjustments")
        var live = colors
        live.brightness = 40
        model.previewHomeColors(live)
        try require(model.displayedHomeColors == live && model.preferences.appearance.homeColors == colors,
                    "Live drag must not overwrite persisted sources on each pointer event")
        model.commitHomeColors()
        let committed = try await store.execute(["op": "snapshot"]).preferences.appearance.homeColors
        try require(committed == live, "Committing a live adjustment persists the exact resolved state")
        var broadPublishes = 0
        var localPublishes = 0
        let broad = model.objectWillChange.sink { broadPublishes += 1 }
        let local = model.homeColorPreview.$draft.dropFirst().sink { _ in localPublishes += 1 }
        for offset in 25...48 {
            live.contrast = offset
            model.previewHomeColors(live)
            try require(model.displayedHomeColors.contrast == offset, "Every contrast step must still be live")
        }
        broad.cancel()
        local.cancel()
        let stillStored = try await store.execute(["op": "snapshot"]).preferences.appearance.homeColors
        try require(broadPublishes == 0 && localPublishes == 24 && stillStored.contrast == colors.contrast,
                    "24 preview inputs must publish locally, not wake the browser or write SQLite")
        model.commitHomeColors()
        let storedContrast = try await store.execute(["op": "snapshot"]).preferences.appearance.homeColors.contrast
        try require(storedContrast == 48, "Commit must save the exact final contrast value")
        try verifyResolvedWallpaperPixels()
        print("PASS: original HEX, rendered solid and gradient, color math, legacy and SQLite persistence, 24 isolated contrast drafts and exact commit")

        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              bitmap.pixelsWide == 8 else {
            throw TestFailure(description: "Cannot make an image fixture")
        }
        for y in 0..<8 { for x in 0..<8 { bitmap.setColor(NSColor(deviceRed: 1, green: 1, blue: 1, alpha: 1), atX: x, y: y) } }
        guard let white = bitmap.cgImage else { throw TestFailure(description: "Cannot make a light fixture") }
        try require(HomeImageContrast.usesDarkControls(NSImage(cgImage: white, size: .zero)), "A light photo needs dark controls")
        for y in 0..<8 { for x in 0..<8 { bitmap.setColor(NSColor(deviceRed: 0, green: 0, blue: 0, alpha: 1), atX: x, y: y) } }
        guard let black = bitmap.cgImage else { throw TestFailure(description: "Cannot make a dark fixture") }
        try require(!HomeImageContrast.usesDarkControls(NSImage(cgImage: black, size: .zero)), "A dark photo needs light controls")
        try require(SearchPageColor.isDark(.black), "Black page needs light search text")
        try require(!SearchPageColor.isDark(.yellow), "Yellow page needs dark search text")
        for y in 0..<8 { for x in 0..<8 { bitmap.setColor(NSColor(deviceRed: 1, green: 0.8, blue: 0, alpha: 1), atX: x, y: y) } }
        guard let yellow = bitmap.cgImage,
              let sampled = SearchPageColor.average(NSImage(cgImage: yellow, size: NSSize(width: 8, height: 8)))?.usingColorSpace(.sRGB) else {
            throw TestFailure(description: "Cannot sample visible page color")
        }
        try require(sampled.redComponent > 0.9 && sampled.greenComponent > 0.7 && sampled.blueComponent < 0.1,
                    "Sampling must preserve a yellow page's color")
        for y in 0..<8 { for x in 0..<8 { bitmap.setColor(NSColor(deviceRed: 1, green: 0, blue: 0, alpha: 1), atX: x, y: y) } }
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw TestFailure(description: "Cannot encode an image fixture")
        }
        let input = folder.appendingPathComponent("image.png")
        try png.write(to: input)
        try model.importHomeImage(input)
        try require(model.customHomeImage != nil && model.preferences.homeBackground == "custom", "Import must select the image")
        try require((model.customHomeImage?.size.width ?? 0) > 0 && (model.customHomeImage?.size.height ?? 0) > 0,
                    "The imported image must have a drawable size immediately")
        let background = NSHostingView(rootView: HomeBackgroundView(background: .custom, palette: AerPalette(.light),
                                                                    dark: false, customImage: model.customHomeImage))
        background.frame = NSRect(x: 0, y: 0, width: 100, height: 100)
        let window = NSWindow(contentRect: background.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = background
        window.orderFront(nil)
        try await Task.sleep(for: .milliseconds(200))
        background.layoutSubtreeIfNeeded()
        guard let rendered = background.bitmapImageRepForCachingDisplay(in: background.bounds) else {
            throw TestFailure(description: "Cannot render imported background")
        }
        background.cacheDisplay(in: background.bounds, to: rendered)
        guard let pixel = rendered.colorAt(x: 50, y: 50)?.usingColorSpace(.deviceRGB) else {
            throw TestFailure(description: "Cannot inspect imported background")
        }
        try require(pixel.redComponent > 0.65 && pixel.greenComponent < 0.45, "The chosen image must remain visible without a white wash")
        window.orderOut(nil)
        window.contentView = nil
        let snapshot = try await store.execute(["op": "snapshot"])
        guard let selected = model.selectedHomeWallpaper else {
            throw TestFailure(description: "The imported image must be selected from the wallpaper library")
        }
        try require(snapshot.preferences.homeBackground == "custom" && snapshot.preferences.appearance.homeWallpaperID == selected.id,
                    "The image selection must persist")
        let copy = selected.url
        try require(FileManager.default.fileExists(atPath: copy.path), "Imported image must be copied into the profile")
        try FileManager.default.removeItem(at: input)
        try require(NSImage(contentsOf: copy) != nil, "The saved copy must survive removal of the original")
        let before = try Data(contentsOf: copy)
        let bad = folder.appendingPathComponent("bad.png")
        try Data("not an image".utf8).write(to: bad)
        do { try model.importHomeImage(bad); throw TestFailure(description: "Invalid image was accepted") }
        catch is TestFailure { throw TestFailure(description: "Invalid image was accepted") }
        catch { }
        try require(try Data(contentsOf: copy) == before, "A failed import must keep the previous image")

        model.pages = [PageRecord(id: "one", title: "One", url: "https://one.example/"),
                       PageRecord(id: "two", title: "Two", url: "https://two.example/"),
                       PageRecord(id: "home", title: "", url: "")]
        model.activeID = "one"
        guard let one = model.webView(for: "one") else { throw TestFailure(description: "Missing first page") }
        one.loadHTMLString("<meta name='theme-color' content='#e04020'><body>One</body>", baseURL: URL(string: "https://one.example/"))
        try await waitFor { model.pageThemeColor?.usingColorSpace(.sRGB)?.redComponent ?? 0 > 0.8 }
        model.activatePage("two")
        guard let two = model.webView(for: "two") else { throw TestFailure(description: "Missing second page") }
        two.loadHTMLString("<meta name='theme-color' content='#2040e0'><body>Two</body>", baseURL: URL(string: "https://two.example/"))
        try await waitFor { model.pageThemeColor?.usingColorSpace(.sRGB)?.blueComponent ?? 0 > 0.8 }
        model.activatePage("one")
        try await waitFor { model.pageThemeColor?.usingColorSpace(.sRGB)?.redComponent ?? 0 > 0.8 }
        model.navigate(URL(string: "https://next.example/")!)
        try require(model.pageThemeColor?.usingColorSpace(.sRGB)?.redComponent ?? 0 > 0.8,
                    "Starting a navigation must keep the previous document's color until the next is ready")
        model.activatePage("home")
        try require(model.pageThemeColor == nil && model.pageBackgroundColor == nil,
                    "A blank page must not keep the site's colors")
    }

    @MainActor private static func verifyResolvedWallpaperPixels() throws {
        func sample(_ type: HomeBackground, _ colors: HomeBackgroundColors) throws -> (NSColor, NSColor) {
            let preview = HomeColorPreviewState()
            var stored = colors
            stored.resetAdjustments()
            preview.update(colors)
            let wallpaper = HomeColorPreviewLayer(preview: preview, stored: stored) {
                HomeBackgroundView(background: type, palette: AerPalette(.light), dark: false, customColors: $0)
            }
            // A window cache may omit compositor-driven SwiftUI gradients
            // while offscreen. Render the same view into a concrete bitmap.
            let renderer = ImageRenderer(content: wallpaper.frame(width: 144, height: 90))
            renderer.scale = 1
            renderer.isOpaque = true
            guard let image = renderer.cgImage else {
                throw TestFailure(description: "Cannot capture the active wallpaper surface")
            }
            let bitmap = NSBitmapImageRep(cgImage: image)
            guard let left = bitmap.colorAt(x: bitmap.pixelsWide / 10, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB),
                  let right = bitmap.colorAt(x: bitmap.pixelsWide * 9 / 10, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB) else {
                throw TestFailure(description: "Missing wallpaper pixels")
            }
            return (left, right)
        }
        var colors = HomeBackgroundColors()
        colors.solid = 0xFFFFFF
        colors.brightness = -100
        let (dark, _) = try sample(.solid, colors)
        try require(max(dark.redComponent, dark.greenComponent, dark.blueComponent) < 0.05,
                    "A white solid with the brightness at minimum must render black on New Tab")
        colors.brightness = 0
        colors.start = 0x000000
        colors.end = 0xFFFFFF
        colors.direction = .horizontal
        let (naturalLeft, naturalRight) = try sample(.gradient, colors)
        try require(naturalRight.redComponent - naturalLeft.redComponent > 0.5,
                    "The renderer must preserve the unadjusted horizontal gradient's distinct endpoints")
        colors.contrast = -100
        let (left, right) = try sample(.gradient, colors)
        try require(colors.resolvedGradient == (0x808080, 0x808080),
                    "The exact sRGB contrast midpoint must be #808080")
        var known = colors
        known.start = 0x808080
        known.end = 0x808080
        known.contrast = 0
        let (referenceLeft, referenceRight) = try sample(.gradient, known)
        func matches(_ actual: NSColor, _ reference: NSColor) -> Bool {
            abs(actual.redComponent - reference.redComponent) < 0.02 &&
                abs(actual.greenComponent - reference.greenComponent) < 0.02 &&
                abs(actual.blueComponent - reference.blueComponent) < 0.02
        }
        try require(matches(left, referenceLeft) && matches(right, referenceRight) && matches(left, right),
                    "Both collapsed gradient pixels must match the renderer's known neutral gray stops")
    }

    @MainActor private static func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw TestFailure(description: "Page color did not follow the active document")
    }
}
