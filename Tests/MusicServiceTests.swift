#if AER_MUSIC_TESTING
import AppKit
import WebKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor private final class PocketDropInfo: NSObject, @preconcurrency NSDraggingInfo {
    let draggingPasteboard = NSPasteboard.withUniqueName()
    var draggingDestinationWindow: NSWindow?
    var draggingSourceOperationMask: NSDragOperation = .copy
    var draggingLocation = NSPoint(x:200,y:130)
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber = 1
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight = .none
    func resetSpringLoading() {}
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey : Any] = [:], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}

extension SearchLoadingTests {
    // Use WebKit's actual destination callbacks with an isolated drag pasteboard.
    @MainActor private static func verifyPocketDrop(_ image: PocketItem) async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let frame = NSRect(x: 0, y: 0, width: 400, height: 260)
        let window = NSWindow(contentRect: frame, styleMask: .titled, backing: .buffered, defer: false)
        let view = WKWebView(frame: frame, configuration: config)
        window.contentView = view
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        let upload = ("<form style='height:100%'><input name=image type=file accept='image/png' style='width:100%;height:100%'></form>",
                      "document.querySelector('input').files[0]?.type === 'image/png'")
        let cases = [
            upload, upload, upload,
            ("<div contenteditable style='height:100%'>Text</div>",
             "document.querySelector('img')?.naturalWidth === 80 && document.querySelectorAll('img').length === 1 && document.body.textContent === 'Text'"),
            ("<div contenteditable style='height:100%' ondrop='event.preventDefault();this.textContent=event.dataTransfer.files[0].type'></div>",
             "document.body.textContent === 'image/png' && !document.querySelector('img')")
        ]
        let pocket = IslandPocket { [view] }
        pocket.installLinkTracking(on: view)
        let png = try pocketTestPNG()
        for (index, entry) in cases.enumerated() {
            let (target, check) = entry
            view.loadHTMLString("<body style='margin:0;height:100vh'>" + target + "</body>", baseURL: nil)
            try await Task.sleep(for: .milliseconds(400))
            if index == 0 {
                let stale = NSPasteboard.withUniqueName()
                defer { stale.releaseGlobally() }
                let previous = NSPasteboardItem()
                previous.setString("https://example.org/old.png", forType: .URL)
                previous.setString("file:///missing/old.png", forType: .init("com.apple.pasteboard.promised-file-url"))
                previous.setData(try pocketTestPNG(), forType: .png)
                try require(stale.writeObjects([previous]), "Could not set up stale image drag")
                pocket.setEnabled(false)
                let stopped: Any? = try await withCheckedThrowingContinuation { continuation in
                    view.evaluateJavaScript("!window.pocketLinks && !window.webkit?.messageHandlers?.pocketLink",
                                            in: nil, in: .world(name: "aer.pocket.links")) { result in
                        continuation.resume(with: result)
                    }
                }
                try require(stopped as? Bool == true && !pocket.receiveNativeDrop(from: stale, includesImage: true),
                            "Disabled pocket still accepts drops or tracks links")
                pocket.setEnabled(true)
                let _: Any? = try await withCheckedThrowingContinuation { continuation in
                    view.evaluateJavaScript(
                        "window.webkit.messageHandlers.pocketLink.postMessage('https://example.org/current'); true",
                        in: nil, in: .world(name: "aer.pocket.links")) { result in
                            continuation.resume(with: result)
                        }
                }
                try require(pocket.receiveNativeDrop(from: stale, includesImage: true)
                            && pocket.items.first?.link?.absoluteString == "https://example.org/current",
                            "Link drag reused the preceding WebKit image")
                if let item = pocket.items.first { pocket.remove(item.id) }
                try require(pocket.receiveNativeDrop(from: stale, includesImage: true)
                            && pocket.items.first?.thumbnail != nil, "Link leaked into next image drag")
                if let item = pocket.items.first { pocket.remove(item.id) }
            }
            let info = PocketDropInfo()
            defer { info.draggingPasteboard.releaseGlobally() }
            info.draggingDestinationWindow = window
            info.draggingSequenceNumber = index + 1
            // Drop a fresh file so no local PocketItem keeps the upload alive.
            let id: UUID
            do {
                guard let item = index < 2 ? PocketItem(imageData: png) : image else {
                    throw TestFailure(description: "Missing pocket image")
                }
                id = item.id
                pocket.insert(item)
                if index < 2 { pocket.togglePin(id) }
                pocket.begin(item)
                guard info.draggingPasteboard.writeObjects([item.writer()]) else {
                    throw TestFailure(description: "Missing pocket image representation")
                }
            }
            _ = view.draggingEntered(info)
            for _ in 0..<6 {
                try await Task.sleep(for: .milliseconds(80))
                info.draggingLocation.x += 1
                _ = view.draggingUpdated(info)
            }
            try require(view.draggingUpdated(info).contains(.copy) && view.prepareForDragOperation(info)
                        && view.performDragOperation(info), "WebKit rejected the pocket image")
            pocket.finish(.copy)
            var accepted = false
            for _ in 0..<40 {
                try await Task.sleep(for: .milliseconds(50))
                if try await view.evaluateJavaScript(check) as? Bool == true { accepted = true; break }
            }
            try require(accepted, "Missing dropped image in WebKit, case \(index)")
            if index < 2 {
                try require(pocket.items.first?.pinned == true, "Dropped image lost its pin")
                if index == 0 { pocket.remove(id) }
                else { pocket.applyImage(image, to: id) }
                let bytes = try await view.callAsyncJavaScript("""
                    const file = new FormData(document.querySelector('form')).get('image');
                    return btoa(String.fromCharCode(...new Uint8Array(await file.arrayBuffer())));
                    """, arguments: [:], in: nil, contentWorld: .page)
                try require(bytes as? String == png.base64EncodedString(),
                            "Form lost its pinned upload after removal or replacement, case \(index)")
                pocket.remove(id)
            }
        }
        print("PASS: automatic WebKit upload, inline image and site-managed drop")
    }

    @MainActor static func swipeReceiver(in view: NSView) -> IslandSwipeMonitor.Receiver? {
        if let receiver = view as? IslandSwipeMonitor.Receiver { return receiver }
        return view.subviews.lazy.compactMap { swipeReceiver(in: $0) }.first
    }

    @MainActor private static func verifyMovingCorners(_ artwork: IslandArtwork) throws {
        for side in [24, 44] {
            for direction in [-1, 1] {
                let cover = MusicCover(art: artwork, playing: true, animated: true, reverse: direction > 0,
                                       pull: CGFloat(direction) / 2, turnDuration: 0.32)
                    .frame(width: CGFloat(side), height: CGFloat(side))
                let renderer = ImageRenderer(content: cover)
                renderer.scale = 2
                guard let image = renderer.cgImage else {
                    throw TestFailure(description: "Could not render moving cover")
                }
                let pixels = NSBitmapImageRep(cgImage: image)
                // At half travel the exposed edge is at the centre of the frame.
                let x = side + (direction > 0 ? 1 : -2)
                guard let corner = pixels.colorAt(x: x, y: 1),
                      let edge = pixels.colorAt(x: x, y: side) else {
                    throw TestFailure(description: "Missing moving cover samples")
                }
                try require(edge.alphaComponent > 0.9 && corner.alphaComponent < 0.65,
                            "Moving cover must retain rounded corners at \(side) pt, direction \(direction)")
            }
        }
    }

    @MainActor static func pocketTestPNG() throws -> Data {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 80, pixelsHigh: 40,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            throw TestFailure(description: "Missing pocket image fixture")
        }
        return png
    }

    @MainActor private static func verifyPocketRenderer(in folder: URL) throws {
        guard let context = CGContext(data: nil, width: 80, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw TestFailure(description: "Missing image editing fixture")
        }
        context.setFillColor(NSColor.red.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
        context.setFillColor(NSColor.blue.cgColor)
        context.fill(CGRect(x: 40, y: 0, width: 40, height: 40))
        guard let input = context.makeImage(),
              let png = NSBitmapImageRep(cgImage: input).representation(using: .png, properties: [:]) else {
            throw TestFailure(description: "Cannot encode image editing fixture")
        }
        let file = folder.appendingPathComponent("source.png")
        try png.write(to: file)
        var edits = PocketEdits(turns: 1, flipped: true, crop: CGRect(x: 0, y: 0, width: 1, height: 0.25))
        let preview = try PocketImageRenderer.preview(input, edits: edits)
        func sample(_ bitmap: NSBitmapImageRep) throws -> NSColor {
            try require(bitmap.pixelsWide == 40 && bitmap.pixelsHigh == 20, "Incorrect transformed crop size")
            guard let color = bitmap.colorAt(x: 10, y: 10)?.usingColorSpace(.deviceRGB) else {
                throw TestFailure(description: "Missing image editing sample")
            }
            return color
        }
        let blue = try sample(NSBitmapImageRep(cgImage: preview))
        try require(blue.blueComponent > 0.9 && blue.redComponent < 0.1, "Expected mirrored right half at the top")
        edits.saturation = 0
        for jpeg in [false, true] {
            let bytes = try PocketImageRenderer.encode(file, edits: edits, jpeg: jpeg, quality: 0.85)
            try require(bytes.starts(with: jpeg ? [0xff, 0xd8] : [0x89, 0x50]), "Incorrect export format")
            guard let bitmap = NSBitmapImageRep(data: bytes) else { throw TestFailure(description: "Unreadable export") }
            let gray = try sample(bitmap)
            try require(abs(gray.redComponent - gray.blueComponent) < 0.03 && gray.redComponent > 0.05,
                        "Export must apply desaturation")
        }
        let original = try Data(contentsOf: file)
        try require(original == png, "Export modified the source file")
    }

    @MainActor static func verifyPocketFiles() async throws {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: folder) }
        try verifyPocketRenderer(in: folder)
        let file = folder.appendingPathComponent("тест 1.txt")
        let bytes = Data("file contents".utf8)
        try bytes.write(to: file)
        let png = try pocketTestPNG()
        let pocket = IslandPocket()
        let drag = NSPasteboard.withUniqueName()
        defer { drag.releaseGlobally() }
        let web = NSPasteboardItem()
        web.setString("file:///missing/aer.png", forType: .init("com.apple.pasteboard.promised-file-url"))
        web.setString("https://example.org/aer.png", forType: .URL)
        web.setData(png, forType: .png)
        try require(drag.writeObjects([web]) && pocket.receiveWebImage(from: drag),
                    "WebKit promised URL must not hide the available PNG")
        drag.clearContents()
        guard let saved = pocket.items.first, let savedURL = saved.file else {
            throw TestFailure(description: "Missing WebKit image after drag ended")
        }
        let savedBytes = try Data(contentsOf: savedURL)
        try require(savedBytes == png && pocket.items.count == 1, "Expected one intact image after drop")
        pocket.remove(saved.id)
        let batch = IslandPocket()
        let entries = (0..<100).map { _ -> NSPasteboardItem in
            let entry = NSPasteboardItem()
            entry.setString(savedURL.absoluteString, forType: .fileURL)
            return entry
        }
        try require(drag.writeObjects(entries) && batch.receiveNativeDrop(from: drag, includesImage: true)
                    && batch.items.count == 100 && batch.items.allSatisfy { $0.isImage && $0.icon == nil },
                    "A batch should keep all files without eagerly decoding thumbnails")
        guard let first = batch.items.first else { throw TestFailure(description: "Missing batch item") }
        let icon = await first.loadIcon()
        let firstPreview = await batch.preview(first, pixels: 80)
        let repeated = await batch.preview(first, pixels: 80)
        try require(firstPreview != nil && firstPreview === repeated, "Reopening should reuse a single preview")
        batch.togglePin(first.id)
        batch.setEnabled(false)
        batch.setEnabled(true)
        let refreshed = await batch.preview(first, pixels: 80)
        try require(refreshed != nil && refreshed !== repeated, "Disabling must drop cached previews")
        try require(icon?.width == 64 && batch.items.first?.pinned == true && batch.items.count == 100
                    && batch.items.dropFirst().allSatisfy { $0.icon == nil },
                    "Only a requested icon should load, and toggling must preserve the stack")
        try require(SettingsSearchIndex.results(for: "карман", isPrivate: false).contains { $0.anchor == "island-pocket" },
                    "Pocket setting must be searchable")
        print("PASS: pocket toggle, 100-file batch and on-demand thumbnails")
        let csv = folder.appendingPathComponent("table.csv")
        try bytes.write(to: csv)
        for url in [file, csv] {
            drag.clearContents()
            let native = NSPasteboardItem()
            native.setString(url.absoluteString, forType: .fileURL)
            native.setData(bytes, forType: .string)
            try require(drag.writeObjects([native]) && pocket.receiveNativeDrop(from: drag, includesImage: false)
                        && pocket.items.first?.writer().string(forType: .fileURL) == url.absoluteString,
                        "Native text file must remain an uploadable file")
            if let item = pocket.items.first { pocket.remove(item.id) }
        }
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { send in
            send(file.dataRepresentation, nil)
            return nil
        }
        pocket.receive(provider)
        let image = NSItemProvider()
        image.registerDataRepresentation(forTypeIdentifier: UTType.url.identifier, visibility: .all) { send in
            send(Data("https://example.org/image".utf8), nil)
            return nil
        }
        image.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { send in
            send(png, nil)
            return nil
        }
        pocket.receive(image)
        for _ in 0..<200 where pocket.items.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        guard let document = pocket.items.first(where: { $0.file == file }),
              let picture = pocket.items.first(where: { $0.thumbnail != nil }),
              let url = picture.file else { throw TestFailure(description: "Missing file or image in pocket") }
        guard let tiff = NSBitmapImageRep(data: png)?.tiffRepresentation,
              let converted = PocketItem(imageData: tiff), converted.file?.pathExtension == "png" else {
            throw TestFailure(description: "Single-frame TIFF should be converted for upload")
        }
        try await verifyPocketDrop(converted)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try require(board.writeObjects([document.writer(), picture.writer()]), "Cannot write native file drag")
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        try require(urls == [file, url] && picture.link == nil && picture.thumbnail?.width == 64,
                    "File drag must expose both files with image priority and bounded preview")
        pocket.remove(document.id)
        pocket.outgoing = picture.id
        pocket.finish([])
        try require(pocket.items.count == 1, "Cancelling an image drag lost its file")
        pocket.outgoing = picture.id
        pocket.finish(.copy)
        let original = try Data(contentsOf: file)
        let upload = try Data(contentsOf: url)
        try require(pocket.items.isEmpty && original == bytes && upload == png && PocketItem(file: folder) == nil,
                    "Keep originals and successful uploads readable, reject folders")
        print("PASS: native pocket file URLs, image priority, thumbnail, cancellation and file preservation")
    }

    /// Service URLs supply the document origin only. WebKit receives all HTML
    /// and media inline, with a policy forbidding remote resources.
    @MainActor static func verifyMusicServices() async throws {
        let pocket = IslandPocket()
        guard let url = URL(string: "https://example.org/a"), let text = PocketItem(text: "  aer 🪐  "),
              let link = PocketItem(link: url) else {
            throw TestFailure(description: "Missing pocket items")
        }
        pocket.receive(NSItemProvider(object: text.text as NSString))
        for _ in 0..<100 where pocket.items.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        pocket.receive(NSItemProvider(object: url as NSURL))
        for _ in 0..<100 where pocket.items.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        try require(pocket.items.map(\.text) == [link.text, text.text] && pocket.items.first?.link == url,
                    "Incoming URL or text lost in pocket")
        guard let text = pocket.items.last, let link = pocket.items.first else {
            throw TestFailure(description: "Pocket did not receive providers")
        }
        try require(pocket.items.map(\.id) == [link.id, text.id] && text.writer().string(forType: .string) == text.text
                    && link.writer().string(forType: .URL) == link.text, "Pocket must retain both objects and payloads")
        pocket.outgoing = text.id
        pocket.finish([])
        try require(pocket.items.count == 2 && pocket.outgoing == nil, "Cancelled drag lost an item")
        pocket.togglePin(text.id)
        pocket.begin(text)
        pocket.finish(.copy)
        try require(pocket.items.count == 2 && pocket.items.last?.pinned == true, "Pinned copy lost the original")
        pocket.togglePin(text.id)
        pocket.outgoing = text.id
        pocket.finish(.copy)
        try require(pocket.items.map(\.id) == [link.id], "Copy removed the wrong item")
        pocket.remove(link.id)
        try require(pocket.items.isEmpty && PocketItem(link: URL(fileURLWithPath: "/tmp")) == nil,
                    "Pocket removal or file filtering failed")
        var drag = IslandSwipe()
        drag.move(dx: -10, dy: 1, time: 0)
        let start = drag.progress
        drag.move(dx: -10, dy: 0, time: 0.016)
        try require(start < 0 && drag.progress < start && drag.progress > -0.5,
                    "Artwork follows the fingers with bounded travel")
        let flick = drag.release(at: 0.025)
        try require(flick.step == 1 && flick.speed > 0 && drag.release(at: 0.3).step == 0,
                    "A short flick carries through, but holding briefly removes momentum")
        drag.move(dx: 19, dy: 0, time: 0.32)
        try require(drag.release(at: 0.34).step == 0, "Reversing back to the origin cancels the skip")
        let demo = IslandDemoPlayer()
        let initial = demo.track.map(IslandArtwork.init)
        guard let initial else { throw TestFailure(description: "Missing demo artwork") }
        try verifyMovingCorners(initial)
        let first = demo.track?.title
        demo.toggle()
        demo.seek(to: 12)
        demo.tick()
        try require(demo.track?.position == 12 && demo.track?.playing == false, "Demo pause and seek")
        demo.toggle()
        demo.tick()
        try require(demo.track?.position == 13, "Demo resume")
        try require(initial == demo.track.map(IslandArtwork.init), "Position and pause must keep the same cover")
        demo.next()
        try require(demo.track?.title != first && demo.track?.position == 0, "Demo next track")
        demo.previous()
        try require(demo.track?.title == first, "Demo previous track")
        try require(SettingsSearchIndex.results(for: "островок", isPrivate: false).contains { $0.section == .island }
                    && !SettingsSearchIndex.results(for: "island", isPrivate: true).contains { $0.section == .island },
                    "Island settings are searchable only in ordinary windows")
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 600, height: 350),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let video = """
            <h1 class="ytd-watch-metadata">First song</h1>
            <div id="owner"><div id="channel-name">Test artist</div></div>
            <video class="html5-main-video" playsinline></video>
            <script>
            // A twelve-second silent WAV in a real, unmuted video element.
            const bytes = new Uint8Array(44 + 96000), header = new DataView(bytes.buffer);
            for (const [i,s] of [[0,'RIFF'],[8,'WAVEfmt '],[36,'data']])
                bytes.set(new TextEncoder().encode(s), i);
            for (const [i,n] of [[4,96036],[16,16],[24,8000],[28,8000],[40,96000]])
                header.setUint32(i,n,true);
            for (const [i,n] of [[20,1],[22,1],[32,1],[34,8]]) header.setUint16(i,n,true);
            bytes.fill(128,44);
            const media = document.querySelector('video');
            media.src = URL.createObjectURL(new Blob([bytes], {type:'audio/wav'}));
            media.play();
            </script>
            """
        let detached = video.replacingOccurrences(of: "document.querySelector('video')",
            with: "new Audio(); media.title = 'First song'; navigator.mediaSession.metadata = new MediaMetadata({title:'First song', artist:'Test artist'})")
        let ad = detached.replacingOccurrences(of: "<script>", with: "<div class='player-controls'><button disabled aria-label='Предыдущая песня'></button><button disabled aria-label='Следующая песня'></button></div><script>")
        let playlist = video + """
            <div id="movie_player"><button class="ytp-prev-button" onclick="document.title='restart'"></button>
            <button class="ytp-next-button" onclick="document.title='next'"></button></div>
            <ytd-playlist-panel-video-renderer><a href="/watch?v=first&amp;list=test"
                onclick="document.title='previous';return false">First</a></ytd-playlist-panel-video-renderer>
            <ytd-playlist-panel-video-renderer selected></ytd-playlist-panel-video-renderer>
            """
        let session = detached + """
            <script>
            navigator.mediaSession.metadata.artwork = [{src:'https://sun9-47.vkuserphoto.ru/first'}];
            navigator.mediaSession.setActionHandler('nexttrack', () => document.title = 'next');
            navigator.mediaSession.setActionHandler('previoustrack', () => document.title = 'previous');
            </script>
            """
        let spotify = """
            <div data-testid="now-playing-widget">
              <a data-testid="context-item-link" id="song">First song</a>
              <a data-testid="context-item-info-artist">Test artist</a>
            </div>
            <button data-testid="control-button-playpause" aria-label="Pause"
                onclick="this.setAttribute('aria-label',this.getAttribute('aria-label')==='Pause'?'Слушать':'Pause')">Toggle</button>
            <button data-testid="control-button-skip-forward" onclick="document.title='next'">Next</button>
            <button data-testid="control-button-skip-back" onclick="document.title='previous'">Back</button>
            <span data-testid="playback-duration">3:00</span>
            <input type="range" aria-label="Change progress" max="1" step="0.01" value="0"
                   oninput="document.title=String(this.value*180)">
            """
        let soundcloud = """
            <div class="playControls">
              <a class="playbackSoundBadge__titleLink" title="First song"></a>
              <a class="playbackSoundBadge__lightLink">Test artist</a>
              <button class="playControl playing" onclick="this.classList.toggle('playing')">Toggle</button>
            </div>
            """
        let transport = """
            <button aria-label="Предыдущая песня" onclick="document.title='previous'">Back</button>
            <button aria-label="Следующая песня" onclick="document.title='next'">Next</button>
            <input type="range" aria-label="Управление таймкодом" min="0" max="180" value="20"
                 oninput="document.title=this.value">
            """
        let vk = """
            <div class="top_audio_player">
              <span class="top_audio_player_title">First song</span>
              <span class="top_audio_player_artist">Test artist</span>
              <div class="top_audio_player_play playing" onclick="this.classList.toggle('playing')"></div>
              \(transport)
            </div>
            """
        let yandex = """
            <div aria-labelledby="player-name"><h3 id="player-name">Плеер</h3>
              <a href="/album/1/track/1">First song</a><a href="/artist/1">Test artist</a>
              \(transport)
              <button aria-label="Пауза"
                onclick="this.setAttribute('aria-label',this.getAttribute('aria-label')==='Пауза'?'Воспроизведение':'Пауза')">Toggle</button>
            </div>
            """
        for (origin, url) in [("open.spotify.com", "https://i.scdn.co/image/abc"),
                              ("www.youtube.com", "https://i.ytimg.com/vi/abc/hqdefault.jpg"),
                              ("music.yandex.ru", "https://avatars.yandex.net/get-music-content/abc/200x200"),
                              ("music.yandex.ru", "https://music-avatars.music.yandex.net/get-music-content/abc/200x200"),
                              ("vk.ru", "https://sun9-47.vkuserphoto.ru/abc"),
                              ("vk.ru", "https://sun9-1.userapi.com/abc")] {
            try require(MusicArtwork.allowedURL(url, origin: origin) != nil &&
                        MusicArtwork.allowedURL(url, origin: "example.org") == nil,
                        "Cover CDN must match the document origin")
        }
        try require(MusicArtwork.allowedURL("https://sun9-47.vkuserphoto.ru/abc", origin: "music.yandex.ru") == nil &&
                    MusicArtwork.allowedURL("https://music-avatars.music.yandex.net.evil.example/cover", origin: "music.yandex.ru") == nil,
                    "Cover domains must not be shared across services or match an unrelated suffix")
        for bad in ["https://i.scdn.co.example.org/a", "http://i.scdn.co/a", "https://localhost/a",
                    "https://user@i.scdn.co/a", "https://i.scdn.co:8443/a"] {
            try require(MusicArtwork.allowedURL(bad, origin: "open.spotify.com") == nil, "Invalid artwork source")
        }
        for (origin, markup) in [("https://www.youtube.com/watch?v=fixture", video),
                                 ("https://www.youtube.com/watch?v=second&list=test", playlist),
                                 ("https://vk.ru/music", session),
                                 ("https://open.spotify.com/", spotify),
                                 ("https://vk.ru/audio", vk),
                                 ("https://vk.com/audio", detached),
                                 ("https://soundcloud.com/", soundcloud),
                                 ("https://music.yandex.ru/", yandex),
                                 ("https://music.yandex.ru/album/1", ad)] {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            configuration.mediaTypesRequiringUserActionForPlayback = []
            let page = WKWebView(frame: window.contentLayoutRect, configuration: configuration)
            let playback = MusicPlayback()
            let firstCover = NSImage(size: NSSize(width: 24, height: 24))
            let secondCover = NSImage(size: NSSize(width: 44, height: 44))
            playback.loadArtwork = { url in
                if url.lastPathComponent == "first" { return firstCover }
                guard url.lastPathComponent == "second" else { return nil }
                try? await Task.sleep(for: .milliseconds(850))
                return secondCover
            }
            playback.install(on: page)
            defer {
                playback.detach(page)
                page.stopLoading()
                window.contentView = nil
            }
            window.contentView = page
            window.orderFrontRegardless()
            page.loadHTMLString("""
                <!doctype html><meta charset="utf-8">
                <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; media-src blob:">
                <title>Service fixture</title>\(markup)
                """, baseURL: URL(string: origin))

            @MainActor func expectTrack(_ title: String, playing: Bool) async throws {
                let deadline = ProcessInfo.processInfo.systemUptime + 6
                repeat {
                    if let track = playback.track, track.playing == playing,
                       track.title == title && track.artist == "Test artist" { return }
                    try await Task.sleep(for: .milliseconds(60))
                } while ProcessInfo.processInfo.systemUptime < deadline
                let actual = playback.track.map { "\($0.title), \($0.artist), playing=\($0.playing)" } ?? "no track"
                throw TestFailure(description: "\(origin): expected \(title), playing=\(playing); received \(actual)")
            }

            if markup == ad {
                let deadline = ProcessInfo.processInfo.systemUptime + 5
                while ProcessInfo.processInfo.systemUptime < deadline {
                    if (try? await page.evaluateJavaScript("media.currentTime > 0.5")) as? Bool == true { break }
                    try await Task.sleep(for: .milliseconds(80))
                }
                let started = try await page.evaluateJavaScript("media.currentTime > 0.5")
                try require(started as? Bool == true && playback.track == nil, "Ad must not inherit the previous track")
                _ = try await page.evaluateJavaScript("document.querySelector('.player-controls').remove()")
            }
            try await expectTrack("First song", playing: true)
            playback.toggle()
            try await expectTrack("First song", playing: false)
            playback.toggle()
            try await expectTrack("First song", playing: true)
            if markup == vk || markup == yandex || markup == spotify || markup == playlist || markup == session {
                _ = try await page.evaluateJavaScript("window.skips = 0; new MutationObserver(records => window.skips += records.length).observe(document.querySelector('title'), {childList:true}); void 0")
                try require(playback.track?.canNext == true && playback.track?.canPrevious == true &&
                            playback.track?.canSeek == true, "Missing transport controls")
                let host = NSHostingView(rootView: MusicSurface(playback: playback, glass: Color.white,
                    width: 218, height: 36, room: 480, enabled: true, animated: true,
                    palette: AerPalette(.light, neutral: true)))
                host.frame = NSRect(x: 0, y: 0, width: 480, height: 150)
                page.addSubview(host)
                defer { host.removeFromSuperview() }
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(120))
                guard let swipe = swipeReceiver(in: host), playback.sourceCount == 1 else {
                    throw TestFailure(description: "A single player must support track swipes")
                }
                let point = swipe.convert(CGPoint(x: swipe.bounds.midX, y: swipe.bounds.midY), to: nil)
                _ = swipe.handle(at: point, phase: .began, momentum: [], dx: 50, dy: 0)
                _ = swipe.handle(at: point, phase: .cancelled, momentum: [], dx: 0, dy: 0)
                _ = swipe.handle(at: point, phase: .began, momentum: [], dx: -40, dy: 1)
                _ = swipe.handle(at: point, phase: .changed, momentum: [], dx: -50, dy: 1)
                let pending = try await page.evaluateJavaScript("window.skips")
                try require(pending as? Int == 0, "No skip before release or after cancellation")
                _ = swipe.handle(at: point, phase: .ended, momentum: [], dx: 0, dy: 0)
                _ = swipe.handle(at: point, phase: [], momentum: .began, dx: -80, dy: 0)
                let next = try await page.evaluateJavaScript("document.title")
                _ = swipe.handle(at: point, phase: .began, momentum: [], dx: 44, dy: 0)
                _ = swipe.handle(at: point, phase: .ended, momentum: [], dx: 0, dy: 0)
                let back = try await page.evaluateJavaScript("document.title")
                let skips = try await page.evaluateJavaScript("window.skips")
                try require(next as? String == "next" && back as? String == "previous" && skips as? Int == 2,
                            "Skip must reach the originating player for \(origin)")
            }
            if markup == session {
                _ = try await page.evaluateJavaScript("media.dispatchEvent(new Event('emptied')); void 0")
                try await Task.sleep(for: .milliseconds(100))
                try require(playback.track != nil, "An empty Audio between VK tracks must not expose a paused tab")
                try require(playback.track?.artwork === firstCover, "VK must start with the first cover")
                _ = try await page.evaluateJavaScript("""
                    navigator.mediaSession.metadata = new MediaMetadata({title:'Second song', artist:'Test artist'});
                    media.dispatchEvent(new Event('playing')); void 0
                    """)
                try await expectTrack("Second song", playing: true)
                try await Task.sleep(for: .milliseconds(400))
                try require(playback.track?.artwork === firstCover, "Keep artwork while waiting for VK metadata")
                _ = try await page.evaluateJavaScript("""
                    navigator.mediaSession.metadata.artwork = [{src:'https://sun9-47.vkuserphoto.ru/second'}];
                    media.dispatchEvent(new Event('playing')); void 0
                    """)
                try await Task.sleep(for: .milliseconds(450))
                try require(playback.track?.artwork === firstCover, "No placeholder during a slow download")
                try await Task.sleep(for: .milliseconds(750))
                try require(playback.track?.artwork === secondCover, "Replace the first cover directly")
                _ = try await page.evaluateJavaScript("""
                    navigator.mediaSession.metadata.artwork = [{src:'https://sun9-47.vkuserphoto.ru/missing'}];
                    media.dispatchEvent(new Event('playing')); void 0
                    """)
                try await Task.sleep(for: .milliseconds(300))
                try require(playback.track?.artwork == nil, "Do not keep stale artwork after download failure")
            }
            if markup == vk || markup == yandex || markup == spotify {
                playback.seek(to: 90)
                let seek = try await page.evaluateJavaScript("document.title")
                try require(seek as? String == "90",
                            "Skip and seek must reach the originating player")
            }
            if origin == "https://open.spotify.com/" {
                _ = try await page.evaluateJavaScript("document.getElementById('song').textContent = 'Second song'")
                try await expectTrack("Second song", playing: true)
                _ = try await page.evaluateJavaScript("document.querySelector('button').disabled = true")
                let deadline = ProcessInfo.processInfo.systemUptime + 4
                while playback.track != nil && ProcessInfo.processInfo.systemUptime < deadline {
                    try await Task.sleep(for: .milliseconds(60))
                }
                try require(playback.track == nil, "An unavailable Spotify player must release the island")
            }
            print("PASS: local music fixture for \(origin), metadata and playback controls")
        }
    }
}
#endif
