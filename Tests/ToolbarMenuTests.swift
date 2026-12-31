import AppKit
import SwiftUI

/// Only the panel presentation boundary is replaced. Hit testing,
/// click arbitration, localization, and native menu actions stay real.
@MainActor private final class MenuPresentationProbe: AerToolbarMenuButton {
    var presentations = 0
    var whilePresenting: (() -> Void)?
    override func presentMenu() {
        presentations += 1
        whilePresenting?()
    }
}

@main struct ToolbarMenuTests {
    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification,
                                                               object: nil, queue: .main) { _ in
            Task { @MainActor in
                do {
                    try await verify()
                    RunLoop.main.perform { app.terminate(nil) }
                } catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
        NotificationCenter.default.removeObserver(observer)
    }

    @MainActor private static func verify() async throws {
        _ = NSApplication.shared
        AerL10n.language = "en"
        defer { AerL10n.language = "en" }
        try await verifyHostedControl()
        try await verifyHoverAndClick()
        try await verifyPresentationOnDown()
        print("PASS: full menu hit area, native actions, retained EN/RU labels and callbacks, deferred tracking titles, click-only presentation and reentrant guards")
    }

    @MainActor private static func verifyHostedControl() async throws {
        var originalHistory = 0
        var originalSettings = 0
        var downloads = 0
        var reopened = 0
        var createSpaceRequests = 0
        var updatedHistory = 0
        var updatedSettings = 0
        var privateWindows = 0
        let host = NSHostingView(rootView: AerToolbarMenu(palette: AerPalette(.light),
                                                         history: { originalHistory += 1 },
                                                         settings: { originalSettings += 1 },
                                                         downloads: { downloads += 1 },
                                                         reopenClosedPage: { reopened += 1 }, canReopenClosedPage: false,
                                                         createSpace: { createSpaceRequests += 1 },
                                                         newPrivateWindow: { privateWindows += 1 })
            .frame(width: 32, height: 32)
            .frame(width: 100, height: 100))
        let window = fixtureWindow()
        window.contentView = host
        defer { window.contentView = nil }
        await settle()
        host.layoutSubtreeIfNeeded()
        guard let button = findButton(in: host), let menu = button.menu else {
            throw TestFailure(description: "Toolbar menu did not mount its native button and menu")
        }
        try require(abs(button.bounds.width - 32) < 0.5 && abs(button.bounds.height - 32) < 0.5,
                    "The whole visible 32×32 menu control must be a native hit target")
        for point in [NSPoint(x: 0.5, y: 0.5), NSPoint(x: 31.5, y: 0.5),
                      NSPoint(x: 0.5, y: 31.5), NSPoint(x: 31.5, y: 31.5), NSPoint(x: 16, y: 16)] {
            try require(host.hitTest(host.convert(point, from: button)) === button,
                        "Native menu target must accept the entire visible square, including \(point)")
        }
        try require(button.accessibilityLabel() == "Menu", "Native menu needs its accessible label")
        guard let mark = button.layer?.sublayers?.first(where: { $0.name == "aer-menu-mark" }) as? CAShapeLayer,
              let path = mark.path else { throw TestFailure(description: "Missing aer menu mark") }
        try require(mark.bounds.insetBy(dx: 0.5, dy: 0.5).contains(path.boundingBoxOfPath) &&
                    button.bounds.contains(mark.frame) && abs(mark.position.x - button.bounds.midX) < 1 &&
                    abs(mark.position.y - button.bounds.midY) < 1,
                    "The complete aer mark must fit inside the button")
        let unit = mark.bounds.width / 24
        let dot = CGPoint(x: 19.6 * unit, y: 3.8 * unit)
        let eye = CGPoint(x: 13.4 * unit, y: 9.4 * unit)
        try require(path == AerIcon.menuMark(in: mark.bounds).cgPath && mark.fillRule == .evenOdd &&
                    path.contains(dot, using: .evenOdd) && !path.contains(eye, using: .evenOdd) &&
                    path.contains(CGPoint(x: 10 * unit, y: eye.y), using: .evenOdd),
                    "Both renderers must use the bird with a transparent eye and a separate dot")
        let top = mark.convert(dot, to: button.layer)
        try require(top.x > button.bounds.midX && (button.isFlipped ? top.y < button.bounds.midY : top.y > button.bounds.midY),
                    "The bird's dot must sit above the beak in the upper-right corner")
        let resting = mark.transform
        var presented: NSMenu?
        button.showPanel = { presented = $0 }
        button.performClick(nil)
        try require(presented === menu && mark.path == path,
                    "Click must hand the commands to the custom panel and preserve the logo")
        let historyItem = try item("openHistory:", in: menu)
        let settingsItem = try item("openSettings:", in: menu)
        let downloadsItem = try item("openDownloads:", in: menu)
        let reopenItem = try item("reopenTab:", in: menu)
        let setsItem = try item("openSavedTabSets:", in: menu)
        try require(setsItem.isHidden && !setsItem.isEnabled, "Unavailable saved sets must stay hidden")
        let createSpaceItem = try item("openSpaceCreator:", in: menu)
        try require(!ToolbarCommandPanel.hasDivider(in: menu, after: reopenItem, before: createSpaceItem),
                    "A hidden saved sets command must not split a command group")
        try require(ToolbarCommandPanel.hasDivider(in: menu, after: downloadsItem, before: reopenItem),
                    "Keep the actual separator before Reopen Closed Tab")
        let siteInfoItem = try item("openSiteInformation:", in: menu)
        let clearDataItem = try item("clearSiteData:", in: menu)
        let privateItem = try item("openPrivateWindow:", in: menu)
        try require(clearDataItem.isHidden, "Site data cleanup must be hidden when no website is active")
        try require(siteInfoItem.isHidden, "Site information must be hidden when no website is active")
        try require(menu.items.filter { !$0.isSeparatorItem }.count == 9,
                    "Native menu must retain both website actions alongside the browser commands")
        try require(historyItem.isHidden == false && settingsItem.isHidden == false,
                    "Pull-down cell must not hide the History action as its title")
        perform(historyItem, in: menu)
        perform(settingsItem, in: menu)
        try require(originalHistory == 1 && originalSettings == 1,
                    "Real NSMenuItem actions must invoke the corresponding callbacks")

        try require(downloadsItem.title == "Downloads" && reopenItem.title == "Reopen Closed Tab",
                    "Downloads and restoring tabs must have explicit labels")
        perform(downloadsItem, in: menu)
        try require(downloads == 1, "Downloads must invoke its real menu action")
        try require(!reopenItem.isEnabled, "Reopen must be disabled when there are no closed tabs")
        perform(reopenItem, in: menu)
        try require(reopened == 0, "A disabled reopen action must not restore a tab")
        button.canReopenClosedPage = true
        button.refreshLocalizedLabels()
        try require(reopenItem.isEnabled, "A closed tab must enable restoring it")
        perform(reopenItem, in: menu)
        try require(reopened == 1, "Reopen must invoke its real menu action")
        try require(createSpaceItem.isEnabled && createSpaceItem.title == "Create Space…",
                    "The browser menu must offer creating a space when available")
        perform(createSpaceItem, in: menu)
        try require(createSpaceRequests == 1, "The native command must open the space creator")
        try require(privateItem.title == "New Private Window" && privateItem.keyEquivalent == "n" &&
                    privateItem.keyEquivalentModifierMask == [.command, .shift],
                    "Private windows need an explicit native menu action and Command-Shift-N shortcut")
        perform(privateItem, in: menu)
        try require(privateWindows == 1, "Private-window menu action must invoke the window callback")

        var clearRequests = 0
        var siteInfoRequests = 0
        host.rootView = AerToolbarMenu(palette: AerPalette(.light), history: {}, settings: {},
                                      siteInformation: { siteInfoRequests += 1 },
                                      clearSiteData: { clearRequests += 1 })
            .frame(width: 32, height: 32)
            .frame(width: 100, height: 100)
        await settle()
        try require(!clearDataItem.isHidden && clearDataItem.title == "Clear website data…",
                    "The toolbar must offer site data cleanup when a website is active")
        perform(clearDataItem, in: menu)
        try require(clearRequests == 1, "The native command must request site data cleanup")
        try require(!siteInfoItem.isHidden && siteInfoItem.title == "Site information",
                    "The toolbar must offer site information when a website is active")
        perform(siteInfoItem, in: menu)
        try require(siteInfoRequests == 1, "The native command must open the site information card")

        menu.delegate?.menuWillOpen?(menu)
        try require(CATransform3DEqualToTransform(mark.transform, resting),
                    "The menu mark must remain static while open")
        AerL10n.language = "ru"
        host.rootView = AerToolbarMenu(palette: AerPalette(.dark), history: { updatedHistory += 1 },
                                      settings: { updatedSettings += 1 },
                                      newPrivateWindow: { privateWindows += 1 }, isPrivate: true)
            .frame(width: 32, height: 32)
            .frame(width: 100, height: 100)
        await settle()
        try require(findButton(in: host) === button && button.menu === menu,
                    "SwiftUI updates must retain the native button and an open menu")
        try require(menu.items.filter { !$0.isSeparatorItem }.count == 9, "SwiftUI updates must retain all native menu items")
        try require(menu.items.contains { $0 === historyItem } && menu.items.contains { $0 === settingsItem },
                    "SwiftUI updates must not replace menu items during native tracking")
        try require(button.accessibilityLabel() == "Меню" && button.toolTip == "Меню",
                    "A retained native toolbar button must refresh its label and tooltip when Russian restores")
        try require(menu.title == "Menu" && historyItem.title == "History" && settingsItem.title == "Settings",
                    "Changing language during native tracking must defer menu title mutations")
        menu.delegate?.menuDidClose?(menu)
        try require(CATransform3DEqualToTransform(mark.transform, resting),
                    "Closing the menu must preserve the mark")
        try require(!createSpaceItem.isEnabled && createSpaceItem.title == "Создать пространство…",
                    "The space command must localize and reflect availability after tracking")
        try require(siteInfoItem.isHidden && siteInfoItem.title == "Информация о сайте",
                    "Site information must localize and hide when the active website is gone")
        try require(menu.title == "Меню" && historyItem.title == "История" && settingsItem.title == "Настройки",
                    "Closing native tracking must apply the current language to the retained menu and items")
        try require(setsItem.isHidden && !setsItem.isEnabled, "Private windows must not expose saved sets")
        try require(historyItem.isHidden && privateItem.title == "Новое приватное окно",
                    "Private windows hide history and localize the private-window action")
        perform(historyItem, in: menu)
        perform(settingsItem, in: menu)
        perform(privateItem, in: menu)
        try require(updatedHistory == 0 && updatedSettings == 1 && originalHistory == 1 && originalSettings == 1 && privateWindows == 2,
                    "Retained native items must use the latest SwiftUI callbacks")

        AerL10n.language = "en"
        host.rootView = AerToolbarMenu(palette: AerPalette(.light), history: { updatedHistory += 1 },
                                      settings: { updatedSettings += 1 })
            .frame(width: 32, height: 32)
            .frame(width: 100, height: 100)
        await settle()
        try require(findButton(in: host) === button && button.menu === menu &&
                    menu.items.contains { $0 === historyItem } && menu.items.contains { $0 === settingsItem },
                    "Restoring English must retain native button, menu and action identities")
        try require(button.accessibilityLabel() == "Menu" && button.toolTip == "Menu" && menu.title == "Menu" &&
                    historyItem.title == "History" && !historyItem.isHidden && settingsItem.title == "Settings" && privateItem.title == "New Private Window",
                    "Restoring English must immediately refresh every native menu label")
        perform(historyItem, in: menu)
        perform(settingsItem, in: menu)
        try require(updatedHistory == 1 && updatedSettings == 2 && originalHistory == 1 && originalSettings == 1,
                    "Native actions must retain their latest callbacks after both language changes")

    }

    @MainActor private static func verifyHoverAndClick() async throws {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        let button = MenuPresentationProbe()
        guard let probeMenu = button.menu else {
            throw TestFailure(description: "Menu presentation fixture did not create its native menu")
        }
        let historyItem = try item("openHistory:", in: probeMenu)
        let settingsItem = try item("openSettings:", in: probeMenu)
        button.frame = NSRect(x: 34, y: 34, width: 32, height: 32)
        content.addSubview(button)
        let field = NSTextField(string: "unfinished search draft")
        field.frame = NSRect(x: 0, y: 0, width: 100, height: 25)
        content.addSubview(field)
        let window = fixtureWindow()
        window.contentView = content
        defer { window.contentView = nil }
        try require(window.makeFirstResponder(field), "Isolated search field should accept focus")
        let editor = window.firstResponder
        let entered = try hoverEvent(.mouseEntered, window: window)
        let exited = try hoverEvent(.mouseExited, window: window)

        button.mouseEntered(with: entered)
        try require(abs((button.layer?.backgroundColor?.alpha ?? 0) - 0.09) < 0.01,
                    "An available toolbar menu must highlight on hover")
        button.updateInk(.black, animates: false)
        button.highlight(true)
        guard let pressedColor = button.layer?.backgroundColor.flatMap(NSColor.init(cgColor:))?.usingColorSpace(.sRGB) else {
            throw TestFailure(description: "A pressed menu must draw a visible highlight")
        }
        try require(abs(pressedColor.alphaComponent - 0.16) < 0.01 &&
                    min(pressedColor.redComponent, pressedColor.greenComponent, pressedColor.blueComponent) > 0.95,
                    "A press must illuminate the menu even when its foreground ink is dark")
        button.highlight(false)
        await settle(milliseconds: 55)
        try require(button.presentations == 0, "Passing over the menu must not open it immediately")
        button.mouseExited(with: exited)
        try require((button.layer?.backgroundColor?.alpha ?? 0) == 0, "Leaving the menu must clear its local highlight")
        await settle(milliseconds: 170)
        try require(button.presentations == 0, "Passing over the menu must never schedule a later presentation")

        AerL10n.language = "ru"
        button.mouseEntered(with: entered)
        await settle(milliseconds: 650)
        try require(button.presentations == 0, "Even a prolonged hover must leave the menu closed")
        try require(window.firstResponder === editor && field.stringValue == "unfinished search draft",
                    "Hovering the menu must leave native field focus and the search draft intact")

        button.sendAction(button.action, to: button.target)
        try require(button.presentations == 1, "A native button action must open the menu exactly once")
        try require(button.accessibilityLabel() == "Меню" && button.toolTip == "Меню" && probeMenu.title == "Меню" &&
                    historyItem.title == "История" && settingsItem.title == "Настройки",
                    "Presentation must refresh native labels even before another SwiftUI update")
        button.mouseEntered(with: entered)
        await settle(milliseconds: 170)
        try require(button.presentations == 1, "Hovering after click dismissal must not reopen the menu")

        AerL10n.language = "en"
        button.mouseExited(with: exited)
        button.mouseEntered(with: entered)
        await settle(milliseconds: 30)
        button.performClick(nil)
        await settle(milliseconds: 170)
        try require(button.presentations == 2, "Clicking while hovered must present once with no delayed opening")
        try require(button.accessibilityLabel() == "Menu" && button.toolTip == "Menu" && probeMenu.title == "Menu" &&
                    historyItem.title == "History" && settingsItem.title == "Settings",
                    "Click presentation must refresh retained native labels when English returns")

        button.mouseExited(with: exited)
        button.whilePresenting = { button.performClick(nil); button.mouseEntered(with: entered) }
        button.performClick(nil)
        button.whilePresenting = nil
        await settle(milliseconds: 170)
        try require(button.presentations == 3, "Native tracking must reject a reentrant click or hover opening")

        probeMenu.delegate?.menuWillOpen?(probeMenu)
        button.performClick(nil)
        try require(button.presentations == 3, "An already open native menu must reject another presentation")
        probeMenu.delegate?.menuDidClose?(probeMenu)
        button.performClick(nil)
        try require(button.presentations == 4, "A closed native menu must allow another click presentation")

        button.mouseExited(with: exited)
        button.mouseEntered(with: entered)
        button.isEnabled = false
        button.performClick(nil)
        await settle(milliseconds: 180)
        try require(button.presentations == 4, "A disabled control must reject click and hover presentation")
        button.isEnabled = true

        button.mouseEntered(with: entered)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        await settle(milliseconds: 180)
        try require(button.presentations == 4, "A hover must stay inert when the window loses focus")

        button.mouseExited(with: exited)
        button.mouseEntered(with: entered)
        button.removeFromSuperview()
        button.performClick(nil)
        await settle(milliseconds: 180)
        try require(button.presentations == 4, "An unmounted control must reject click and hover presentation")
    }

    @MainActor private static func fixtureWindow() -> NSWindow {
        NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 100, height: 100),
                 styleMask: [.borderless], backing: .buffered, defer: false)
    }

    @MainActor private static func verifyPresentationOnDown() async throws {
        let button = MenuPresentationProbe()
        let window = fixtureWindow()
        window.contentView = button
        defer { window.contentView = nil }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        let point = NSPoint(x: 16, y: 16)
        let number = window.windowNumber
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else {
            throw TestFailure(description: "Could not construct a held native menu press")
        }
        var countBeforeRelease: Int?
        let release = Timer(timeInterval: 0.06, repeats: false) { _ in
            MainActor.assumeIsolated {
                countBeforeRelease = button.presentations
                guard let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [],
                                                  timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: number,
                                                  context: nil, eventNumber: 2, clickCount: 1, pressure: 0) else {
                    reportTestFailure(TestFailure(description: "Could not construct the paced menu release"))
                }
                NSApp.postEvent(up, atStart: true)
            }
        }
        RunLoop.main.add(release, forMode: .common)
        RunLoop.main.add(release, forMode: .eventTracking)
        defer { release.invalidate() }
        button.mouseDown(with: down)
        await settle(milliseconds: 100)
        print("PRESS: before release=\(String(describing: countBeforeRelease)), after=\(button.presentations)")
        try require(button.presentations == 1, "A held menu press must present exactly once")
        try require(countBeforeRelease == 1, "The menu must already be presented while the mouse button is still held")
    }

    @MainActor private static func hoverEvent(_ type: NSEvent.EventType, window: NSWindow) throws -> NSEvent {
        guard let event = NSEvent.enterExitEvent(with: type, location: .zero, modifierFlags: [],
                                                timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil,
                                                eventNumber: 0, trackingNumber: 0, userData: nil) else {
            throw TestFailure(description: "Could not construct fixture hover event")
        }
        return event
    }

    @MainActor private static func findButton(in view: NSView) -> AerToolbarMenuButton? {
        if let button = view as? AerToolbarMenuButton { return button }
        return view.subviews.lazy.compactMap { findButton(in: $0) }.first
    }

    @MainActor private static func item(_ action: String, in menu: NSMenu) throws -> NSMenuItem {
        guard let item = menu.items.first(where: { $0.action == NSSelectorFromString(action) }) else {
            throw TestFailure(description: "Native menu is missing action \(action)")
        }
        return item
    }

    @MainActor private static func perform(_ item: NSMenuItem, in menu: NSMenu) {
        menu.performActionForItem(at: menu.index(of: item))
    }

    @MainActor private static func settle(milliseconds: Int = 60) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
        await Task.yield()
    }
}
