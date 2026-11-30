import AppKit
import Combine
import Darwin
import SwiftUI
import WebKit

/// An isolated, visible production host for physical/CUA tab drags. This is a
/// diagnostic fixture, so event logs describe observations rather than assert.
@MainActor private final class DragProbeLog {
    let startedAt = ProcessInfo.processInfo.systemUptime
    private let formatter: ISO8601DateFormatter = {
        let value = ISO8601DateFormatter()
        value.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return value
    }()
    private(set) var sequence = 0
    private var draggedEvents = 0

    func write(_ message: String) {
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
        print("\(formatter.string(from: Date())) +\(String(format: "%.3f", elapsed)) \(message)")
    }

    func dequeue(_ event: NSEvent, probeWindow: NSWindow?, requestedMode: RunLoop.Mode) {
        if event.type == .leftMouseDown { sequence += 1; draggedEvents = 0 }
        if event.type == .leftMouseDragged { draggedEvents += 1 }
        write("dequeue seq=\(sequence) drags=\(draggedEvents) requestedMode=\(requestedMode.rawValue) \(details(event, probeWindow: probeWindow))")
    }

    func receive(_ event: NSEvent, probeWindow: NSWindow?) {
        write("local seq=\(sequence) drags=\(draggedEvents) \(details(event, probeWindow: probeWindow))")
    }

    func details(_ event: NSEvent, probeWindow: NSWindow?) -> String {
        let name: String
        switch event.type {
        case .leftMouseDown: name = "down"
        case .leftMouseDragged: name = "drag"
        case .leftMouseUp: name = "up"
        default: name = "type-\(event.type.rawValue)"
        }
        let lag = (ProcessInfo.processInfo.systemUptime - event.timestamp) * 1_000
        let point = event.locationInWindow
        let mouse = NSEvent.mouseLocation
        return "event=\(name) number=\(event.eventNumber) lagMS=\(String(format: "%.2f", lag)) " +
            "eventWindow=\(event.windowNumber) resolvedWindow=\(event.window?.windowNumber ?? -1) " +
            "probeWindow=\(probeWindow?.windowNumber ?? -1) matches=\(event.window === probeWindow) " +
            "local=(\(Int(point.x)),\(Int(point.y))) mouse=(\(Int(mouse.x)),\(Int(mouse.y))) " +
            "buttons=\(NSEvent.pressedMouseButtons) mode=\(RunLoop.current.currentMode?.rawValue ?? "nil")"
    }
}

/// Local event monitors can be bypassed by native tracking loops; observing
/// dequeue lets the probe see the physical release even in that case.
@MainActor private final class DragProbeApplication: NSApplication {
    weak var probeLog: DragProbeLog?
    weak var probeWindow: NSWindow?
    var onMouseDequeued: ((NSEvent) -> Void)?

    override func nextEvent(matching mask: NSEvent.EventTypeMask, until expiration: Date?,
                            inMode mode: RunLoop.Mode, dequeue deqFlag: Bool) -> NSEvent? {
        let event = super.nextEvent(matching: mask, until: expiration, inMode: mode, dequeue: deqFlag)
        if deqFlag, let event, [.leftMouseDown, .leftMouseDragged, .leftMouseUp].contains(event.type) {
            probeLog?.dequeue(event, probeWindow: probeWindow, requestedMode: mode)
            onMouseDequeued?(event)
        }
        return event
    }
}

@MainActor private final class DragProbeWindow: NSWindow {
    weak var probeLog: DragProbeLog?

    override func sendEvent(_ event: NSEvent) {
        guard [.leftMouseDown, .leftMouseDragged, .leftMouseUp].contains(event.type) else {
            super.sendEvent(event)
            return
        }
        let started = ProcessInfo.processInfo.systemUptime
        probeLog?.write("window-enter seq=\(probeLog?.sequence ?? 0) \(probeLog?.details(event, probeWindow: self) ?? "")")
        super.sendEvent(event)
        let duration = (ProcessInfo.processInfo.systemUptime - started) * 1_000
        probeLog?.write("window-exit seq=\(probeLog?.sequence ?? 0) number=\(event.eventNumber) durationMS=\(String(format: "%.2f", duration)) mode=\(RunLoop.current.currentMode?.rawValue ?? "nil")")
    }
}

@MainActor private final class DragProbeDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let log = DragProbeLog()
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-tab-drag-probe-" + UUID().uuidString)
    private var model: BrowserModel?
    private var window: DragProbeWindow?
    private var localMonitor: Any?
    private var modelSubscription: AnyCancellable?
    private var heartbeatTimer: Timer?
    private var lastHeartbeat = ProcessInfo.processInfo.systemUptime
    private var snapshotPending = false
    private var snapshotReasons = Set<String>()
    private var lastSnapshot = ""
    private var htmlViews = Set<ObjectIdentifier>()
    private var shuttingDown = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            do { try await open() }
            catch { cleanup(); reportTestFailure(error) }
        }
    }

    func observeDequeued(_ event: NSEvent) {
        scheduleSnapshot("dequeue-\(event.type.rawValue)-\(event.eventNumber)", force: true)
    }

    private func open() async throws {
        let flags = Set(CommandLine.arguments.dropFirst())
        guard flags.isSubset(of: ["--split", "--private"]) else {
            throw TestFailure(description: "Usage: tab-drag-probe [--split] [--private]")
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = CoreStore(databaseURL: folder.appendingPathComponent("probe.sqlite3"))
        let model = BrowserModel(store: store, websiteDataStore: .nonPersistent(), isPrivate: flags.contains("--private"))
        self.model = model
        await model.restore()
        model.pages = ["A", "B", "C", "D"].map { PageRecord(id: $0, title: "Page " + $0, url: "about:blank") }
        model.activeID = "A"
        if flags.contains("--split"), !model.placePage("B", on: .right, fraction: 0.5) {
            throw TestFailure(description: "Could not create the requested A/B split")
        }

        let window = DragProbeWindow(contentRect: NSRect(x: 100, y: 100, width: 1_000, height: 700),
                                     styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                     backing: .buffered, defer: false)
        self.window = window
        window.title = "aer drag probe"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = false
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.probeLog = log
        (NSApp as? DragProbeApplication)?.probeWindow = window

        // Install before BrowserRootView mounts its pane monitor. Log every
        // event, including a nil/foreign window, to expose routing mismatches.
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            MainActor.assumeIsolated {
                self?.log.receive(event, probeWindow: self?.window)
                self?.scheduleSnapshot("event-\(event.type.rawValue)-\(event.eventNumber)", force: true)
            }
            return event
        }
        modelSubscription = model.objectWillChange.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleSnapshot("model-change") }
        }
        window.contentView = NSHostingView(rootView: BrowserRootView(model: model))
        installVisibleHTML()
        installMenu()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        lastHeartbeat = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.heartbeat() }
        }
        heartbeatTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        log.write("READY private=\(model.isPrivate) split=\(flags.contains("--split")) window=\(window.windowNumber) frame=\(NSStringFromRect(window.frame)) temp=\(folder.path)")
        log.write("Drag tabs/pane handles normally. Quit with Command-Q or the close button. All documents and storage are isolated.")
        emitSnapshot(reason: "ready", force: true, queuedAt: ProcessInfo.processInfo.systemUptime)
    }

    private func installMenu() {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "aer drag probe")
        appMenu.addItem(withTitle: "Quit aer drag probe", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        menu.addItem(appItem)
        NSApp.mainMenu = menu
    }

    private func installVisibleHTML() {
        guard let model else { return }
        for id in model.visiblePageIDs {
            guard let view = model.webView(for: id), htmlViews.insert(ObjectIdentifier(view)).inserted else { continue }
            let color = ["A": "#e9f2e7", "B": "#ede9f5", "C": "#f5eddf", "D": "#e3eef6"][id] ?? "#eeeeee"
            view.loadHTMLString("""
                <!doctype html><html><head><meta charset="utf-8"><title>Page \(id)</title>
                <style>html{background:\(color);color:#24362e;font:18px -apple-system,sans-serif}body{margin:56px 38px}h1{font-size:64px;margin:0 0 20px}input{font:inherit;padding:10px;width:80%;max-width:340px}small{display:block;margin-top:28px;line-height:1.5;max-width:420px}</style></head>
                <body><h1>Page \(id)</h1><p>Isolated tab drag probe</p><input value="Unsent draft in \(id)"><small>Drag a tab into a split, move a pane back into the tab row, or reorder tabs. This page uses synthetic HTML and a nonpersistent WebKit store.</small><div style="height:1000px"></div><p>Page \(id) bottom</p></body></html>
                """, baseURL: nil)
        }
    }

    private func scheduleSnapshot(_ reason: String, force: Bool = false) {
        snapshotReasons.insert(reason)
        if force { snapshotReasons.insert("force") }
        guard !snapshotPending else { return }
        snapshotPending = true
        let queuedAt = ProcessInfo.processInfo.systemUptime
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.shuttingDown else { return }
            self.snapshotPending = false
            let reasons = self.snapshotReasons
            self.snapshotReasons.removeAll()
            self.installVisibleHTML()
            self.emitSnapshot(reason: reasons.sorted().joined(separator: ","), force: reasons.contains("force"), queuedAt: queuedAt)
        }
    }

    private func emitSnapshot(reason: String, force: Bool, queuedAt: TimeInterval) {
        guard let model else { return }
        let snapshot = "pages=\(model.pages.map(\.id)) top=\(model.topLevelPages.map(\.id)) visible=\(model.visiblePageIDs) active=\(model.activeID) loaded=\(model.livePageCount)"
        guard force || snapshot != lastSnapshot else { return }
        lastSnapshot = snapshot
        let delay = (ProcessInfo.processInfo.systemUptime - queuedAt) * 1_000
        log.write("state seq=\(log.sequence) reason=\(reason) dispatchMS=\(String(format: "%.2f", delay)) \(snapshot) mode=\(RunLoop.current.currentMode?.rawValue ?? "nil")")
    }

    private func heartbeat() {
        let now = ProcessInfo.processInfo.systemUptime
        let interval = now - lastHeartbeat
        lastHeartbeat = now
        if interval > 0.2 {
            log.write("heartbeat-stall gapMS=\(String(format: "%.2f", interval * 1_000)) seq=\(log.sequence) buttons=\(NSEvent.pressedMouseButtons) mode=\(RunLoop.current.currentMode?.rawValue ?? "nil")")
        }
    }

    func windowWillClose(_ notification: Notification) {
        if !shuttingDown { NSApp.terminate(nil) }
    }

    func applicationWillTerminate(_ notification: Notification) { cleanup() }

    private func cleanup() {
        guard !shuttingDown else { return }
        shuttingDown = true
        log.write("STOP seq=\(log.sequence)")
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        localMonitor = nil
        modelSubscription?.cancel()
        modelSubscription = nil
        model?.shutdown()
        window?.contentView = nil
        do { if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) } }
        catch { reportTestFailure(TestFailure(description: "Could not remove isolated probe folder: \(error)")) }
    }
}

@main struct TabDragManualProbe {
    @MainActor static func main() {
        setbuf(stdout, nil)
        guard let app = DragProbeApplication.shared as? DragProbeApplication else {
            reportTestFailure(TestFailure(description: "The probe must create its NSApplication subclass before any AppKit singleton"))
        }
        app.setActivationPolicy(.regular)
        let delegate = DragProbeDelegate()
        app.probeLog = delegate.log
        app.onMouseDequeued = { [weak delegate] event in delegate?.observeDequeued(event) }
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
