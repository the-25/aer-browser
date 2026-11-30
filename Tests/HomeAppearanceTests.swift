import AppKit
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

    @MainActor private static func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw TestFailure(description: "Page color did not follow the active document")
    }
}
