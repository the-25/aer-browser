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
    var shortcuts: [String: (key: String, modifiers: NSEvent.ModifierFlags)]?
    var animatesFeedback = true
    var controlWidth: CGFloat = 32

    func makeNSView(context: Context) -> AerToolbarMenuButton {
        let button = AerToolbarMenuButton()
        updateNSView(button, context: context)
        return button
    }

    func updateNSView(_ button: AerToolbarMenuButton, context: Context) {
        // Keep the NSMenu and its items alive during AppKit's tracking loop.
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
    var shortcuts: [String: (key: String, modifiers: NSEvent.ModifierFlags)]?

    private var isPresenting = false
    private var isMenuTracking = false
    private var hoverArea: NSTrackingArea?
    private var hovered = false
    private var animatesFeedback = true

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 32, height: 32))
        isBordered = false
        setButtonType(.momentaryChange)
        imagePosition = .imageOnly
        focusRingType = .none
        target = self
        action = #selector(openFromButton(_:))
        title = ""
        image = Self.menuImage()
        wantsLayer = true
        layer?.cornerRadius = 16
        layer?.cornerCurve = .continuous
        setAccessibilityLabel(AerText.menu)
        toolTip = AerText.menu

        let menu = NSMenu(title: AerText.menu)
        menu.autoenablesItems = false
        menu.delegate = self
        let historyItem = NSMenuItem(title: AerText.history, action: #selector(openHistory(_:)), keyEquivalent: "")
        historyItem.target = self
        menu.addItem(historyItem)
        let downloadsItem = NSMenuItem(title: AerL10n.string("Downloads"), action: #selector(openDownloads(_:)), keyEquivalent: "")
        downloadsItem.target = self
        menu.addItem(downloadsItem)
        let reopenItem = NSMenuItem(title: AerL10n.string("Reopen Closed Tab"), action: #selector(reopenTab(_:)), keyEquivalent: "")
        reopenItem.target = self
        reopenItem.isEnabled = false
        menu.addItem(reopenItem)
        let savedTabSetsItem = NSMenuItem(title: AerL10n.string("Saved Tab Sets…"), action: #selector(openSavedTabSets(_:)), keyEquivalent: "")
        savedTabSetsItem.target = self
        savedTabSetsItem.isHidden = true
        savedTabSetsItem.isEnabled = false
        menu.addItem(savedTabSetsItem)
        let spaceItem = NSMenuItem(title: AerL10n.string("Create Space…"), action: #selector(openSpaceCreator(_:)), keyEquivalent: "")
        spaceItem.target = self
        menu.addItem(spaceItem)
        let siteInfoItem = NSMenuItem(title: AerL10n.string("Site information"), action: #selector(openSiteInformation(_:)), keyEquivalent: "")
        siteInfoItem.target = self
        siteInfoItem.isHidden = true
        menu.addItem(siteInfoItem)
        let clearDataItem = NSMenuItem(title: AerL10n.string("Clear website data…"), action: #selector(clearSiteData(_:)), keyEquivalent: "")
        clearDataItem.target = self
        clearDataItem.isHidden = true
        menu.addItem(clearDataItem)
        menu.addItem(.separator())
        let settingsItem = NSMenuItem(title: AerText.settings, action: #selector(openSettings(_:)), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)
        menu.addItem(.separator())
        let privateItem = NSMenuItem(title: AerText.newPrivateWindow, action: #selector(openPrivateWindow(_:)), keyEquivalent: "n")
        privateItem.keyEquivalentModifierMask = [.command, .shift]
        privateItem.target = self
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
        // Let the menu own the original press/release sequence. Starting a
        // separate NSButton tracker first would wait for release to open it.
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

    /// AppKit owns the blocking menu tracking loop, keyboard navigation,
    /// dismissal, and item hit testing after the button is clicked.
    func presentMenu() {
        guard let menu else { return }
        let origin = NSPoint(x: bounds.maxX - menu.size.width, y: bounds.minY - 4)
        menu.popUp(positioning: nil, at: origin, in: self)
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
                item.keyEquivalent = shortcut.key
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

    private static func menuImage() -> NSImage {
        let image = NSImage(size: NSSize(width: 19, height: 19), flipped: false) { _ in
            NSColor.black.setStroke()
            let scale: CGFloat = 19 / 24
            let path = NSBezierPath()
            path.lineWidth = 1.65 * scale
            path.lineCapStyle = .round
            for y: CGFloat in [6.5, 12, 17.5] {
                path.move(to: NSPoint(x: 5 * scale, y: y * scale))
                path.line(to: NSPoint(x: 19 * scale, y: y * scale))
            }
            path.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }
}
