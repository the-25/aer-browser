import AppKit
import SwiftUI

enum ToolbarAddressMetrics {
    static let fontSize: CGFloat = 13
    static let leading: CGFloat = 36
    static let trailing: CGFloat = 12

    static func idealWidth(_ address: String) -> CGFloat {
        let font = NSFont.systemFont(ofSize: fontSize)
        return ceil((address as NSString).size(withAttributes: [.font: font]).width) + leading + trailing
    }
}

enum SearchSiteLabel {
    static func host(for address: String?) -> String? {
        guard let address, let url = URL(string: address),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty else { return nil }
        return host
    }
}

/// One fixed, interruptible transition settles without bounce in either direction.
enum SearchMotion {
    static let homeHeight: CGFloat = 44
    static let homeWidth: CGFloat = 400

    static func animation(reduceMotion: Bool) -> Animation? {
        guard !reduceMotion else { return nil }
        return .timingCurve(0.30, 0.08, 0.20, 1, duration: 0.34)
    }

    static func loadingAnimation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .timingCurve(0.2, 0.7, 0.25, 1, duration: 0.22)
    }
}

// Drive the handoff from the field's presentation progress so a quick
// reversal retraces the same frames without a delayed completion callback.
struct IslandHandoff {
    let title, shell, address: Double
    let contact: CGFloat

    init(progress: CGFloat) {
        func ramp(_ start: CGFloat, _ end: CGFloat) -> Double {
            let t = min(1, max(0, (progress - start) / (end - start)))
            return Double(t * t * (3 - 2 * t))
        }
        title = ramp(0.18, 0.52)
        shell = ramp(0.025, 0.18)
        address = 1 - ramp(0, 0.13)
        contact = CGFloat(4 * shell * (1 - shell))
    }
}

/// One persistent surface translates and expands. Native text keeps its real
/// font size and final width; the shell reveals it without scaling a bitmap.
struct SearchMorph<Content: View>: View, Animatable {
    var progress: CGFloat
    var collapsedCenterY: CGFloat = 29
    var separatePlayerCenterY: CGFloat? = nil
    var home: CGFloat = 0
    var expandedWidth: CGFloat
    var expandedCenterY: CGFloat
    let canvasWidth: CGFloat
    let expanded: Bool
    let focused: Bool
    let palette: AerPalette
    var surfaceColor: Color? = nil
    var neutralOutline = false
    var subtleOutline = false
    var usesGlass = false
    var glassStrength = 1.0
    var floatingGlass = false
    var loading = false
    var loadingProgress = 0.0
    var siteHost: String? = nil
    var siteIsUnsecured = false
    var collapsedShift: CGFloat = 0
    var expandedShift: CGFloat = 0
    var siteInformationControl: AnyView? = nil
    var showsPointerFeedback = true
    var collapsedAddress: String? = nil
    var collapsedAddressWidth: CGFloat? = nil
    var hiddenAddressShift: CGFloat = 0
    let open: () -> Void
    let content: Content
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.aerPowerSavingMotion) private var powerSavingMotion
    private var reduceMotion: Bool { systemReduceMotion || powerSavingMotion }

    @Environment(\.aerToolbarInteraction) private var interaction
    #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
    @Environment(\.musicPlacement) private var music
    private var islandPreferences = IslandPreferences()
    @State private var settledNavigation: Int?
    #endif
    @State private var pressCount = 0

    private var collapsedWidth: CGFloat { collapsedAddressWidth ?? (loading ? 44 : 154) }

    // Interpolate the toolbar endpoint too. On reversal the destination tab's
    // address disappears immediately, while its width is still on screen.
    typealias MotionPair = AnimatablePair<CGFloat, CGFloat>
    private var toolbarEndpoint: MotionPair?
    // The address can travel independently of the music island. Animate its
    // complete resting frame even while the editor remains collapsed.
    typealias MotionRect = AnimatablePair<MotionPair, MotionPair>
    typealias Endpoints = AnimatablePair<MotionPair, AnimatablePair<MotionPair, CGFloat>>
    // Interpolate the rendered rectangle once. Blending two moving endpoints
    // again by progress made the home field overshoot its final height.
    private var presentedRect: MotionRect?
    private var targetRect: MotionRect {
        .init(.init(expanded ? expandedWidth : collapsedWidth,
                    expanded ? (home == 1 ? SearchMotion.homeHeight : 64) : 36),
              .init(expanded ? expandedShift : collapsedShift, expanded ? expandedCenterY : collapsedCenterY))
    }
    typealias Placement = AnimatablePair<MotionRect, AnimatablePair<Endpoints, CGFloat>>
    var animatableData: AnimatablePair<Placement, MotionRect> {
        get {
            let endpoint = toolbarEndpoint ?? (home == 1 ? .init(44, 0) : .init(collapsedWidth, collapsedShift))
            let resting = AnimatablePair(MotionPair(collapsedWidth, collapsedShift), collapsedCenterY)
            let placement = Placement(.init(.init(progress, home), .init(expandedWidth, expandedCenterY)),
                                      .init(.init(endpoint, resting), expandedShift))
            return .init(placement, presentedRect ?? targetRect)
        }
        set {
            presentedRect = newValue.second
            let placement = newValue.first
            progress = placement.first.first.first
            home = placement.first.first.second
            expandedWidth = placement.first.second.first
            expandedCenterY = placement.first.second.second
            expandedShift = placement.second.second
            toolbarEndpoint = placement.second.first.first
            collapsedAddressWidth = placement.second.first.second.first.first
            collapsedShift = placement.second.first.second.first.second
            collapsedCenterY = placement.second.first.second.second
        }
    }

    var body: some View {
        let p = min(1, max(0, progress))
        let hasAddress = collapsedAddress != nil
        let showsCollapsedIcon = hasAddress || siteHost == nil || siteIsUnsecured || siteInformationControl != nil
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
        let islandX = music?.homeCenter(preferred: canvasWidth / 2 + expandedShift, canvasWidth: canvasWidth)
        let docking = separatePlayerCenterY == nil && home > 0 && abs(p - home) < 0.0001 && islandPreferences.showsHomePlayer &&
            music?.playback.track != nil && islandX != nil
        let submitting = docking && settledNavigation != nil && settledNavigation != music?.homeNavigationRevision
        #else
        let islandX: CGFloat? = nil
        let docking = false
        let submitting = false
        #endif
        // Switching tabs follows the same path both ways. Only navigation
        // within the new tab contracts to a loading pill before expanding.
        let switchingTabs = docking && !submitting
        let arrival: CGFloat = 0.30
        let flight = submitting ? max(0, (p - arrival) / (1 - arrival)) : p
        let reveal = submitting ? max(0, 1 - p / arrival) : 1
        let separatePlayer = separatePlayerCenterY != nil || (docking ? flight > 0 : home > 0)
        let dock = animatableData.first.second.first.first
        let rect = presentedRect ?? targetRect
        let baseWidth = submitting ? 44 + (dock.first - 44) * reveal : collapsedWidth
        let homeWidth = min(SearchMotion.homeWidth, expandedWidth)
        let width = submitting ? baseWidth + (homeWidth - baseWidth) * flight : rect.first.first
        let expandedHeight = 64 + (SearchMotion.homeHeight - 64) * home
        let height = submitting ? 36 + (SearchMotion.homeHeight - 36) * flight : rect.first.second
        let centerY = submitting ? collapsedCenterY + (expandedCenterY - collapsedCenterY) * flight : rect.second.second
        let islandShift = (islandX ?? canvasWidth / 2) - canvasWidth / 2
        let shift = submitting ? islandShift + (dock.second - islandShift) * reveal : collapsedShift
        let centerX = canvasWidth / 2 + (submitting ? shift + (expandedShift - shift) * flight : rect.second.first)
        // The editor already contains the destination URL on a tab click.
        // Fade into the fitted toolbar label before the editor clips it.
        let tabReturn = switchingTabs && !expanded
        let textOpacity = tabReturn ? max(0, (p - 0.66) / 0.34) : min(1, max(0, (flight - 0.10) / 0.45))
        let handoff = IslandHandoff(progress: p)
        let labelOpacity = tabReturn ? handoff.address :
            switchingTabs ? 0 : submitting ? Double(max(0, reveal * 2 - 1)) : Double(max(0, 1 - p * 4))
        // Once the field dissolves, keep the incoming label anchored to the player.
        let labelY = tabReturn ? collapsedCenterY + (centerY - collapsedCenterY) * handoff.shell : centerY
        let inset: CGFloat = hasAddress ? 20 : (loading ? 22 : 26)
        let iconInset = 22 + (inset - 22) * reveal
        let iconX = centerX - width / 2 + iconInset + (29.5 - 6.5 * home - iconInset) * flight
        let iconSize = 17 + (5 - 4 * home) * p
        let collapsedLabelWidth = collapsedWidth - (hasAddress ? ToolbarAddressMetrics.leading + ToolbarAddressMetrics.trailing :
                                                    (showsCollapsedIcon ? 52 : 24))
        let collapsedLabelShift = hasAddress ? (ToolbarAddressMetrics.leading - ToolbarAddressMetrics.trailing) / 2 :
            (showsCollapsedIcon ? 14 : 0)
        let pageProgress = loadingProgress.isFinite ? min(1, max(0, loadingProgress)) : 0
        let progressValue = AerL10n.format("%d percent", Int(pageProgress * 100))
        let siteHint = siteHost.map {
            siteIsUnsecured ? "\($0) · \(AerL10n.string("Unsecured connection (HTTP)"))" : $0
        }

        let addressHint = collapsedAddress.map {
            siteIsUnsecured ? "\($0) · \(AerL10n.string("Unsecured connection (HTTP)"))" : $0
        } ?? siteHint

        ZStack(alignment: .topLeading) {
            let capsule = home == 1 || (home == 0 && p > 0)
            let shell = RoundedRectangle(cornerRadius: capsule ? height / 2 : 18 + (height / 2 - 18) * home,
                                         style: capsule ? .circular : .continuous)
            #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
            // The existing field moves out of the toolbar and docks again on submit.
            // During the flight only the stationary surface owns playback controls.
            if separatePlayer, let music {
                HomeMusicIsland(playback: music.playback, placement: music,
                                width: switchingTabs ? dock.first + (154 - 44) * p : 154,
                                titleOpacity: switchingTabs ? handoff.title : 1,
                                contact: tabReturn && islandPreferences.motion && music.animated ? handoff.contact : 0,
                                glass: shellSurface(RoundedRectangle(cornerRadius: 18, style: .continuous),
                                                    tint: music.toolbarPalette.floating)
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                                            .strokeBorder(outlineColor, lineWidth: 1)
                                            .opacity(tabReturn ? 1 - handoff.shell : 0)
                                            .allowsHitTesting(false)
                                    },
                                centerX: switchingTabs ? centerX : canvasWidth / 2 + expandedShift, centerY: separatePlayerCenterY ?? collapsedCenterY,
                                canvasWidth: canvasWidth, onHome: home > 0)
            }
            #endif
            // The top player stays mounted when a floating sidebar hides its address.
            Group {
            shellSurface(shell)
                .overlay {
                    if usesGlass {
                        SearchGlassReflection(shape: shell, strength: reflectionStrength)
                    }
                }
                .overlay {
                    shell.strokeBorder(outlineColor, lineWidth: focused && expanded && !subtleOutline ? 1.5 : 1)
                        .animation(AerControlMotion.feedback(reduceMotion: reduceMotion), value: focused)
                }
                .shadow(color: palette.shadow.opacity(subtleOutline || usesNativeGlass ? 0 : (expanded ? 1.5 : 1)),
                        radius: 5 + 13 * p, x: 0, y: 2 + 6 * p)
                .allowsHitTesting(false)
                #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
                .opacity(tabReturn ? handoff.shell : 1)
                .modifier(MusicIsland(width: width, height: height, centerX: centerX, canvasWidth: canvasWidth,
                                      searching: separatePlayer || (expanded && !docking),
                                      detached: docking && separatePlayer, loading: loading, palette: palette))
                #endif
                .frame(width: width, height: height)
                .keyframeAnimator(initialValue: CGFloat.zero, trigger: pressCount) { surface, compression in
                    surface.scaleEffect(x: 1 - compression * 0.014, y: 1 - compression * 0.065)
                } keyframes: { _ in
                    CubicKeyframe(1, duration: 0.075)
                    SpringKeyframe(0, duration: 0.32, spring: .bouncy)
                }
                .overlay {
                    if showsPointerFeedback {
                        AerPointerSurface(shape: capsule ? .capsule : .roundedRectangle(cornerRadius: 18),
                                          onPress: {
                            if home == 1 && expanded && interaction.animates && !reduceMotion { pressCount += 1 }
                        })
                    }
                }
                .background {
                    #if AER_LAYOUT_TESTING
                    SearchMorphLayoutProbe(name: "search-shell")
                    #endif
                }
                .position(x: centerX, y: centerY)

            content
                .frame(width: expandedWidth, height: expandedHeight)
                .opacity(textOpacity)
                .frame(width: width, height: height, alignment: .leading)
                .clipped()
                .contentShape(shell)
                #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
                .modifier(PocketDestination(active: expanded && music?.sidebarPocket == true))
                #endif
                .position(x: centerX, y: centerY)
                .allowsHitTesting(expanded)
                .accessibilityHidden(!expanded)

            if loading {
                SearchLoadingCue(progress: pageProgress, color: palette.accent)
                    .frame(width: iconSize, height: iconSize)
                    .background {
                        #if AER_LAYOUT_TESTING
                        SearchMorphLayoutProbe(name: "search-loading-cue")
                        #endif
                    }
                    .position(x: iconX, y: labelY)
                    .allowsHitTesting(false)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(AerL10n.string("Loading page"))
                    .accessibilityValue(progressValue)
                    .accessibilityHidden(!expanded)
                    .transition(.identity)
            } else {
                AerIcon(.search)
                    .frame(width: iconSize, height: iconSize)
                    .foregroundStyle(focused && expanded ? palette.accent : palette.subtle)
                    .opacity(expanded || siteHost == nil || (hasAddress && siteInformationControl == nil && !siteIsUnsecured) ? 1 : 0)
                    .position(x: iconX, y: labelY)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.identity)
            }

            if siteIsUnsecured && siteInformationControl == nil && !loading && !expanded && reveal > 0 {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.orange)
                    .opacity(tabReturn ? labelOpacity : 1)
                    .position(x: iconX, y: labelY)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }

            Text(verbatim: collapsedAddress ?? siteHost ?? AerText.search)
                .font(.system(size: ToolbarAddressMetrics.fontSize, weight: hasAddress ? .regular : .medium))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: max(0, collapsedLabelWidth), alignment: hasAddress ? .leading : .center)
                .opacity(loading && !hasAddress ? 0 : labelOpacity)
                .position(x: centerX + collapsedLabelShift, y: labelY)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            Button(action: open) {
                RoundedRectangle(cornerRadius: 18).fill(Color.clear)
                    .frame(width: width, height: height)
                    .contentShape(RoundedRectangle(cornerRadius: 18))
            }
            .buttonStyle(.plain)
            #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
            .modifier(PocketDestination(active: !expanded && !loading))
            #endif
            .position(x: centerX, y: centerY)
            .allowsHitTesting(!expanded)
            .accessibilityHidden(expanded)
            .accessibilityLabel(AerL10n.string("Open address and search"))
            .accessibilityValue(loading ? AerL10n.string("Loading page") + ", " + progressValue : (addressHint ?? ""))
            .help(addressHint ?? AerL10n.string("Address and search"))

            if let siteInformationControl, !loading, !expanded, reveal > 0 {
                siteInformationControl.opacity(tabReturn ? labelOpacity : 1).position(x: iconX, y: labelY)
            }
            }
            .offset(x: hiddenAddressShift)
            .opacity(hiddenAddressShift == 0 ? 1 : 0)
            .allowsHitTesting(hiddenAddressShift == 0)
            .accessibilityHidden(hiddenAddressShift != 0)
        }
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
        .onChange(of: home, initial: true) { _, value in
            if value == 0 || value == 1 { settledNavigation = music?.homeNavigationRevision }
        }
        #endif
        .animation(SearchMotion.loadingAnimation(reduceMotion: reduceMotion), value: loading)
    }

    private var usesNativeGlass: Bool {
        if #available(macOS 26.0, *) { return usesGlass }
        return false
    }

    private var reflectionStrength: Double {
        glassStrength * (floatingGlass ? 1 : Double(home))
    }

    private var outlineColor: Color {
        if usesGlass && !(focused && expanded) && reflectionStrength > 0 {
            return Color.primary.opacity(0.18 - 0.12 * reflectionStrength)
        }
        if neutralOutline || (expanded && !subtleOutline) {
            return Color.primary.opacity(focused && expanded ? 0.40 : 0.18)
        }
        let restingColor = surfaceColor == nil ? palette.rule : palette.ink.opacity(0.22)
        return (focused && expanded ? palette.accent : restingColor).opacity(subtleOutline ? 0.45 : 1)
    }

    @ViewBuilder private func shellSurface(_ shape: RoundedRectangle, tint: Color? = nil) -> some View {
        let color = tint ?? surfaceColor ?? palette.floating
        let solidOpacity = subtleOutline ? 0.50 : 0.76
        if usesGlass, #available(macOS 26.0, *) {
            Color.clear.modifier(AerGlassTint(shape: shape, color: color, opacity: 0.86 * (1 - glassStrength)))
                .modifier(GlassHighlight(shape: shape, strength: 0.04 * glassStrength))
        } else {
            shape.fill(color.opacity(usesGlass ? solidOpacity + (0.28 - solidOpacity) * glassStrength : solidOpacity))
                .background(.regularMaterial, in: shape)
        }
    }
}

/// The repeating animation belongs only to this loading cue. Removing it from
/// Search also removes its animation; there is no polling task or timer.
private struct SearchLoadingCue: View {
    let progress: Double
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.aerPowerSavingMotion) private var powerSavingMotion
    private var reduceMotion: Bool { systemReduceMotion || powerSavingMotion }
    @State private var rotating = false

    var body: some View {
        ZStack {
            Circle().stroke(color.opacity(0.18), lineWidth: 1.7)
            Circle()
                .trim(from: 0, to: reduceMotion ? max(0.04, progress) : min(0.88, max(0.18, progress)))
                .stroke(color, style: StrokeStyle(lineWidth: 1.7, lineCap: .round))
                .rotationEffect(.degrees(reduceMotion || !rotating ? -90 : 270))
                .animation(reduceMotion ? nil : .linear(duration: 1).repeatForever(autoreverses: false), value: rotating)
        }
        .padding(1)
        .onAppear { rotating = !reduceMotion }
        .onChange(of: reduceMotion) { _, reduced in rotating = !reduced }
        .onDisappear { rotating = false }
    }
}

#if AER_LAYOUT_TESTING
private struct SearchMorphLayoutProbe: NSViewRepresentable {
    let name: String
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.identifier = NSUserInterfaceItemIdentifier("aer-layout-" + name)
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}
#endif
