#if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
import SwiftUI
import UniformTypeIdentifiers
import ImageIO
import PDFKit
import AVKit
import WebKit

// Only images supplied as bytes need a file of our own for WebKit upload targets.
final class PocketImageFile {
    let url: URL
    private let directory: URL

    init?(data: Data, name: String = "Image") {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let identifier = CGImageSourceGetType(source),
              let type = UTType(identifier as String), type.conforms(to: .image),
              let ext = type.preferredFilenameExtension else { return nil }
        // WebKit often supplies TIFF for a dragged bitmap. Most upload widgets expect PNG.
        var payload = data
        var suffix = ext
        if type == .tiff, CGImageSourceGetCount(source) == 1,
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? Int,
           let height = properties[kCGImagePropertyPixelHeight] as? Int,
           height > 0, width <= 24_000_000 / height,
           let bitmap = CGImageSourceCreateImageAtIndex(source, 0, nil),
           let png = NSBitmapImageRep(cgImage: bitmap).representation(using: .png, properties: [:]) {
            payload = png
            suffix = "png"
        }
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("aer-pocket-" + UUID().uuidString, isDirectory: true)
        url = directory.appendingPathComponent(name).appendingPathExtension(suffix)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { return nil }
        do { try payload.write(to: url, options: .atomic) }
        catch {
            try? FileManager.default.removeItem(at: directory)
            return nil
        }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

// Only visible rows request a thumbnail. Serial decoding bounds transient
// ImageIO memory when the user scrolls or rapidly advances through a stack.
private final class PocketThumbnail {
    @MainActor var image: CGImage?
}

private actor PocketDecoder {
    static let shared = PocketDecoder()

    func decode(_ file: URL, pixels: Int) -> CGImage? {
        guard !Task.isCancelled, let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels
        ] as CFDictionary)
    }
}

struct PocketItem: Identifiable {
    fileprivate(set) var id = UUID()
    var pinned = false
    private(set) var details: String?
    let text: String
    let link: URL?
    private(set) var file: URL?
    private(set) var thumbnail: CGImage?
    private(set) var temporary: PocketImageFile?

    private var deferred: PocketThumbnail?
    var isImage: Bool { thumbnail != nil || deferred != nil }
    @MainActor var icon: CGImage? { thumbnail ?? deferred?.image }

    @MainActor func loadIcon() async -> CGImage? {
        if let deferred, deferred.image == nil, let file {
            deferred.image = await PocketDecoder.shared.decode(file, pixels: 64)
        }
        return icon
    }

    init?(file: URL) { self.init(file: file, deferThumbnail: false) }

    init?(file: URL, deferThumbnail: Bool) {
        guard file.isFileURL, file.host == nil || file.host == "" || file.host == "localhost",
              let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .contentTypeKey, .fileSizeKey]),
              values.isRegularFile == true, FileManager.default.isReadableFile(atPath: file.path) else { return nil }
        self.file = file
        link = nil
        text = file.lastPathComponent
        details = values.fileSize.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }
        if values.contentType?.conforms(to: .image) == true,
           let source = CGImageSourceCreateWithURL(file as CFURL, nil) {
            if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let width = properties[kCGImagePropertyPixelWidth] as? Int,
               let height = properties[kCGImagePropertyPixelHeight] as? Int {
                details = "\(width) × \(height)" + (details.map { " · " + $0 } ?? "")
            }
            if deferThumbnail, CGImageSourceGetType(source) != nil {
                deferred = PocketThumbnail()
                return
            }
            thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 64
            ] as CFDictionary)
        }
    }

    init?(imageData: Data, name: String = "Image") {
        guard let image = PocketImageFile(data: imageData, name: name) else { return nil }
        self.init(file: image.url)
        guard thumbnail != nil else { return nil }
        temporary = image
    }

    init?(text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        self.text = text
        link = nil
    }

    init?(link: URL) {
        guard ["https", "http"].contains(link.scheme?.lowercased() ?? ""), link.host != nil else { return nil }
        self.link = link
        text = link.absoluteString
    }

    // WebKit prioritizes file URLs over inline content, even inside rich text editors.
    func inlineWriter() -> NSPasteboardItem? {
        guard isImage, let file,
              let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let identifier = CGImageSourceGetType(source),
              var type = UTType(identifier as String) else { return nil }
        let data: Data
        if [.png, .jpeg, .gif, .webP].contains(type),
           let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 8 * 1024 * 1024,
           let original = try? Data(contentsOf: file, options: .mappedIfSafe) {
            data = original
        } else {
            // Bound the base64 preview for large files and convert non-web formats.
            guard let preview = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048
            ] as CFDictionary),
            let png = NSBitmapImageRep(cgImage: preview).representation(using: .png, properties: [:]) else { return nil }
            type = .png
            data = png
        }
        guard let mime = type.preferredMIMEType else { return nil }
        let item = NSPasteboardItem()
        item.setString("<img src='data:\(mime);base64,\(data.base64EncodedString())'>", forType: .html)
        item.setData(data, forType: NSPasteboard.PasteboardType(type.identifier))
        return item
    }

    func writer() -> NSPasteboardItem {
        let item = NSPasteboardItem()
        if let file {
            item.setString(file.absoluteString, forType: .fileURL)
            return item
        }
        item.setString(text, forType: .string)
        if link != nil { item.setString(text, forType: .URL) }
        return item
    }
}

// One transient collection per browser window. Nothing goes to the general pasteboard.
final class IslandPocket: ObservableObject {
    @Published private(set) var items: [PocketItem] = []
    @Published var targeted = false
    @Published var outgoing: UUID?
    // Reuse only the last decoded preview, never the file sent on drag.
    // Local originals can change outside aer between two clicks.
    private struct PreviewKey: Equatable {
        let id: UUID
        let pixels: Int
        let modified: Date
        let bytes: Int
    }
    private var lastPreview: (key: PreviewKey, image: CGImage)?
    private var expiry: Task<Void, Never>?

    private func clearPreview() {
        expiry?.cancel()
        expiry = nil
        lastPreview = nil
    }

    @MainActor func preview(_ item: PocketItem, pixels: Int) async -> CGImage? {
        guard enabled, let file = item.file else { return nil }
        var url = file
        url.removeAllCachedResourceValues()
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let date = values.contentModificationDate, let bytes = values.fileSize else {
            return await PocketDecoder.shared.decode(file, pixels: pixels)
        }
        let key = PreviewKey(id: item.id, pixels: pixels, modified: date, bytes: bytes)
        if let lastPreview, lastPreview.key == key { return lastPreview.image }
        guard let image = await PocketDecoder.shared.decode(file, pixels: pixels),
              !Task.isCancelled, enabled, items.contains(where: { $0.id == item.id }) else { return nil }
        clearPreview()
        lastPreview = (key, image)
        expiry = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            self?.clearPreview()
        }
        return image
    }

    private weak var linkSource: WKWebView?
    private var draggedLink: URL?

    private let trackedViews = NSHashTable<WKWebView>.weakObjects()
    private(set) var enabled = true
    private static let linkWorld = WKContentWorld.world(name: "aer.pocket.links")
    // WebKit may leave the preceding image on the drag board during a link drag.
    // The isolated bootstrap stays inert on new documents without the native handler.
    private static let linkTracking = """
        (() => {
            window.pocketLinks?.abort();
            if (!window.webkit?.messageHandlers?.pocketLink) return;
            const listeners = window.pocketLinks = new AbortController();
            const options = {capture: true, signal: listeners.signal};
            const send = href => window.webkit?.messageHandlers?.pocketLink?.postMessage(href);
            window.addEventListener('dragstart', event => {
                if (!event.isTrusted) return;
                const link = event.target.closest?.('a[href]');
                send(link && !event.target.closest('img') ? link.href : '');
                queueMicrotask(() => { if (event.defaultPrevented) send(''); });
            }, options);
            window.addEventListener('dragend', event => { if (event.isTrusted) send(''); }, options);
            window.addEventListener('pagehide', () => send(''), options);
        })()
        """

    @MainActor func installLinkTracking(on view: WKWebView) {
        trackedViews.add(view)
        let controller = view.configuration.userContentController
        if enabled { controller.add(PocketLinkHandler(self), contentWorld: Self.linkWorld, name: "pocketLink") }
        controller.addUserScript(WKUserScript(source: Self.linkTracking, injectionTime: .atDocumentStart,
                                               forMainFrameOnly: false, in: Self.linkWorld))
    }

    // Hide the stack without discarding unsent files. Leave accepted uploads
    // readable until their window closes, even if the user disables the pocket.
    @MainActor func setEnabled(_ value: Bool) {
        guard enabled != value else { return }
        enabled = value
        clearPreview()
        targeted = false
        linkSource = nil
        draggedLink = nil
        for view in trackedViews.allObjects {
            let controller = view.configuration.userContentController
            if value {
                controller.add(PocketLinkHandler(self), contentWorld: Self.linkWorld, name: "pocketLink")
            } else {
                controller.removeScriptMessageHandler(forName: "pocketLink", contentWorld: Self.linkWorld)
            }
            view.evaluateJavaScript(value ? Self.linkTracking : "window.pocketLinks?.abort(); delete window.pocketLinks",
                                    in: nil, in: Self.linkWorld, completionHandler: nil)
        }
    }

    @MainActor fileprivate func trackLink(_ href: String, from view: WKWebView) {
        guard enabled else { return }
        if href.isEmpty && linkSource !== view { return }
        linkSource = view
        draggedLink = href.isEmpty ? nil : URL(string: href)
    }

    @MainActor func receiveNativeDrop(from board: NSPasteboard, includesImage: Bool) -> Bool {
        guard enabled else { return false }
        defer { draggedLink = nil; linkSource = nil }
        if let draggedLink, let source = linkSource, destinations().contains(where: { $0 === source }),
           let link = PocketItem(link: draggedLink) {
            insert(link)
            return true
        }
        // SwiftUI can vend the contents of TXT and CSV files as plain text.
        // Preserve the native file URLs before asking for converted providers.
        if let entries = board.pasteboardItems, !entries.isEmpty,
           entries.allSatisfy({ $0.types.contains(.fileURL) }) {
            let files = entries.compactMap { entry in
                entry.string(forType: .fileURL).flatMap(URL.init(string:)).flatMap {
                    PocketItem(file: $0, deferThumbnail: true)
                }
            }
            if !files.isEmpty { items.insert(contentsOf: files.reversed(), at: 0) }
            return !files.isEmpty
        }
        return includesImage && receiveWebImage(from: board)
    }
    private let destinations: @MainActor () -> [WKWebView]
    private let armedViews = NSHashTable<WKWebView>.weakObjects()

    init(destinations: @escaping @MainActor () -> [WKWebView] = { [] }) {
        self.destinations = destinations
    }

    // Leave the native file representation intact for uploads. Only handle an
    // unclaimed drop in rich text, using the File WebKit gave that target.
    private static let editorDrop = """
    (() => {
        window.pocketDrag?.abort();
        const drag = window.pocketDrag = new AbortController();
        window.addEventListener('drop', event => {
            if (!event.isTrusted || event.defaultPrevented || event.dataTransfer?.files.length !== 1) return;
            const target = event.target;
            if (!target.isContentEditable || target.closest('input,textarea,[contenteditable="plaintext-only"]')) return;
            const file = event.dataTransfer.files[0];
            if (!file.type.startsWith('image/')) return;
            let editor = target;
            while (editor.parentElement?.isContentEditable) editor = editor.parentElement;
            const range = document.caretRangeFromPoint(event.clientX, event.clientY);
            if (!range || !editor.contains(range.startContainer)) return;
            event.preventDefault();
            const reader = new FileReader();
            reader.onload = () => {
                if (!editor.isConnected || !editor.isContentEditable || !editor.contains(range.startContainer)) return;
                editor.focus({preventScroll: true});
                range.collapse(true);
                const selection = window.getSelection();
                selection.removeAllRanges();
                selection.addRange(range);
                document.execCommand('insertImage', false, reader.result);
            };
            reader.readAsDataURL(file);
        }, {signal: drag.signal, once: true});
    })()
    """

    @MainActor func begin(_ item: PocketItem) {
        outgoing = item.id
        guard item.isImage else { return }
        for view in destinations() {
            armedViews.add(view)
            view.evaluateJavaScript(Self.editorDrop, in: nil, in: .world(name: "aer.pocket"), completionHandler: nil)
        }
    }

    // A site can read a dropped File later, e.g. when the user submits its form.
    private var delivered: [URL: PocketImageFile] = [:]

    func insert(_ item: PocketItem) { items.insert(item, at: 0) }
    @MainActor func applyImage(_ copy: PocketItem, to id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }), copy.isImage else { return }
        var replacement = copy
        replacement.id = id
        replacement.pinned = items[index].pinned
        clearPreview()
        items[index] = replacement
    }

    func togglePin(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].pinned.toggle()
    }

    func remove(_ id: UUID) {
        if lastPreview?.key.id == id { clearPreview() }
        items.removeAll { $0.id == id }
    }

    @MainActor func finish(_ operation: NSDragOperation) {
        for view in armedViews.allObjects {
            view.evaluateJavaScript("window.pocketDrag?.abort(); delete window.pocketDrag",
                                    in: nil, in: .world(name: "aer.pocket"), completionHandler: nil)
        }
        armedViews.removeAllObjects()
        if let outgoing, operation.contains(.copy), let item = items.first(where: { $0.id == outgoing }) {
            if let image = item.temporary { delivered[image.url] = image }
            if !item.pinned { remove(outgoing) }
        }
        outgoing = nil
    }

    // WebKit promises a file and offers pixels in the same drag. Snapshot those
    // bytes before the drag ends, without waiting for a promised URL to resolve.
    func receiveWebImage(from board: NSPasteboard) -> Bool {
        guard let entries = board.pasteboardItems, entries.count == 1, let entry = entries.first,
              !entry.types.contains(.fileURL),
              entry.types.contains(.init("com.apple.webarchive")) ||
              entry.types.contains(.init("com.apple.pasteboard.promised-file-url")) else { return false }
        for type in [NSPasteboard.PasteboardType.png, .init(UTType.jpeg.identifier),
                     .init(UTType.gif.identifier), .init(UTType.webP.identifier), .tiff] {
            if let data = entry.data(forType: type), let image = PocketItem(imageData: data) {
                insert(image)
                return true
            }
        }
        return false
    }

    func receive(_ provider: NSItemProvider) {
        guard enabled else { return }
        // A WebKit image may also advertise its source URL and alt text.
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        guard let type = types.first(where: { $0 == .fileURL })
                ?? types.first(where: { [.png, .jpeg, .gif, .webP].contains($0) })
                ?? types.first(where: { $0.conforms(to: .image) })
                ?? types.first(where: { $0.conforms(to: .url) })
                ?? types.first(where: { $0.conforms(to: .plainText) }) else { return }
        provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { [weak self] data, _ in
            guard let data else { return }
            let item: PocketItem?
            if type.conforms(to: .fileURL) {
                item = URL(dataRepresentation: data, relativeTo: nil).flatMap(PocketItem.init(file:))
            } else if type.conforms(to: .image) {
                item = PocketItem(imageData: data)
            } else if type.conforms(to: .url) {
                item = URL(dataRepresentation: data, relativeTo: nil).flatMap(PocketItem.init(link:))
            } else {
                let encoding: String.Encoding = type == .utf16PlainText ? .utf16 : .utf8
                item = String(data: data, encoding: encoding).flatMap(PocketItem.init(text:))
            }
            if let item {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.enabled else { return }
                    self.insert(item)
                }
            }
        }
    }
}

@MainActor private final class PocketLinkHandler: NSObject, WKScriptMessageHandler {
    weak var pocket: IslandPocket?
    init(_ pocket: IslandPocket) { self.pocket = pocket }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let view = message.webView, let href = message.body as? String else { return }
        pocket?.trackLink(href, from: view)
    }
}

private struct PocketDrop: DropDelegate {
    static let types: [UTType] = [.fileURL, .image, .url, .plainText]
    let pocket: IslandPocket

    func validateDrop(info: DropInfo) -> Bool {
        pocket.enabled && pocket.outgoing == nil && info.hasItemsConforming(to: Self.types)
    }
    func dropEntered(info: DropInfo) { pocket.targeted = true }
    func dropExited(info: DropInfo) { pocket.targeted = false }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .copy) }
    func performDrop(info: DropInfo) -> Bool {
        pocket.targeted = false
        guard validateDrop(info: info) else { return false }
        if pocket.receiveNativeDrop(from: NSPasteboard(name: .drag), includesImage: info.hasItemsConforming(to: [.image])) {
            return true
        }
        let providers = info.itemProviders(for: Self.types)
        providers.forEach(pocket.receive)
        return !providers.isEmpty
    }
}

struct PocketDestination: ViewModifier {
    @Environment(\.musicPlacement) private var placement
    private var preferences = IslandPreferences()
    let active: Bool
    func body(content: Content) -> some View {
        if let placement {
            // Changing supported types preserves the native editor and its selection.
            let accepts = active && preferences.showsPocket && placement.enabled
            content.onDrop(of: accepts ? PocketDrop.types : [], delegate: PocketDrop(pocket: placement.pocket))
        } else {
            content
        }
    }
}

/// A sidebar address has no spare horizontal room for the toolbar stack.
struct SidebarPocketButton: View {
    @ObservedObject var pocket: IslandPocket
    @Binding var open: Bool
    let palette: AerPalette
    let animated: Bool
    let reveal: () -> Void

    var body: some View {
        Group {
            if pocket.targeted || !pocket.items.isEmpty {
                Button { open.toggle() } label: {
                    HStack(spacing: 7) {
                        Image(systemName: pocket.targeted ? "tray.and.arrow.down.fill" : "square.stack.fill")
                        Text(AerL10n.string("Pocket")).lineLimit(1)
                        Spacer(minLength: 2)
                        Text(verbatim: String(pocket.items.count)).monospacedDigit()
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(open || pocket.targeted ? palette.accent : palette.ink)
                    .padding(.horizontal, 10).frame(height: 32)
                    .background(palette.ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                    .contentShape(Rectangle())
                }
                .buttonStyle(AerControlButtonStyle(palette: palette, cornerRadius: 10))
                .onDrop(of: PocketDrop.types, delegate: PocketDrop(pocket: pocket))
                .inspectTabsLayout("sidebar-pocket")
                .padding(.horizontal, 12).padding(.bottom, 10)
                .transition(.opacity.combined(with: .offset(y: 5)))
            }
        }
        .animation(animated ? .smooth(duration: 0.22) : nil, value: pocket.items.isEmpty)
        .onChange(of: pocket.items.count) { previous, count in
            if count > previous { reveal() }
            if count == 0 { open = false }
        }
    }
}

struct SidebarPocketPanel: View {
    @ObservedObject var pocket: IslandPocket
    @Binding var open: Bool
    let palette: AerPalette
    let sideWidth: CGFloat
    let onRight: Bool
    let size: CGSize
    @Environment(\.musicPlacement) private var placement
    private var island = IslandPreferences()
    @Namespace private var transition
    @State private var previewID: UUID?
    @State private var enlarged = false

    var body: some View {
        let selected = pocket.items.first { $0.id == previewID }
        let animated = placement?.animated == true && island.motion
        let width = min(selected == nil ? 326 : (enlarged ? 710 : 460), max(0, size.width - sideWidth - 24))
        let height = min(max(0, size.height - 88), selected == nil ? CGFloat(min(5, pocket.items.count) * 34 + 6) : (enlarged ? 560 : 344))
        ZStack {
            if open && !pocket.items.isEmpty {
                VStack(spacing: 0) {
                    if let selected {
                        PocketPreview(pocket: pocket, item: selected, palette: palette, namespace: transition,
                                      animated: animated, enlarged: $enlarged, select: { previewID = $0 },
                                      dismiss: { open = false }, openLink: { open = false; placement?.openLink($0) })
                            .inspectTabsLayout("pocket-preview")
                    } else {
                        PocketList(pocket: pocket, palette: palette, namespace: transition) { previewID = $0 }
                            .background {
                                PocketEvents(outside: { open = false }) { key in
                                    guard key == 53 else { return false }
                                    open = false
                                    return true
                                }
                            }
                    }
                }
                .frame(width: width, height: height)
                .padding(.top, 10)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .shadow(color: palette.shadow, radius: 14, y: 6)
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(key: MusicPanelBounds.self, value: proxy.frame(in: .named("aer-tabs")))
                    }
                }
                .inspectTabsLayout("sidebar-pocket-panel")
                .opacity(placement?.editor.wrappedValue == nil ? 1 : 0)
                .allowsHitTesting(placement?.editor.wrappedValue == nil)
                .transition(.opacity.combined(with: .offset(y: 6)))
            }
        }
        .padding(onRight ? .trailing : .leading, sideWidth + 10)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: onRight ? .bottomTrailing : .bottomLeading)
        .animation(animated ? .smooth(duration: 0.22) : nil, value: open)
        .animation(animated ? .smooth(duration: 0.24) : nil, value: previewID)
        .animation(animated ? .smooth(duration: 0.24) : nil, value: enlarged)
        .onChange(of: open) { _, shown in if !shown { previewID = nil; enlarged = false } }
        .onChange(of: pocket.outgoing) { previous, current in
            if previous != nil && current == nil { open = false }
        }
    }
}

struct PocketList: View {
    @ObservedObject var pocket: IslandPocket
    let palette: AerPalette
    let namespace: Namespace.ID
    let preview: (UUID) -> Void
    @State private var hovered: UUID?

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(pocket.items) { item in
                    HStack(spacing: 6) {
                        HStack(spacing: 8) {
                            Image(systemName: "circle.grid.2x3.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(hovered == item.id ? palette.accent : palette.subtle)
                            PocketIcon(item: item, palette: palette)
                                .frame(width: 24, height: 24)
                                .matchedGeometryEffect(id: item.id, in: namespace)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(verbatim: item.text).lineLimit(1).truncationMode(.middle)
                                if item.isImage && hovered == item.id {
                                    Text(AerL10n.string("Drag to upload or insert"))
                                        .font(.system(size: 10)).foregroundStyle(palette.subtle).lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, 6)
                        .frame(height: 34)
                        .background {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(palette.accent.opacity(hovered == item.id ? 0.12 : 0.035))
                                .padding(.vertical, 1)
                        }
                        .overlay { PocketDrag(item: item, pocket: pocket, click: { preview(item.id) }) }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(item.text)
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { preview(item.id) }
                        .onHover { inside in
                            if inside { hovered = item.id }
                            else if hovered == item.id { hovered = nil }
                        }
                        .help(AerL10n.string(item.isImage ? "Drag to upload or insert" : item.file == nil ? "Drag onto the page" : "Drag to a file upload area") + "\n" + item.text)
                        PocketPin(item: item, pocket: pocket, palette: palette)
                        Button { pocket.remove(item.id) } label: {
                            Image(systemName: "xmark").font(.system(size: 10, weight: .medium))
                                .foregroundStyle(palette.subtle).frame(width: 24, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(AerL10n.string("Remove from pocket"))
                    }
                    .padding(.horizontal, 12)
                }
            }
        }
        .background {
            PocketEvents { key in
                guard key == 49, let hovered, pocket.outgoing == nil else { return false }
                preview(hovered)
                return true
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .font(.system(size: 13)).foregroundStyle(palette.ink)
        .padding(.bottom, 6)
        .background {
            GeometryReader { panel in
                Color.clear.preference(key: MusicPanelBounds.self, value: panel.frame(in: .named("aer-tabs")))
                    .contentShape(Rectangle()).onTapGesture {}
            }
        }
    }
}

// SwiftUI onDrag doesn't report whether the destination accepted the copy.
private struct PocketDrag: NSViewRepresentable {
    let item: PocketItem
    let pocket: IslandPocket
    var click: (() -> Void)? = nil
    var magnify: ((CGFloat) -> Void)? = nil
    func makeNSView(context: Context) -> Source { Source() }
    func updateNSView(_ view: Source, context: Context) {
        view.click = click
        view.magnify = magnify
        view.item = item
        view.pocket = pocket
    }

    final class Source: NSView, NSDraggingSource {
        var item: PocketItem?
        var pocket: IslandPocket?
        var click: (() -> Void)?
        var magnify: ((CGFloat) -> Void)?
        private var scale: CGFloat = 1
        override func magnify(with event: NSEvent) {
            guard let magnify else { return }
            scale = min(4, max(1, scale * (1 + event.magnification)))
            if !event.phase.intersection([.ended, .cancelled]).isEmpty { scale = 1 }
            magnify(scale)
        }
        private var start: NSPoint?
        override func mouseUp(with event: NSEvent) {
            defer { start = nil }
            guard start != nil, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
            click?()
        }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
        override func mouseDown(with event: NSEvent) { start = event.locationInWindow }
        override func mouseDragged(with event: NSEvent) {
            guard let start, let item, let pocket, pocket.outgoing == nil,
                  hypot(start.x - event.locationInWindow.x, start.y - event.locationInWindow.y) > 3 else { return }
            self.start = nil
            if let file = item.file, !FileManager.default.isReadableFile(atPath: file.path) {
                NSSound.beep()
                return
            }
            let inline = item.isImage && event.modifierFlags.contains(.option)
            guard let writer = inline ? item.inlineWriter() : item.writer() else {
                NSSound.beep()
                return
            }
            let drag = NSDraggingItem(pasteboardWriter: writer)
            let dragBounds = NSRect(x: 0, y: 0, width: min(252, bounds.width), height: 34)
            let image = NSImage(size: dragBounds.size)
            image.lockFocus()
            NSColor.controlBackgroundColor.setFill()
            NSBezierPath(roundedRect: dragBounds, xRadius: 10, yRadius: 10).fill()
            var label = dragBounds.insetBy(dx: 9, dy: 8)
            if let thumbnail = item.icon {
                let scale = 24 / CGFloat(max(thumbnail.width, thumbnail.height))
                let size = NSSize(width: CGFloat(thumbnail.width) * scale, height: CGFloat(thumbnail.height) * scale)
                NSImage(cgImage: thumbnail, size: size).draw(at: NSPoint(x: 8, y: dragBounds.midY - size.height / 2),
                                                          from: .zero, operation: .sourceOver, fraction: 1)
                label.origin.x += 32
                label.size.width -= 32
            }
            (item.text as NSString).draw(in: label,
                withAttributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor])
            image.unlockFocus()
            let cursor = convert(event.locationInWindow, from: nil)
            drag.setDraggingFrame(dragBounds.offsetBy(dx: cursor.x - 22, dy: cursor.y - 17), contents: image)
            pocket.begin(item)
            beginDraggingSession(with: [drag], event: event, source: self)
        }
        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            pocket?.finish(operation)
        }
    }
}

private struct PocketIcon: View {
    let item: PocketItem
    let palette: AerPalette
    @State private var loaded: CGImage?
    var body: some View {
        if let thumbnail = item.icon ?? loaded {
            Image(decorative: thumbnail, scale: 2).resizable().scaledToFill()
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        } else if item.isImage {
            Image(systemName: "photo").foregroundStyle(palette.subtle)
                .task(id: item.id) { loaded = await item.loadIcon() }
        } else if let file = item.file {
            Image(nsImage: NSWorkspace.shared.icon(forFile: file.path)).resizable().scaledToFit()
        } else {
            Image(systemName: item.link == nil ? "text.alignleft" : "link")
                .foregroundStyle(palette.accent)
        }
    }
}

private struct PocketPin: View {
    let item: PocketItem
    let pocket: IslandPocket
    let palette: AerPalette
    var body: some View {
        PocketAction(symbol: item.pinned ? "pin.fill" : "pin", label: item.pinned ? "Unpin from pocket" : "Pin in pocket") {
            pocket.togglePin(item.id)
        }
        .foregroundStyle(item.pinned ? palette.accent : palette.subtle)
    }
}

struct PocketAction: View {
    let symbol: String
    let label: String
    let action: () -> Void
    @State private var hovered = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 24, height: 28)
                .background(.primary.opacity(hovered ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityLabel(AerL10n.string(label))
        .help(AerL10n.string(label))
    }
}

// Observe shortcuts without taking first responder from the live web page.
struct PocketEvents: NSViewRepresentable {
    var outside: (() -> Void)? = nil
    let key: (UInt16) -> Bool
    func makeNSView(context: Context) -> Observer { Observer() }
    func updateNSView(_ view: Observer, context: Context) { view.actions = self }
    static func dismantleNSView(_ view: Observer, coordinator: ()) { view.stop() }
    final class Observer: NSView {
        var actions: PocketEvents?
        var monitor: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
                guard let self, let window = self.window, event.window === window, let actions = self.actions else { return event }
                if event.type == .keyDown {
                    guard event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return event }
                    if actions.key(event.keyCode) { return nil }
                } else if !self.bounds.contains(self.convert(event.locationInWindow, from: nil)) {
                    actions.outside?()
                }
                return event
            }
        }
        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

struct PocketPreview: View {
    @ObservedObject var pocket: IslandPocket
    let item: PocketItem
    let palette: AerPalette
    let namespace: Namespace.ID
    let animated: Bool
    @Binding var enlarged: Bool
    let select: (UUID?) -> Void
    let dismiss: () -> Void
    let openLink: (URL) -> Void
    @Environment(\.musicPlacement) private var placement
    @State private var source: PocketEditorSource?
    @State private var panelFrame = CGRect.zero
    @State private var strip = false
    @State private var reverse = false
    @State private var pull: CGFloat = 0
    @State private var copied: UUID?
    @State private var error: String?
    private var index: Int { pocket.items.firstIndex(where: { $0.id == item.id }) ?? 0 }
    private var title: String {
        item.file?.lastPathComponent ?? item.link?.host ?? AerL10n.string("Pocket text")
    }

    private func move(_ step: Int) {
        guard !pocket.items.isEmpty, step != 0 else { return }
        let count = pocket.items.count
        reverse = step < 0
        select(pocket.items[(index + step + count) % count].id)
    }

    var body: some View {
        VStack(spacing: 5) {
            HStack(spacing: 5) {
                PocketAction(symbol: "chevron.left", label: "Back") { select(nil) }
                Text(verbatim: title).font(.system(size: 13, weight: .semibold))
                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                    .overlay { PocketDrag(item: item, pocket: pocket) }
                Text(verbatim: "\(index + 1) / \(pocket.items.count)").font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(palette.subtle)
                PocketPin(item: item, pocket: pocket, palette: palette)
                PocketAction(symbol: enlarged ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                             label: enlarged ? "Shrink preview" : "Expand preview") { enlarged.toggle() }
            }
            .padding(.horizontal, 3)
            GeometryReader { geo in
                PocketContent(item: item, pocket: pocket, palette: palette, enlarged: enlarged)
                    .id(item.file)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .background(palette.ink.opacity(0.045))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .matchedGeometryEffect(id: item.id, in: namespace)
                    .offset(x: animated ? pull * geo.size.width : 0)
                    .id(item.id)
                    .transition(.asymmetric(
                        insertion: .move(edge: reverse ? .leading : .trailing).combined(with: .opacity),
                        removal: .move(edge: reverse ? .trailing : .leading).combined(with: .opacity)))
            }
            .clipped()
            .background {
                if pocket.items.count > 1 {
                    IslandSwipeMonitor(drag: { pull = $0 }, release: { step, _ in
                        withAnimation(animated ? .spring(duration: 0.28, bounce: 0.06) : nil) {
                            pull = 0
                            move(step)
                        }
                    })
                }
            }
            HStack(spacing: 4) {
                PocketAction(symbol: "chevron.left", label: "Previous item") { move(-1) }
                PocketAction(symbol: "chevron.right", label: "Next item") { move(1) }
                if let details = item.details {
                    Text(verbatim: details).font(.system(size: 11)).foregroundStyle(palette.subtle)
                        .lineLimit(1).padding(.leading, 6).layoutPriority(-1)
                }
                Spacer(minLength: 0)
                if let link = item.link {
                    PocketAction(symbol: "arrow.up.right", label: "Open") { openLink(link) }
                }
                PocketAction(symbol: copied == item.id ? "checkmark" : "doc.on.doc", label: "Copy") {
                    let board = NSPasteboard.general
                    board.clearContents()
                    if board.writeObjects([item.writer()]) { copied = item.id }
                }
                if item.isImage {
                    PocketAction(symbol: "pencil", label: "Edit image") {
                        guard let source, source.id == item.id else { return }
                        strip = false
                        placement?.editor.wrappedValue = PocketEditorSession(item: item, source: source, panel: panelFrame, animated: animated)
                    }
                    .disabled(source?.id != item.id || source?.file != item.file)
                    .inspectTabsLayout("pocket-edit")
                }
                PocketAction(symbol: "square.and.arrow.down", label: "Save a copy", action: save)
                PocketAction(symbol: "trash", label: "Remove from pocket") {
                    if pocket.items.count > 1 { move(1) } else { dismiss() }
                    pocket.remove(item.id)
                }
            }
            .frame(height: 32).contentShape(Rectangle())
        }
        .padding(.horizontal, 12).padding(.bottom, 6)
        .overlay(alignment: .bottom) {
            if strip && pocket.items.count > 1 {
                thumbnails.padding(.horizontal, 14).padding(.bottom, 40)
                    .transition(.opacity.combined(with: .offset(y: 6)))
            }
        }
        .background {
            GeometryReader { bounds in
                AerToolbarPointerReader(shape: .roundedRectangle(cornerRadius: 12)) { pointer in
                    let distance = bounds.size.height - (pointer.location?.y ?? -100)
                    let show = distance <= (strip ? 94 : 42)
                    if strip != show { strip = show }
                }
            }
        }
        .foregroundStyle(palette.ink)
        .animation(animated ? .easeOut(duration: 0.16) : nil, value: strip)
        .task(id: copied) {
            guard copied != nil else { return }
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { copied = nil }
        }
        .background {
            GeometryReader { panel in
                let frame = panel.frame(in: .named("aer-tabs"))
                Color.clear.preference(key: MusicPanelBounds.self, value: frame)
                    .onChange(of: frame, initial: true) { _, rect in panelFrame = rect }
                    .contentShape(Rectangle()).onTapGesture {}
            }
            if placement?.editor.wrappedValue == nil {
                previewEvents
            }
        }
        .onPreferenceChange(PocketEditorSourceKey.self) { source = $0 }
        .onDisappear {
            if placement?.editor.wrappedValue?.item.id == item.id { placement?.editor.wrappedValue = nil }
        }
        .alert(error ?? "", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {}
    }

    private var previewEvents: some View {
        PocketEvents(outside: dismiss) { code in
            guard pocket.outgoing == nil else { return false }
            switch code {
            case 53, 49: select(nil)
            case 123: move(-1)
            case 124: move(1)
            default: return false
            }
            return true
        }
    }

    private var thumbnails: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 5) {
                    ForEach(pocket.items) { entry in
                        Button {
                            reverse = (pocket.items.firstIndex { $0.id == entry.id } ?? index) < index
                            select(entry.id)
                        } label: {
                            PocketIcon(item: entry, palette: palette)
                                .frame(width: 28, height: 28).padding(3)
                                .overlay(RoundedRectangle(cornerRadius: 8)
                                    .stroke(entry.id == item.id ? palette.accent : .clear, lineWidth: 2))
                        }
                        .buttonStyle(.plain).id(entry.id).help(entry.text)
                        .accessibilityLabel(entry.text)
                    }
                }.padding(6)
            }
            .frame(maxWidth: CGFloat(pocket.items.count * 39 + 7)).frame(height: 46)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 13))
            .shadow(color: palette.shadow, radius: 6, y: 2)
            .onChange(of: item.id, initial: true) { _, id in proxy.scrollTo(id, anchor: .center) }
        }
    }

    private func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = item.file?.lastPathComponent ?? title + ".txt"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            if let file = item.file {
                guard file.standardizedFileURL != destination.standardizedFileURL else { return }
                if !FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.copyItem(at: file, to: destination)
                    return
                }
                let temporary = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
                try FileManager.default.copyItem(at: file, to: temporary)
                defer { try? FileManager.default.removeItem(at: temporary) }
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
            } else {
                try item.text.write(to: destination, atomically: true, encoding: .utf8)
            }
        } catch { self.error = error.localizedDescription }
    }
}

private struct PocketContent: View {
    let item: PocketItem
    let pocket: IslandPocket
    let palette: AerPalette
    let enlarged: Bool
    @State private var image: CGImage?
    @State private var text: String?
    @State private var missing = false
    @State private var zoom: CGFloat = 1
    private var type: UTType? { item.file.flatMap { UTType(filenameExtension: $0.pathExtension) } }

    var body: some View {
        ZStack {
            if missing {
                Label(AerL10n.string("File unavailable"), systemImage: "doc.badge.ellipsis")
            } else if item.isImage {
                if let preview = image ?? item.icon {
                    Image(decorative: preview, scale: 1).resizable().scaledToFit()
                        .background {
                            if let image {
                                GeometryReader { bounds in
                                    Color.clear.preference(key: PocketEditorSourceKey.self, value:
                                        PocketEditorSource(id: item.id, file: item.file, image: image, frame: bounds.frame(in: .named("aer-tabs"))))
                                }
                            }
                        }
                        .scaleEffect(zoom)
                        .overlay { PocketDrag(item: item, pocket: pocket, magnify: { zoom = $0 }) }
                } else {
                    ProgressView().controlSize(.small)
                }
            } else if let file = item.file, type?.conforms(to: .pdf) == true {
                PocketPDF(file: file)
            } else if let file = item.file, type?.conforms(to: .movie) == true || type?.conforms(to: .audio) == true {
                PocketMedia(file: file)
            } else if let value = text ?? (item.file == nil && item.link == nil ? item.text : nil) {
                ScrollView {
                    Text(verbatim: value).textSelection(.enabled).font(.system(size: 13))
                        .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                }
            } else {
                VStack(spacing: 10) {
                    PocketIcon(item: item, palette: palette)
                        .font(.system(size: 32, weight: .light))
                        .frame(width: 54, height: 54)
                    Text(verbatim: item.text).font(.system(size: 13)).lineLimit(4)
                        .multilineTextAlignment(.center)
                }
                .padding(12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if !missing && !item.isImage && (item.link != nil || (item.file != nil && text == nil &&
                type?.conforms(to: .pdf) != true && type?.conforms(to: .movie) != true && type?.conforms(to: .audio) != true)) {
                PocketDrag(item: item, pocket: pocket)
            }
        }
        .onDisappear { image = nil; text = nil }
        .task(id: enlarged || zoom > 1) {
            guard let file = item.file else { return }
            missing = !FileManager.default.isReadableFile(atPath: file.path)
            guard !missing else { return }
            if item.isImage {
                let pixels = enlarged || zoom > 1 ? 1800 : 900
                let loaded = await pocket.preview(item, pixels: pixels)
                guard !Task.isCancelled else { return }
                image = loaded
                missing = loaded == nil
            } else if type?.conforms(to: .text) == true || type?.conforms(to: .json) == true {
                let loaded = await Task.detached(priority: .userInitiated) { () -> String? in
                    guard let input = try? FileHandle(forReadingFrom: file) else { return nil }
                    defer { try? input.close() }
                    guard let bytes = try? input.read(upToCount: 128 * 1024 + 1) else { return "" }
                    let value = String(decoding: bytes.prefix(128 * 1024), as: UTF8.self)
                    return bytes.count > 128 * 1024 ? value + "\n…" : value
                }.value
                if !Task.isCancelled { text = loaded }
            }
        }
    }
}

private struct PocketPDF: NSViewRepresentable {
    let file: URL
    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.document = PDFDocument(url: file)
        return view
    }
    func updateNSView(_ view: PDFView, context: Context) {}
}

private struct PocketMedia: NSViewRepresentable {
    let file: URL
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.player = AVPlayer(url: file)
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {}
    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}
#endif

#if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
private struct PocketEditorSourceKey: PreferenceKey {
    static let defaultValue: PocketEditorSource? = nil
    static func reduce(value: inout PocketEditorSource?, nextValue: () -> PocketEditorSource?) {
        value = nextValue() ?? value
    }
}

struct PocketEditorSource: Equatable {
    let id: UUID
    let file: URL?
    let image: CGImage
    let frame: CGRect
}

struct PocketEditorSession {
    let item: PocketItem
    let source: PocketEditorSource
    let panel: CGRect
    let animated: Bool
}
#endif
