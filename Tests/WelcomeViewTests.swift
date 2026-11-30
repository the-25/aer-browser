import AppKit
import SwiftUI

@MainActor private final class WelcomeFixtureState: ObservableObject {
    @Published var preferences = Preferences() {
        didSet { AerL10n.language = preferences.language }
    }
    @Published var busy = false
    @Published var finishing = false
    @Published var completionError: String?
    @Published var replay = false
    @Published var expandedImport = false
    var finished = 0
    var closed = 0
    var importMounts = 0
    var importClicks = 0
    weak var importContentProbe: NSView?
    weak var importButtonProbe: NSView?
}

private final class ImportProbeView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct ImportMountProbe: NSViewRepresentable {
    let state: WelcomeFixtureState
    func makeNSView(context: Context) -> NSView {
        state.importMounts += 1
        let view = ImportProbeView()
        state.importContentProbe = view
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

private struct ImportButtonBoundsProbe: NSViewRepresentable {
    let state: WelcomeFixtureState
    func makeNSView(context: Context) -> NSView {
        let view = ImportProbeView()
        state.importButtonProbe = view
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

@MainActor private struct WelcomeFixture: View {
    @ObservedObject var state: WelcomeFixtureState
    var body: some View {
        WelcomeView(preferences: $state.preferences,
                    palette: AerPalette(.light, neutral: true),
                    importContent: VStack(spacing: 12) {
                        Text("Import preview")
                        if state.expandedImport {
                            ForEach(0..<16, id: \.self) { index in
                                Text("Profile \(index + 1)").frame(height: 26)
                            }
                        }
                        Button("Import selected data") { state.importClicks += 1 }
                            .background(ImportButtonBoundsProbe(state: state))
                    }
                    .frame(maxWidth: 400)
                    .background(ImportMountProbe(state: state)),
                    finishing: state.finishing, completionError: state.completionError,
                    busy: state.busy, finish: { state.finished += 1 },
                    dismiss: state.replay ? { state.closed += 1 } : nil)
            .frame(width: 700, height: 500)
            .preferredColorScheme(.light)
    }
}

@MainActor private final class WelcomeFixtureHost: NSHostingView<WelcomeFixture> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor private final class WelcomeFixtureWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

@main struct WelcomeViewTests {
    @MainActor static func main() {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        let delegate = WelcomeTestDelegate()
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
        AerL10n.language = "en"
        let state = WelcomeFixtureState()
        let host = WelcomeFixtureHost(rootView: WelcomeFixture(state: state))
        let window = WelcomeFixtureWindow(contentRect: NSRect(x: -10000, y: -10000, width: 700, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        await settle()
        try require(window.firstResponder != nil && window.firstResponder !== window,
                    "Welcome should establish a scoped native first responder after appearing")
        let welcomeResponder = window.firstResponder
        try require(state.importMounts == 1, "Import content should mount once, even before its stage is shown")
        let languagePicker = try findLanguagePicker(in: host)
        let languageBounds = languagePicker.convert(languagePicker.bounds, to: host)
        try require(languageBounds.minY > 435 && languageBounds.midX < 250,
                    "The language chooser must be separate from the wordmark, in the fixed lower-left footer")
        try await selectLanguage("Русский", picker: languagePicker)
        try require(state.preferences.language == "ru" && state.importMounts == 1,
                    "The welcome language control must update preferences without remounting import content")
        try await selectLanguage("English", picker: languagePicker)
        try require(state.preferences.language == "en", "The welcome language control must also restore English")
        window.makeFirstResponder(welcomeResponder)
        try await click(NSPoint(x: 616, y: 36), in: host, window: window)
        try require(state.closed == 0, "First-run setup should not expose a replay close control")
        try sendKey(to: window, characters: "\u{1b}", keyCode: 53)
        await settle()
        try require(state.closed == 0, "Escape must not dismiss required first-run setup")
        try sendKey(to: window, characters: "\r", keyCode: 36, modifiers: .command)
        try sendKey(to: window, characters: "\r", keyCode: 36, isARepeat: true)
        await settle()
        try await click(importButtonPoint(state, in: host), in: host, window: window)
        try require(state.importClicks == 0, "Hidden import controls must not receive clicks on the welcome step")
        try sendKey(to: window, characters: "\r", keyCode: 36)
        await settle()
        try await click(NSPoint(x: 350, y: 312), in: host, window: window)
        try require(state.preferences.searchEngine == "yandex", "Choosing Yandex must update the parent preferences Binding")
        try await click(NSPoint(x: 554, y: 459), in: host, window: window)
        let centeredImportPoint = try importButtonPoint(state, in: host)
        try require(abs(centeredImportPoint.x - 350) < 1 && centeredImportPoint.y > 220 && centeredImportPoint.y < 350,
                    "The final stage must center its compact import controls in the available viewport")
        try await click(centeredImportPoint, in: host, window: window)
        try require(state.importClicks == 1 && state.importMounts == 1,
                    "The original import content should become interactive without remounting")

        state.busy = true
        await settle()
        try require(!languagePicker.isEnabled, "An in-flight import must disable the native language chooser")
        let disabledLanguageBounds = languagePicker.convert(languagePicker.bounds, to: host)
        try await click(NSPoint(x: disabledLanguageBounds.midX, y: disabledLanguageBounds.midY), in: host, window: window)
        try require(state.preferences.language == "en", "An in-flight import must disable welcome language changes")
        window.makeFirstResponder(welcomeResponder)
        try sendKey(to: window, characters: "\r", keyCode: 36)
        try sendKey(to: window, characters: "\u{1b}", keyCode: 53)
        await settle()
        try await click(NSPoint(x: 554, y: 459), in: host, window: window)
        try await click(NSPoint(x: 437, y: 459), in: host, window: window)
        try require(state.finished == 0, "An in-flight import must disable setup completion")
        state.busy = false
        await settle()
        try await click(importButtonPoint(state, in: host), in: host, window: window)
        try require(state.importClicks == 2, "An in-flight import must also disable backward step navigation")

        state.expandedImport = true
        await settle()
        guard let contentProbe = state.importContentProbe, let scroll = contentProbe.enclosingScrollView,
              let document = scroll.documentView else {
            throw TestFailure(description: "Import details must have an outer native scroll container")
        }
        try require(contentProbe.bounds.height > scroll.contentView.bounds.height,
                    "Variable import details should retain their natural height in a short welcome window")
        let bottomOffset = max(0, document.bounds.height - scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: document.isFlipped ? bottomOffset : 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        await settle()
        let scrolledImportPoint = try importButtonPoint(state, in: host)
        try require(host.bounds.contains(scrolledImportPoint) && scrolledImportPoint.y < 435,
                    "Scrolling must make the last import control visible above the fixed footer")
        try await click(scrolledImportPoint, in: host, window: window)
        try require(state.importClicks == 3, "Import controls below the initial viewport must remain clickable after scrolling")
        try await click(NSPoint(x: 437, y: 459), in: host, window: window)
        try await click(importButtonPoint(state, in: host), in: host, window: window)
        try require(state.importClicks == 3, "Going back must stop hidden import controls receiving clicks")
        try await click(NSPoint(x: 554, y: 459), in: host, window: window)
        try require(state.importMounts == 1 && state.preferences.searchEngine == "yandex",
                    "Returning to import must retain its native content and previous choices")

        state.expandedImport = false
        await settle()

        state.completionError = "Unable to save setup."
        await settle()
        window.makeFirstResponder(welcomeResponder)
        try sendKey(to: window, characters: "\r", keyCode: 36)
        await settle()
        try require(state.finished == 1, "Return on the retry step should invoke completion exactly once")
        state.finishing = true
        await settle()
        window.makeFirstResponder(welcomeResponder)
        try sendKey(to: window, characters: "\r", keyCode: 36)
        await settle()
        try await click(NSPoint(x: 554, y: 459), in: host, window: window)
        try require(state.finished == 1, "Saving setup must prevent duplicate completion requests")
        state.finishing = false
        state.replay = true
        await settle()
        window.makeFirstResponder(welcomeResponder)
        try sendKey(to: window, characters: "\u{1b}", keyCode: 53)
        await settle()
        try require(state.closed == 1, "Escape must dismiss optional replay exactly once")
        try await click(NSPoint(x: 616, y: 36), in: host, window: window)
        try require(state.closed == 2, "Replayed setup must also allow the supplied close callback")
        print("PASS: native welcome focus, Return once/modifier/repeat guards, required/replay Escape, engine/language bindings, centered persistent import content, variable-height scrolling above the fixed footer, hidden stage hit testing, busy lock and completion retry at 700×500")
    }

    @MainActor private static func importButtonPoint(_ state: WelcomeFixtureState, in host: NSView) throws -> NSPoint {
        guard let probe = state.importButtonProbe else {
            throw TestFailure(description: "The mounted import button must expose its fixture bounds")
        }
        let bounds = probe.convert(probe.bounds, to: host)
        try require(bounds.width > 0 && bounds.height > 0, "The mounted import button must retain nonzero bounds")
        return NSPoint(x: bounds.midX, y: bounds.midY)
    }

    @MainActor private static func findLanguagePicker(in host: NSView) throws -> NSPopUpButton {
        func find(in view: NSView) -> NSPopUpButton? {
            if let picker = view as? NSPopUpButton,
               picker.itemTitles.contains("English"), picker.itemTitles.contains("Русский") { return picker }
            return view.subviews.lazy.compactMap { find(in: $0) }.first
        }
        guard let picker = find(in: host) else {
            throw TestFailure(description: "Welcome must expose a native language chooser with both language names")
        }
        return picker
    }

    @MainActor private static func selectLanguage(_ title: String, picker: NSPopUpButton) async throws {
        guard let item = picker.item(withTitle: title), let action = item.action else {
            throw TestFailure(description: "The language chooser must expose its native menu selection action")
        }
        try require(NSApp.sendAction(action, to: item.target, from: item), "The native language selection must dispatch")
        await settle()
    }

    @MainActor private static func click(_ point: NSPoint, in host: NSView, window: NSWindow) async throws {
        let location = host.convert(point, to: nil)
        let timestamp = ProcessInfo.processInfo.systemUptime
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [],
                                          timestamp: timestamp, windowNumber: window.windowNumber,
                                          context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [],
                                        timestamp: timestamp + 0.001, windowNumber: window.windowNumber,
                                        context: nil, eventNumber: 2, clickCount: 1, pressure: 0) else {
            throw TestFailure(description: "Could not construct the isolated welcome click")
        }
        NSApp.postEvent(down, atStart: false)
        NSApp.postEvent(up, atStart: false)
        await settle()
    }

    @MainActor private static func sendKey(to window: NSWindow, characters: String, keyCode: UInt16,
                                         modifiers: NSEvent.ModifierFlags = [], isARepeat: Bool = false) throws {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                           isARepeat: isARepeat, keyCode: keyCode) else {
            throw TestFailure(description: "Could not construct the isolated welcome key event")
        }
        window.sendEvent(event)
    }
    @MainActor private static func settle() async {
        try? await Task.sleep(for: .milliseconds(300))
        await Task.yield()
    }
}

@MainActor private final class WelcomeTestDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { await WelcomeViewTests.runChecks() }
    }
}
