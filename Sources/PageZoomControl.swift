import SwiftUI

/// Only nondefault site zoom needs a place in the toolbar.
@MainActor struct PageZoomControl: View {
    @ObservedObject var model: BrowserModel
    let palette: AerPalette
    @State private var presented = false
    private var percentage: Int { Int((model.pageZoom * 100).rounded()) }

    var body: some View {
        Button { presented.toggle() } label: {
            Text("\(percentage)%")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .padding(.horizontal, 8)
                .frame(minWidth: 42, minHeight: 32)
                .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(AerControlButtonStyle(palette: palette, selected: presented, hitCornerRadius: 8))
        .foregroundStyle(presented ? palette.accent : palette.subtle)
        .help(AerL10n.format("Page zoom: %d%%", percentage))
        .accessibilityLabel(AerL10n.string("Page zoom"))
        .accessibilityValue(AerL10n.format("%d percent", percentage))
        .accessibilityIdentifier("aer-page-zoom")
        .popover(isPresented: $presented, arrowEdge: .top) {
            PageZoomPopover(model: model, palette: palette, dismiss: { presented = false })
        }
        .onChange(of: model.hasPageZoomOverride) { _, overridden in
            if !overridden { presented = false }
        }
        .onChange(of: model.activeID) { _, _ in presented = false }
        .onChange(of: model.searchExpanded) { _, expanded in
            if expanded { presented = false }
        }
        .onChange(of: model.panel) { _, panel in
            if panel != nil { presented = false }
        }
        .onChange(of: model.welcomePresented) { _, shown in
            if shown { presented = false }
        }
    }
}

@MainActor private struct PageZoomPopover: View {
    @ObservedObject var model: BrowserModel
    let palette: AerPalette
    let dismiss: () -> Void
    @FocusState private var keyboardActive: Bool

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                control("−", label: "Zoom Out", enabled: model.canZoomOut, action: model.zoomOut)
                Text("\(Int((model.pageZoom * 100).rounded()))%")
                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                    .frame(width: 52)
                    .accessibilityLabel(AerL10n.string("Page zoom"))
                    .accessibilityValue(AerL10n.format("%d percent", Int((model.pageZoom * 100).rounded())))
                control("+", label: "Zoom In", enabled: model.canZoomIn, action: model.zoomIn)
            }
            Button(model.resetPageZoomTitle) {
                dismiss()
                model.resetZoom()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(palette.accent)
            .padding(.vertical, 4)
            .accessibilityIdentifier("aer-zoom-reset")
        }
        .padding(12)
        .foregroundStyle(palette.ink)
        .background(palette.floating)
        .focusable()
        .focusEffectDisabled()
        .focused($keyboardActive)
        .onAppear { keyboardActive = true }
        .onExitCommand(perform: dismiss)
    }

    private func control(_ title: String, label: String, enabled: Bool,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 19, weight: .regular))
                .frame(width: 32, height: 30)
                .background(palette.accent.opacity(enabled ? 0.08 : 0.025),
                            in: RoundedRectangle(cornerRadius: 7))
                .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .foregroundStyle(enabled ? palette.ink : palette.subtle.opacity(0.4))
        .disabled(!enabled)
        .help(AerL10n.string(label))
        .accessibilityLabel(AerL10n.string(label))
        .accessibilityIdentifier(label == "Zoom In" ? "aer-zoom-in" : "aer-zoom-out")
    }
}
