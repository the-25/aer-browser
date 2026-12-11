import AppKit
import SwiftUI

/// Window-wide observer of trackpad pinches. Other windows, sheets, setup and
/// import keep native behaviour.
struct TabOverviewGestureBridge: NSViewRepresentable {
    let model: BrowserModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.view = view
        context.coordinator.start()
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.model = model
        context.coordinator.view = view
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.stop()
    }

    @MainActor final class Coordinator {
        weak var model: BrowserModel?
        weak var view: NSView?
        private var monitor: Any?
        private var pinch = TabOverviewPinch()

        init(model: BrowserModel) { self.model = model }

        func start() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .magnify) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            pinch.reset()
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard let model, let window = view?.window, event.window === window,
                  window.attachedSheet == nil, model.canShowTabOverview || model.tabOverviewPresented else {
                pinch.reset()
                return event
            }
            switch pinch.action(magnification: event.magnification, phase: event.phase,
                                overviewShown: model.tabOverviewPresented) {
            case .passThrough: return event
            case .consume: return nil
            case .open:
                model.showTabOverview()
                return nil
            case .close:
                model.closeTabOverview()
                return nil
            }
        }
    }
}

/// Every tab as a card with its last snapshot. Snapshots are taken only of
/// pages that are already loaded: opening the overview never wakes a tab.
@MainActor struct TabOverview: View {
    @ObservedObject var model: BrowserModel
    let palette: AerPalette
    let reduceMotion: Bool
    @FocusState private var focused: Bool

    private static let cardMinimum: CGFloat = 220
    private static let spacing: CGFloat = 24
    private static let inset: CGFloat = 32

    private var tabIDs: [String] { model.topLevelPages.map(\.id) + model.openUtilityTabs.map(\.rawValue) }

    var body: some View {
        GeometryReader { geometry in
            let count = Self.columnCount(for: geometry.size.width)
            VStack(spacing: 0) {
                header
                ScrollViewReader { reader in
                    ScrollView(.vertical) {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Self.spacing, alignment: .top),
                                                 count: count),
                                  alignment: .leading, spacing: Self.spacing) {
                            ForEach(model.topLevelPages) { page in
                                pageCard(page).id(page.id)
                            }
                            ForEach(model.openUtilityTabs, id: \.self) { tab in
                                utilityCard(tab).id(tab.rawValue)
                            }
                            newTabCard
                        }
                        .padding(.horizontal, Self.inset)
                        .padding(.top, 8)
                        .padding(.bottom, Self.inset)
                    }
                    .onAppear {
                        model.tabOverviewSelection = model.selectedTabID
                        reader.scrollTo(model.selectedTabID, anchor: .center)
                        focused = true
                    }
                }
            }
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .return, .escape]) { press in
                guard press.modifiers.intersection([.command, .control, .option]).isEmpty else { return .ignored }
                switch press.key {
                case .leftArrow: moveSelection(-1)
                case .rightArrow: moveSelection(1)
                case .upArrow: moveSelection(-count)
                case .downArrow: moveSelection(count)
                case .return: model.closeTabOverview()
                case .escape: model.dismissTabOverview()
                default: return .ignored
                }
                return .handled
            }
        }
        .foregroundStyle(palette.ink)
        .background(palette.canvas)
        .onChange(of: tabIDs) { _, ids in
            if model.tabOverviewSelection.map({ !ids.contains($0) }) ?? true {
                model.tabOverviewSelection = model.selectedTabID
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AerL10n.string("All tabs"))
    }

    static func columnCount(for width: CGFloat) -> Int {
        max(1, Int((width - inset * 2 + spacing) / (cardMinimum + spacing)))
    }

    private var header: some View {
        ZStack {
            HStack(spacing: 9) {
                Text(AerText.tabs)
                    .font(.system(size: 16, weight: .medium))
                Text("\(model.selectableTabCount)")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(palette.subtle)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(palette.ink.opacity(0.045), in: Capsule())
            }
            HStack {
                Spacer()
                Button { model.dismissTabOverview() } label: {
                    AerIcon(.close)
                        .frame(width: 15, height: 15)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(AerControlButtonStyle(palette: palette, cornerRadius: 8))
                .accessibilityLabel(AerL10n.string("Close tab overview"))
                .help(AerL10n.string("Close tab overview"))
            }
            .padding(.horizontal, Self.inset - 8)
        }
        .frame(height: 64)
    }

    private func pageCard(_ page: PageRecord) -> some View {
        let paneCount = model.tabPaneCount(page.id)
        let title = Self.title(of: page, paneCount: paneCount)
        return TabOverviewCard(
            title: title,
            icon: model.tabIcon(page.id),
            fallbackSymbol: nil,
            snapshot: model.tabSnapshot(page.id),
            paneCount: paneCount,
            active: page.id == model.selectedTabID,
            selected: page.id == model.tabOverviewSelection,
            palette: palette,
            reduceMotion: reduceMotion,
            hover: { if $0 { model.tabOverviewSelection = page.id } },
            open: { model.openFromTabOverview(page.id) },
            close: { model.closeTab(page.id) }
        )
    }

    private func utilityCard(_ tab: BrowserModel.UtilityTab) -> some View {
        TabOverviewCard(
            title: tab.title,
            icon: nil,
            fallbackSymbol: tab.symbol,
            snapshot: nil,
            paneCount: 1,
            active: tab.rawValue == model.selectedTabID,
            selected: tab.rawValue == model.tabOverviewSelection,
            palette: palette,
            reduceMotion: reduceMotion,
            hover: { if $0 { model.tabOverviewSelection = tab.rawValue } },
            open: { model.openFromTabOverview(tab.rawValue) },
            close: { model.closeTab(tab.rawValue) }
        )
    }

    private var newTabCard: some View {
        Button {
            model.newPage()
        } label: {
            VStack(alignment: .leading, spacing: 9) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.rule, style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                    .aspectRatio(16 / 10, contentMode: .fit)
                    .overlay { AerIcon(.plus).frame(width: 22, height: 22).foregroundStyle(palette.subtle) }
                Text(AerText.newPage)
                    .font(.system(size: 12))
                    .foregroundStyle(palette.subtle)
                    .frame(height: 22)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(AerText.newPage)
    }

    private func moveSelection(_ offset: Int) {
        let ids = tabIDs
        guard !ids.isEmpty else { return }
        let index = ids.firstIndex { $0 == model.tabOverviewSelection } ?? ids.firstIndex(of: model.selectedTabID) ?? 0
        model.tabOverviewSelection = ids[max(0, min(ids.count - 1, index + offset))]
    }

    static func title(of page: PageRecord, paneCount: Int) -> String {
        if paneCount == 1 && page.url.isEmpty { return AerText.newPage }
        let value = page.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? (page.url.isEmpty ? AerText.newPage : page.url.displayHost) : value
    }
}

@MainActor private struct TabOverviewCard: View {
    let title: String
    let icon: NSImage?
    let fallbackSymbol: String?
    let snapshot: NSImage?
    let paneCount: Int
    let active: Bool
    let selected: Bool
    let palette: AerPalette
    let reduceMotion: Bool
    let hover: (Bool) -> Void
    let open: () -> Void
    let close: () -> Void
    @State private var hovered = false
    @State private var closeHovered = false

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 12, style: .continuous) }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Button(action: open) {
                preview
                    .aspectRatio(16 / 10, contentMode: .fit)
                    .clipShape(shape)
                    .overlay {
                        shape.strokeBorder(active ? palette.accent : palette.rule.opacity(0.9),
                                           lineWidth: active ? 2 : 1)
                    }
                    .overlay {
                        shape.inset(by: -4)
                            .strokeBorder(selected && !active ? palette.accent.opacity(0.55) : .clear, lineWidth: 1.5)
                    }
                    .shadow(color: palette.shadow.opacity(hovered ? 1 : 0.6), radius: hovered ? 12 : 7, x: 0, y: hovered ? 6 : 3)
                    .scaleEffect(hovered && !reduceMotion ? 1.015 : 1)
                    .contentShape(shape)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AerL10n.format(active ? "Active tab: %@" : "Tab: %@", title))
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityValue(paneCount > 1 ? AerL10n.format("%d panes", paneCount) : "")

            HStack(spacing: 7) {
                siteIcon
                Text(title)
                    .font(.system(size: 12, weight: active ? .medium : .regular))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if paneCount > 1 {
                    Image(systemName: "rectangle.split.2x1")
                        .font(.system(size: 10))
                        .foregroundStyle(palette.subtle)
                        .accessibilityHidden(true)
                }
                Spacer(minLength: 0)
                Button(action: close) {
                    AerIcon(.close)
                        .frame(width: 12, height: 12)
                        .foregroundStyle(closeHovered ? palette.ink : palette.subtle)
                        .frame(width: 22, height: 22)
                        .background(palette.ink.opacity(closeHovered ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(hovered || active ? 1 : 0)
                .onHover { closeHovered = $0 }
                .accessibilityLabel(AerL10n.format("Close tab: %@", title))
                .help(AerText.closePage)
            }
            .frame(height: 22)
        }
        .onHover { value in
            hovered = value
            hover(value)
        }
        .animation(AerControlMotion.feedback(reduceMotion: reduceMotion), value: hovered)
        .contextMenu {
            Button(AerText.closePage, action: close)
        }
    }

    @ViewBuilder private var preview: some View {
        Color.clear
            .background(palette.floating)
            .overlay(alignment: .top) {
                if let snapshot {
                    Image(nsImage: snapshot)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFill()
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .accessibilityHidden(true)
                } else {
                    placeholder
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
    }

    @ViewBuilder private var placeholder: some View {
        if let icon {
            Image(nsImage: icon)
                .resizable().interpolation(.high).scaledToFit()
                .frame(width: 36, height: 36)
                .accessibilityHidden(true)
        } else if let fallbackSymbol {
            Image(systemName: fallbackSymbol)
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(palette.subtle)
                .accessibilityHidden(true)
        } else {
            AerIcon(.globe)
                .frame(width: 30, height: 30)
                .foregroundStyle(palette.subtle)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private var siteIcon: some View {
        if let icon {
            Image(nsImage: icon)
                .resizable().interpolation(.high).scaledToFit()
                .frame(width: 14, height: 14)
                .accessibilityHidden(true)
        } else if let fallbackSymbol {
            Image(systemName: fallbackSymbol)
                .font(.system(size: 11))
                .frame(width: 14, height: 14)
                .accessibilityHidden(true)
        } else {
            AerIcon(.page)
                .frame(width: 14, height: 14)
                .foregroundStyle(palette.subtle)
                .accessibilityHidden(true)
        }
    }
}
