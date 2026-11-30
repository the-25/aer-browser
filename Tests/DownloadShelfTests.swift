import AppKit
import SwiftUI
import WebKit
import Darwin

@MainActor private final class ShelfFixtureWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

@MainActor private final class ShelfFixtureHost: NSHostingView<BrowserRootView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Exercises the production root so a modal-sheet regression cannot pass by
/// testing an isolated list or a separately constructed NSPopover.
@main struct DownloadShelfTests {
    @MainActor static func main() {
        setbuf(stdout, nil)
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        let delegate = ShelfTestDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }

    @MainActor fileprivate static func runChecks() async {
        do {
            try await verify()
            NSApp.terminate(nil)
        } catch { reportTestFailure(error) }
    }

    @MainActor private static func verify() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-shelf-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("fixture.sqlite3")),
                                 websiteDataStore: .nonPersistent())
        await model.restore()
        let width: CGFloat = 900
        let height: CGFloat = 600
        let host = ShelfFixtureHost(rootView: BrowserRootView(model: model))
        let visibleFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let window = ShelfFixtureWindow(contentRect: NSRect(x: visibleFrame.midX - width / 2,
                                                            y: visibleFrame.midY - height / 2,
                                                            width: width, height: height),
                                        styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        defer { model.panel = nil; window.orderOut(nil); window.contentView = nil }
        try await waitUntil("The native shelf fixture must own keyboard input") { NSApp.isActive && window.isKeyWindow }
        await settle()
        host.layoutSubtreeIfNeeded()
        let baseline = Set(NSApp.windows.map(ObjectIdentifier.init))

        // Three trailing controls are 32 points wide, separated by six points,
        // with the actual toolbar's 24-point trailing inset.
        let buttonPoint = NSPoint(x: width - 24 - 32 - 6 - 32 - 6 - 16, y: 29)
        try await click(buttonPoint, in: host, window: window)
        try await waitUntil("The toolbar button must present Downloads") { model.panel == .downloads }
        let popup = try await waitForPopup(excluding: baseline, parent: window)
        try require(window.attachedSheet == nil && NSApp.modalWindow == nil,
                    "Downloads must use a nonmodal popover, never a browser sheet")
        try require(popup.frame.width >= 360 && popup.frame.width < 420 && popup.frame.height < 260,
                    "The empty downloads popover must retain its compact native frame: \(popup.frame)")
        let buttonScreen = window.convertPoint(toScreen: host.convert(buttonPoint, to: nil))
        try require(popup.frame.minX < buttonScreen.x && popup.frame.maxX > buttonScreen.x &&
                    abs(popup.frame.maxY - buttonScreen.y) < 65,
                    "The popover must open directly beneath its toolbar destination: \(popup.frame), button \(buttonScreen)")

        try await escape()
        try await waitUntil("Escape must clear the Downloads presentation binding") { model.panel == nil }
        try await waitUntil("Escape must close the native popover") { !popup.isVisible }

        try await click(buttonPoint, in: host, window: window)
        try await waitUntil("Downloads must reopen after Escape") { model.panel == .downloads }
        let reopened = try await waitForPopup(excluding: baseline, parent: window)
        try await click(NSPoint(x: 40, y: height - 40), in: host, window: window)
        try await waitUntil("An outside click must clear the Downloads presentation binding") { model.panel == nil }
        try await waitUntil("An outside click must dismiss the native popover") { !reopened.isVisible }

        // The native menu/app command writes the same panel state without
        // synthesizing a toolbar click; it must retain the toolbar anchor.
        model.panel = .downloads
        let commanded = try await waitForPopup(excluding: baseline, parent: window)
        try require(window.attachedSheet == nil && abs(commanded.frame.maxY - buttonScreen.y) < 65,
                    "Programmatic Downloads presentation must use the same nonmodal toolbar anchor")
        model.panel = nil
        try await waitUntil("Clearing panel state must close the popover") { !commanded.isVisible }
        print("PASS: production Downloads opens as a compact toolbar-anchored native popover; Escape, outside click, and panel binding dismiss without a modal sheet")
    }

    @MainActor private static func waitForPopup(excluding baseline: Set<ObjectIdentifier>, parent: NSWindow) async throws -> NSWindow {
        func popup() -> NSWindow? {
            NSApp.windows.first { $0 !== parent && $0.isVisible && !baseline.contains(ObjectIdentifier($0)) }
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            if let candidate = popup() {
                // SwiftUI can replace its transient presentation window while
                // opening. Retain and validate the same candidate after layout.
                await settle()
                if candidate.isVisible { return candidate }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TestFailure(description: "Downloads must create a stable visible native popup window")
    }

    @MainActor private static func click(_ point: NSPoint, in host: NSView, window: NSWindow) async throws {
        let location = host.convert(point, to: nil)
        let timestamp = ProcessInfo.processInfo.systemUptime
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [],
                                          timestamp: timestamp, windowNumber: window.windowNumber, context: nil,
                                          eventNumber: 1, clickCount: 1, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [],
                                        timestamp: timestamp + 0.001, windowNumber: window.windowNumber, context: nil,
                                        eventNumber: 2, clickCount: 1, pressure: 0) else {
            throw TestFailure(description: "Could not create a native shelf click")
        }
        NSApp.postEvent(down, atStart: false)
        NSApp.postEvent(up, atStart: false)
        await settle()
    }

    @MainActor private static func escape() async throws {
        guard let window = NSApp.keyWindow,
              let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                          timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: window.windowNumber, context: nil,
                                          characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                          isARepeat: false, keyCode: 53) else {
            throw TestFailure(description: "Could not create a native Escape event")
        }
        NSApp.postEvent(event, atStart: false)
        await settle()
    }

    @MainActor private static func settle() async {
        try? await Task.sleep(for: .milliseconds(120))
        await Task.yield()
    }

    @MainActor private static func waitUntil(_ message: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        try require(condition(), message)
        await settle()
    }
}

@MainActor private final class ShelfTestDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { await DownloadShelfTests.runChecks() }
    }
}
