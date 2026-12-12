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
    static func animation(reduceMotion: Bool) -> Animation? {
        guard !reduceMotion else { return nil }
        return .timingCurve(0.2, 0.7, 0.25, 1, duration: 0.30)
    }

    static func loadingAnimation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .timingCurve(0.2, 0.7, 0.25, 1, duration: 0.22)
    }
}

/// One persistent surface translates and expands. Native text keeps its real
/// font size and final width; the shell reveals it without scaling a bitmap.
struct SearchMorph<Content: View>: View, Animatable {
    var progress: CGFloat
    var collapsedCenterY: CGFloat = 29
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
    let open: () -> Void
    let content: Content
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.aerPowerSavingMotion) private var powerSavingMotion
    private var reduceMotion: Bool { systemReduceMotion || powerSavingMotion }

    var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
        get { .init(progress, .init(expandedWidth, expandedCenterY)) }
        set {
            progress = newValue.first
            expandedWidth = newValue.second.first
            expandedCenterY = newValue.second.second
        }
    }

    var body: some View {
        let p = min(1, max(0, progress))
        let hasAddress = collapsedAddress != nil
        let showsCollapsedIcon = hasAddress || siteHost == nil || siteIsUnsecured || siteInformationControl != nil
        let collapsedWidth = collapsedAddressWidth ?? (loading ? 44 : 154)
        let width = collapsedWidth + (expandedWidth - collapsedWidth) * p
        let height = 36 + 28 * p
        let centerY = collapsedCenterY + (expandedCenterY - collapsedCenterY) * p
        let centerX = canvasWidth / 2 + collapsedShift + (expandedShift - collapsedShift) * p
        let textOpacity = min(1, max(0, (p - 0.10) / 0.45))
        let iconInset: CGFloat = hasAddress ? 20 : (loading ? 22 : 26)
        let iconX = centerX - width / 2 + iconInset + (29.5 - iconInset) * p
        let iconSize = 17 + 5 * p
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
            let shell = RoundedRectangle(cornerRadius: 18, style: .continuous)
            shellSurface(shell)
                .overlay {
                    shell.strokeBorder(outlineColor, lineWidth: focused && expanded && !subtleOutline ? 1.5 : 1)
                        .animation(AerControlMotion.feedback(reduceMotion: reduceMotion), value: focused)
                }
                .shadow(color: palette.shadow.opacity(subtleOutline || usesNativeGlass ? 0 : (expanded ? 1.5 : 1)),
                        radius: 5 + 13 * p, x: 0, y: 2 + 6 * p)
                .frame(width: width, height: height)
                .allowsHitTesting(false)
                .overlay {
                    if showsPointerFeedback {
                        AerPointerSurface(shape: .roundedRectangle(cornerRadius: 18))
                    }
                }
                .background {
                    #if AER_LAYOUT_TESTING
                    SearchMorphLayoutProbe(name: "search-shell")
                    #endif
                }
                .position(x: centerX, y: centerY)

            content
                .frame(width: expandedWidth, height: 64)
                .opacity(textOpacity)
                .frame(width: width, height: height, alignment: .leading)
                .clipped()
                .contentShape(RoundedRectangle(cornerRadius: 18))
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
                    .position(x: iconX, y: centerY)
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
                    .position(x: iconX, y: centerY)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.identity)
            }

            if siteIsUnsecured && siteInformationControl == nil && !loading && !expanded {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.orange)
                    .position(x: iconX, y: centerY)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }

            Text(verbatim: collapsedAddress ?? siteHost ?? AerText.search)
                .font(.system(size: ToolbarAddressMetrics.fontSize, weight: hasAddress ? .regular : .medium))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: max(0, collapsedLabelWidth), alignment: hasAddress ? .leading : .center)
                .opacity(loading && !hasAddress ? 0 : max(0, 1 - p * 4))
                .position(x: centerX + collapsedLabelShift, y: centerY)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            Button(action: open) {
                RoundedRectangle(cornerRadius: 18).fill(Color.clear)
                    .frame(width: width, height: height)
                    .contentShape(RoundedRectangle(cornerRadius: 18))
            }
            .buttonStyle(.plain)
            .position(x: centerX, y: centerY)
            .allowsHitTesting(!expanded)
            .accessibilityHidden(expanded)
            .accessibilityLabel(AerL10n.string("Open address and search"))
            .accessibilityValue(loading ? AerL10n.string("Loading page") + ", " + progressValue : (addressHint ?? ""))
            .help(addressHint ?? AerL10n.string("Address and search"))

            if let siteInformationControl, !loading, !expanded {
                siteInformationControl.position(x: iconX, y: centerY)
            }
        }
        .animation(SearchMotion.loadingAnimation(reduceMotion: reduceMotion), value: loading)
    }

    private var usesNativeGlass: Bool {
        if #available(macOS 26.0, *) { return usesGlass }
        return false
    }

    private var outlineColor: Color {
        if neutralOutline {
            return Color.primary.opacity(focused && expanded ? 0.40 : 0.18)
        }
        let restingColor = surfaceColor == nil ? palette.rule : palette.ink.opacity(0.22)
        return (focused && expanded ? palette.accent : restingColor).opacity(subtleOutline ? 0.45 : 1)
    }

    @ViewBuilder private func shellSurface(_ shape: RoundedRectangle) -> some View {
        let color = surfaceColor ?? palette.floating
        let solidOpacity = subtleOutline ? 0.50 : 0.76
        if usesGlass, #available(macOS 26.0, *) {
            Color.clear.glassEffect(.regular.tint(color.opacity(0.86 * (1 - glassStrength))), in: shape)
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
