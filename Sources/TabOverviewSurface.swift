#if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
import AppKit
import SwiftUI

/// A frozen view of a tab. Showing the overview never mounts or wakes a page.
struct TabOverviewItem: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let image: NSImage?
    var icon: NSImage? = nil
    var paneCount: Int = 1
}

/// Choose the largest previews that fit, centering the last row independently.
/// When the titles would no longer be readable, keep the grid and let it scroll.
struct TabOverviewLayout {
    static let captionHeight: CGFloat = 35
    let contentHeight: CGFloat
    let columns: Int
    private let count: Int
    private let centerX: CGFloat
    private let firstY: CGFloat
    private let thumbnail: CGSize
    private let gap: CGFloat

    init(size: CGSize, contentBounds: CGRect, count: Int) {
        let n = max(1, count)
        let gap = min(34, max(20, size.width * 0.023))
        let width = max(1, size.width - gap * 4)
        let height = max(1, size.height - gap * 2)
        let ratio = contentBounds.isEmpty ? 1.7 : min(2.4, max(1, contentBounds.width / contentBounds.height))
        let limit = min(n, max(1, Int((width + gap) / (178 + gap))))
        var bestWidth: CGFloat = 0
        var bestColumns = limit
        for cols in 1...limit {
            let rows = CGFloat((n - 1) / cols + 1)
            let byWidth = (width + gap) / CGFloat(cols) - gap
            let byHeight = ((height + gap) / rows - gap - Self.captionHeight) * ratio
            let candidate = min(byWidth, byHeight)
            if candidate >= bestWidth {
                bestWidth = candidate
                bestColumns = cols
            }
        }
        if bestWidth < 178 {
            bestColumns = limit
            bestWidth = (width + gap) / CGFloat(limit) - gap
        }
        let w = max(1, floor(min(bestWidth, n == 1 ? width * 0.69 : 680)))
        let h = max(1, floor(w / ratio))
        let rows = CGFloat((n - 1) / bestColumns + 1)
        let gridHeight = rows * (h + Self.captionHeight + gap) - gap
        self.count = n
        self.gap = gap
        columns = bestColumns
        centerX = size.width / 2
        firstY = gap + floor(max(0, height - gridHeight) / 2)
        thumbnail = CGSize(width: w, height: h)
        contentHeight = max(size.height, gridHeight + gap * 2)
    }

    /// In canvas coordinates before scrolling, excluding the title below.
    func frame(at index: Int) -> CGRect {
        let row = index / columns
        let inRow = min(columns, count - row * columns)
        let pitch = thumbnail.width + gap
        let x = centerX - (CGFloat(inRow) * pitch - gap) / 2 + CGFloat(index % columns) * pitch
        let y = firstY + CGFloat(row) * (thumbnail.height + Self.captionHeight + gap)
        return CGRect(origin: CGPoint(x: x.rounded(), y: y.rounded()), size: thumbnail)
    }
}

/// Pinch, its settling animation and the return all use the same scalar. The
/// selected image stays in one SwiftUI hierarchy throughout the transition.
/// Render a soft, opaque wallpaper once instead of blurring a Retina-sized
/// SwiftUI subtree while the user's fingers are moving.
@MainActor enum TabOverviewWallpaperRaster {
    static func targetSize(_ size: CGSize) -> CGSize? {
        guard size.width.isFinite, size.height.isFinite, min(size.width, size.height) >= 1 else { return nil }
        let ratio = min(1, 896 / max(size.width, size.height))
        return CGSize(width: max(1, (size.width * ratio).rounded()), height: max(1, (size.height * ratio).rounded()))
    }

    static func make<Artwork: View>(artwork: Artwork, size: CGSize) -> NSImage? {
        guard let pixels = targetSize(size) else { return nil }
        let scale = pixels.width / size.width
        let renderer = ImageRenderer(content: artwork.frame(width: pixels.width, height: pixels.height)
            .blur(radius: max(2, 8 * scale), opaque: true))
        renderer.proposedSize = ProposedViewSize(pixels)
        renderer.scale = 1
        renderer.isOpaque = true
        return renderer.cgImage.map { NSImage(cgImage: $0, size: pixels) }
    }
}

enum TabOverviewToolbarMotion {
    static func filtered(_ progress: CGFloat, from start: CGFloat, to end: CGFloat) -> CGFloat {
        let t = min(1, max(0, (progress - start) / (end - start)))
        return t * t * (3 - 2 * t)
    }

    static func visibility(_ progress: CGFloat) -> CGFloat {
        1 - filtered(progress, from: 0.14, to: 0.68)
    }

    static func scrim(_ progress: CGFloat) -> CGFloat {
        filtered(progress, from: 0.20, to: 0.76)
    }

    static func feather(header: CGFloat, height: CGFloat) -> ClosedRange<CGFloat> {
        let canvas = max(1, height)
        let edge = min(canvas, max(0, header))
        let half = min(23, max(13, edge * 0.26))
        return (max(0, edge - half) / canvas)...(min(canvas, edge + half) / canvas)
    }

    static func scrimMask(header: CGFloat, height: CGFloat, top: CGFloat, body: CGFloat) -> LinearGradient {
        let band = feather(header: header, height: height)
        let span = band.upperBound - band.lowerBound
        // Smooth the difference between the two timed fades in space, too.
        // One shared mask avoids a horizontal edge between stacked layers.
        let ramp: [CGFloat] = [0, 0.25, 0.5, 0.75, 1]
        let middle: [Gradient.Stop] = ramp.map { amount in
            let eased = amount * amount * (3 - 2 * amount)
            return .init(color: .white.opacity(top + (body - top) * eased),
                         location: band.lowerBound + amount * span)
        }
        return LinearGradient(stops: [.init(color: .white.opacity(top), location: 0)] + middle +
            [.init(color: .white.opacity(body), location: 1)], startPoint: .top, endPoint: .bottom)
    }
}

/// Move the live browser chrome; no alternate toolbar or screenshot is mounted.
struct TabOverviewToolbarArrival: AnimatableModifier {
    var progress: CGFloat
    var lift: CGFloat = 8

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let visible = TabOverviewToolbarMotion.visibility(progress)
        content
            .opacity(visible)
            .offset(y: -lift * (1 - visible))
    }
}

struct TabOverviewSurface: View, Animatable {
    let items: [TabOverviewItem]
    let focusedID: String
    var progress: CGFloat
    let contentBounds: CGRect
    let palette: AerPalette
    let reduceMotion: Bool
    var wallpaper: AnyView? = nil
    let choose: (String) -> Void
    let dismiss: () -> Void
    var hover: (String, Bool) -> Void = { _, _ in }
    @ObservedObject var arrangement: TabOverviewArrangement
    var returnBounds: CGRect? = nil
    var returnMatte: Color? = nil
    var returningHeaderHeight: CGFloat = 0
    var applyWallpaperBlur = true

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    private var p: CGFloat { min(1, max(0, progress)) }
    private var reveal: CGFloat { ease(from: 0.48, to: 0.98) }
    private var chromeReveal: CGFloat { ease(from: 0.63, to: 0.99) }
    private var interactive: Bool { p >= 0.99 }

    private var alignedHandoff: Bool {
        guard !reduceMotion, let returnBounds, !returnBounds.isEmpty else { return false }
        return items.contains { $0.id == focusedID && $0.image != nil }
    }

    private var revealsLiveToolbar: Bool {
        !reduceMotion && returnBounds != nil && returningHeaderHeight > 0
    }

    private var overviewFade: CGFloat { ease(from: 0, to: 0.14) }

    private var flightProgress: CGFloat {
        // Never expose a live page through a still-moving snapshot.
        alignedHandoff ? max(0, (p - 0.025) / 0.975) : p
    }

    var body: some View {
        GeometryReader { canvas in
            let layout = TabOverviewLayout(size: canvas.size, contentBounds: contentBounds, count: items.count)
            ZStack(alignment: .topLeading) {
                transitionBackdrop
                Group {
                    if layout.contentHeight > canvas.size.height {
                        ScrollViewReader { reader in
                            ScrollView(.vertical) {
                                GeometryReader { grid in
                                    let y = grid.frame(in: .named("tab-overview-canvas")).minY
                                    cards(layout: layout, viewport: canvas.size, scrollY: y, scrollable: true)
                                }
                                .frame(height: layout.contentHeight)
                            }
                            .coordinateSpace(name: "tab-overview-canvas")
                            .onAppear { reader.scrollTo(focusedID, anchor: .center) }
                        }
                    } else {
                        cards(layout: layout, viewport: canvas.size, scrollY: 0)
                    }
                }
                .opacity(revealsLiveToolbar && !alignedHandoff ? overviewFade : 1)
            }
            .frame(width: canvas.size.width, height: canvas.size.height)
            .clipped()
            .compositingGroup()
            .opacity(alignedHandoff || revealsLiveToolbar ? 1 : overviewFade)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tab-overview")
        .inspectTabsLayout("tab-overview")
        .transition(.identity)
    }

    @ViewBuilder private var transitionBackdrop: some View {
        if (alignedHandoff || revealsLiveToolbar), let returnBounds {
            ZStack(alignment: .topLeading) {
                if alignedHandoff {
                    // Keep the page hidden behind its aligned screenshot.
                    Rectangle().fill(returnMatte ?? palette.canvas)
                        .frame(width: returnBounds.width, height: returnBounds.height)
                        .position(x: returnBounds.midX, y: returnBounds.midY)
                }
                let bodyShade = alignedHandoff ? ease(from: 0.095, to: 0.25) : overviewFade
                if revealsLiveToolbar {
                    // Reveal the top independently; the page keeps the
                    // exact same cover and handoff as before.
                    backdrop.mask {
                        GeometryReader { bounds in
                            TabOverviewToolbarMotion.scrimMask(header: returningHeaderHeight, height: bounds.size.height,
                                                                 top: TabOverviewToolbarMotion.scrim(p), body: bodyShade)
                        }
                    }
                } else {
                    backdrop.opacity(bodyShade)
                }
            }
        } else { backdrop }
    }

    private var backdrop: some View {
        // An opaque wallpaper composite, not a backdrop material: the browser
        // toolbar must not ghost through once the overview covers the window.
        ZStack {
            palette.canvas
            if let wallpaper {
                Group {
                    if applyWallpaperBlur { wallpaper.blur(radius: 8, opaque: true) }
                    else { wallpaper }
                }
                .overlay(palette.canvas.opacity(0.15))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func cards(layout: TabOverviewLayout, viewport: CGSize, scrollY: CGFloat, scrollable: Bool = false) -> some View {
        let slots = items.indices.map { layout.frame(at: $0) }
        return ZStack(alignment: .topLeading) {
            Color.clear.contentShape(Rectangle()).onTapGesture(perform: dismiss)
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                let slot = arrangement.slot(for: item.id, fallback: index)
                let target = slots.indices.contains(slot) ? slots[slot] : slots[index]
                let focused = item.id == focusedID
                let moving = focused && !reduceMotion && !contentBounds.isEmpty
                let dragging = arrangement.draggingID == item.id
                let viewport = alignedHandoff ? (returnBounds ?? contentBounds) : contentBounds
                let source = viewport.offsetBy(dx: 0, dy: -scrollY)
                let flight = moving ? flightFrame(from: source, to: target) : target
                let frame = arrangement.floatingFrame(for: item.id) ?? flight
                let imageSize = item.image.map {
                    imageFrame($0.size, from: moving && !dragging ? source.size : target.size, to: target.size)
                }
                if scrollable {
                    // Never scroll to the hero itself: its frame is still
                    // moving when the overview opens.
                    Color.clear
                        .frame(width: target.width, height: target.height)
                        .position(x: target.midX, y: target.midY)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .id(item.id)
                }
                TabOverviewCard(item: item, focused: focused, size: frame.size, imageSize: imageSize, palette: palette,
                                reveal: chromeReveal, placeholderReveal: moving ? ease(from: 0.22, to: 0.65) : 1,
                                cornerRadius: moving ? flightRadius : 12, dragging: dragging,
                                interactive: interactive, reduceMotion: reduceMotion, choose: choose, hover: hover)
                    .opacity(moving ? 1 : reveal)
                    .scaleEffect(moving || reduceMotion ? 1 : 0.95 + 0.05 * reveal)
                    .position(x: frame.midX, y: frame.midY + TabOverviewLayout.captionHeight / 2)
                    .transaction { if dragging { $0.animation = nil } }
                    .zIndex(dragging ? 2 : moving && !interactive ? 1 : 0)
            }
        }
        .frame(width: viewport.width, height: layout.contentHeight)
    }

    private func flightFrame(from start: CGRect, to end: CGRect) -> CGRect {
        // The center leads the scale slightly on the way back to the page.
        // A single progress value reaches exact bounds and reverses cleanly.
        let width = start.width + (end.width - start.width) * zoom
        let height = start.height + (end.height - start.height) * zoom
        let x = start.midX + (end.midX - start.midX) * flightProgress
        let y = start.midY + (end.midY - start.midY) * flightProgress
        return CGRect(x: x - width / 2, y: y - height / 2, width: width, height: height)
    }

    private var zoom: CGFloat { flightProgress + 0.16 * flightProgress * (1 - flightProgress) }

    private func imageFrame(_ image: CGSize, from start: CGSize, to end: CGSize) -> CGSize {
        guard image.width > 0, image.height > 0 else { return end }
        let a = max(start.width / image.width, start.height / image.height)
        let b = max(end.width / image.width, end.height / image.height)
        let scale = a + (b - a) * zoom
        return CGSize(width: image.width * scale, height: image.height * scale)
    }

    private var flightRadius: CGFloat {
        12 * ease(from: 0.04, to: 0.85) + 48 * flightProgress * flightProgress * (1 - flightProgress) * (1 - flightProgress)
    }

    /// Continuous envelopes driven by the same pinch scalar as geometry.
    /// Each envelope starts and ends with zero slope, including when reversed.
    private func ease(from start: CGFloat, to end: CGFloat) -> CGFloat {
        let t = min(1, max(0, (p - start) / (end - start)))
        return reduceMotion ? p : t * t * (3 - 2 * t)
    }
}

private struct TabOverviewCard: View {
    let item: TabOverviewItem
    let focused: Bool
    let size: CGSize
    let imageSize: CGSize?
    let palette: AerPalette
    let reveal: CGFloat
    let placeholderReveal: CGFloat
    let cornerRadius: CGFloat
    let dragging: Bool
    let interactive: Bool
    let reduceMotion: Bool
    let choose: (String) -> Void
    let hover: (String, Bool) -> Void
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @State private var pointerInside = false
    private var hovered: Bool { interactive && pointerInside }

    var body: some View {
        let key = "tab-overview-card-\(item.id)"
        let outline = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        Button { if interactive && !dragging { choose(item.id) } } label: {
            VStack(spacing: 0) {
                preview
                    .frame(width: size.width, height: size.height)
                    .background(palette.floating)
                    .clipShape(outline)
                    .overlay { outline.strokeBorder(palette.ink.opacity(0.12 * reveal), lineWidth: 0.75) }
                    .shadow(color: palette.shadow.opacity(reveal), radius: dragging ? 19 : 12, y: dragging ? 9 : 5)
                    .overlay {
                        outline.inset(by: -3)
                            .stroke(palette.accent.opacity(hovered ? 0.94 : focused ? 0.68 : 0),
                                    lineWidth: hovered || focused ? 2 : 1.5)
                            .animation(AerControlMotion.feedback(reduceMotion: reduceMotion), value: hovered)
                            .opacity(reveal)
                    }
                    .inspectTabsLayout(key)
                HStack(spacing: 6) {
                    if let icon = item.icon, item.image != nil {
                        Image(nsImage: icon).resizable().scaledToFit().frame(width: 14, height: 14)
                    }
                    if item.paneCount > 1 {
                        Image(systemName: "rectangle.split.2x1")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(palette.subtle)
                    }
                    Text(verbatim: item.title)
                        .font(.system(size: 12, weight: focused ? .semibold : .medium))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(palette.floating.opacity(opaque ? 1 : 0.88), in: Capsule())
                .padding(.horizontal, 6)
                .frame(width: size.width, height: TabOverviewLayout.captionHeight)
                .opacity(reveal)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { pointerInside = $0 }
        .onChange(of: hovered) { _, value in hover(item.id, value) }
        .accessibilityHidden(!interactive)
        .accessibilityLabel(AerL10n.format(focused ? "Active tab: %@" : "Tab: %@", item.title))
        .accessibilityValue(item.paneCount > 1 ? AerL10n.format("%d panes", item.paneCount) : item.subtitle)
        .accessibilityIdentifier(key)
    }

    @ViewBuilder private var preview: some View {
        if let image = item.image, let imageSize {
            // Animate the image's uniform scale independently of the mask.
            // Aspect-fill doesn't switch axes as the mask changes proportions.
            Image(nsImage: image).resizable().interpolation(.high)
                .frame(width: imageSize.width, height: imageSize.height)
                .frame(width: size.width, height: size.height, alignment: .top)
        } else {
            ZStack {
                if item.paneCount > 1 {
                    HStack(spacing: 0) {
                        ForEach(0..<min(item.paneCount, 4), id: \.self) { pane in
                            if pane > 0 { palette.rule.opacity(0.72).frame(width: 1) }
                            palette.ink.opacity(pane.isMultiple(of: 2) ? 0.025 : 0.055)
                        }
                    }
                }
                VStack(spacing: 8) {
                    if item.title == AerText.newPage && item.subtitle.isEmpty {
                        Text("aer.").font(.system(size: 29, weight: .medium)).tracking(-1.6)
                    } else {
                        if let icon = item.icon {
                            Image(nsImage: icon).resizable().scaledToFit().frame(width: 26, height: 26)
                        } else {
                            Image(systemName: "globe").font(.system(size: 24, weight: .light))
                        }
                        if !item.subtitle.isEmpty && item.subtitle != item.title {
                            Text(verbatim: item.subtitle).font(.system(size: 12))
                                .lineLimit(1).truncationMode(.middle).padding(.horizontal, 12)
                        }
                    }
                }
                .foregroundStyle(palette.subtle)
            }
            .opacity(placeholderReveal)
        }
    }
}
#endif
