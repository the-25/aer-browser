#if AER_BUILD_PREVIEW || AER_BACK_HISTORY_TESTING
import AppKit
import SwiftUI
import WebKit

/// Local demo captures only: no browsing screenshots are saved or fetched.
@MainActor final class BackHistorySnapshots {
    private struct Entry {
        weak var view: WKWebView?
        let item: WKBackForwardListItem
        let image: NSImage
    }
    private var entries: [Entry] = []
    private var pending = false

    static func permits(_ response: URLResponse) -> Bool {
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
              let url = response.url, url.scheme == "http", url.host == "127.0.0.1", url.port != nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.hasPrefix("/aer-preview/history/"), response.mimeType == "text/html" else { return false }
        return response.value(forHTTPHeaderField: "X-Aer-History-Demo") == "snapshot"
    }

    func image(for item: WKBackForwardListItem, in view: WKWebView) -> NSImage? {
        entries.first { $0.view === view && $0.item === item }?.image
    }

    func capture(_ view: WKWebView, url: URL) {
        guard !pending, view.window != nil, view.url == url,
              let item = view.backForwardList.currentItem, item.url == url,
              view.bounds.width >= 24, view.bounds.height >= 24 else { return }
        let config = WKSnapshotConfiguration()
        // Crop to a short viewport preview; cap its output width independently
        // of the WebView's size. One request and eight small images per window.
        config.rect = CGRect(x: 0, y: 0, width: view.bounds.width,
                             height: min(view.bounds.height, view.bounds.width * 0.52))
        config.snapshotWidth = NSNumber(value: 240)
        config.afterScreenUpdates = true
        pending = true
        view.takeSnapshot(with: config) { [weak self, weak view] image, _ in
            guard let self else { return }
            self.pending = false
            guard let view, view.url == url, view.backForwardList.currentItem === item, let image else { return }
            self.entries.removeAll { $0.view == nil || ($0.view === view && $0.item === item) }
            self.entries.append(Entry(view: view, item: item, image: image))
            if self.entries.count > 8 { self.entries.removeFirst(self.entries.count - 8) }
        }
    }
}

struct BackHistoryCard {
    let title: String
    let host: String?
    let icon: NSImage?
    let thumbnail: NSImage?
}

struct BackHistoryLayout {
    static let width: CGFloat = 276
    static let rowHeight: CGFloat = 68
    static let gap: CGFloat = 3
    static let padding: CGFloat = 6
    let origin: CGPoint
    let count: Int

    init(button: CGRect, canvasWidth: CGFloat, count: Int) {
        self.origin = CGPoint(x: max(8, min(button.minX - 4, canvasWidth - Self.width - 8)), y: button.maxY + 8)
        self.count = count
    }

    var height: CGFloat {
        Self.padding * 2 + CGFloat(count) * Self.rowHeight + CGFloat(max(0, count - 1)) * Self.gap
    }

    func item(at point: CGPoint) -> Int? {
        for index in 0..<count {
            let row = CGRect(x: origin.x + Self.padding,
                             y: origin.y + Self.padding + CGFloat(index) * (Self.rowHeight + Self.gap),
                             width: Self.width - Self.padding * 2, height: Self.rowHeight)
            if RoundedRectangle(cornerRadius: 10).path(in: row).contains(point) { return index }
        }
        return nil
    }
}

@MainActor final class BackHistoryPreviewState: ObservableObject {
    struct Presentation {
        let layout: BackHistoryLayout
        let cards: [BackHistoryCard]
    }

    @Published private(set) var presentation: Presentation?
    @Published private(set) var highlighted: Int?
    private var press: Press?

    private final class Press {
        let pageID: String
        weak var view: WKWebView?
        let current: WKBackForwardListItem
        let start: CGPoint
        var targets: [WKBackForwardListItem] = []
        var cancelled = false

        init(pageID: String, view: WKWebView, current: WKBackForwardListItem, start: CGPoint) {
            self.pageID = pageID
            self.view = view
            self.current = current
            self.start = start
        }
    }

    /// Own the pointer sequence only when it begins on an enabled Back button.
    /// AppKit/SwiftUI can otherwise capture the down and bypass local drag/up
    /// monitors. The existing Button is still the keyboard/accessibility path.
    func handle(_ event: NSEvent, on surface: AerToolbarPointerView, model: BrowserModel,
                enabled: Bool, animates: Bool) -> Bool {
        guard let window = surface.window, let content = window.contentView else { return false }
        if event.type == .leftMouseDown {
            cancel()
            press = nil
        }
        guard event.window === window else {
            if press != nil, event.type == .leftMouseDragged || event.type == .leftMouseUp {
                cancel()
                if event.type == .leftMouseUp { press = nil }
                return true
            }
            return false
        }

        // The Back control is the first 32-pt child inside the navigation
        // group's 4-pt horizontal and 2-pt vertical padding.
        let localButton = CGRect(x: 4, y: 2, width: 32, height: 32)
        let localPointer = surface.convert(event.locationInWindow, from: nil)
        let onBack = RoundedRectangle(cornerRadius: 8).path(in: localButton).contains(localPointer)
        let contentBounds = content.bounds
        let nativePoint = content.convert(event.locationInWindow, from: nil)
        func canvasY(_ y: CGFloat) -> CGFloat {
            content.isFlipped ? y - contentBounds.minY : contentBounds.maxY - y
        }
        let point = CGPoint(x: nativePoint.x - contentBounds.minX, y: canvasY(nativePoint.y))
        #if AER_BACK_HISTORY_TESTING
        if ProcessInfo.processInfo.environment["AER_TRACE_BACK_HISTORY"] != nil,
           event.type == .leftMouseDown || event.type == .leftMouseDragged || event.type == .leftMouseUp {
            print("Back pointer \(event.type.rawValue) onBack=\(onBack) active=\(NSApp.isActive) key=\(window.isKeyWindow) validView=\(model.backHistoryWebView != nil) hasBack=\(model.canGoBack) captured=\(press != nil)")
        }
        #endif

        switch event.type {
        case .leftMouseDown:
            guard enabled, onBack, window.isKeyWindow, NSApp.isActive, window.attachedSheet == nil,
                  NSApp.modalWindow == nil,
                  event.modifierFlags.intersection([.shift, .option, .control, .command]).isEmpty,
                  let view = model.backHistoryWebView, view.canGoBack,
                  let current = view.backForwardList.currentItem else { return false }
            press = Press(pageID: model.activeID, view: view, current: current, start: point)
            return true
        case .leftMouseDragged:
            guard let press else { return false }
            guard enabled, let view = stillCurrent(press, in: model), window.isKeyWindow else {
                cancel()
                return true
            }
            if let presentation {
                setHighlight(presentation.layout.item(at: point))
            } else {
                let dy = point.y - press.start.y
                guard dy >= 10, dy >= abs(point.x - press.start.x) * 0.75 else { return true }
                let targets = Array(view.backForwardList.backList.suffix(3).reversed())
                guard !targets.isEmpty else { cancel(); return true }
                press.targets = targets
                let frame = surface.convert(localButton, to: content)
                let button = CGRect(x: frame.minX - contentBounds.minX,
                                    y: min(canvasY(frame.minY), canvasY(frame.maxY)),
                                    width: frame.width, height: frame.height)
                let layout = BackHistoryLayout(button: button, canvasWidth: contentBounds.width, count: targets.count)
                let cards = targets.map { item -> BackHistoryCard in
                    let url = item.url
                    let host = SearchSiteLabel.host(for: url.absoluteString)
                    let name = item.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let title = name.isEmpty || name.contains("://") ? (host ?? AerL10n.string("Page")) : String(name.prefix(160))
                    return BackHistoryCard(title: title, host: host == title ? nil : host,
                                           icon: model.backHistoryCachedIcon(for: url),
                                           thumbnail: model.backHistorySnapshots.image(for: item, in: view))
                }
                setHighlight(layout.item(at: point))
                withAnimation(animates ? .easeOut(duration: 0.14) : nil) {
                    presentation = Presentation(layout: layout, cards: cards)
                }
            }
            return true
        case .leftMouseUp:
            guard let press else { return false }
            let selection = presentation?.layout.item(at: point)
            let triedDrag = !press.targets.isEmpty
            let view = enabled && window.isKeyWindow && NSApp.isActive ? stillCurrent(press, in: model) : nil
            cancel()
            self.press = nil
            guard let view else { return true }
            if let selection, press.targets.indices.contains(selection) {
                let item = press.targets[selection]
                if view.backForwardList.backList.contains(where: { $0 === item }) { view.go(to: item) }
            } else if !triedDrag && onBack {
                model.goBack()
            }
            return true
        case .keyDown:
            guard event.keyCode == 53, press != nil else { return false }
            cancel()
            return true
        default:
            return false
        }
    }

    func cancel() {
        press?.cancelled = true
        if presentation != nil { presentation = nil }
        setHighlight(nil)
    }

    private func stillCurrent(_ press: Press, in model: BrowserModel) -> WKWebView? {
        guard !press.cancelled, press.pageID == model.activeID, let view = press.view, model.backHistoryWebView === view,
              view.backForwardList.currentItem === press.current else { return nil }
        return view
    }

    private func setHighlight(_ next: Int?) {
        if highlighted != next { highlighted = next }
    }
}

struct BackHistoryPreviewLayer: View {
    @ObservedObject var state: BackHistoryPreviewState
    let palette: AerPalette

    var body: some View {
        if let preview = state.presentation {
            VStack(spacing: BackHistoryLayout.gap) {
                ForEach(Array(preview.cards.enumerated()), id: \.offset) { index, card in
                    historyRow(card, index: index, selected: state.highlighted == index)
                }
            }
            .padding(BackHistoryLayout.padding)
            .frame(width: BackHistoryLayout.width)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 15))
            .background(palette.canvas, in: RoundedRectangle(cornerRadius: 15))
            .overlay { RoundedRectangle(cornerRadius: 15).strokeBorder(palette.rule, lineWidth: 1) }
            .shadow(color: .black.opacity(0.20), radius: 13, y: 6)
            .position(x: preview.layout.origin.x + BackHistoryLayout.width / 2,
                      y: preview.layout.origin.y + preview.layout.height / 2)
            .transition(.opacity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func historyRow(_ card: BackHistoryCard, index: Int, selected: Bool) -> some View {
        HStack(spacing: 10) {
            Group {
                if let image = card.thumbnail {
                    Image(nsImage: image).resizable().scaledToFill()
                        .frame(width: 100, height: 54)
                        .clipped()
                        .inspectTabsLayout("back-history-thumbnail-\(index)")
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 7).fill(palette.shade)
                        if let icon = card.icon {
                            Image(nsImage: icon).resizable().interpolation(.high).scaledToFit().frame(width: 19, height: 19)
                        } else {
                            Image(systemName: "globe").font(.system(size: 16, weight: .medium)).foregroundStyle(palette.subtle)
                        }
                    }
                }
            }
            .frame(width: 100, height: 54)
            .clipShape(RoundedRectangle(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 3) {
                Text(card.title).font(.system(size: 12, weight: .semibold)).lineLimit(2)
                if let host = card.host {
                    Text(host).font(.system(size: 10)).foregroundStyle(palette.subtle).lineLimit(1)
                }
            }
            .foregroundStyle(palette.ink)
            .frame(maxWidth: .infinity, alignment: .leading)
            Text("\(index + 1)")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(selected ? palette.accent : palette.subtle)
        }
        .padding(.horizontal, 7)
        .frame(height: BackHistoryLayout.rowHeight)
        .background(selected ? palette.accent.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            if selected {
                RoundedRectangle(cornerRadius: 10).strokeBorder(palette.accent.opacity(0.48), lineWidth: 1)
                    .inspectTabsLayout("back-history-highlight-\(index)")
            }
        }
        .inspectTabsLayout("back-history-\(index)")
    }
}
#endif
