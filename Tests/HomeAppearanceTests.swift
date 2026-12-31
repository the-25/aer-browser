import AppKit
import AVFoundation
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

        var birdLayout = BrowserAppearance()
        try require(birdLayout.fixedBirdOnRight == nil, "Top tabs must leave bird placement free")
        let birdCases: [(TabLayout, Bool, Bool)] = [
            (.left, false, true), (.right, false, false), (.icons, false, true), (.icons, true, false)
        ]
        for (layout, iconsOnRight, expectedRight) in birdCases {
            birdLayout.tabLayout = layout
            birdLayout.iconsOnRight = iconsOnRight
            try require(birdLayout.fixedBirdOnRight == expectedRight, "The bird must face the sidebar across the page")
        }
        birdLayout.hiddenHomeItems = [.tabs]
        try require(birdLayout.fixedBirdOnRight == nil, "Hidden tabs must leave bird placement free")

        var sidebar = model.preferences
        try require(!sidebar.appearance.moveAddressBarWithTabs, "Retain the legacy address flag for older profiles")
        sidebar.appearance.moveAddressBarWithTabs = true
        try require(!sidebar.appearance.moveMusicIslandWithTabs && sidebar.appearance.fullHeightPage,
                    "By default music stays on top and docked controls free the full height")
        sidebar.appearance.moveMusicIslandWithTabs = true
        sidebar.appearance.fullHeightPage = false
        for layout in [TabLayout.left, .icons, .top, .right] {
            sidebar.appearance.tabLayout = layout
            model.updatePreferences(sidebar)
            let saved = try await store.execute(["op": "snapshot"]).preferences.appearance
            try require(saved.moveAddressBarWithTabs && saved.docksToolbarButtons == layout.hasResizableSidebar &&
                        saved.docksAddressBar == (layout == .left || layout == .right),
                        "Only full sidebars dock the controls, even in a legacy profile")
            try require(saved.moveMusicIslandWithTabs && !saved.fullHeightPage &&
                        saved.docksMusicIsland == (layout == .left || layout == .right),
                        "Music and page height must persist independently across all tab layouts")
        }

        var hiddenStrip = BrowserAppearance()
        for layout in [TabLayout.left, .right, .icons, .top, .top] {
            hiddenStrip.hiddenHomeItems = [.bookmarks, .tabs, .reload]
            hiddenStrip.selectTabLayout(layout)
            try require(hiddenStrip.tabLayout == layout && hiddenStrip.isControlVisible(.tabs) &&
                        hiddenStrip.hiddenHomeItems == [.bookmarks, .reload],
                        "Choosing a tab position must restore only the hidden tab strip")
        }

        var first = BrowserAppearance()
        first.selectTabLayout(.left)
        try require(first.tabSidebarWidth == 240 && first.usesFullHeightPage && first.docksMusicIsland && first.fillsWindow,
                    "The first left layout should dock everything at 240 points without page margins")
        sidebar.appearance.tabSidebarWidth = 176
        sidebar.appearance.moveMusicIslandWithTabs = false
        sidebar.appearance.selectTabLayout(.left)
        try require(sidebar.appearance.usesFullHeightPage && sidebar.appearance.docksMusicIsland &&
                    sidebar.appearance.tabSidebarWidth == 240, "The first left preset should ignore right-side changes")
        let glass = SidebarStyle(material: .liquid, intensity: 75, autoHide: true, revealDelay: 100, hideDelay: 650)
        sidebar.appearance.sidebar = glass
        sidebar.appearance.fillWindow = true
        sidebar.appearance.tabSidebarWidth = 272
        sidebar.appearance.moveAddressBarWithTabs = false
        sidebar.appearance.selectTabLayout(.icons)
        try require(!sidebar.appearance.fillsWindow && !sidebar.appearance.floatsSidebar, "Icon tabs should keep their own margins")
        model.updatePreferences(sidebar)
        var restored = try await store.execute(["op": "snapshot"]).preferences.appearance
        restored.selectTabLayout(.right)
        try require(restored.sidebar == SidebarStyle() && restored.tabSidebarWidth == 176 && !restored.moveMusicIslandWithTabs && restored.docksMusicIsland && restored.docksAddressBar &&
                    restored.docksToolbarButtons && restored.usesFullHeightPage && !restored.fullHeightPage && restored.fillsWindow,
                    "The original right sidebar must survive migration and a store round trip")
        restored.selectTabLayout(.left)
        try require(restored.sidebar == glass && restored.floatsSidebar && restored.tabSidebarWidth == 272 && restored.docksMusicIsland && !restored.moveAddressBarWithTabs && restored.docksAddressBar &&
                    restored.docksToolbarButtons && restored.fullHeightPage && restored.fillsWindow,
                    "The left sidebar must restore its own width, controls and margins")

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
        try require(HomeBackground.presets == [.aer, .opal, .frost] &&
                    HomeBackground.selected(in: Preferences()) == .aer, "The default should follow the app icon")
        var discontinued = Preferences()
        discontinued.appearance.brandWallpaper = "glass"
        try require(HomeBackground.selected(in: discontinued) == .aer,
                    "Profiles with the glass preset should open on the subtle bird")
        for legacy in [HomeBackground.polarNight, .satinRibbon, .pearl] {
            legacy.select(in: &options)
            try require(HomeBackground.selected(in: options) == .frost, "Retired winter art should use Snowflake")
        }
        discontinued.appearance.brandWallpaper = "dayCycle"
        try require(HomeBackground.selected(in: discontinued) == .aer, "Retired video preview must resolve to a built-in wallpaper")
        for wallpaper in HomeBackground.presets {
            wallpaper.select(in: &options)
            model.updatePreferences(options)
            let restored = try await store.execute(["op": "snapshot"]).preferences
            try require(HomeBackground.selected(in: restored) == wallpaper &&
                        restored.appearance.winterWallpaper == nil &&
                        wallpaper.colorScheme(for: restored.appearance.homeColors, at: 0.5) == nil,
                        "Brand wallpapers should supersede seasonal art and preserve contrast")
        }
        HomeBackground.none.select(in: &options)
        try require(options.appearance.brandWallpaper == nil, "Plain must clear the bird wallpaper")
        try require(HomeBackground.selected(in: options) == .aer && options.appearance.winterWallpaper == nil,
                    "Legacy Plain should resolve to Automatic")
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
        try verifyBirdWallpapers()
        try await verifyWallpaperControls()
        print("PASS: original HEX, rendered solid and gradient, color math, legacy and SQLite persistence, 24 isolated contrast drafts and exact commit")

        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              bitmap.pixelsWide == 8 else {
            throw TestFailure(description: "Cannot make an image fixture")
        }
        for y in 0..<8 { for x in 0..<8 { bitmap.setColor(NSColor(deviceRed: 1, green: 1, blue: 1, alpha: 1), atX: x, y: y) } }
        guard let white = bitmap.cgImage else { throw TestFailure(description: "Cannot make a light fixture") }
        let square = CGRect(x: 0, y: 0, width: 800, height: 800)
        let brightPhoto = HomePhotoContrast(NSImage(cgImage: white, size: .zero)).sample(square, in: square.size)
        try require(brightPhoto.usesDarkControls, "A light photo needs dark controls")
        for y in 0..<8 { for x in 0..<8 { bitmap.setColor(NSColor(deviceRed: 0, green: 0, blue: 0, alpha: 1), atX: x, y: y) } }
        guard let black = bitmap.cgImage else { throw TestFailure(description: "Cannot make a dark fixture") }
        let darkPhoto = HomePhotoContrast(NSImage(cgImage: black, size: .zero)).sample(square, in: square.size)
        try require(!darkPhoto.usesDarkControls, "A dark photo needs light controls")
        // The sky and right edge are bright. The center and left rail are dark.
        for y in 0..<8 { for x in 0..<8 where y == 0 || x >= 6 { bitmap.setColor(NSColor(deviceRed: 1, green: 1, blue: 1, alpha: 1), atX: x, y: y) } }
        guard let splitPhoto = bitmap.cgImage else { throw TestFailure(description: "Cannot render split photo") }
        let contrast = HomePhotoContrast(NSImage(cgImage: splitPhoto, size: .zero))
        let left = contrast.sample(CGRect(x: 0, y: 0, width: 180, height: 800), in: square.size)
        let right = contrast.sample(CGRect(x: 620, y: 0, width: 180, height: 800), in: square.size)
        let top = contrast.sample(CGRect(x: 0, y: 0, width: 800, height: 75), in: square.size)
        let cropped = contrast.sample(CGRect(x: 300, y: 0, width: 100, height: 800), in: CGSize(width: 400, height: 800))
        try require(!left.usesDarkControls && right.usesDarkControls && top.usesDarkControls && !cropped.usesDarkControls,
                    "Visible left, right and top regions must select their own ink after center cropping: \(left), \(right), \(top), \(cropped)")
        let zoomedTop = contrast.sample(CGRect(x: 0, y: 0, width: 800, height: 75), in: square.size, zoom: 200)
        try require(!zoomedTop.usesDarkControls, "At 200% the bright sky must be outside the toolbar crop")
        func edgeBrightness(_ zoom: Int) throws -> CGFloat {
            let photo = HomeBackgroundView(background: .custom, palette: AerPalette(.light), dark: false,
                                           customImage: NSImage(cgImage: splitPhoto, size: .zero), zoom: zoom)
            guard let image = ImageRenderer(content: photo.frame(width: 100, height: 100)).cgImage,
                  let edge = NSBitmapImageRep(cgImage: image).colorAt(x: 85, y: 50)?.usingColorSpace(.sRGB) else {
                throw TestFailure(description: "Cannot sample the zoomed photo")
            }
            return edge.brightnessComponent
        }
        try require(try edgeBrightness(100) > 0.85 && edgeBrightness(200) < 0.2,
                    "The centered crop must move the photo's white edge off screen")
        let backing = left.tintOpacity(transmission: 1, liquid: false)
        try require(backing > darkPhoto.tintOpacity(transmission: 1, liquid: false) &&
                    backing > left.tintOpacity(transmission: 1, liquid: true) &&
                    backing < left.tintOpacity(transmission: 0.5, liquid: false) &&
                    left.tintOpacity(transmission: 0, liquid: true) == 1,
                    "Adaptive tint must respect detail, material, glass strength and opaque settings")
        try require(left.headerOpacity(transmission: 1) > backing &&
                    darkPhoto.headerOpacity(transmission: 1) == darkPhoto.tintOpacity(transmission: 1, liquid: false) &&
                    left.headerOpacity(transmission: 0) == 1,
                    "Only textured photos need additional contrast behind exposed toolbar icons")
        print("PASS: independent photo contrast for header, sidebars, crop and glass strength")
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
        var photo = selected
        try require(photo.zoom == 100)
        try photo.setZoom(75)
        try require(photo.zoom == 100)
        try model.setHomeWallpaperZoom(145, for: photo.url)
        try require(model.selectedHomeWallpaper?.zoom == 145)
        try require(try Data(contentsOf: copy) == before, "Zoom must leave JPEG pixels untouched")
        try require(HomeWallpaper.load(directory: store.homeWallpapersDirectory, legacy: nil)
            .first(where: { $0.id == photo.id })?.zoom == 145, "Photo zoom must survive library reload")
        let bad = folder.appendingPathComponent("bad.png")
        try Data("not an image".utf8).write(to: bad)
        do { try model.importHomeImage(bad); throw TestFailure(description: "Invalid image was accepted") }
        catch is TestFailure { throw TestFailure(description: "Invalid image was accepted") }
        catch { }
        try require(try Data(contentsOf: copy) == before, "A failed import must keep the previous image")

        let gif = folder.appendingPathComponent("motion.gif")
        try writeGIF(gif, delays: [0.12, 0.34, 0.18])
        try await model.importHomeVideo(gif)
        guard let animated = model.selectedHomeWallpaper, let movie = animated.videoURL else {
            throw TestFailure(description: "Animated GIF must import as a looping movie")
        }
        let duration = try await AVURLAsset(url: movie).load(.duration)
        try require(abs(duration.seconds - 0.64) < 0.005, "GIF frame delays must survive import")
        try model.removeHomeWallpaper(animated.id)
        try require(!FileManager.default.fileExists(atPath: movie.path))
        try writeGIF(gif, delays: [0.1])
        try await model.importHomeVideo(gif)
        guard let still = model.selectedHomeWallpaper, still.videoURL == nil, still.url != copy else {
            throw TestFailure(description: "A single frame GIF must stay a still photo")
        }
        try model.removeHomeWallpaper(still.id)
        let change = Task { @MainActor in model.selectHomeBackground(.frost) }
        try await model.importHomeVideo(gif)
        await change.value
        try require(HomeBackground.selected(in: model.homePreferences) == .frost,
                    "Importing a single frame GIF must respect a newer wallpaper choice")
        guard let added = model.homeWallpapers.last, added.url != copy else {
            throw TestFailure(description: "The GIF should still enter the gallery")
        }
        try model.removeHomeWallpaper(added.id)
        try model.selectHomeWallpaper(photo.id)
        print("PASS: animated GIF timing, poster cleanup and single frame GIF")
        for (ext, type) in [("mp4", AVFileType.mp4), ("mov", AVFileType.mov)] {
            try await verifyVideoImport(model, movie: folder.appendingPathComponent("loop." + ext), type: type, store: store)
            try require(model.selectedHomeWallpaper?.url == copy, "Removing a movie must restore the earlier photo")
        }
        print("PASS: MP4 and MOV import, poster, silent loop, pause, failed import and cleanup")

        model.pages = [PageRecord(id: "one", title: "One", url: "https://one.example/"),
                       PageRecord(id: "two", title: "Two", url: "https://two.example/"),
                       PageRecord(id: "home", title: "", url: "")]
        model.activeID = "one"
        guard let one = model.webView(for: "one") else { throw TestFailure(description: "Missing first page") }
        one.loadHTMLString("<meta name='theme-color' content='#e04020'><body>One</body>", baseURL: URL(string: "https://one.example/"))
        try await waitFor { model.pageThemeColor?.usingColorSpace(.sRGB)?.redComponent ?? 0 > 0.8 }
        try verifyTopGlass()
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

    private static func writeGIF(_ url: URL, delays: [Double]) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "com.compuserve.gif" as CFString, delays.count, nil),
              let context = CGContext(data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 512,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw TestFailure(description: "Could not create a GIF fixture") }
        for (index, delay) in delays.enumerated() {
            context.setFillColor(red: index == 0 ? 1 : 0, green: index == 1 ? 1 : 0, blue: index == 2 ? 1 : 0, alpha: 1)
            context.fill(CGRect(x: 32, y: 32, width: 64, height: 64))
            guard let image = context.makeImage() else { throw TestFailure(description: "Could not create a GIF fixture") }
            CGImageDestinationAddImage(destination, image, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]] as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else { throw TestFailure(description: "Could not create a GIF fixture") }
    }

    @MainActor private static func verifyVideoImport(_ model: BrowserModel, movie: URL, type: AVFileType, store: CoreStore) async throws {
        let writer = try AVAssetWriter(outputURL: movie, fileType: type)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 128, AVVideoHeightKey: 128
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 128, kCVPixelBufferHeightKey as String: 128
        ])
        try require(writer.canAdd(input))
        writer.add(input)
        try require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for i in 0..<4 {
            try await waitFor("Movie writer must accept frames") { input.isReadyForMoreMediaData }
            var frame: CVPixelBuffer?
            guard let pool = adaptor.pixelBufferPool,
                  CVPixelBufferPoolCreatePixelBuffer(nil, pool, &frame) == kCVReturnSuccess, let frame else {
                throw TestFailure(description: "Missing wallpaper video buffer")
            }
            CVPixelBufferLockBaseAddress(frame, [])
            if let base = CVPixelBufferGetBaseAddress(frame) {
                memset(base, 60 * Int32(i + 1), CVPixelBufferGetBytesPerRow(frame) * 128)
            }
            CVPixelBufferUnlockBaseAddress(frame, [])
            try require(adaptor.append(frame, withPresentationTime: CMTime(value: Int64(i), timescale: 4)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        try require(writer.status == .completed)
        // Simulate removing a wallpaper in 1.3.4, which deletes only the JPEG.
        let rollback = movie.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        let poster = rollback.appendingPathComponent(UUID().uuidString).appendingPathExtension("jpg")
        let orphan = try await HomeVideoImport.save(from: movie, to: poster)
        let unrelated = rollback.appendingPathComponent(UUID().uuidString).appendingPathExtension(movie.pathExtension)
        try FileManager.default.copyItem(at: orphan, to: unrelated)
        try FileManager.default.removeItem(at: poster)
        _ = HomeWallpaper.load(directory: rollback, legacy: nil)
        try require(!FileManager.default.fileExists(atPath: orphan.path) &&
                    FileManager.default.fileExists(atPath: unrelated.path) && FileManager.default.fileExists(atPath: movie.path),
                    "Only the owned movie for the deleted poster should be removed")
        try await model.importHomeVideo(movie)
        try FileManager.default.removeItem(at: movie)
        let saved = try await store.execute(["op": "snapshot"]).preferences
        let library = HomeWallpaper.load(directory: store.homeWallpapersDirectory, legacy: nil)
        guard let selected = library.first(where: { $0.id == saved.appearance.homeWallpaperID }),
              let local = selected.videoURL else { throw TestFailure(description: "Video did not survive library reload") }
        try require(local != movie && FileManager.default.fileExists(atPath: local.path) && model.customHomeImage != nil &&
                    selected.thumbnail.size.width > 0 && HomeBackground.selected(in: saved) == .custom,
                    "The library must keep an independent movie, poster and selection")
        var video = selected
        try require(video.zoom == 100, "Imported video must start at its own default zoom")
        try video.setZoom(230)
        let reloaded = HomeWallpaper.load(directory: store.homeWallpapersDirectory, legacy: nil)
        try require(reloaded.first(where: { $0.id == selected.id })?.zoom == 200 &&
                    reloaded.first(where: { $0.videoURL == nil })?.zoom == 145,
                    "Reload must preserve independent zoom for photos and movies")
        try await verifyVideoPlayback(local, poster: model.customHomeImage)
        let beforeImport = model.homeWallpapers.map(\.id)
        let playing = model.selectedHomeWallpaper?.videoURL
        try require(playing?.standardizedFileURL == local.standardizedFileURL, "The reloaded video must match the selected file")
        try Data("invalid".utf8).write(to: movie)
        do { try await model.importHomeVideo(movie); throw TestFailure(description: "Invalid video accepted") }
        catch is TestFailure { throw TestFailure(description: "Invalid video accepted") }
        catch {}
        try require(model.selectedHomeWallpaper?.videoURL == playing && model.homeWallpapers.map(\.id) == beforeImport,
                    "A failed import must preserve the active wallpaper")
        try model.removeHomeWallpaper(selected.id)
        try require(!FileManager.default.fileExists(atPath: local.path) && !FileManager.default.fileExists(atPath: selected.url.path),
                    "Removing video wallpaper must also remove its poster")
    }

    @MainActor private static func verifyTopGlass() throws {
        let liquid = AerGlass(strength: 1, frosted: false)
        let clear = liquid.toolbarMaterialOpacity(wallpaperTransparency: 100)
        try require(clear > 0 && clear < liquid.toolbarMaterialOpacity(wallpaperTransparency: 0) &&
                    clear < AerGlass(strength: 0.5, frosted: false).toolbarMaterialOpacity(wallpaperTransparency: 100) &&
                    AerGlass(strength: 1, frosted: true).toolbarMaterialOpacity(wallpaperTransparency: 100) == 1,
                    "Both sliders should thin Liquid Glass while preserving Frosted Glass")
        let viewport = NSView()
        let web = WKWebView(frame: .zero, configuration: {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            return config
        }())
        viewport.addSubview(web)
        web.autoresizingMask = [.width, .height]
        let host = GlassPageHost(page: viewport)
        let parent = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 560))
        parent.addSubview(host)
        for (strength, adaptive, soften) in [(1.0, false, true), (0.25, false, true), (1, true, true), (1, false, true), (0.48, true, true),
                                             (1, true, false), (1, false, false), (0, true, true), (1, false, true)] {
            let mode = TopGlass(header: 94, transmission: strength, adaptive: adaptive, soften: soften, animates: strength == 1)
            let expected: CGFloat = strength > 0 && soften ? 94 : 0
            let previous = host.glass
            try require(mode.extensionHeight == expected, "Switching adaptive glass must keep the host height stable")
            host.glass = mode
            host.frame = NSRect(x: 0, y: 0, width: 800, height: 466 + mode.extensionHeight)
            host.layoutSubtreeIfNeeded()
            try require(web.superview === viewport && web.frame == NSRect(x: 0, y: 0, width: 800, height: 466),
                        "Glass changes must preserve the native document and its viewport")
            guard let replica = viewport.superview?.layer as? CAReplicatorLayer else {
                throw TestFailure(description: "Missing page compositor")
            }
            if expected > 0 {
                guard let mask = host.layer?.mask as? CAGradientLayer,
                      let stops = mask.locations, let colors = mask.colors as? [CGColor],
                      colors.count == stops.count,
                      let opaque = colors.firstIndex(where: { $0.alpha == 1 }) else {
                    throw TestFailure(description: "Missing glass fade")
                }
                let visible = expected - CGFloat(stops[0].doubleValue) * host.bounds.height
                try require(abs(visible - (adaptive ? 94 : 32)) < 0.01, "Only adaptive glass should span the header")
                let transitions = mode.animates && previous.extensionHeight > 0 && previous.adaptive != adaptive
                for key in ["locations", "colors"] {
                    try require((mask.animation(forKey: key) != nil) == transitions, "Unexpected glass animation for \(key)")
                }
                try require(CGFloat(stops[opaque].doubleValue) * host.bounds.height <= expected - 4 &&
                            colors[opaque...].allSatisfy { $0.alpha == 1 },
                            "Both glass modes must reach full opacity before the seam")
                if !adaptive {
                    try require(colors.first?.alpha == 0, "Local reflection must fade out below the toolbar")
                }
                let transform = replica.instanceTransform
                let midX = viewport.frame.midX
                try require(abs(transform.m11 * midX + transform.m41 - midX) < 0.01 &&
                            transform.m11 * 15 + transform.m41 <= 0 &&
                            transform.m11 * (viewport.frame.width - 15) + transform.m41 >= viewport.frame.width,
                            "Keep the reflection centered and both scrollbar gutters outside the header")
                let edge = viewport.frame.maxY
                try require(replica.instanceCount == 2 && transform.m22 < 0 &&
                            abs(transform.m22 * edge + transform.m42 - edge) < 0.01,
                            "The reflected page must meet the top edge without a gap")
            } else {
                try require(replica.instanceCount == 1, "No reflection without glass or edge smoothing")
            }
            try require(host.hitTest(NSPoint(x: 10, y: 480)) == nil, "Reflections must pass clicks to the toolbar")
            try require((host.layer?.mask != nil) == (strength > 0 && soften), "No seam mask with glass or smoothing off")
        }
    }

    @MainActor private static func verifyVideoPlayback(_ url: URL, poster: NSImage?) async throws {
        let host = NSHostingView(rootView: HomeBackgroundView(background: .custom, palette: AerPalette(.light),
                                                              dark: false, customImage: poster, videoURL: url))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 160, height: 100),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.center()
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        @MainActor func layer(in view: NSView) -> AVPlayerLayer? {
            if let layer = view.layer as? AVPlayerLayer { return layer }
            for child in view.subviews { if let result = layer(in: child) { return result } }
            return nil
        }
        try await waitFor("Video wallpaper must render a frame") { layer(in: host)?.isReadyForDisplay == true }
        guard let player = layer(in: host)?.player, let item = player.currentItem else {
            throw TestFailure(description: "Missing wallpaper player")
        }
        try require(player.isMuted && !player.preventsDisplaySleepDuringVideoPlayback)
        host.rootView = HomeBackgroundView(background: .custom, palette: AerPalette(.light), dark: false,
                                           customImage: poster, videoURL: url, zoom: 175)
        host.layoutSubtreeIfNeeded()
        try await waitFor("The wallpaper must loop") { player.currentItem !== item && player.rate > 0 }
        try require(layer(in: host)?.player === player, "Zoom must retain the live player")
        window.orderOut(nil)
        try await waitFor("The hidden wallpaper must pause") { player.rate == 0 }
    }

    private final class PickerModel: ObservableObject {
        @Published var artwork = WallpaperArtwork(selection: "bird-pearl", onRight: nil)
    }

    private struct PickerFixture: View {
        @ObservedObject var model: PickerModel
        let individual: Bool

        var body: some View {
            WallpaperBirdPicker(animated: false, individual: individual ? $model.artwork : nil)
        }
    }

    @MainActor private static func verifyWallpaperControls() async throws {
        let suite = "dev.aer.wallpaper-picker." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw TestFailure(description: "Cannot isolate wallpaper picker")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = PickerModel()
        let host = NSHostingView(rootView: PickerFixture(model: model, individual: false)
            .frame(width: 620, height: 60).defaultAppStorage(defaults))
        let window = NSWindow(contentRect: NSRect(x: 80, y: 90, width: 620, height: 60),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await Task.sleep(for: .milliseconds(200))

        func click(_ x: CGFloat) async throws {
            let point = host.convert(NSPoint(x: x, y: host.bounds.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) else {
                    throw TestFailure(description: "Cannot click wallpaper control")
                }
                NSApp.postEvent(event, atStart: false)
            }
            try await Task.sleep(for: .milliseconds(100))
        }

        // Current bird, palette and automatic side must all be idempotent.
        for x: CGFloat in [20, 137, 271] {
            try await click(x)
            try require((defaults.string(forKey: AppBrand.wallpaperKey) ?? "").isEmpty &&
                        defaults.object(forKey: AppBrand.wallpaperRightKey) == nil,
                        "Reselecting a visible choice must preserve automatic settings")
        }
        try await click(305)
        try require(defaults.bool(forKey: AppBrand.wallpaperRightKey), "Right side must be explicit")
        try await click(344)
        try require(defaults.object(forKey: AppBrand.wallpaperRightKey) == nil,
                    "Reset must restore the automatic side")
        try await click(58)
        try require(defaults.string(forKey: AppBrand.wallpaperKey) == "swallow-pearl",
                    "Changing the silhouette must still customize the wallpaper")
        try await click(169)
        try require(defaults.string(forKey: AppBrand.wallpaperKey) == "swallow-polar",
                    "Changing the palette must retain the custom silhouette")

        host.rootView = PickerFixture(model: model, individual: true)
            .frame(width: 620, height: 60).defaultAppStorage(defaults)
        try await Task.sleep(for: .milliseconds(200))
        try await click(305)
        try await click(58)
        try await click(232)
        let local = model.artwork
        try require(local == WallpaperArtwork(selection: "swallow-silver", onRight: true),
                    "Individual picker wrote \(local) instead of swallow-silver on the right")
        try require(defaults.string(forKey: AppBrand.wallpaperKey) == "swallow-polar" &&
                    defaults.object(forKey: AppBrand.wallpaperRightKey) == nil,
                    "Individual edits must leave both shared preferences unchanged")
    }

    @MainActor private static func verifyBirdWallpapers() throws {
        let suite = "dev.aer.wallpapers." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw TestFailure(description: "Cannot isolate wallpaper icon choice")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = AppBrand(bird: .swallow, palette: .polar)
        let custom = AppBrand(bird: .dive, palette: .sunset)
        try require(AppBrand.wallpaper("", icon: original.name) == original &&
                    AppBrand.wallpaper(custom.name, icon: original.name) == custom,
                    "A custom bird must be independent of the app icon")
        try require(!AppBrand().isOnRight(nil) && original.isOnRight(nil) && custom.isOnRight(nil),
                    "Unconfigured wallpapers should retain their original corner")
        for right in [false, true] {
            defaults.set(right, forKey: AppBrand.wallpaperRightKey)
            for bird in AppBrand.Bird.allCases {
                defaults.set(AppBrand(bird: bird).name, forKey: AppBrand.wallpaperKey)
                let wallpaper = HomeBackgroundView(background: .opal, palette: AerPalette(.dark), dark: true)
                    .frame(width: 356, height: 230).defaultAppStorage(defaults)
                guard let image = ImageRenderer(content: wallpaper).cgImage else {
                    throw TestFailure(description: "Could not render positioned bird")
                }
                let bitmap = NSBitmapImageRep(cgImage: image)
                var leftPixels = 0
                var rightPixels = 0
                for y in stride(from: 100, to: 230, by: 4) {
                    for x in stride(from: 0, to: 356, by: 4) {
                        guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                              pixel.brightnessComponent > 0.6 else { continue }
                        if x < 178 { leftPixels += 1 } else { rightPixels += 1 }
                    }
                }
                try require(right ? (leftPixels == 0 && rightPixels > 30) : (rightPixels == 0 && leftPixels > 30),
                            "Every bird must stay on the selected side")
            }
        }
        // An automatic side must not fall through to the explicit shared side.
        func pixels(_ artwork: WallpaperArtwork?) throws -> Data {
            let surface = HomeBackgroundView(background: .frost, palette: AerPalette(.light),
                                             dark: false, artwork: artwork)
                .frame(width: 356, height: 230).defaultAppStorage(defaults)
            guard let image = ImageRenderer(content: surface).cgImage,
                  let bytes = image.dataProvider?.data else { throw TestFailure(description: "Missing wallpaper pixels") }
            return bytes as Data
        }
        let local = WallpaperArtwork(selection: "dive-silver", onRight: nil)
        defaults.set(false, forKey: AppBrand.wallpaperRightKey)
        let individual = try pixels(local)
        try require(try pixels(nil) != individual, "Individual silver artwork must override the shared bird")
        defaults.set(local.selection, forKey: AppBrand.wallpaperKey)
        defaults.set(true, forKey: AppBrand.wallpaperRightKey)
        try require(try pixels(nil) == individual, "Individual artwork must render silver on the automatic side")
        defaults.removeObject(forKey: AppBrand.wallpaperKey)
        defaults.removeObject(forKey: AppBrand.wallpaperRightKey)
        for palette in AppBrand.Palette.allCases {
            let choices: [HomeBackground] = palette == .silver ? [.opal] : [.aer, .opal, .frost]
            try require(HomeBackground.presets(for: palette) == choices, "Silver only supports its monochrome gradient")
            for style in HomeBackground.presets {
                try require(style.displayed(for: palette) == (palette == .silver ? .opal : style),
                            "Silver must render the middle style without changing saved preferences")
            }
            try require(HomeBackground.custom.displayed(for: palette) == .custom, "Keep personal photos")
        }
        for type in HomeBackground.presets + [.dune, .solid, .gradient, .custom] {
            for dark in [false, true] {
                for transmission in [0.0, 0.5, 1.0] {
                    let surface = HomeBackgroundView(background: type, palette: AerPalette(dark ? .dark : .light),
                                                     dark: dark, windowTransmission: transmission)
                        .frame(width: 160, height: 100).defaultAppStorage(defaults)
                    guard let image = ImageRenderer(content: surface).cgImage,
                          let center = NSBitmapImageRep(cgImage: image).colorAt(x: 80, y: 50) else {
                        throw TestFailure(description: "Cannot sample the home window tint")
                    }
                    let maximum: Double
                    if type == .custom { maximum = 0.08 }
                    else if type.isBrand { maximum = dark ? 0.65 : 0.74 }
                    else { maximum = dark ? 0.40 : 0.46 }
                    try require(abs(Double(center.alphaComponent) - (1 - transmission * maximum)) < 0.01,
                                "Wallpaper transparency must follow the slider (\(type), \(transmission))")
                }
            }
        }
        // Composite over representative window glass so fully opaque ink cannot hide a contrast loss.
        for dark in [false, true] {
            for palette in AppBrand.Palette.allCases {
                defaults.set(AppBrand(bird: .bird, palette: palette).name, forKey: AppBrand.wallpaperKey)
                for style in HomeBackground.presets(for: palette) where style != .opal || palette == .silver {
                    let view = HomeBackgroundView(background: style, palette: AerPalette(dark ? .dark : .light),
                                                  dark: dark, fixedBirdOnRight: true, windowTransmission: 1)
                        .frame(width: 712, height: 459)
                        .background(Color(hex: dark ? 0x293348 : 0xD4D9DF)).defaultAppStorage(defaults)
                    guard let image = ImageRenderer(content: view).cgImage else {
                        throw TestFailure(description: "Cannot render wallpaper on glass")
                    }
                    let bitmap = NSBitmapImageRep(cgImage: image)
                    func luma(_ x: Int, _ y: Int) throws -> CGFloat {
                        guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else {
                            throw TestFailure(description: "Missing wallpaper sample")
                        }
                        return 0.213 * c.redComponent + 0.715 * c.greenComponent + 0.072 * c.blueComponent
                    }
                    let paper = try luma(300, 200)
                    let feather = try luma(585, 319)
                    let mark = try luma(506, 275)
                    try require(abs(feather - paper) > 0.10 && abs(mark - paper) > 0.10,
                                "Low contrast on glass: \(palette), \(style), dark=\(dark), \(feather), \(mark), \(paper)")
                }
            }
        }
        defaults.set(AppBrand(bird: .bird, palette: .pearl).name, forKey: AppBrand.wallpaperKey)
        for transmission in [0.0, 0.5, 1.0] {
            let view = HomeBackgroundView(background: .opal, palette: AerPalette(.light), dark: false,
                                          windowTransmission: transmission)
                .frame(width: 356, height: 230).defaultAppStorage(defaults)
            guard let image = ImageRenderer(content: view).cgImage else {
                throw TestFailure(description: "Cannot render Pearl on glass")
            }
            let bitmap = NSBitmapImageRep(cgImage: image)
            guard let paper = bitmap.colorAt(x: 178, y: 115)?.usingColorSpace(.sRGB),
                  let feather = bitmap.colorAt(x: 25, y: 198)?.usingColorSpace(.sRGB) else {
                throw TestFailure(description: "Missing Pearl pixels")
            }
            try require(paper.saturationComponent < 0.05 && paper.brightnessComponent < 0.94,
                        "Pearl needs a neutral light background without bright white glare: \(paper)")
            try require(feather.alphaComponent > 0.99 && feather.saturationComponent > 0.23,
                        "Pearl must keep its color as the paper fades: \(feather)")
        }
        defaults.set(AppBrand(bird: .bird, palette: .silver).name, forKey: AppBrand.wallpaperKey)
        for dark in [false, true] {
            for paper in [Color.white, Color.black] {
                let view = HomeBackgroundView(background: .opal, palette: AerPalette(dark ? .dark : .light),
                                              dark: dark, fixedBirdOnRight: true, windowTransmission: 1)
                    .frame(width: 712, height: 459).background(paper).defaultAppStorage(defaults)
                guard let image = ImageRenderer(content: view).cgImage else {
                    throw TestFailure(description: "Could not render Silver on glass")
                }
                let bitmap = NSBitmapImageRep(cgImage: image)
                // At unit scale, sample the eye, adjacent plumage and untouched background.
                guard let eye = bitmap.colorAt(x: 561, y: 319)?.usingColorSpace(.sRGB),
                      let feather = bitmap.colorAt(x: 585, y: 319)?.usingColorSpace(.sRGB),
                      let background = bitmap.colorAt(x: 300, y: 200)?.usingColorSpace(.sRGB) else {
                    throw TestFailure(description: "Cannot sample the Silver eye")
                }
                try require(abs(eye.redComponent - background.redComponent) < 0.02 &&
                            abs(eye.redComponent - feather.redComponent) > 0.04,
                            "The Silver eye must show the wallpaper and stay distinct from the bird: \(eye), \(feather)")
            }
        }
        defaults.removeObject(forKey: AppBrand.wallpaperKey)
        for type in HomeBackground.presets {
            for dark in [false, true] {
                var silhouettes = Set<Data>()
                for palette in AppBrand.Palette.allCases {
                    for bird in AppBrand.Bird.allCases {
                        defaults.set(AppBrand(bird: bird, palette: palette).name, forKey: AppBrand.key)
                        let wallpaper = HomeBackgroundView(background: type, palette: AerPalette(dark ? .dark : .light), dark: dark)
                            .frame(width: 356, height: 230).defaultAppStorage(defaults)
                        guard let image = ImageRenderer(content: wallpaper).cgImage else {
                            throw TestFailure(description: "Could not render bird wallpaper")
                        }
                        let bitmap = NSBitmapImageRep(cgImage: image)
                        guard let png = bitmap.representation(using: .png, properties: [:]),
                              let center = bitmap.colorAt(x: 178, y: 115)?.usingColorSpace(.sRGB) else {
                            throw TestFailure(description: "Missing wallpaper pixels")
                        }
                        try require((center.redComponent < 0.5) == dark,
                                    "All bird wallpapers should darken behind search")
                        if type.displayed(for: palette) == .opal && dark && bird == .bird {
                            guard let feather = bitmap.colorAt(x: 25, y: 198)?.usingColorSpace(.sRGB) else {
                                throw TestFailure(description: "Missing bird pixels")
                            }
                            let silver = palette == .silver
                            try require(feather.brightnessComponent > 0.7 &&
                                        (silver ? feather.saturationComponent < 0.02 : feather.saturationComponent > 0.08),
                                        "The bird should retain its bright gradient on dark wallpaper")
                        }
                        if type == .aer && palette == .pearl && bird == .bird {
                            guard let feather = bitmap.colorAt(x: 25, y: 198)?.usingColorSpace(.sRGB) else {
                                throw TestFailure(description: "Missing subtle bird")
                            }
                            let difference = abs(feather.redComponent - center.redComponent)
                            let range: ClosedRange<CGFloat> = dark ? 0.21...0.34 : 0.08...0.17
                            try require(range.contains(difference) && feather.saturationComponent < 0.1, "Neutral silhouette contrast (dark \(dark)): \(feather) on \(center)")
                        }
                        silhouettes.insert(png)
                    }
                }
                try require(silhouettes.count == AppBrand.Bird.allCases.count * AppBrand.Palette.allCases.count,
                            "Every icon must produce its own wallpaper")
            }
        }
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

    @MainActor private static func waitFor(_ message: String = "Page color did not follow the active document", _ condition: () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw TestFailure(description: message)
    }
}
