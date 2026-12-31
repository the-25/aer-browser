import AppKit
import Combine
import ScreenCaptureKit
import SwiftUI
import WebKit

@MainActor private final class SearchLoadingHost: NSHostingView<BrowserRootView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor private final class SearchLoadingWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    var mouseEvents = 0
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown || event.type == .leftMouseUp { mouseEvents += 1 }
        super.sendEvent(event)
    }
}

/// Removing BrowserRootView's loading binding, replacing the persistent address
/// field, or covering the contracted Search target must fail this native test.
@main enum SearchLoadingTests {
    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    guard CommandLine.arguments.count > 1, let port = Int(CommandLine.arguments[1]),
                          let base = URL(string: "http://127.0.0.1:\(port)") else {
                        throw TestFailure(description: "Expected isolated loopback fixture port")
                    }
                    #if AER_MUSIC_TESTING
                    try await verifyPocketFiles()
                    #endif
                    try await verify(base: base)
                    #if AER_MUSIC_TESTING
                    try await verifyMusicServices()
                    #endif
                    print("PASS: Search owns loading feedback; contraction, immediate native input, persistent field, stop, completion, failure and tab switching")
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private static func verify(base: URL) async throws {
        try require(SearchSiteLabel.host(for: "https://docs.example.com:8443/a?q=b") == "docs.example.com",
                    "The collapsed search label must show the current host without paths or queries")
        try require(SearchSiteLabel.host(for: "file:///tmp/example") == nil && SearchSiteLabel.host(for: "") == nil,
                    "A blank or non-web page must not show a misleading website label")
        let fixture = try await Fixture()
        defer { fixture.close() }
        let model = fixture.model
        guard let original = field(in: fixture.host) else {
            throw TestFailure(description: "The native address field must be mounted before loading")
        }
        var appearance = model.preferences.appearance
        appearance.interfaceAnimations = true
        appearance.savePower = true
        try require(PageReveal.enabled(appearance, reduceMotion: false, powerLimited: false) &&
                    !PageReveal.enabled(appearance, reduceMotion: true, powerLimited: false) &&
                    !PageReveal.enabled(appearance, reduceMotion: false, powerLimited: true),
                    "Page reveal must respect Reduce Motion and power saving")
        appearance.interfaceAnimations = false
        try require(!PageReveal.enabled(appearance, reduceMotion: false, powerLimited: false),
                    "Disabling interface animation must also disable page reveal")
        let surface = CALayer()
        let incoming = CALayer()
        surface.addSublayer(incoming)
        PageReveal.crossfade(on: surface)
        PageReveal.play(on: incoming)
        guard let blend = surface.animation(forKey: PageReveal.transitionKey) as? CATransition,
              let timing = blend.timingFunction else {
            throw TestFailure(description: "Switches must blend the outgoing and incoming page")
        }
        var first = [Float](repeating: 0, count: 2)
        timing.getControlPoint(at: 1, values: &first)
        try require(blend.type == .fade && (0.15...0.20).contains(blend.duration) && first[1] < first[0] &&
                    incoming.animation(forKey: PageReveal.animationKey) == nil && incoming.opacity == 1,
                    "A high-contrast switch must start gently without a second opacity dip on first paint")
        guard let web = model.webView(for: model.activeID), let layer = web.layer else {
            throw TestFailure(description: "Expected a mounted WebKit layer for page reveal")
        }
        PageReveal.play(on: layer)
        let fade = layer.animation(forKey: PageReveal.animationKey) as? CABasicAnimation
        try require(fade?.keyPath == "opacity" && (fade?.duration ?? 1) < 0.25 &&
                    layer.opacity == 1 && web.alphaValue == 1 && web.window === fixture.window,
                    "Reveal must be brief and keep the original interactive view fully mounted")
        let originalWidth = original.bounds.width
        let originalFont = original.font?.pointSize
        try require(originalWidth > 350 && original.currentEditor() == nil,
                    "Collapsed Search must retain its real expanded native field width without taking focus")

        model.navigate(base.appendingPathComponent("slow-document").appending(queryItems: [.init(name: "case", value: "stop")]))
        try await wait("The real main-document navigation must report loading") { model.loading }
        try require(web === model.webView(for: model.activeID) && layer.animation(forKey: PageReveal.animationKey) == nil,
                    "Starting a replacement navigation must clear the old reveal on the same WebKit view")
        await settle(350)
        guard let cue = probe("search-loading-cue", in: fixture.host) else {
            throw TestFailure(description: "Loading feedback must appear at Search rather than only at the content edge")
        }
        guard let shell = probe("search-shell", in: fixture.host) else {
            throw TestFailure(description: "The actual Search shell must expose its native layout")
        }
        let cueFrame = frame(cue, in: fixture.host)
        let shellFrame = frame(shell, in: fixture.host)
        try require(abs(shellFrame.width - 44) < 1 && abs(shellFrame.height - 36) < 1,
                    "Loading must contract the collapsed Search shell to its small clickable capsule: \(shellFrame)")
        try require(abs(cueFrame.midX - shellFrame.midX) < 1 && abs(cueFrame.midY - shellFrame.midY) < 1 && cueFrame.width <= 22,
                    "The small loading cue must sit inside Search at the toolbar location")
        try require(field(in: fixture.host) === original && abs(original.bounds.width - originalWidth) < 1 && original.font?.pointSize == originalFont,
                    "Loading contraction must retain the full-size native address field and typography")

        let started = ProcessInfo.processInfo.systemUptime
        try await click(at: NSPoint(x: shellFrame.midX, y: shellFrame.midY), fixture: fixture)
        try await wait("Search must open and focus its native field during loading", timeout: 0.15) {
            model.searchExpanded && original.currentEditor() != nil
        }
        try require(ProcessInfo.processInfo.systemUptime - started < 0.25,
                    "Opening and native focus must not wait for the Search movement to finish")
        guard let editor = original.currentEditor() as? NSTextView else {
            throw TestFailure(description: "Expected the native Search editor during expansion")
        }
        editor.insertText("draft during loading", replacementRange: NSRange(location: NSNotFound, length: 0))
        model.progress = 0.65
        await settle(350)
        try require(model.searchText == "draft during loading" && field(in: fixture.host) === original && original.currentEditor() === editor,
                    "Progress changes must preserve the user's draft and native focus")
        guard let expandedShell = probe("search-shell", in: fixture.host),
              let expandedCue = probe("search-loading-cue", in: fixture.host) else {
            throw TestFailure(description: "Expanded Search must retain its small loading cue")
        }
        let expandedFrame = frame(expandedShell, in: fixture.host)
        let expandedCueFrame = frame(expandedCue, in: fixture.host)
        try require(abs(expandedFrame.width - 560) < 1 && abs(expandedFrame.height - 64) < 1 &&
                    abs(expandedCueFrame.midX - expandedFrame.minX - 29.5) < 2,
                    "Expanded Search must keep its real width and use the existing search-icon position")

        model.reloadOrStop()
        try await wait("Stop must clear model loading") { !model.loading }
        await settle(100)
        try require(probe("search-loading-cue", in: fixture.host) == nil && field(in: fixture.host) === original &&
                    original.currentEditor() === editor && model.searchText == "draft during loading",
                    "Stopping must clear the cue without rebuilding, blurring or replacing the draft")
        model.dismissSearch()
        _ = fixture.window.makeFirstResponder(nil)
        try await wait("Stopped collapsed Search must return to its normal usable width", timeout: 1) {
            abs(frame(shell, in: fixture.host).width - 154) < 1
        }

        model.navigate(base.appendingPathComponent("slow-document").appending(queryItems: [.init(name: "case", value: "complete")]))
        try await wait("Completion fixture must start loading") { model.loading }
        await settle(350)
        try require(probe("search-loading-cue", in: fixture.host) != nil, "Every loading document must show the Search cue")
        try await wait("Finished document must clear loading", timeout: 5) { !model.loading }
        await settle(350)
        try require(probe("search-loading-cue", in: fixture.host) == nil && field(in: fixture.host) === original,
                    "Completion must clear loading feedback and retain Search's native field")

        model.navigate(base.appendingPathComponent("slow-document").appending(queryItems: [.init(name: "case", value: "switch")]))
        try await wait("Switch fixture must start loading") { model.loading }
        await settle(350)
        model.activatePage("B")
        try await wait("A settled tab must not inherit the other tab's loading state") { !model.loading }
        await settle(350)
        try require(probe("search-loading-cue", in: fixture.host) == nil && field(in: fixture.host) === original,
                    "Switching to an idle page must clear the cue while retaining the shared native field")
        model.navigate(base.appendingPathComponent("disconnect"))
        try await wait("A failed document must clear loading and report its page error", timeout: 5) { !model.loading && model.pageError != nil }
        await settle(100)
        try require(probe("search-loading-cue", in: fixture.host) == nil,
                    "A failed document must not leave a stale Search loading cue")

        // Published progress is untrusted presentation input. Neither layout
        // nor accessibility percentage conversion may trap on a nonfinite value.
        for progress in [Double.nan, .infinity, -.infinity, -0.5, 1.5] {
            model.progress = progress
            model.loading = true
            await settle(35)
            try require(probe("search-loading-cue", in: fixture.host) != nil && field(in: fixture.host) === original,
                        "Invalid or out-of-range progress must still produce a safe Search loading state")
        }
        model.loading = false
        await settle(350)
        try require(probe("search-loading-cue", in: fixture.host) == nil,
                    "An idle model must remove the cue even when its last progress value was invalid")

        var preferences = model.preferences
        preferences.theme = "light"
        preferences.appearance.animateSearchField = false
        model.updatePreferences(preferences)
        guard let page = model.webView(for: model.activeID) else {
            throw TestFailure(description: "Expected a live WebKit page to check search appearance")
        }
        fixture.window.center()
        fixture.window.orderFrontRegardless()
        // A site's viewport and advertised toolbar color can differ. Expanding
        // Search must keep the same contrast as the collapsed field.
        page.loadHTMLString("""
            <meta name="theme-color" content="#eeeeee">
            <style>html, body { background: #080808; color: #fff; }</style>
            <body>Dark viewport with a light toolbar</body>
            """, baseURL: base)
        try await wait("WebKit must publish the document's light toolbar color") {
            model.pageThemeColor?.usingColorSpace(.sRGB)?.redComponent ?? 0 > 0.9 && !model.loading
        }
        _ = try await page.evaluateJavaScript("document.readyState")
        await settle(250)
        let lightText = NSColor(AerPalette(.light, neutral: true).ink)
        try await wait("The collapsed field must be ready") {
            abs(frame(shell, in: fixture.host).width - 154) < 1
        }
        model.openSearch()
        try await wait("Search must immediately focus the same native field on the themed page", timeout: 0.2) {
            original.currentEditor() != nil && abs(frame(shell, in: fixture.host).width - 560) < 1
        }
        try require(original.textColor == lightText, "Search must open using the current site's light toolbar palette")
        await settle(450)
        try require(original.textColor == lightText && field(in: fixture.host) === original && original.currentEditor() != nil,
                    "The site's palette and native focus must stay stable after Search opens")
        #if AER_BUILD_PREVIEW || AER_MUSIC_TESTING
        try await verifyMusic(fixture, base: base, page: page, original: original)
        #endif
    }

    #if AER_BUILD_PREVIEW || AER_MUSIC_TESTING
    @MainActor private static func verifyPocket(_ fixture: Fixture) async throws {
        let host = fixture.host
        let pocket = fixture.model.islandPocket
        let active = fixture.model.activeID
        func sources(_ view: NSView) -> [NSView] {
            if view is NSDraggingSource && String(describing: type(of: view)) == "Source" { return [view] }
            return view.subviews.flatMap { sources($0) }
        }
        guard let cover = probe("music-cover", in: host) else {
            throw TestFailure(description: "Missing cover beside pocket")
        }
        let rect = frame(cover, in: host)
        try await click(at: CGPoint(x: rect.maxX + 17, y: rect.midY), fixture: fixture)
        await settle(550)
        try require(sources(host).count == 2 && pocket.items.count == 2, "Pocket should reveal both drag sources after switching tabs")
        guard let first = pocket.items.first, let row = sources(host).first else {
            throw TestFailure(description: "Missing drag source")
        }
        let rowFrame = frame(row, in: host)
        try await click(at: CGPoint(x: rowFrame.midX, y: rowFrame.midY), fixture: fixture)
        try await wait("A click must open the pocket preview") { probe("pocket-preview", in: host) != nil }
        await settle(500)
        try require(pocket.items.count == 2 && fixture.model.activeID == active, "Preview changed the tab or lost an item")
        #if AER_MUSIC_TESTING
        func press(_ name: String) async throws {
            guard let control = probe(name, in: host) else { throw TestFailure(description: "Missing " + name) }
            let bounds = frame(control, in: host)
            try await click(at: CGPoint(x: bounds.midX, y: bounds.midY), fixture: fixture)
        }
        let order = pocket.items.map(\.id)
        let defaults = UserDefaults.standard
        let motion = defaults.object(forKey: "island.motion")
        defer { defaults.set(motion, forKey: "island.motion") }
        for animated in [true, false] {
            let previousFile = pocket.items.first?.file
            defaults.set(animated, forKey: "island.motion")
            await settle(120)
            try await press("pocket-edit")
            try await wait("Pencil should open the editor") { probe("editor-plus", in: host) != nil }
            await settle(450)
            try await press("editor-plus")
            try await press("editor-rotate")
            await settle(200)
            try await press("editor-undo")
            try await press("editor-rotate")
            await settle(120)
            try await press(animated ? "editor-done" : "editor-cancel")
            try await wait("Editor must finish rendering and close", timeout: 6) { probe("editor-done", in: host) == nil }
            await settle(180)
            if animated {
                try require(pocket.items.first?.file != first.file && pocket.items.first?.id == first.id,
                            "Done should replace the pocket copy without changing its identity")
            } else {
                try require(pocket.items.first?.file == previousFile, "Cancel should discard pending changes")
            }
            try require(probe("editor-plus", in: host) == nil && probe("pocket-edit", in: host) != nil &&
                        pocket.items.map(\.id) == order && pocket.items.first?.pinned == true &&
                        fixture.model.activeID == active, "Editor must return to the same pinned image and tab")
        }
        pocket.togglePin(first.id)
        print("PASS: pocket image editor returns via Done and Cancel with and without island motion")
        #endif
        pocket.begin(first)
        await settle(500)
        pocket.finish([])
        try await wait("Cancelled drag should close the list and keep both items") {
            sources(host).isEmpty && pocket.items.count == 2
        }
        try await click(at: CGPoint(x: rect.maxX + 17, y: rect.midY), fixture: fixture)
        await settle(550)
        for count in [1, 0] {
            guard let row = sources(host).first else { throw TestFailure(description: "Missing pocket row") }
            let bounds = frame(row, in: host)
            try await click(at: CGPoint(x: bounds.maxX + 48, y: bounds.midY), fixture: fixture)
            await settle(500)
            try require(pocket.items.count == count && fixture.model.activeID == active && !fixture.model.searchExpanded,
                        "Remove must affect only one pocket item without selecting an underlying tab")
        }
        print("PASS: pocket survives tab switch and supports individual removal alongside music")
    }

    @MainActor private static func capture(_ key: String, fixture: Fixture) async throws {
        let host = fixture.host
        if let path = ProcessInfo.processInfo.environment[key], CGPreflightScreenCaptureAccess(),
           let own = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
                .windows.first(where: { $0.windowID == CGWindowID(fixture.window.windowNumber) &&
                    $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier }) {
            let config = SCStreamConfiguration()
            config.width = Int(host.bounds.width)
            config.height = Int(host.bounds.height)
            config.showsCursor = false
            config.ignoreShadowsSingleWindow = true
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(desktopIndependentWindow: own), configuration: config)
            try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
    }

    @MainActor private static func verifyPlayerOcclusion(_ fixture: Fixture) async throws {
        let host = fixture.host
        func bridge(_ view: NSView) -> TabHoverTrackingView? {
            if let tracking = view as? TabHoverTrackingView { return tracking }
            return view.subviews.lazy.compactMap { bridge($0) }.first
        }
        guard let cover = probe("music-cover", in: host),
              let tab = probe("tab-select-C", in: host), let hover = bridge(host) else {
            throw TestFailure(description: "Missing cover, underlying tab or hover monitor")
        }
        let coverFrame = frame(cover, in: host)
        let active = fixture.model.activeID
        try await click(at: CGPoint(x: coverFrame.midX, y: coverFrame.midY), fixture: fixture)
        await settle(450)
        guard let panel = probe("music-panel", in: host) else {
            throw TestFailure(description: "Clicking the album cover should open the music panel")
        }
        try await capture("AER_PLAYER_CAPTURE", fixture: fixture)
        let overlap = frame(tab, in: host).intersection(frame(panel, in: host))
        try require(!overlap.isEmpty, "The player must actually cover another tab in this fixture")
        let point = CGPoint(x: overlap.midX, y: overlap.midY)
        hover.state.move(to: hover.convert(point, from: host))
        await settle(320)
        try require(hover.state.pageID == nil, "A covered tab must not show a hover card above the player")
        try await click(at: point, fixture: fixture)
        await settle(100)
        try require(fixture.model.activeID == active && !fixture.model.searchExpanded,
                    "Player clicks must not open a tab underneath")
        print("PASS: expanded music panel shields underlying tabs from hover and click")
    }

    @MainActor private static func playLocalAudio(_ page: WKWebView, fixture: Fixture) async throws {
        // WebKit can consume the first click just to activate the test window.
        if !fixture.window.isKeyWindow {
            NSApp.activate(ignoringOtherApps: true)
            fixture.window.makeKeyAndOrderFront(nil)
            try await wait("Local player needs an active window") { fixture.window.isKeyWindow }
        }
        let center = NSPoint(x: page.bounds.midX, y: page.bounds.midY)
        try await click(at: page.convert(center, to: fixture.host), fixture: fixture)
    }

    @MainActor private static func verifyNewTabIsland(_ fixture: Fixture, base: URL,
                                                      original: AerTextField) async throws {
        let model = fixture.model
        let source = model.activeID
        let host = fixture.host
        let defaults = UserDefaults.standard
        let visibilityKey = "island.showOnHome"
        for step in 0...100 {
            let phase = IslandHandoff(progress: CGFloat(step) / 100)
            try require(phase.address * phase.title == 0, "The track title and address must never overlap")
        }
        let contact = IslandHandoff(progress: 0.1)
        try require(contact.shell > 0 && contact.shell < 1 && contact.contact > 0.9 &&
                    IslandHandoff(progress: 0).address == 1 && IslandHandoff(progress: 1).title == 1,
                    "Search must blend into the player and settle on the address")
        let savedVisibility = defaults.object(forKey: visibilityKey)
        defer { defaults.set(savedVisibility, forKey: visibilityKey) }
        defaults.removeObject(forKey: visibilityKey)
        try require(SettingsSearchIndex.results(for: "new tab player", isPrivate: false)
                        .contains { $0.anchor == "island-show-on-home" }, "Settings search must find the home player")
        let savedPreferences = model.preferences
        var animated = savedPreferences
        animated.appearance.animateSearchField = true
        animated.appearance.alwaysShowAddressBar = true
        model.updatePreferences(animated)
        defer { model.updatePreferences(savedPreferences) }
        try require(IslandHoverTiming(rawValue: 80) == .short && IslandHoverTiming.standard.enter == 80 &&
                    IslandHoverTiming.long.enter == 190 && IslandHoverTiming.short.enter < 80 &&
                    IslandHoverTiming.short.exit < IslandHoverTiming.standard.exit &&
                    IslandHoverTiming.standard.exit < IslandHoverTiming.long.exit,
                    "Keep stored hover presets, with faster entry and dismissal")
        await settle(300)
        guard let plus = probe("add-tab", in: host), let moving = probe("search-shell", in: host) else {
            throw TestFailure(description: "Expected the New Tab toolbar button and the address field")
        }
        let button = frame(plus, in: host)
        let address = frame(moving, in: host)
        try await click(at: CGPoint(x: button.midX, y: button.midY), fixture: fixture)
        let home = model.activeID
        func sampleMotion(from start: CGRect, trace: String?) async throws -> [CGRect] {
            var frames = [NSBitmapImageRep]()
            var samples = [start]
            let stop = ProcessInfo.processInfo.systemUptime + 0.5
            while ProcessInfo.processInfo.systemUptime < stop {
                guard let currentShell = probe("search-shell", in: host) else {
                    throw TestFailure(description: "The search surface must remain visible while switching tabs")
                }
                let rect = frame(currentShell, in: host)
                if samples.last != rect {
                    samples.append(rect)
                    let crop = CGRect(x: 285, y: 0, width: 430, height: 320)
                    if trace != nil, let rep = host.bitmapImageRepForCachingDisplay(in: crop) {
                        host.cacheDisplay(in: crop, to: rep)
                        frames.append(rep)
                    }
                    guard let cover = probe("music-cover", in: host),
                          abs(frame(cover, in: host).midY - address.midY) < 1 else {
                        throw TestFailure(description: "The cover must stay in the toolbar while switching tabs")
                    }
                }
                await settle(6)
            }
            if let trace {
                for (index, rep) in frames.enumerated() {
                    try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: trace + String(index) + ".png"))
                }
            }
            return samples
        }
        let opening = try await sampleMotion(from: address, trace: ProcessInfo.processInfo.environment["AER_NEW_TAB_TRACE"])
        guard let shell = probe("search-shell", in: host), let cover = probe("music-cover", in: host),
              let toggle = probe("music-toggle", in: host), original.currentEditor() is NSTextView else {
            throw TestFailure(description: "A new tab needs both a focused search field and the background player")
        }
        let search = frame(shell, in: host)
        try require(home != source && model.isNewPage &&
                    opening.contains { $0.midY > address.midY + 1 && $0.midY < search.midY - 1 } &&
                    zip(opening, opening.dropFirst()).allSatisfy { $1.width >= $0.width - 1 && $1.midY >= $0.midY - 1 },
                    "New Tab must open directly from the address without squeezing first: \(opening)")
        let art = frame(cover, in: host)
        let wave = frame(toggle, in: host)
        try require(art.maxY < search.minY && abs(art.midY - wave.midY) < 1 &&
                    art.minX > 0 && wave.maxX < host.bounds.maxX && field(in: host) === original,
                    "The island must stay in the toolbar above the original editor: \(art), \(wave), \(search)")
        try await capture("AER_ISLAND_CAPTURE", fixture: fixture)
        func clickTab(_ id: String) async throws {
            guard let tab = probe("tab-select-" + id, in: host) else {
                throw TestFailure(description: "Missing tab for the music transition")
            }
            let bounds = frame(tab, in: host)
            try await click(at: CGPoint(x: bounds.midX, y: bounds.midY), fixture: fixture, selecting: id)
        }
        try await clickTab(source)
        let returning = try await sampleMotion(from: search, trace: ProcessInfo.processInfo.environment["AER_RETURN_TRACE"])
        if ProcessInfo.processInfo.environment["AER_RETURN_TRACE"] != nil { print("RETURN", returning) }
        try require(model.activeID == source && model.musicPlayback.track?.playing == true &&
                    returning.contains { $0.midY < search.midY - 1 && $0.midY > address.midY + 1 } &&
                    zip(returning, returning.dropFirst()).allSatisfy { $1.width <= $0.width + 1 && $1.midY <= $0.midY + 1 } &&
                    abs((returning.last?.width ?? 0) - address.width) < 1,
                    "Returning to music must settle directly at the address width: \(returning)")
        try await clickTab(home)
        await settle(400)
        guard let editor = original.currentEditor() as? NSTextView else {
            throw TestFailure(description: "Returning home must refocus the original address field")
        }
        let destination = base.appendingPathComponent("slow-document")
        editor.insertText(destination.absoluteString, replacementRange: editor.selectedRange())
        await settle(200)
        try require(original.currentEditor() === editor && model.searchText == destination.absoluteString &&
                    probe("music-cover", in: host) != nil, "Typing must keep the player and draft in place")
        try await click(at: CGPoint(x: wave.midX, y: wave.midY), fixture: fixture)
        try await wait("New-tab waveform must control the original source") { model.musicPlayback.track?.playing == false }
        try require(model.activeID == home && model.searchText == destination.absoluteString,
                    "Music controls must leave the new tab and its draft intact")
        try await click(at: CGPoint(x: wave.midX, y: wave.midY), fixture: fixture)
        try await wait("New-tab playback must resume") { model.musicPlayback.track?.playing == true }
        let playingView = model.webView(for: source)
        await model.sleepInactivePages(manually: true)
        try require(playingView != nil && model.webView(for: source) === playingView &&
                    model.musicPlayback.track?.playing == true && model.activeID == home &&
                    model.sleepConfirmation == nil, "Manual sleep must leave background music playing")
        try require(original.currentEditor() === editor, "Music controls must not take focus from the home editor")
        animated.appearance.alwaysShowAddressBar = false
        model.updatePreferences(animated)
        model.submitSearch()
        try await wait("Submitting the new tab must dock Search") { !model.isNewPage && !model.searchExpanded }
        var samples: [CGRect] = []
        let deadline = ProcessInfo.processInfo.systemUptime + 0.55
        while ProcessInfo.processInfo.systemUptime < deadline {
            guard let currentShell = probe("search-shell", in: host) else {
                throw TestFailure(description: "Missing Search during submit")
            }
            let rect = frame(currentShell, in: host)
            if samples.last != rect { samples.append(rect) }
            await settle(6)
        }
        let flying = samples.filter { $0.midY > wave.midY + 1 }
        try require(flying.contains { $0.midY < search.midY - 10 } &&
                    zip(flying, flying.dropFirst()).allSatisfy { $1.width <= $0.width + 1 } &&
                    samples.contains { abs($0.midY - wave.midY) < 1 && abs($0.width - 44) < 1 &&
                        abs($0.midX - (art.midX + wave.midX) / 2) < 1 },
                    "Submit must contract into the center of the player: \(samples)")
        guard let docked = probe("music-toggle", in: host), let addressShell = probe("search-shell", in: host) else {
            throw TestFailure(description: "The player must remain available while Search docks")
        }
        try require(abs(frame(docked, in: host).midY - frame(addressShell, in: host).midY) < 1 &&
                    field(in: host) === original, "The search and player must share the toolbar again")
        model.newPage()
        let blank = model.activeID
        func currentFrame() -> CGRect {
            probe("search-shell", in: host).map { frame($0, in: host) } ?? .null
        }
        await settle(500)
        model.activatePage(source)
        try await wait("Search must move toward the island before reversing") {
            let y = currentFrame().midY
            return y < search.midY - 15 && y > wave.midY + 10
        }
        let interrupted = currentFrame()
        model.activatePage(blank)
        try await wait("Interrupted Search must expand back toward home") {
            let rect = currentFrame()
            return rect.midY > interrupted.midY + 3 && rect.width > interrupted.width && rect.midY < search.midY
        }
        await settle(500)
        try require(abs(currentFrame().width - search.width) < 1 &&
                    abs(currentFrame().midY - search.midY) < 1 && field(in: host) === original,
                    "Reversing must restore the original home field")
        defaults.set(false, forKey: visibilityKey)
        try await wait("Hiding the home player must leave search available and playback running") {
            probe("music-toggle", in: host) == nil && original.currentEditor() != nil &&
                model.musicPlayback.track?.playing == true
        }
        try await clickTab(source)
        await settle(450)
        try require(probe("music-toggle", in: host) != nil && abs(currentFrame().width - 154) < 1,
                    "Hiding the home player must not hide the website player")
        try await clickTab(blank)
        await settle(400)
        try require(probe("music-cover", in: host) == nil, "Home must retain its hidden player preference")
        defaults.set(true, forKey: visibilityKey)
        try await wait("Re-enabling the home player must restore the same track") {
            probe("music-toggle", in: host) != nil && model.musicPlayback.track?.playing == true
        }
        let reveal = SidebarPlayerReveal()
        reveal.hover(true, enabled: false, delay: .short)
        await settle(70)
        try require(!reveal.open, "Disabling island hover must keep the sidebar player compact")
        reveal.hover(true, enabled: true, delay: .short)
        try await wait("Hover must expand the sidebar player") { reveal.open }
        reveal.hover(false, enabled: true, delay: .short)
        reveal.hover(true, panel: true, enabled: true, delay: .short)
        await settle(160)
        try require(reveal.open, "Crossing from the island to its controls must cancel dismissal")
        reveal.hover(false, panel: true, enabled: true, delay: .short)
        try await wait("Leaving both surfaces must close the sidebar player") { !reveal.open }
        let originalLayout = model.preferences
        for (layout, right) in [(TabLayout.left, false), (.right, true), (.icons, false), (.icons, true)] {
            var options = originalLayout
            options.appearance.tabLayout = layout
            options.appearance.iconsOnRight = right
            options.appearance.moveMusicIslandWithTabs = true
            options.appearance.tabSidebarWidth = TabSidebarWidth.minimum
            model.updatePreferences(options)
            await settle(550)
            guard let cover = probe("music-cover", in: host), let toggle = probe("music-toggle", in: host) else {
                throw TestFailure(description: "Missing home island with sidebar \(layout)")
            }
            if layout.hasResizableSidebar {
                guard let card = probe("tab-sidebar-card", in: host) else {
                    throw TestFailure(description: "Missing home sidebar")
                }
                let rail = frame(card, in: host)
                try require(rail.contains(frame(cover, in: host)) && rail.contains(frame(toggle, in: host)) &&
                            frame(cover, in: host).midY > rail.midY, "Home player must stay at the bottom of the sidebar")
                continue
            }
            let middle = (frame(cover, in: host).midX + frame(toggle, in: host).midX) / 2
            let axis = currentFrame().midX
            try require(abs(middle - axis) < 1 && abs(axis - host.bounds.midX) > 20,
                        "Player and search must share the content center: \(layout), right=\(right), player=\(middle), search=\(axis)")
        }
        model.activatePage(source)
        for layout in [TabLayout.left, .right] {
            var options = originalLayout
            options.appearance.tabLayout = layout
            options.appearance.tabSidebarWidth = TabSidebarWidth.minimum
            options.appearance.moveToolbarButtonsWithTabs = true
            options.appearance.moveAddressBarWithTabs = false
            options.appearance.moveMusicIslandWithTabs = false
            for full in [true, false] {
                options.appearance.fullHeightPage = full
                model.updatePreferences(options)
                await settle(550)
                guard let player = probe("sidebar-music", in: host), let card = probe("tab-sidebar-card", in: host),
                      let page = probe("web-viewport", in: host), let toggle = probe("music-toggle", in: host) else {
                    throw TestFailure(description: "Missing sidebar music controls or page")
                }
                let rail = frame(card, in: host), island = frame(player, in: host), address = currentFrame()
                try require(rail.contains(address) && address.midY < rail.midY && field(in: host) === original &&
                            rail.contains(island) && island.midY > rail.midY && island.contains(frame(toggle, in: host)) &&
                            abs(frame(page, in: host).minY - 8) < 1,
                            "Legacy settings must keep the address above tabs and music below in \(layout): \(rail), \(address), \(island)")
            }
        }
        let pocket = model.islandPocket
        for layout in [TabLayout.left, .right] {
            var options = originalLayout
            options.appearance.tabLayout = layout
            options.appearance.tabSidebarWidth = 156
            options.appearance.moveToolbarButtonsWithTabs = true
            options.appearance.moveAddressBarWithTabs = true
            options.appearance.moveMusicIslandWithTabs = true
            options.appearance.fullHeightPage = false
            options.appearance.fillWindow = true
            options.appearance.sidebar.autoHide = layout == .right
            model.updatePreferences(options)
            await settle(460)
            pocket.receive(NSItemProvider(object: "Sidebar pocket" as NSString))
            try await wait("A drop must reveal the sidebar stack") {
                probe("sidebar-pocket", in: host) != nil && pocket.items.count == 1
            }
            await settle(460)
            guard let button = probe("sidebar-pocket", in: host), let rail = probe("tab-sidebar-card", in: host),
                  let player = probe("sidebar-music", in: host), let viewport = probe("web-viewport", in: host),
                  let item = pocket.items.first else { throw TestFailure(description: "Missing pocket or player") }
            let rect = frame(button, in: host), card = frame(rail, in: host), page = frame(viewport, in: host)
            try require(card.contains(rect) && !rect.intersects(frame(player, in: host)) && card.minX >= 0 &&
                        card.maxX <= host.bounds.width && abs(page.minY - (layout == .left ? 8 : 44)) < 1 &&
                        abs(page.width - (host.bounds.width - (layout == .left ? 156 + 8 : 16))) < 1,
                        "Inset page, player and pocket must fit with the toolbar visible: \(card), \(rect), \(page)")
            try await click(at: CGPoint(x: rect.midX, y: rect.midY), fixture: fixture)
            try await wait("Click must open the pocket list") { probe("sidebar-pocket-panel", in: host) != nil }
            await settle(380)
            guard let list = probe("sidebar-pocket-panel", in: host) else { throw TestFailure(description: "Pocket vanished") }
            if layout == .left { try await capture("AER_SIDEBAR_CAPTURE", fixture: fixture) }
            let bounds = frame(list, in: host)
            try require(!bounds.intersects(card) && host.bounds.contains(bounds), "Pocket must fit beside the sidebar")
            try await click(at: CGPoint(x: bounds.midX, y: bounds.midY), fixture: fixture)
            try await wait("Click must open a sidebar item preview") { probe("pocket-preview", in: host) != nil }
            pocket.remove(item.id)
            await settle(350)
            try require(probe("sidebar-pocket-panel", in: host) == nil && probe("sidebar-pocket", in: host) == nil,
                        "An empty sidebar pocket must release its space")
            if layout == .left {
                let start = currentFrame()
                model.activatePage(blank)
                var heights: [CGFloat] = []
                for _ in 0..<30 {
                    await settle(14)
                    heights.append(currentFrame().height)
                }
                try require(heights.filter { $0 > start.height + 0.5 && $0 < 43.5 }.count > 2 &&
                            heights.allSatisfy { $0 <= 44.5 } && abs(currentFrame().height - 44) < 0.5 &&
                            field(in: host) === original, "Home field must settle without overshoot: \(heights)")
                model.activatePage(source)
                await settle(420)
            }
            guard let compact = probe("sidebar-music", in: host), let cover = probe("music-cover", in: host),
                  let site = probe("web-viewport", in: host) else {
                throw TestFailure(description: "Missing sidebar player or page after closing the pocket")
            }
            try require(frame(site, in: host) == page && field(in: host) === original,
                        "Closing the pocket must preserve the viewport and editor")
            if layout == .left {
                let before = frame(compact, in: host)
                let hit = frame(cover, in: host)
                try await click(at: CGPoint(x: hit.midX, y: hit.midY), fixture: fixture)
                try await wait("Clicking the sidebar player must show its controls") { probe("music-panel", in: host) != nil }
                await settle(480)
                guard let panel = probe("music-panel", in: host) else { throw TestFailure(description: "Missing player panel") }
                let detail = frame(panel, in: host)
                try require(probe("sidebar-music-glass", in: host) != nil && host.bounds.contains(detail) &&
                            !detail.intersects(card) && frame(compact, in: host) == before,
                            "Player controls must expand beside the sidebar without moving the island")
            }
        }
        for layout in [TabLayout.right, .top, .left, .icons, .right, .left] {
            var changing = originalLayout
            changing.appearance.tabLayout = layout
            changing.appearance.moveAddressBarWithTabs = true
            changing.appearance.moveMusicIslandWithTabs = true
            model.updatePreferences(changing)
            model.activatePage(layout == .right ? blank : source)
            await settle(65)
        }
        await settle(550)
        try require(field(in: host) === original && model.activeID == source &&
                    probe("sidebar-music", in: host) != nil, "Rapid layout reversals must retain the editor and player")
        print("PASS: pocket drops, preview, edge-to-edge pages, fixed sidebar controls and rapid switches")
        model.updatePreferences(originalLayout)
        await settle(500)
        print("PASS: home player docks in full sidebars and follows the search axis with icon rails")
        model.activatePage(source)
        model.closePage(blank)
        model.closePage(home)
        await settle(450)
        print("PASS: background player on new tabs, typing, pause/resume, preserved draft and docking")
    }

    @MainActor private static func verifyMusic(_ fixture: Fixture, base: URL, page: WKWebView,
                                               original: AerTextField) async throws {
        let model = fixture.model
        let playback = model.musicPlayback
        model.dismissSearch()
        _ = fixture.window.makeFirstResponder(nil)
        model.pages += ["C", "D"].map { PageRecord(id: $0, title: "Covered tab", url: "about:blank") }
        model.navigate(base.appendingPathComponent("music"))
        try await wait("Local music fixture must load") { page.title == "Local audio" && !model.loading }
        await settle(350)
        try require(playback.track == nil, "Idle audio must keep the ordinary address pill")
        try await playLocalAudio(page, fixture: fixture)
        try await wait("The player must reflect the real audio element and its Media Session metadata", timeout: 5) {
            guard let track = playback.track else { return false }
            return track.playing && track.title == "Polar Light" && track.artist == "aer." && track.duration > 19
        }
        await settle(500)
        try await wait("The first playing song must briefly show its title") {
            probe("music-announcement", in: fixture.host) != nil
        }
        try await wait("Time updates must not hold the announcement open", timeout: 4) {
            probe("music-announcement", in: fixture.host) == nil
        }
        guard let shell = probe("search-shell", in: fixture.host) else {
            throw TestFailure(description: "Music must preserve the Search shell")
        }
        guard let toggle = probe("music-toggle", in: fixture.host) else {
            throw TestFailure(description: "Playing music must expose a waveform next to the domain")
        }
        let wave = frame(toggle, in: fixture.host)
        let bounds = frame(shell, in: fixture.host)
        try require(wave.minX >= bounds.maxX - 1, "Music controls must preserve the full address hit area")
        try await click(at: NSPoint(x: wave.midX, y: wave.midY), fixture: fixture)
        try await wait("Clicking the waveform must pause without opening Search") {
            playback.track?.playing == false && !model.searchExpanded
        }
        try await click(at: NSPoint(x: wave.midX, y: wave.midY), fixture: fixture)
        try await wait("Clicking play must resume") { playback.track?.playing == true }
        await settle(180)
        try require(probe("music-announcement", in: fixture.host) == nil,
                    "Resuming the same song must not repeat the announcement")
        try await verifyNewTabIsland(fixture, base: base, original: original)
        try await verifyPlayerOcclusion(fixture)
        try await click(at: NSPoint(x: bounds.midX, y: bounds.midY), fixture: fixture)
        try await wait("Music must leave center clicks to Search") {
            model.searchExpanded && original.currentEditor() != nil
        }
        guard let editor = original.currentEditor() as? NSTextView else {
            throw TestFailure(description: "Music displaced the native address editor")
        }
        editor.insertText("draft during playback", replacementRange: NSRange(location: NSNotFound, length: 0))
        playback.toggle()
        try await wait("Music must pause without disappearing") { playback.track?.playing == false }
        playback.seek(to: 15)
        try require(playback.track?.position == 15, "Mouse-up must immediately display the requested position")
        playback.seek(to: 7)
        try require(playback.track?.position == 7, "A second seek must immediately replace the first")
        var positions: [Double] = []
        let observation = playback.$track.sink { if let song = $0 { positions.append(song.position) } }
        await settle(350)
        observation.cancel()
        try require(positions.allSatisfy { abs($0 - 7) < 0.2 },
                    "Late updates must not pull the slider back after release")
        let paused = try await page.evaluateJavaScript("document.querySelector('audio').paused && Math.abs(document.querySelector('audio').currentTime - 7) < 0.2")
        try require(paused as? Bool == true, "Pause and seek must reach WebKit")
        playback.toggle()
        try await wait("Music must resume and advance") {
            playback.track?.playing == true && (playback.track?.position ?? 0) > 7.1
        }
        try require(original.currentEditor() === editor && field(in: fixture.host) === original &&
                    model.searchText == "draft during playback", "Player updates must preserve address focus and draft")
        model.dismissSearch()
        try require(page.url?.path == "/music", "Dismissing Search must preserve the playing document")
        let pocket = model.islandPocket
        #if AER_MUSIC_TESTING
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        try Data("Pocket".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        guard let image = PocketItem(imageData: try pocketTestPNG()), let document = PocketItem(file: file),
              image.thumbnail != nil else { throw TestFailure(description: "Missing pocket rows") }
        pocket.insert(document)
        pocket.insert(image)
        pocket.togglePin(image.id)
        #else
        pocket.receive(NSItemProvider(object: "First" as NSString))
        pocket.receive(NSItemProvider(object: "Second" as NSString))
        try await wait("Pocket should receive two items") { pocket.items.count == 2 }
        #endif
        let musicID = model.activeID
        model.activatePage(musicID == "A" ? "B" : "A")
        await settle(450)
        if playback.track?.playing == false { playback.toggle() }
        try await wait("Music must play in the background") { playback.track?.playing == true }
        playback.toggle()
        try await wait("Background pause must reach the original tab") { playback.track?.playing == false }
        let secondID = model.activeID
        model.navigate(base.appendingPathComponent("music"))
        guard let second = model.webView(for: secondID) else {
            throw TestFailure(description: "Missing second player")
        }
        try await wait("Second player must load") { second.title == "Local audio" && !model.loading }
        await settle(400)
        try await playLocalAudio(second, fixture: fixture)
        try await wait("Both music tabs should be available") {
            playback.sourceCount == 2 && playback.track?.playing == true
        }
        await settle(450)
        try await verifyPocket(fixture)
        #if AER_MUSIC_TESTING
        try require(FileManager.default.fileExists(atPath: file.path), "Removing the document deleted the original")
        #endif
        guard let small = probe("music-cover", in: fixture.host) else {
            throw TestFailure(description: "Missing compact cover")
        }
        let compactFrame = frame(small, in: fixture.host)
        try await click(at: CGPoint(x: compactFrame.midX, y: compactFrame.midY), fixture: fixture)
        await settle(500)
        try require(probe("music-panel", in: fixture.host) != nil,
                    "Player should reopen after emptying pocket, cover frame \(compactFrame), current \(frame(small, in: fixture.host)), search \(model.searchExpanded)")
        guard let swipe = swipeReceiver(in: fixture.host) else {
            throw TestFailure(description: "Missing music swipe monitor")
        }
        let point = swipe.convert(CGPoint(x: swipe.bounds.midX, y: swipe.bounds.midY), to: nil)
        try require(!swipe.handle(at: point, phase: .began, momentum: [], dx: 4, dy: 26) &&
                    !swipe.handle(at: point, phase: .changed, momentum: [], dx: 55, dy: 0),
                    "Do not steal a vertical scroll")
        _ = swipe.handle(at: point, phase: .began, momentum: [], dx: -15, dy: 1)
        _ = swipe.handle(at: point, phase: .changed, momentum: [], dx: -22, dy: 0)
        _ = swipe.handle(at: point, phase: .changed, momentum: [], dx: -62, dy: 0)
        _ = swipe.handle(at: point, phase: [], momentum: .began, dx: -60, dy: 0)
        try require(playback.sourceIndex == 0, "A swipe must never change players, even without a queue")
        guard let source = probe("music-source-1", in: fixture.host) else {
            throw TestFailure(description: "Missing second source indicator")
        }
        let sourceFrame = frame(source, in: fixture.host)
        try await click(at: CGPoint(x: sourceFrame.midX, y: sourceFrame.midY), fixture: fixture)
        try await wait("The source indicator must switch players without switching tabs") {
            playback.sourceIndex == 1 && model.activeID == secondID
        }
        playback.seek(to: 4)
        try await wait("Seek must reach the selected background player") {
            playback.sourceIndex == 1 && playback.track?.playing == false &&
                abs((playback.track?.position ?? 0) - 4) < 0.2
        }
        let otherPlaying = try await second.evaluateJavaScript("!document.querySelector('audio').paused")
        try require(otherPlaying as? Bool == true && model.activeID == secondID,
                    "Selecting a player must not switch tabs or interrupt audio")
        await settle(400)
        guard let large = probe("music-open-source", in: fixture.host) else {
            throw TestFailure(description: "Missing music tab action")
        }
        let coverFrame = frame(large, in: fixture.host)
        try await click(at: CGPoint(x: coverFrame.midX, y: coverFrame.midY), fixture: fixture)
        try await wait("Large cover must open the exact selected tab") { model.activeID == musicID }
        try require(model.webView(for: musicID) === page, "Cover must reuse the live page")
        model.closePage(secondID)
        try require(playback.sourceCount == 1 && playback.sourceIndex == 0, "Remove closed sources")
        print("PASS: two players, background seek and large cover navigation")
        await settle(700)
        let stillPaused = try await page.evaluateJavaScript("document.querySelector('audio').paused")
        try require(stillPaused as? Bool == true && playback.track?.playing == false,
                    "Reattaching the music tab must respect background pause")
        model.navigate(base.appendingPathComponent("same-document"))
        try await wait("Navigating away must clear the music island") {
            page.url?.path == "/same-document" && !model.loading && playback.track == nil
        }
        print("PASS: live music, address click, draft preservation, pause, seek, resume and navigation cleanup")
    }
    #endif

    @MainActor private static func probe(_ name: String, in view: NSView) -> NSView? {
        if view.identifier?.rawValue == "aer-layout-" + name { return view }
        return view.subviews.lazy.compactMap { probe(name, in: $0) }.first
    }

    @MainActor private static func field(in view: NSView) -> AerTextField? {
        if let field = view as? AerTextField { return field }
        return view.subviews.lazy.compactMap { field(in: $0) }.first
    }

    @MainActor private static func frame(_ view: NSView, in host: NSView) -> NSRect {
        host.layoutSubtreeIfNeeded()
        return view.convert(view.bounds, to: host)
    }

    @MainActor private static func click(at point: NSPoint, fixture: Fixture, selecting tabID: String? = nil, line: Int = #line) async throws {
        let location = fixture.host.convert(point, to: nil)
        let ticket = Int(ProcessInfo.processInfo.systemUptime * 1_000_000)
        var delivered = false
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: fixture.window.windowNumber,
                                           context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [],
                                         timestamp: ProcessInfo.processInfo.systemUptime + 0.001, windowNumber: fixture.window.windowNumber,
                                         context: nil, eventNumber: 2, clickCount: 1, pressure: 0),
              let barrier = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: fixture.window.windowNumber,
                                               context: nil, subtype: 0, data1: ticket, data2: 0),
              let monitor = NSEvent.addLocalMonitorForEvents(matching: .applicationDefined, handler: { event in
                  if event.data1 == ticket { delivered = true; return nil }
                  return event
              }) else { throw TestFailure(description: "Cannot construct native Search click and queue barrier") }
        defer { NSEvent.removeMonitor(monitor) }
        let before = fixture.window.mouseEvents
        NSApp.postEvent(down, atStart: false)
        NSApp.postEvent(up, atStart: false)
        NSApp.postEvent(barrier, atStart: false)
        try await wait("Native queued Search input must be delivered before inspection", timeout: 1) { delivered }
        // The tab drag monitor consumes both events before NSWindow.sendEvent.
        if let tabID {
            try require(fixture.model.activeID == tabID, "Native click must select the requested tab")
            return
        }
        try require(fixture.window.mouseEvents == before + 2, "The isolated window must receive both native click events at line \(line), received \(fixture.window.mouseEvents - before)")
    }

    @MainActor private static func wait(_ message: String, timeout: Double = 3, _ condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            if condition() { return }
            await settle(5)
        }
        throw TestFailure(description: message)
    }

    @MainActor private static func settle(_ milliseconds: Int) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
        await Task.yield()
    }

    @MainActor private final class Fixture {
        let folder: URL
        let model: BrowserModel
        let host: SearchLoadingHost
        let window: SearchLoadingWindow

        init() async throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-search-loading-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("fixture.sqlite3")), websiteDataStore: .nonPersistent())
            await model.restore()
            model.pages = [PageRecord(id: "A", title: "First local page", url: "about:blank"),
                           PageRecord(id: "B", title: "Second local page", url: "about:blank")]
            let fixtureModel = model
            model.activatePage("B")
            try await SearchLoadingTests.wait("Second local page must settle") { !fixtureModel.loading }
            model.activatePage("A")
            try await SearchLoadingTests.wait("First local page must settle") { !fixtureModel.loading }
            host = SearchLoadingHost(rootView: BrowserRootView(model: model))
            window = SearchLoadingWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1000, height: 720),
                                         styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            await SearchLoadingTests.settle(350)
            host.layoutSubtreeIfNeeded()
        }

        func close() {
            model.shutdown()
            window.orderOut(nil)
            window.contentView = nil
            window.close()
            try? FileManager.default.removeItem(at: folder)
        }
    }
}
