import AppKit
import QuartzCore
import SwiftUI

/// The native target itself occupies the complete toolbar square. A SwiftUI
/// Menu with a clear custom label otherwise reduces its AppKit target to the
/// empty popup cell's intrinsic size.
@MainActor
struct AerToolbarMenu: NSViewRepresentable {
    let palette: AerPalette
    let history: () -> Void
    let settings: () -> Void
    var downloads: () -> Void = {}
    var reopenClosedPage: () -> Void = {}
    var canReopenClosedPage = false
    var siteInformation: (() -> Void)? = nil
    var clearSiteData: (() -> Void)? = nil
    var createSpace: (() -> Void)? = nil
    var savedTabSets: ((NSWindow) -> Void)? = nil
    var newPrivateWindow: () -> Void = {}
    var isPrivate = false
    var shortcuts: [String: AerKeyBinding]?
    var animatesFeedback = true
    var showPanel: (NSMenu) -> Void = { _ in }
    var controlWidth: CGFloat = 32

    func makeNSView(context: Context) -> AerToolbarMenuButton {
        let button = AerToolbarMenuButton()
        updateNSView(button, context: context)
        return button
    }

    func updateNSView(_ button: AerToolbarMenuButton, context: Context) {
        button.showPanel = showPanel
        button.history = history
        button.settings = settings
        button.downloads = downloads
        button.reopenClosedPage = reopenClosedPage
        button.canReopenClosedPage = canReopenClosedPage
        button.siteInformation = siteInformation
        button.clearSiteData = clearSiteData
        button.createSpace = createSpace
        button.savedTabSets = savedTabSets
        button.newPrivateWindow = newPrivateWindow
        button.isPrivate = isPrivate
        button.shortcuts = shortcuts
        button.isEnabled = context.environment.isEnabled
        button.toolbarDockActionGate = context.environment.toolbarDockActionGate
        button.updateInk(NSColor(palette.subtle.opacity(context.environment.toolbarDockPaintOpacity)),
                         animates: animatesFeedback && !context.environment.accessibilityReduceMotion)
        button.refreshLocalizedLabels()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: AerToolbarMenuButton, context: Context) -> CGSize? {
        CGSize(width: controlWidth, height: 32)
    }
}

@MainActor
class AerToolbarMenuButton: NSButton, NSMenuDelegate {
    var toolbarDockActionGate: (@MainActor () -> Bool)?
    var history: () -> Void = {}
    var settings: () -> Void = {}
    var downloads: () -> Void = {}
    var reopenClosedPage: () -> Void = {}
    var canReopenClosedPage = false
    var siteInformation: (() -> Void)?
    var clearSiteData: (() -> Void)?
    var createSpace: (() -> Void)?
    var savedTabSets: ((NSWindow) -> Void)?
    var newPrivateWindow: () -> Void = {}
    var isPrivate = false
    var shortcuts: [String: AerKeyBinding]?

    var showPanel: (NSMenu) -> Void = { _ in }
    private var isPresenting = false
    private var isMenuTracking = false
    private var hoverArea: NSTrackingArea?
    private var hovered = false
    private var animatesFeedback = true
    private let mark = CAShapeLayer()

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 32, height: 32))
        isBordered = false
        setButtonType(.momentaryChange)
        imagePosition = .imageOnly
        focusRingType = .none
        target = self
        action = #selector(openFromButton(_:))
        title = ""
        wantsLayer = true
        layer?.cornerRadius = 16
        layer?.cornerCurve = .continuous
        mark.name = "aer-menu-mark"
        mark.bounds = CGRect(x: 0, y: 0, width: 19, height: 19)
        mark.fillRule = .evenOdd
        mark.path = AerIcon.menuMark(in: mark.bounds).cgPath
        layer?.addSublayer(mark)

        setAccessibilityLabel(AerText.menu)
        toolTip = AerText.menu

        let menu = NSMenu(title: AerText.menu)
        menu.autoenablesItems = false
        menu.delegate = self
        let historyItem = NSMenuItem(title: AerText.history, action: #selector(openHistory(_:)), keyEquivalent: "")
        historyItem.target = self
        historyItem.representedObject = "clock"
        menu.addItem(historyItem)
        let downloadsItem = NSMenuItem(title: AerL10n.string("Downloads"), action: #selector(openDownloads(_:)), keyEquivalent: "")
        downloadsItem.target = self
        downloadsItem.representedObject = "arrow.down.circle"
        menu.addItem(downloadsItem)
        let reopenItem = NSMenuItem(title: AerL10n.string("Reopen Closed Tab"), action: #selector(reopenTab(_:)), keyEquivalent: "")
        reopenItem.target = self
        reopenItem.isEnabled = false
        menu.addItem(.separator())
        reopenItem.representedObject = "arrow.uturn.backward"
        menu.addItem(reopenItem)
        let savedTabSetsItem = NSMenuItem(title: AerL10n.string("Saved Tab Sets…"), action: #selector(openSavedTabSets(_:)), keyEquivalent: "")
        savedTabSetsItem.target = self
        savedTabSetsItem.isHidden = true
        savedTabSetsItem.isEnabled = false
        savedTabSetsItem.representedObject = "square.stack"
        menu.addItem(savedTabSetsItem)
        let spaceItem = NSMenuItem(title: AerL10n.string("Create Space…"), action: #selector(openSpaceCreator(_:)), keyEquivalent: "")
        spaceItem.target = self
        spaceItem.representedObject = "plus.square.dashed"
        menu.addItem(spaceItem)
        let siteInfoItem = NSMenuItem(title: AerL10n.string("Site information"), action: #selector(openSiteInformation(_:)), keyEquivalent: "")
        siteInfoItem.target = self
        siteInfoItem.isHidden = true
        menu.addItem(.separator())
        siteInfoItem.representedObject = "info.circle"
        menu.addItem(siteInfoItem)
        let clearDataItem = NSMenuItem(title: AerL10n.string("Clear website data…"), action: #selector(clearSiteData(_:)), keyEquivalent: "")
        clearDataItem.target = self
        clearDataItem.isHidden = true
        clearDataItem.representedObject = "trash"
        menu.addItem(clearDataItem)
        menu.addItem(.separator())
        let settingsItem = NSMenuItem(title: AerText.settings, action: #selector(openSettings(_:)), keyEquivalent: "")
        settingsItem.target = self
        settingsItem.representedObject = "gearshape"
        menu.addItem(settingsItem)
        let privateItem = NSMenuItem(title: AerText.newPrivateWindow, action: #selector(openPrivateWindow(_:)), keyEquivalent: "n")
        privateItem.keyEquivalentModifierMask = [.command, .shift]
        privateItem.target = self
        privateItem.representedObject = "eyeglasses"
        menu.addItem(privateItem)
        self.menu = menu
    }

    required init?(coder: NSCoder) { super.init(coder: coder) }

    override var intrinsicContentSize: NSSize { NSSize(width: 32, height: 32) }
    override var isEnabled: Bool { didSet { updateHighlight(animated: false) } }

    func updateInk(_ ink: NSColor, animates: Bool) {
        animatesFeedback = animates
        if contentTintColor != ink {
            contentTintColor = ink
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            mark.fillColor = ink.cgColor
            CATransaction.commit()
            updateHighlight(animated: false)
        }
    }

    override func updateTrackingAreas() {
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        hoverArea = area
        addTrackingArea(area)
        super.updateTrackingAreas()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        hovered = false
        updateHighlight(animated: false)
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; updateHighlight() }
    override func mouseExited(with event: NSEvent) { hovered = false; updateHighlight() }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        updateHighlight(pressed: flag)
    }

    private func updateHighlight(animated: Bool = true, pressed: Bool? = nil) {
        guard let layer else { return }
        let pressing = pressed ?? (cell?.isHighlighted == true)
        let opacity: CGFloat = !isEnabled ? 0 : pressing ? 0.16 : hovered ? 0.09 : 0
        let ink = pressing ? NSColor.white : (contentTintColor ?? .labelColor)
        let color = ink.withAlphaComponent(opacity).cgColor
        guard layer.backgroundColor != color else { return }
        let previous = layer.presentation()?.backgroundColor ?? layer.backgroundColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.backgroundColor = color
        CATransaction.commit()
        layer.removeAnimation(forKey: "aer-toolbar-menu-highlight")
        guard animated, animatesFeedback, window != nil,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let previous else { return }
        let spring = CASpringAnimation(keyPath: "backgroundColor")
        spring.fromValue = previous
        spring.toValue = color
        spring.stiffness = 540
        spring.damping = 35
        spring.duration = spring.settlingDuration
        layer.add(spring, forKey: "aer-toolbar-menu-highlight")
    }

    override func mouseDown(with event: NSEvent) {
        guard toolbarDockActionGate?() != false, window != nil, isEnabled, !isMenuTracking, !isPresenting else { return }
        highlight(true)
        defer { highlight(false) }
        performClick(self)
    }

    override func performClick(_ sender: Any?) {
        guard toolbarDockActionGate?() != false, window != nil, isEnabled, !isMenuTracking, !isPresenting else { return }
        isPresenting = true
        defer { isPresenting = false }
        refreshLocalizedLabels()
        presentMenu()
    }

    // Keep AppKit command identities for shortcuts and dispatch. Both mouse
    // buttons use the same in-window presentation.
    override func menu(for event: NSEvent) -> NSMenu? { nil }
    override func rightMouseDown(with event: NSEvent) { performClick(self) }

    func presentMenu() {
        if let menu { showPanel(menu) }
    }

    func menuWillOpen(_ menu: NSMenu) {
        isMenuTracking = true
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuTracking = false
        refreshLocalizedLabels()
    }

    func refreshLocalizedLabels() {
        let menuTitle = AerText.menu
        if accessibilityLabel() != menuTitle { setAccessibilityLabel(menuTitle) }
        if toolTip != menuTitle { toolTip = menuTitle }
        // Changing item titles inside AppKit's tracking loop can invalidate its
        // layout. Closing the menu applies the latest language in place.
        guard !isMenuTracking, let menu else { return }
        if menu.title != menuTitle { menu.title = menuTitle }
        for item in menu.items {
            let label: String
            let shortcutID: String?
            switch item.action {
            case #selector(openHistory(_:)):
                label = AerText.history
                shortcutID = "history"
                item.isHidden = isPrivate
            case #selector(openSettings(_:)):
                label = AerText.settings
                shortcutID = "settings"
            case #selector(openDownloads(_:)):
                label = AerL10n.string("Downloads")
                shortcutID = "downloads"
            case #selector(openPrivateWindow(_:)):
                label = AerText.newPrivateWindow
                shortcutID = "new-private-window"
            case #selector(reopenTab(_:)):
                label = AerL10n.string("Reopen Closed Tab")
                shortcutID = "reopen-page"
                item.isEnabled = canReopenClosedPage
            case #selector(openSavedTabSets(_:)):
                label = AerL10n.string("Saved Tab Sets…")
                shortcutID = nil
                item.isHidden = isPrivate || savedTabSets == nil
                item.isEnabled = !item.isHidden
            case #selector(openSpaceCreator(_:)):
                label = AerL10n.string("Create Space…")
                shortcutID = nil
                item.isEnabled = createSpace != nil
            case #selector(clearSiteData(_:)):
                label = AerL10n.string("Clear website data…")
                shortcutID = nil
                item.isHidden = clearSiteData == nil
            case #selector(openSiteInformation(_:)):
                label = AerL10n.string("Site information")
                shortcutID = nil
                item.isHidden = siteInformation == nil
            default: continue
            }
            if item.title != label { item.title = label }
            if let shortcutID, let shortcut = shortcuts?[shortcutID] {
                item.toolTip = shortcut.displayValue
                item.keyEquivalent = shortcut.menuKey
                item.keyEquivalentModifierMask = shortcut.modifiers
            }
        }
    }

    @objc private func openFromButton(_ sender: NSButton) { performClick(sender) }
    @objc private func openHistory(_ sender: NSMenuItem) { if !isPrivate { history() } }
    @objc private func openSettings(_ sender: NSMenuItem) { settings() }
    @objc private func openDownloads(_ sender: NSMenuItem) { downloads() }
    @objc private func reopenTab(_ sender: NSMenuItem) { if canReopenClosedPage { reopenClosedPage() } }
    @objc private func openSavedTabSets(_ sender: NSMenuItem) {
        guard !isPrivate, savedTabSets != nil, let window else { return }
        // Attach the sheet to the button's own window after menu tracking.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, !self.isPrivate, let window, self.window === window else { return }
            self.savedTabSets?(window)
        }
    }
    @objc private func openSpaceCreator(_ sender: NSMenuItem) { createSpace?() }
    @objc private func openSiteInformation(_ sender: NSMenuItem) { siteInformation?() }
    @objc private func clearSiteData(_ sender: NSMenuItem) { clearSiteData?() }
    @objc private func openPrivateWindow(_ sender: NSMenuItem) { newPrivateWindow() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mark.position = CGPoint(x: bounds.midX, y: bounds.midY)
        mark.setAffineTransform(CGAffineTransform(scaleX: 1, y: isFlipped ? 1 : -1))
        CATransaction.commit()
    }
}

@MainActor
struct ToolbarCommandPanel: View {
    let menu: NSMenu
    let palette: AerPalette
    let animates: Bool
    let dismiss: () -> Void
    @State private var selection: NSMenuItem?
    @FocusState private var focused: Bool
    @Namespace private var highlight

    static func hasDivider(in menu: NSMenu, after previous: NSMenuItem, before next: NSMenuItem) -> Bool {
        let start = menu.index(of: previous) + 1
        let end = menu.index(of: next)
        guard start > 0, start < end else { return false }
        return menu.items[start..<end].contains { $0.isSeparatorItem && !$0.isHidden }
    }

    private var commands: [NSMenuItem] {
        menu.items.filter { !$0.isHidden && !$0.isSeparatorItem }
    }

    private func activate(_ item: NSMenuItem) {
        guard item.isEnabled, !item.isHidden, let action = item.action, let target = item.target else { return }
        dismiss()
        NSApp.sendAction(action, to: target, from: item)
    }

    private func move(_ delta: Int) {
        let enabled = commands.filter(\.isEnabled)
        guard !enabled.isEmpty else { return }
        let current = selection.flatMap { enabled.firstIndex(of: $0) } ?? (delta > 0 ? -1 : 0)
        selection = enabled[(current + delta + enabled.count) % enabled.count]
    }

    var body: some View {
        let rows = commands
        VStack(spacing: 2) {
            ForEach(rows, id: \.self) { item in
                if let index = rows.firstIndex(of: item), index > 0,
                   Self.hasDivider(in: menu, after: rows[index - 1], before: item) {
                    Rectangle().fill(palette.rule.opacity(0.65)).frame(height: 1)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                }
                Button { activate(item) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: item.representedObject as? String ?? "circle")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(selection === item ? palette.accent : palette.subtle)
                            .frame(width: 18)
                        Text(item.title).lineLimit(1).minimumScaleFactor(0.88)
                        Spacer(minLength: 8)
                        if let keys = item.toolTip {
                            Text(keys).font(.system(size: 12)).foregroundStyle(palette.subtle)
                        }
                    }
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .padding(.horizontal, 10).frame(height: 34)
                    .background {
                        if selection === item {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(palette.accent.opacity(0.13))
                                .matchedGeometryEffect(id: "selection", in: highlight)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).focusable(false)
                .inspectTabsLayout("toolbar-command-" + (item.representedObject as? String ?? ""))
                .disabled(!item.isEnabled).opacity(item.isEnabled ? 1 : 0.42)
                .onHover { inside in
                    if inside && item.isEnabled { selection = item }
                    else if selection === item { selection = nil }
                }
            }
        }
        .animation(animates ? .easeOut(duration: 0.12) : nil, value: selection)
        .padding(7).frame(width: 294)
        .focusable().focusEffectDisabled().focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.downArrow) { move(1); return .handled }
        .onKeyPress(.upArrow) { move(-1); return .handled }
        .onKeyPress(.return) { if let selection { activate(selection) }; return .handled }
        .onExitCommand(perform: dismiss)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
            if let button = rows.first?.target as? AerToolbarMenuButton,
               note.object as? NSWindow === button.window { dismiss() }
        }
    }
}
