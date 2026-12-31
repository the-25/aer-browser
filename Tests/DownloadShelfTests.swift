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
        func probe(_ name: String, in view: NSView) -> NSView? {
            if view.identifier?.rawValue == "aer-layout-" + name { return view }
            return view.subviews.lazy.compactMap { probe(name, in: $0) }.first
        }
        func panel() -> NSView? { probe("action-panel-downloads", in: host) }
        func verifyPanel() async throws {
            try await waitUntil("Downloads must settle inside the browser") {
                guard let view = panel(), view.window === window else { return false }
                let frame = view.convert(view.bounds, to: host)
                return abs(frame.width - 360) < 1 && abs(frame.midY - host.bounds.midY) < 1
            }
            guard let view = panel() else { throw TestFailure(description: "Downloads disappeared") }
            let frame = view.convert(view.bounds, to: host)
            try require(window.attachedSheet == nil && NSApp.modalWindow == nil && window.isKeyWindow,
                        "Downloads must remain nonmodal in the browser window")
            try require(abs(frame.midX - host.bounds.midX) < 1 && abs(frame.midY - host.bounds.midY) < 1 &&
                        abs(frame.width - 360) < 1 && frame.height > 0 && frame.height < 260,
                        "The empty downloads panel must stay compact and centered: \(frame)")
        }
        func buttonPoint() throws -> CGPoint {
            guard let button = probe("download-button", in: host) else {
                throw TestFailure(description: "Missing Downloads toolbar button")
            }
            return button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: host)
        }
        try await click(buttonPoint(), in: host, window: window)
        try await waitUntil("The toolbar button must present Downloads") { model.panel == .downloads }
        try await verifyPanel()
        try await escape()
        try await waitUntil("Escape must dismiss Downloads") { model.panel == nil && panel() == nil }

        try await click(buttonPoint(), in: host, window: window)
        try await waitUntil("Downloads must reopen after Escape") { model.panel == .downloads }
        try await verifyPanel()
        try await click(NSPoint(x: 40, y: height - 40), in: host, window: window)
        try await waitUntil("An outside click must dismiss Downloads") { model.panel == nil && panel() == nil }

        model.panel = .downloads
        try await verifyPanel()
        model.panel = nil
        try await waitUntil("Clearing panel state must close Downloads") { panel() == nil }
        print("PASS: centered nonmodal Downloads panel, Escape, outside click and command binding")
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
