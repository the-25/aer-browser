#if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
import SwiftUI

/// Tab capture and hover both use the root's aer-tabs coordinate space.
struct MusicPanelBounds: PreferenceKey {
    static let defaultValue = CGRect.null
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        value = value.union(nextValue())
    }
}

struct MusicPlacement: EnvironmentKey {
    static let defaultValue: MusicPlacement? = nil
    let playback: MusicPlayback
    let pocket: IslandPocket
    let homeNavigationRevision: Int
    let editor: Binding<PocketEditorSession?>
    let availableHeight: CGFloat
    let openLink: (URL) -> Void
    let slot: CGRect
    let toolbarPalette: AerPalette
    let enabled: Bool
    let animated: Bool
    var sidebarPlayer = false
    var sidebarPocket = false

    // Keep the player on the home search axis, within the free toolbar span.
    func homeSlot(canvasWidth: CGFloat) -> CGRect {
        slot.width > 0 ? slot : CGRect(x: 272, y: 0, width: max(0, canvasWidth - 544), height: 36)
    }

    func homeCenter(preferred: CGFloat, canvasWidth: CGFloat) -> CGFloat? {
        let available = homeSlot(canvasWidth: canvasWidth)
        let margin: CGFloat = 135
        guard enabled, !sidebarPlayer, editor.wrappedValue == nil, available.width >= 2 * margin else { return nil }
        return min(max(preferred, available.minX + margin), available.maxX - margin)
    }
}

extension EnvironmentValues {
    var musicPlacement: MusicPlacement? {
        get { self[MusicPlacement.self] }
        set { self[MusicPlacement.self] = newValue }
    }
}

/// Only the glass grows. The address button, native text field and site-info
/// control keep their original frames and their original focus lifecycle.
struct MusicIsland: ViewModifier {
    let width, height, centerX, canvasWidth: CGFloat
    let searching, detached, loading: Bool
    let palette: AerPalette
    @Environment(\.musicPlacement) private var placement

    func body(content: Content) -> some View {
        // A fading MusicSurface would travel with the departing field.
        // During the flight only HomeMusicIsland renders the controls.
        if let placement, !detached {
            // The native glass toolbar can omit the spacer preference. Reserve
            // both toolbar groups before offering the island in that layout.
            let room = placement.slot.width > 0
                ? 2 * min(centerX - placement.slot.minX, placement.slot.maxX - centerX)
                : 2 * min(centerX, canvasWidth - centerX) - 544
            MusicSurface(playback: placement.playback, glass: content, width: width, height: height,
                         room: room, enabled: placement.enabled && !searching,
                         animated: placement.animated, palette: palette, pocket: placement.pocket,
                         availableHeight: placement.availableHeight, openLink: placement.openLink,
                         allowsPocket: !loading && !placement.sidebarPocket, allowsPlayer: !placement.sidebarPlayer)
                .transition(.identity)
                .opacity(placement.editor.wrappedValue == nil ? 1 : 0)
                .animation(placement.editor.wrappedValue?.animated == true ? .easeOut(duration: 0.16) : nil,
                           value: placement.editor.wrappedValue != nil)
                .allowsHitTesting(placement.editor.wrappedValue == nil)
                .accessibilityHidden(placement.editor.wrappedValue != nil)
        } else {
            content
        }
    }
}

/// The home field travels independently of the player. Observe playback here
/// so position updates never invalidate the native address editor.
struct HomeMusicIsland<Glass: View>: View {
    @ObservedObject var playback: MusicPlayback
    let placement: MusicPlacement
    let width: CGFloat
    let titleOpacity: Double
    let contact: CGFloat
    let glass: Glass
    let centerX, centerY, canvasWidth: CGFloat
    var onHome = true
    private var preferences = IslandPreferences()

    var body: some View {
        let slot = placement.homeSlot(canvasWidth: canvasWidth)
        if (onHome ? preferences.showsHomePlayer : preferences.showsMusic), playback.track != nil,
           let x = placement.homeCenter(preferred: centerX, canvasWidth: canvasWidth) {
            MusicSurface(playback: playback, glass: glass, width: width, height: 36,
                         room: 2 * min(x - slot.minX, slot.maxX - x),
                         enabled: true, animated: placement.animated, palette: placement.toolbarPalette,
                         pocket: placement.pocket, availableHeight: placement.availableHeight,
                         allowsPocket: false, showsTitle: true, titleOpacity: titleOpacity)
                .scaleEffect(x: 1 + 0.012 * contact, y: 1 - 0.045 * contact)
                .position(x: x, y: centerY)
                .transition(.identity)
        }
    }
}

@MainActor protocol IslandPlayer: ObservableObject {
    var track: MusicTrack? { get }
    var sourceCount: Int { get }
    var sourceIndex: Int { get }
    func sourceTitle(_ index: Int) -> String?
    func selectSource(_ index: Int)
    func toggle()
    func next()
    func previous()
    func seek(to seconds: Double)
}

extension MusicPlayback: IslandPlayer {}

// The original milliseconds are persisted identifiers. Keep existing choices
// while adjusting the actual delays, including the grace period on exit.
enum IslandHoverTiming: Int {
    case short = 80, standard = 190, long = 450

    var enter: Int {
        switch self { case .short: 20; case .standard: 80; case .long: 190 }
    }
    var exit: Int {
        switch self { case .short: 90; case .standard: 180; case .long: 360 }
    }
    var pocketExit: Int { self == .long ? 420 : exit }
    var duration: Double { self == .short ? 0.22 : 0.4 }
}

struct IslandPreferences: DynamicProperty {
    @AppStorage("island.enabled") var enabled = true
    @AppStorage("island.pocket") var pocket = true
    @AppStorage("island.music") var music = true
    @AppStorage("island.showOnHome") var showOnHome = true
    @AppStorage("island.hover") var hover = true
    @AppStorage("island.delay") var delay = IslandHoverTiming.standard
    @AppStorage("island.motion") var motion = true
    @AppStorage("island.tint") var tint = true

    var showsPocket: Bool { enabled && pocket }
    var showsMusic: Bool { enabled && music }
    var showsHomePlayer: Bool { showsMusic && showOnHome }
}

// Position updates and pause/resume must not restart the track transition.
struct IslandSong: Hashable {
    let title, artist: String
    init(_ track: MusicTrack) {
        title = track.title
        artist = track.artist
    }
}

struct IslandArtwork: Equatable {
    let song: IslandSong
    let image: NSImage?

    init(_ track: MusicTrack) {
        song = IslandSong(track)
        image = track.artwork
    }
}

/// Bridge the short gap between the compact player and its in-window controls.
/// Only publish visibility changes so pointer movement never relayouts the sidebar.
@MainActor final class SidebarPlayerReveal: ObservableObject {
    @Published private(set) var open = false
    private var pending: Task<Void, Never>?
    private var overIsland = false
    private var overPanel = false
    var reverseUntil = Date.distantPast

    func show() {
        pending?.cancel()
        if !open { open = true }
    }

    func close() {
        pending?.cancel()
        overIsland = false
        overPanel = false
        if open { open = false }
    }

    func hover(_ inside: Bool, panel: Bool = false, enabled: Bool, delay: IslandHoverTiming) {
        if panel { overPanel = inside } else { overIsland = inside }
        pending?.cancel()
        let show = overIsland || overPanel
        guard show != open, !show || enabled else { return }
        pending = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(show ? delay.enter : delay.exit))
            guard !Task.isCancelled else { return }
            self?.open = show
        }
    }
}

private struct SidebarIslandGlass: View {
    let glass: AerGlass
    let palette: AerPalette
    let artwork: NSImage?
    let expanded, animated: Bool
    @Environment(\.accessibilityReduceTransparency) private var opaque

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: expanded ? 22 : 18, style: .continuous)
        let transmission = glass.transmission
        ZStack {
            if opaque || transmission == 0 {
                shape.fill(palette.floating)
            } else if #available(macOS 26, *) {
                Color.clear.modifier(AerGlassTint(shape: shape, color: palette.floating,
                                                  opacity: 0.86 * (1 - transmission)))
            } else {
                shape.fill(palette.floating.opacity(0.76 - 0.48 * transmission))
                    .background(glass.fallback, in: shape)
            }
            if let artwork {
                IslandReflection(image: artwork, expanded: expanded, animated: animated)
                    .clipShape(shape)
            }
            shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.32), .clear, .white.opacity(0.15)],
                                              startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.8)
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Keep the transport reachable at the minimum sidebar width. The full
/// controls open outside the strip so they never displace or cover its tabs.
struct SidebarMusicIsland: View {
    @ObservedObject var playback: MusicPlayback
    let palette: AerPalette
    let glass: AerGlass
    let motion: Bool
    private var preferences = IslandPreferences()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.aerPowerSavingMotion) private var powerSavingMotion
    @ObservedObject var reveal: SidebarPlayerReveal

    private var animated: Bool { motion && preferences.motion && !reduceMotion && !powerSavingMotion }

    var body: some View {
        if let track = playback.track {
            let summary = [track.title, track.artist].filter { !$0.isEmpty }.joined(separator: " · ")
            HStack(spacing: 0) {
                Button { reveal.show() } label: {
                    HStack(spacing: 8) {
                        MusicCover(art: IslandArtwork(track), playing: track.playing, animated: animated,
                                   reverse: reveal.reverseUntil > Date(), pull: 0, turnDuration: 0.32)
                            .frame(width: 30, height: 30)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: track.title.isEmpty ? track.artist : track.title)
                                .font(.system(size: 12, weight: .semibold))
                            if !track.artist.isEmpty && !track.title.isEmpty {
                                Text(verbatim: track.artist).font(.system(size: 11)).foregroundStyle(palette.subtle)
                            }
                        }
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, 7)
                    .frame(height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(IslandPress(animated: animated))
                .accessibilityLabel(AerL10n.string("Show player"))
                .accessibilityValue(summary)
                .accessibilityIdentifier("music-cover")
                .inspectTabsLayout("music-cover")
                Button { playback.toggle() } label: {
                    MusicWave(playing: track.playing, animated: animated)
                }
                .buttonStyle(IslandPress(animated: animated))
                .accessibilityLabel(AerL10n.string(track.playing ? "Pause music" : "Play music"))
                .accessibilityIdentifier("music-toggle")
                .inspectTabsLayout("music-toggle")
            }
            .foregroundStyle(palette.ink)
            .background {
                SidebarIslandGlass(glass: glass, palette: palette, artwork: preferences.tint ? track.artwork : nil,
                                   expanded: false, animated: animated)
            }
            .inspectTabsLayout("sidebar-music")
            .contentShape(Rectangle())
            .onHover { reveal.hover($0, enabled: preferences.hover, delay: preferences.delay) }
            .onDisappear { reveal.close() }
        }
    }
}

struct SidebarMusicDetail: View {
    @ObservedObject var playback: MusicPlayback
    let palette: AerPalette
    @ObservedObject var reveal: SidebarPlayerReveal
    let animated: Bool
    let glass: AerGlass
    private var preferences = IslandPreferences()
    @State private var scrub: Double?

    var body: some View {
        if let track = playback.track {
            MusicDetail(track: track, playback: playback, palette: palette, art: IslandArtwork(track),
                        animated: animated, reverse: reveal.reverseUntil > Date(), pull: 0, turnDuration: 0.32,
                        reverseUntil: $reveal.reverseUntil, openSource: {
                            reveal.close()
                            playback.openSource()
                        }, scrub: $scrub, changeTrack: { step in
                            reveal.reverseUntil = step < 0 ? Date().addingTimeInterval(2) : .distantPast
                            if step < 0 { playback.previous() } else { playback.next() }
                        })
                .frame(width: 326, height: 112)
                .foregroundStyle(palette.ink)
                .background {
                    SidebarIslandGlass(glass: glass, palette: palette, artwork: preferences.tint ? track.artwork : nil,
                                       expanded: true, animated: animated)
                        .inspectTabsLayout("sidebar-music-glass")
                }
                .shadow(color: palette.shadow, radius: 14, y: 6)
                .background {
                    PocketEvents(outside: { reveal.close() }) { key in
                        guard key == 53 else { return false }
                        reveal.close()
                        return true
                    }
                }
                .onHover { reveal.hover($0, panel: true, enabled: preferences.hover, delay: preferences.delay) }
                .inspectTabsLayout("music-panel")
        }
    }
}

struct MusicSurface<Glass: View, Player: IslandPlayer>: View {
    private var preferences = IslandPreferences()
    @ObservedObject var playback: Player
    let glass: Glass
    let width, height, room: CGFloat
    let enabled, animated: Bool
    let palette: AerPalette
    @ObservedObject var pocket: IslandPocket = IslandPocket()
    var availableHeight: CGFloat = 640
    var openLink: (URL) -> Void = { _ in }
    var allowsPocket = true
    var allowsPlayer = true
    var showsTitle = false
    var titleOpacity: Double = 1
    @Namespace private var pocketTransition
    @State private var previewID: UUID?
    @State private var enlarged = false
    @State private var showingPocket = false
    @State private var overPocket = false
    @State private var pocketHover: Task<Void, Never>?
    @State private var pocketClose: Task<Void, Never>?
    @State private var revealed = false
    @State private var hoverTask: Task<Void, Never>?
    @State private var overCover = false
    @State private var reverseUntil = Date.distantPast
    @State private var scrub: Double?
    @State private var pull: CGFloat = 0
    @State private var settling: Task<Void, Never>?
    @State private var swipeImage: ObjectIdentifier?
    @State private var turnDuration = 0.32
    @State private var announcement: IslandSong?

    private var visible: Bool { allowsPlayer && preferences.showsMusic && enabled && playback.track != nil && room >= max(270, width + 76) }
    private var hasPocket: Bool {
        allowsPocket && enabled && preferences.showsPocket && (pocket.targeted || !pocket.items.isEmpty) && room >= width + 68
    }
    private var pocketOpen: Bool { hasPocket && showingPocket && !pocket.items.isEmpty && !pocket.targeted }
    private var open: Bool { visible && (!hasPocket || room >= width + 144) && revealed && !pocketOpen && !pocket.targeted }
    private var animates: Bool { animated && preferences.motion }
    private var motion: Animation? { animates ? .spring(duration: preferences.delay.duration, bounce: 0.08) : nil }

    var body: some View {
        let bothFit = room >= width + 144
        let showPlayer = visible && (!hasPocket || bothFit)
        let compact = width + (showPlayer ? 76 : 0) + (hasPocket ? 68 : 0)
        let selected = pocketOpen ? pocket.items.first(where: { $0.id == previewID }) : nil
        let targetWidth: CGFloat = selected == nil ? 326 : (enlarged ? 710 : 460)
        let span = open || pocketOpen ? max(compact, min(room - 2, targetWidth)) : compact
        let previewHeight = max(168, min(enlarged ? 560 : 344, availableHeight * (enlarged ? 0.78 : 0.52)))
        let canAnnounce = !showsTitle && showPlayer && !open && !pocketOpen && !pocket.targeted && pocket.outgoing == nil
        let announcing = canAnnounce && announcement != nil
        let playerDepth: CGFloat = open ? 112 : (announcing ? 32 : 0)
        let depth: CGFloat = selected != nil ? previewHeight : pocketOpen ? CGFloat(min(5, pocket.items.count) * 34 + 6) : playerDepth
        glass
            .frame(width: span, height: height + depth)
            .overlay(alignment: .topLeading) {
                if showPlayer && preferences.tint && !pocketOpen, let artwork = playback.track?.artwork {
                    IslandReflection(image: artwork, expanded: open, animated: animates)
                        .frame(width: span, height: height + depth)
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .overlay {
                if showPlayer, let track = playback.track {
                    let display = IslandArtwork(track)
                    let reverse = reverseUntil > Date()
                    let offset = animates && swipeImage == display.image.map(ObjectIdentifier.init) ? pull : 0
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            Button {
                                hoverTask?.cancel()
                                showingPocket = false
                                revealed = true
                            } label: {
                                MusicCover(art: display, playing: track.playing, animated: animates, reverse: reverse,
                                           pull: offset, turnDuration: turnDuration)
                                    .frame(width: 24, height: 24)
                                    .frame(width: 38, height: 36)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(IslandPress(animated: animates))
                            .accessibilityLabel(AerL10n.string("Show player"))
                            .accessibilityValue(track.artwork == nil ? "" : track.title)
                            .accessibilityIdentifier("music-cover")
                            .inspectTabsLayout("music-cover")
                            .onHover { inside in
                                overCover = inside
                                guard !revealed else { return }
                                hoverTask?.cancel()
                                if inside && preferences.hover && !pocketOpen { schedule(true) }
                            }
                            if showsTitle {
                                Text(verbatim: track.title.isEmpty ? track.artist : track.title)
                                    .font(.system(size: 13, weight: .medium))
                                    .lineLimit(1).truncationMode(.tail)
                                    .frame(maxWidth: .infinity)
                                    .contentTransition(.opacity)
                                    .opacity(titleOpacity)
                                    .offset(y: -3 * (1 - titleOpacity))
                            } else {
                                Spacer(minLength: 0)
                            }
                            Button { playback.toggle() } label: {
                                MusicWave(playing: track.playing, animated: animates)
                            }
                            .buttonStyle(IslandPress(animated: animates))
                            .accessibilityLabel(AerL10n.string(track.playing ? "Pause music" : "Play music"))
                            .accessibilityIdentifier("music-toggle")
                            .inspectTabsLayout("music-toggle")
                        }
                        .frame(height: 36)
                        if open {
                            MusicDetail(track: track, playback: playback, palette: palette,
                                        art: display, animated: animates, reverse: reverse,
                                        pull: offset, turnDuration: turnDuration,
                                        reverseUntil: $reverseUntil, openSource: openSource,
                                        scrub: $scrub, changeTrack: changeTrack)
                                .frame(width: span, height: 112)
                                .inspectTabsLayout("music-panel")
                                .background {
                                    GeometryReader { panel in
                                        Color.clear
                                            .preference(key: MusicPanelBounds.self,
                                                        value: panel.frame(in: .named("aer-tabs")))
                                            .contentShape(Rectangle())
                                            .onTapGesture { } // Absorb clicks in the spaces between controls.
                                            .accessibilityHidden(true)
                                    }
                                }
                                .transition(.opacity.combined(with: .offset(y: -8)))
                        } else if announcing {
                            Button {
                                hoverTask?.cancel()
                                revealed = true
                            } label: {
                                HStack(spacing: 6) {
                                    Text(verbatim: track.title).fontWeight(.semibold).layoutPriority(1)
                                    if !track.artist.isEmpty {
                                        Text(verbatim: track.artist).foregroundStyle(palette.subtle)
                                    }
                                    Spacer(minLength: 0)
                                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(palette.subtle)
                                }
                                .font(.system(size: 12)).lineLimit(1)
                                .padding(.horizontal, 16).frame(width: span, height: 32)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(display.song)
                            .inspectTabsLayout("music-announcement")
                            .background {
                                GeometryReader { panel in
                                    Color.clear.preference(key: MusicPanelBounds.self,
                                                           value: panel.frame(in: .named("aer-tabs")))
                                }
                            }
                            .transition(.opacity.combined(with: .offset(y: -5)))
                        }
                    }
                    .foregroundStyle(palette.ink)
                    .frame(width: span, height: height + depth, alignment: .top)
                    .background {
                        if !pocketOpen { IslandSwipeMonitor(drag: followSwipe, release: finishSwipe) }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .onHover { inside in
                        if inside && revealed { hoverTask?.cancel() }
                        if !inside && revealed { schedule(false) }
                    }
                    .transition(.opacity)
                }
            }
            .overlay(alignment: .top) {
                if hasPocket {
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            Button {
                                reset()
                                pocketHover?.cancel()
                                showingPocket.toggle()
                            } label: {
                                Image(systemName: pocket.targeted ? "tray.and.arrow.down.fill" : "square.stack.fill")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(pocket.targeted || pocketOpen ? palette.accent : palette.ink)
                                    .overlay(alignment: .topTrailing) {
                                        if !pocket.targeted {
                                            Text(verbatim: String(pocket.items.count))
                                                .font(.system(size: 9, weight: .bold, design: .rounded))
                                                .foregroundStyle(.white).padding(.horizontal, 3)
                                                .frame(minWidth: 13, minHeight: 13)
                                                .fixedSize(horizontal: true, vertical: false)
                                                .background(palette.accent, in: Capsule()).offset(x: 7, y: -5)
                                        }
                                    }
                                    .frame(width: 34, height: height).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .background {
                                AerToolbarPointerReader(shape: .roundedRectangle(cornerRadius: 6)) { pointer in
                                    trackPocket(pointer.location != nil)
                                }
                            }
                            .accessibilityLabel(AerL10n.string("Pocket"))
                            .accessibilityValue(String(pocket.items.count))
                            .padding(.leading, showPlayer ? 38 : 0)
                            Spacer(minLength: 0)
                        }
                        if let selected {
                            PocketPreview(pocket: pocket, item: selected, palette: palette,
                                          namespace: pocketTransition, animated: animates, enlarged: $enlarged,
                                          select: { previewID = $0 },
                                          dismiss: { showingPocket = false },
                                          openLink: { showingPocket = false; openLink($0) })
                                .frame(width: span, height: depth)
                                .inspectTabsLayout("pocket-preview")
                                .transition(.opacity)
                        } else if pocketOpen {
                            PocketList(pocket: pocket, palette: palette, namespace: pocketTransition) { id in
                                pocketClose?.cancel()
                                previewID = id
                            }
                                .frame(height: depth)
                                .transition(.opacity.combined(with: .offset(y: -6)))
                        }
                    }
                    .frame(width: span)
                    // The returning cover occupies the old pocket button's hit area.
                    .transition(.identity)
                }
            }
            .overlay {
                if pocket.targeted {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(palette.accent, lineWidth: 1.5).allowsHitTesting(false)
                }
            }
            .background {
                if hasPocket {
                    AerToolbarPointerReader(shape: .roundedRectangle(cornerRadius: 18)) { pointer in
                        pocketClose?.cancel()
                        if pointer.location == nil && pocketOpen && previewID == nil {
                            pocketClose = Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(preferences.delay.pocketExit))
                                if !Task.isCancelled && pocket.outgoing == nil { showingPocket = false }
                            }
                        }
                    }
                }
            }
            .onChange(of: pocketOpen) { _, active in if !active { previewID = nil } }
            .onChange(of: previewID) { _, id in if id == nil { enlarged = false } }
            .animation(motion, value: previewID)
            .animation(motion, value: enlarged)
            .onChange(of: preferences.showsPocket, initial: true) { _, enabled in
                pocket.setEnabled(enabled)
            }
            .onChange(of: hasPocket) { _, available in if !available { trackPocket(false); showingPocket = false } }
            .onChange(of: pocket.outgoing) { previous, current in
                guard previous != nil, current == nil else { return }
                pocketClose?.cancel()
                trackPocket(false)
                showingPocket = false
            }
            .onChange(of: pocket.targeted) { _, active in
                if active { pocketHover?.cancel(); reset(); showingPocket = false }
            }
            // Only metadata changes start a notice. Progress, pause and late artwork
            // must never extend its lifetime or resurrect it after opening a panel.
            .onChange(of: playback.track.map(IslandSong.init)) { _, song in
                guard canAnnounce, playback.track?.playing == true, let song, !song.title.isEmpty else {
                    announcement = nil
                    return
                }
                announcement = song
            }
            .onChange(of: canAnnounce) { _, allowed in if !allowed { announcement = nil } }
            .task(id: announcement) {
                guard announcement != nil else { return }
                do { try await Task.sleep(for: .milliseconds(2600)) } catch { return }
                announcement = nil
            }
            .animation(animates ? .smooth(duration: 0.26) : nil, value: announcing)
            .animation(motion, value: hasPocket)
            .animation(motion, value: pocketOpen)
            .animation(motion, value: pocket.items.count)
            .shadow(color: palette.shadow.opacity(open || pocketOpen ? 0.55 : 0), radius: 16, y: 8)
            // Home playback controls sit outside Search but must not end a draft.
            .searchClickTarget(showsTitle)
            .frame(width: width, height: height, alignment: .top)
            .transaction { if !animates { $0.animation = nil } }
            .animation(motion, value: open)
            .animation(animates ? .easeInOut(duration: 0.22) : nil, value: visible)
            .onChange(of: visible) { _, shown in if !shown { reset() } }
            .onDisappear { pocketHover?.cancel(); pocketClose?.cancel(); reset() }
    }

    private func followSwipe(_ progress: CGFloat) {
        guard animates, scrub == nil, let track = playback.track else { return }
        settling?.cancel()
        swipeImage = track.artwork.map(ObjectIdentifier.init)
        let available = progress < 0 ? track.canNext : track.canPrevious
        pull = available ? progress : progress * 0.22
    }

    private func finishSwipe(_ step: Int, speed: CGFloat) {
        guard let track = playback.track else { return }
        let commit = scrub == nil && (step < 0 ? track.canPrevious : step > 0 && track.canNext)
        guard commit else {
            withAnimation(animates ? .spring(duration: 0.3, bounce: 0.12) : nil) { pull = 0 }
            return
        }
        if animates {
            let energy = Double(speed) / 1200
            turnDuration = 0.32 - energy * 0.11
            withAnimation(.easeOut(duration: 0.18 - energy * 0.06)) {
                pull = -CGFloat(step) * (0.42 + energy * 0.12)
            }
            // Keep the outgoing cover in motion while WebKit responds. A rejected
            // skip or another track on the same album must still settle back.
            settling?.cancel()
            settling = Task { @MainActor in
                do { try await Task.sleep(for: .milliseconds(420)) } catch { return }
                withAnimation(.spring(duration: 0.32, bounce: 0.06)) { pull = 0 }
                turnDuration = 0.32
            }
        }
        changeTrack(step)
    }

    private func changeTrack(_ step: Int) {
        guard let track = playback.track else { return }
        if step < 0 && track.canPrevious {
            reverseUntil = Date().addingTimeInterval(2)
            playback.previous()
        } else if step > 0 && track.canNext {
            reverseUntil = .distantPast
            playback.next()
        }
    }

    private var openSource: (() -> Void)? {
        guard let player = playback as? MusicPlayback else { return nil }
        return {
            reset()
            player.openSource()
        }
    }

    private func trackPocket(_ inside: Bool) {
        guard overPocket != inside else { return }
        overPocket = inside
        pocketHover?.cancel()
        guard inside, preferences.hover, !pocketOpen, !pocket.targeted else { return }
        pocketHover = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(preferences.delay.enter))
            guard !Task.isCancelled, overPocket, preferences.hover, hasPocket,
                  !pocket.targeted, pocket.outgoing == nil else { return }
            reset()
            showingPocket = true
        }
    }

    private func schedule(_ show: Bool) {
        hoverTask?.cancel()
        hoverTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(show ? preferences.delay.enter : preferences.delay.exit))
            guard !Task.isCancelled, !show || (overCover && preferences.hover) else { return }
            revealed = show
        }
    }

    private func reset() {
        announcement = nil
        hoverTask?.cancel()
        settling?.cancel()
        pull = 0
        turnDuration = 0.32
        revealed = false
        overCover = false
        reverseUntil = .distantPast
    }
}

// Keep the reflection near the artwork so the address stays legible.
private struct IslandReflection: View {
    let image: NSImage
    let expanded, animated: Bool

    @State private var tint = Color.clear

    var body: some View {
        RadialGradient(colors: [tint.opacity(0.26), tint.opacity(0.10), tint.opacity(0)],
                       center: UnitPoint(x: expanded ? 0.12 : 0.06, y: expanded ? 0.55 : 0.50),
                       startRadius: 0, endRadius: expanded ? 150 : 74)
            .onChange(of: ObjectIdentifier(image), initial: true) { previous, current in
                let color = sample()
                withAnimation(animated && previous != current ? .easeInOut(duration: 0.46) : nil) {
                    tint = color
                }
            }
    }

    // Sample only when the cover changes. Prefer a vivid midtone over white
    // lettering and black borders, even for very small artwork.
    @MainActor private func sample() -> Color {
        guard let pixels = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 6, pixelsHigh: 6,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: pixels) else { return .clear }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        image.draw(in: NSRect(x: 0, y: 0, width: 6, height: 6), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        var best: CGFloat = 0
        var result = Color.clear
        for y in 0..<6 {
            for x in 0..<6 {
                guard let color = pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let score = color.saturationComponent * color.brightnessComponent * color.alphaComponent
                if score > best {
                    best = score
                    result = Color(nsColor: color)
                }
            }
        }
        return result
    }
}

struct MusicCover: View {
    let art: IslandArtwork
    let playing, animated, reverse: Bool
    let pull: CGFloat
    let turnDuration: Double
    @State private var pointer: UnitPoint?

    private let outline = RoundedRectangle(cornerRadius: 7, style: .continuous)
    private var highlight: UnitPoint? { animated ? pointer : nil }
    private var tilt: Double { Double((highlight?.x ?? 0.5) - 0.5) * 12 }
    private var pitch: Double { Double(0.5 - (highlight?.y ?? 0.5)) * 10 }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                face
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    // The exposed edge needs its own rounded corners as it travels.
                    .clipShape(outline)
                    .offset(x: pull * proxy.size.width)
                    .id(art.image.map(ObjectIdentifier.init))
                    .transition(.push(from: reverse ? .leading : .trailing))
            }
            .animation(animated ? .easeInOut(duration: turnDuration) : nil, value: art.image)
            .background {
                if pull != 0 {
                    face.blur(radius: 8).opacity(0.48)
                }
            }
        }
        .overlay {
            if let highlight {
                RadialGradient(colors: [.white.opacity(0.24), .clear], center: highlight,
                               startRadius: 0, endRadius: 34)
                    .allowsHitTesting(false)
            }
        }
        .clipShape(outline)
        .overlay { outline.strokeBorder(.white.opacity(highlight == nil ? 0.12 : 0.32), lineWidth: 0.6) }
        .rotation3DEffect(.degrees(pitch), axis: (x: 1, y: 0, z: 0))
        .rotation3DEffect(.degrees(tilt), axis: (x: 0, y: 1, z: 0))
        .scaleEffect(highlight != nil ? 1.045 : (animated && !playing ? 0.94 : 1))
        .animation(animated ? .spring(duration: 0.26, bounce: 0.12) : nil, value: playing)
        .animation(animated ? .easeOut(duration: 0.14) : nil, value: highlight)
        .overlay {
            GeometryReader { proxy in
                Color.clear.contentShape(Rectangle())
                    .onContinuousHover { phase in
                        if animated, case .active(let point) = phase {
                            pointer = UnitPoint(x: point.x / max(1, proxy.size.width),
                                                y: point.y / max(1, proxy.size.height))
                        } else { pointer = nil }
                    }
            }
        }
        .accessibilityHidden(true)
    }

    private var face: some View {
        ZStack {
            if let image = art.image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                LinearGradient(colors: [Color(red: 0.18, green: 0.15, blue: 0.42), .indigo, .pink],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: "music.note").resizable().scaledToFit()
                    .foregroundStyle(.white).scaleEffect(0.52)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }
}

private struct IslandPress: ButtonStyle {
    let animated: Bool
    var transport = false
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        configuration.label
            .background {
                if transport {
                    Circle().fill(.primary.opacity(pressed ? 0.13 : hovered ? 0.075 : 0))
                }
            }
            .opacity(pressed ? 0.76 : 1)
            .scaleEffect(animated ? (pressed ? 0.87 : hovered && transport ? 1.07 : 1) : 1)
            .animation(animated ? .smooth(duration: 0.16) : nil, value: hovered)
            .animation(animated ? .spring(duration: pressed ? 0.12 : 0.28, bounce: pressed ? 0 : 0.24) : nil,
                       value: pressed)
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
    }
}

private struct MusicWave: View {
    let playing, animated: Bool
    @State private var hovering = false

    var body: some View {
        ZStack {
            if playing {
                wave.transition(.scale(scale: 0.68).combined(with: .opacity))
            } else {
                Image(systemName: "play.fill").font(.system(size: 12))
                    .transition(.scale(scale: 0.68).combined(with: .opacity))
            }
        }
        .frame(width: 38, height: 36)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .animation(animated ? .spring(duration: 0.24, bounce: 0.12) : nil, value: playing)
    }

    private var wave: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !animated || hovering)) { timeline in
            let t = animated ? timeline.date.timeIntervalSinceReferenceDate : 0
            ZStack {
                ForEach(0..<5, id: \.self) { i in
                    let phase = t * (5 + Double(i)) + Double(i) * 1.8
                    let level = 4 + (1 + sin(phase)) * (i == 2 ? 6 : 4)
                    let bar = i == 1 || i == 3
                    Capsule()
                        .frame(width: hovering && bar ? 3.5 : 2, height: hovering ? (bar ? 13 : 1) : level)
                        .offset(x: CGFloat(i - 2) * (hovering ? 3.1 : 3.7))
                        .opacity(hovering && !bar ? 0 : 1)
                }
            }
            .animation(animated ? .spring(duration: 0.23, bounce: 0.08) : nil, value: hovering)
        }
    }
}

private struct MusicDetail<Player: IslandPlayer>: View {
    let track: MusicTrack
    let playback: Player
    let palette: AerPalette
    let art: IslandArtwork
    let animated, reverse: Bool
    let pull: CGFloat
    let turnDuration: Double
    @Binding var reverseUntil: Date
    let openSource: (() -> Void)?
    @Binding var scrub: Double?
    let changeTrack: (Int) -> Void
    @State private var overSeek = false

    var body: some View {
        VStack(spacing: 9) {
            HStack(spacing: 11) {
                let cover = MusicCover(art: art, playing: track.playing, animated: animated, reverse: reverse,
                                       pull: pull, turnDuration: turnDuration)
                    .frame(width: 44, height: 44)
                if let openSource {
                    Button(action: openSource) { cover.contentShape(Rectangle()) }
                        .buttonStyle(IslandPress(animated: animated))
                        .accessibilityLabel(AerL10n.string("Open music tab"))
                        .accessibilityIdentifier("music-open-source")
                        .inspectTabsLayout("music-open-source")
                        .help(AerL10n.string("Open music tab"))
                } else {
                    cover
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: track.title).font(.system(size: 14, weight: .semibold))
                    if !track.artist.isEmpty {
                        Text(verbatim: track.artist).font(.system(size: 12)).foregroundStyle(palette.subtle)
                    }
                }
                .lineLimit(1)
                .id(art.song)
                .transition(.asymmetric(
                    insertion: .opacity.combined(with: .offset(x: reverse ? -9 : 9)),
                    removal: .opacity.combined(with: .offset(x: reverse ? 9 : -9))))
                .offset(x: animated ? pull * 12 : 0)
                Spacer(minLength: 0)
                HStack(spacing: 2) {
                    if track.canPrevious {
                        skip("backward.fill", "Previous track", "music-previous") {
                            changeTrack(-1)
                        }
                    }
                    Button { playback.toggle() } label: {
                        Image(systemName: track.playing ? "pause.fill" : "play.fill")
                            .contentTransition(.symbolEffect(.replace))
                            .font(.system(size: 15)).frame(width: 34, height: 34)
                            .background(palette.ink.opacity(0.09), in: Circle())
                    }
                    .buttonStyle(IslandPress(animated: animated, transport: true))
                    .animation(animated ? .smooth(duration: 0.2) : nil, value: track.playing)
                    .accessibilityLabel(AerL10n.string(track.playing ? "Pause music" : "Play music"))
                    .accessibilityIdentifier("music-play-pause")
                    if track.canNext {
                        skip("forward.fill", "Next track", "music-next") {
                            changeTrack(1)
                        }
                    }
                }.fixedSize()
            }
            .animation(animated ? .easeInOut(duration: turnDuration) : nil, value: art.song)
            if track.duration.isFinite && track.duration > 0 {
                HStack(spacing: 9) {
                    Text(time(scrub ?? track.position))
                    Slider(value: Binding(get: { min(track.duration, scrub ?? track.position) },
                                          set: { scrub = $0 }), in: 0...track.duration, onEditingChanged: { editing in
                        if !editing, let value = scrub { playback.seek(to: value); scrub = nil }
                    })
                    .disabled(!track.canSeek)
                    .accessibilityIdentifier("music-seek")
                    .scaleEffect(x: 1, y: animated && track.canSeek && (overSeek || scrub != nil) ? 1.14 : 1)
                    .animation(animated ? .easeOut(duration: 0.16) : nil, value: overSeek || scrub != nil)
                    .onHover { overSeek = $0 }
                    .onChange(of: IslandSong(track)) { _, _ in scrub = nil }
                    .labelsHidden().controlSize(.small).tint(palette.ink)
                    .accessibilityLabel(AerL10n.string("Track position"))
                    Text(time(track.duration))
                }
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .foregroundStyle(palette.subtle)
            }
        }
        .padding(.horizontal, 16).padding(.bottom, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottom) {
            if playback.sourceCount > 1 {
                sourceDots.padding(.bottom, 5)
            }
        }
        .onDisappear { scrub = nil }
        .onChange(of: playback.sourceIndex) { _, _ in scrub = nil }
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("music-player")
    }

    private func select(_ index: Int, backwards: Bool) {
        guard index != playback.sourceIndex else { return }
        reverseUntil = backwards ? Date().addingTimeInterval(2) : .distantPast
        playback.selectSource(index)
    }

    private var sourceDots: some View {
        let current = playback.sourceIndex
        let count = playback.sourceCount
        let start = max(0, min(current - 2, count - 5))
        return HStack(spacing: 0) {
            ForEach(start..<min(count, start + 5), id: \.self) { index in
                Button { select(index, backwards: index < current) } label: {
                    Capsule().fill(palette.ink.opacity(current == index ? 0.76 : 0.25))
                        .frame(width: current == index ? 13 : 4, height: 4)
                        .frame(width: 19, height: 16).contentShape(Rectangle())
                }
                .buttonStyle(IslandPress(animated: animated))
                .help(playback.sourceTitle(index) ?? AerL10n.string("Click to switch players"))
                .accessibilityValue(playback.sourceTitle(index) ?? "")
                .inspectTabsLayout("music-source-\(index)")
                .accessibilityLabel(AerL10n.format("Music source %d of %d", index + 1, count))
                .accessibilityAddTraits(index == current ? .isSelected : [])
                .accessibilityIdentifier("music-source-\(index)")
            }
        }
        .animation(animated ? .easeInOut(duration: 0.2) : nil, value: current)
    }

    private func skip(_ symbol: String, _ label: String, _ id: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                .frame(width: 26, height: 34).contentShape(Rectangle())
        }
        .buttonStyle(IslandPress(animated: animated, transport: true))
        .accessibilityLabel(AerL10n.string(label))
        .accessibilityIdentifier(id)
    }

    private func time(_ seconds: Double) -> String {
        let t = Int(min(8640000, max(0, seconds)))
        return String(format: "%d:%02d", t / 60, t % 60)
    }
}
#endif
