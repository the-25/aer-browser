import AppKit
import Darwin
import SwiftUI

@MainActor private final class MorphState: ObservableObject {
    @Published var expanded = false
    @Published var focused = false
    @Published var text = "https://example.net"
    var focusToken = 0
    @Published var backgroundClicks = 0
    @Published var resultActivations = 0
    @Published var reduceMotion = false

    func open() {
        focusToken += 1
        expanded = true
    }
}

@MainActor private struct MorphFixture: View {
    @ObservedObject var state: MorphState

    var body: some View {
        ZStack {
            Color.white
                .contentShape(Rectangle())
                .onTapGesture { state.backgroundClicks += 1 }
            // A pre-mounted native scroll view must neither intercept the
            // collapsed background nor be rebuilt for the moving search field.
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(0..<12) { index in
                        Button("Prepared result \(index)") { state.resultActivations += 1 }
                            .buttonStyle(.plain)
                            .frame(width: 520, height: 24)
                            .contentShape(Rectangle())
                    }
                }
            }
            .frame(width: 560, height: 100)
            .position(x: 400, y: 340)
            .opacity(state.expanded ? 1 : 0)
            .allowsHitTesting(state.expanded)
            .accessibilityHidden(!state.expanded)
        SearchMorph(
            progress: state.expanded ? 1 : 0,
            expandedWidth: 560,
            expandedCenterY: 220,
            canvasWidth: 800,
            expanded: state.expanded,
            focused: state.focused,
            palette: AerPalette(.light),
            open: state.open,
            content: HStack(spacing: 14) {
                Color.clear.frame(width: 19, height: 1)
                AddressTextField(
                    text: $state.text,
                    focusToken: "fixture:\(state.focusToken)",
                    wantsFocus: state.expanded,
                    textColor: .labelColor,
                    placeholderColor: .secondaryLabelColor,
                    submit: {}, escape: {}, moveSelection: { _ in },
                    focusChanged: { state.focused = $0 }
                )
                .frame(height: 30)
                .transaction { $0.animation = nil }
                Image(systemName: "arrow.right").frame(width: 32, height: 32)
            }
            .padding(.horizontal, 20)
        )
        .animation(SearchMotion.animation(reduceMotion: state.reduceMotion), value: state.expanded)
        }
        .frame(width: 800, height: 500)
    }
}

private struct MorphFailure: Error, CustomStringConvertible {
    let description: String
}

@main struct SearchMorphTests {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = MorphTestDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    @MainActor fileprivate static func runChecks() async {
        do {
            try await verify()
            NSApp.terminate(nil)
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            Darwin.exit(1)
        }
    }

    @MainActor private static func verify() async throws {
        _ = NSApplication.shared
        let state = MorphState()
        let host = MorphFixtureHostingView(rootView: MorphFixture(state: state))
        let window = MorphFixtureWindow(contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        await settle(milliseconds: 80)
        guard let original = findField(in: host) else {
            throw MorphFailure(description: "Persistent native address field did not join the hosting window")
        }
        let initial = bounds(of: original, in: host)
        try check(abs(initial.midY - 29) < 2, "Collapsed field should share the top search capsule centre, actual \(initial.midY)")
        try check(original.currentEditor() == nil, "Collapsed search must not steal native focus")
        guard let preparedScroll = findScroll(in: host) else {
            throw MorphFailure(description: "Hidden result scroll view was not prepared before opening")
        }
        try await click(NSPoint(x: 400, y: 302), in: host, window: window)
        try check(window.mouseEvents == 2, "The isolated native window must receive both click events")
        try check(state.backgroundClicks == 1 && state.resultActivations == 0,
                  "Hidden prepared results must let a background click pass through: background=\(state.backgroundClicks), results=\(state.resultActivations), nativeMouseEvents=\(window.mouseEvents)")

        let nativeWidth = original.bounds.width
        let nativeFontSize = original.font?.pointSize
        try check(nativeWidth > 350 && nativeFontSize == 19, "Native address typography must retain its expanded layout")

        // Sampling the representable's real window geometry exercises SwiftUI's
        // animation runtime; no synthetic progress values are fed into the view.
        state.open()
        let samples = await sample(original, host: host, count: 36)
        print("Motion centreY samples: " + samples.map { String(format: "%.1f", $0.midY) }.joined(separator: ", "))
        try check(findField(in: host) === original, "Opening search must retain the native field instance")
        try check(findScroll(in: host) === preparedScroll, "Opening must reveal the prepared result view without mounting another scroll view")
        try check(samples.contains { $0.midY > 40 && $0.midY < 209 },
                  "Search jumped to its endpoint: no real intermediate native geometry was rendered")
        try check(abs(samples.last!.midY - 220) < 2, "Opening should settle at the central address position")
        try check(samples.allSatisfy { abs($0.width - nativeWidth) < 1 },
                  "Opening should reveal the full-width native text field without stretching it")
        try check(original.font?.pointSize == nativeFontSize, "Motion must not change native text font size")
        try check(original.currentEditor() != nil && state.focused, "Expanded search should receive native focus")

        state.expanded = false
        _ = window.makeFirstResponder(nil)
        let closing = await sample(original, host: host, count: 24)
        try check(closing.contains { $0.midY > 40 && $0.midY < 209 }, "Closing should translate smoothly back to the top")
        try check(abs(closing.last!.midY - 29) < 2, "Closing should settle at the top capsule")
        try check(original.currentEditor() == nil && !state.focused, "Dismissed search must not reacquire native focus")

        // The single approved 300 ms transition must reach both endpoints with
        // continuous intermediate geometry, even without a settings slider.
        let fixed = try await measureMotion(state: state, field: original, host: host, window: window)
        print(String(format: "Native fixed search motion: opening %.0f ms, closing %.0f ms", fixed.opening * 1000, fixed.closing * 1000))
        try check(fixed.opening > 0.235 && fixed.opening < 0.40,
                  "Opening must use the approved 300 ms motion, actual \(fixed.opening) s")
        try check(fixed.closing > 0.235 && fixed.closing < 0.40,
                  "Closing must use the approved 300 ms motion, actual \(fixed.closing) s")

        // Interrupt both directions before their endpoint; the same field must
        // reach the latest requested state rather than finish a stale animation.
        state.open()
        await settle(milliseconds: 45)
        try check(original.currentEditor() != nil, "Typing must be ready before the movement finishes")
        state.expanded = false
        _ = window.makeFirstResponder(nil)
        await settle(milliseconds: 45)
        state.open()
        await settle(milliseconds: 540)
        try check(findField(in: host) === original && abs(bounds(of: original, in: host).midY - 220) < 2,
                  "Rapid open/close/open must preserve identity and settle expanded")
        try check(original.currentEditor() != nil, "Latest reopen should own native focus")

        // A draft entered before opening finishes must survive every
        // intermediate update and stay editable without a second focus request.
        state.expanded = false
        _ = window.makeFirstResponder(nil)
        await settle(milliseconds: 320)
        state.open()
        await settle(milliseconds: 65)
        guard let editor = original.currentEditor() as? NSTextView else {
            throw MorphFailure(description: "Native editor was unavailable during the opening animation")
        }
        editor.insertText("draft entered during motion", replacementRange: NSRange(location: NSNotFound, length: 0))
        await settle(milliseconds: 460)
        try check(state.text == "draft entered during motion" && original.stringValue == state.text,
                  "Animated updates must preserve the user draft and native editing")
        try await click(NSPoint(x: 400, y: 302), in: host, window: window)
        try check(state.resultActivations == 1, "Revealed prepared results must accept clicks")
        try await click(NSPoint(x: 40, y: 120), in: host, window: window)
        try check(state.backgroundClicks == 2, "The morph must not consume unrelated background clicks")

        state.expanded = false
        _ = window.makeFirstResponder(nil)
        state.open()
        state.expanded = false
        _ = window.makeFirstResponder(nil)
        await settle(milliseconds: 380)
        try check(original.currentEditor() == nil && abs(bounds(of: original, in: host).midY - 29) < 2,
                  "An immediately cancelled request must remain collapsed without stealing focus")
        state.reduceMotion = true
        await settle(milliseconds: 40)
        state.open()
        await settle(milliseconds: 45)
        try check(abs(bounds(of: original, in: host).midY - 220) < 2 && original.currentEditor() != nil,
                  "Reduce Motion should reveal and focus the field without waiting for a transition")
        state.expanded = false
        _ = window.makeFirstResponder(nil)
        await settle(milliseconds: 45)
        try check(abs(bounds(of: original, in: host).midY - 29) < 2 && original.currentEditor() == nil,
                  "Reduce Motion should dismiss directly without reacquiring the editor")
        print("PASS: fixed native search motion, prepared result identity/hit-testing, persistent native field, constant typography, early focus, draft editing, interruption, cancellation and Reduce Motion")
    }

    @MainActor private static func measureMotion(state: MorphState,
                                                 field: AerTextField, host: NSView,
                                                 window: NSWindow) async throws -> (opening: Double, closing: Double) {
        await settle(milliseconds: 55)
        let startedOpening = ProcessInfo.processInfo.systemUptime
        state.open()
        let opening = try await timeToEndpoint(field, host: host, expectedY: 220,
                                               expanding: true, started: startedOpening)
        await settle(milliseconds: 70)
        let startedClosing = ProcessInfo.processInfo.systemUptime
        state.expanded = false
        _ = window.makeFirstResponder(nil)
        let closing = try await timeToEndpoint(field, host: host, expectedY: 29,
                                               expanding: false, started: startedClosing)
        await settle(milliseconds: 70)
        return (opening, closing)
    }

    @MainActor private static func timeToEndpoint(_ field: AerTextField, host: NSView,
                                                  expectedY: CGFloat, expanding: Bool,
                                                  started: Double) async throws -> Double {
        var previousY = bounds(of: field, in: host).midY
        var intermediateFrames = 0
        for _ in 0..<70 {
            await settle(milliseconds: 10)
            let y = bounds(of: field, in: host).midY
            try check(y >= 28 && y <= 221, "Search motion should stay between its endpoints without overshooting, actual \(y)")
            try check(expanding ? y >= previousY - 1 : y <= previousY + 1,
                      "Uninterrupted search travel should remain continuous in its requested direction")
            if y > 31 && y < 218 { intermediateFrames += 1 }
            if abs(y - expectedY) < 1.5 {
                try check(intermediateFrames >= 2, "A configured transition must render real intermediate native frames")
                return ProcessInfo.processInfo.systemUptime - started
            }
            previousY = y
        }
        throw MorphFailure(description: "The configured search transition did not reach its native endpoint")
    }

    @MainActor private static func sample(_ field: AerTextField, host: NSView, count: Int) async -> [NSRect] {
        var result: [NSRect] = []
        for _ in 0..<count {
            await settle(milliseconds: 15)
            result.append(bounds(of: field, in: host))
        }
        return result
    }

    @MainActor private static func bounds(of field: AerTextField, in host: NSView) -> NSRect {
        host.layoutSubtreeIfNeeded()
        return field.convert(field.bounds, to: host)
    }

    @MainActor private static func findField(in view: NSView) -> AerTextField? {
        if let field = view as? AerTextField { return field }
        return view.subviews.lazy.compactMap { findField(in: $0) }.first
    }

    @MainActor private static func findScroll(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap { findScroll(in: $0) }.first
    }

    @MainActor private static func click(_ point: NSPoint, in host: NSView, window: NSWindow) async throws {
        let location = host.convert(point, to: nil)
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [],
                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                          context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [],
                                        timestamp: ProcessInfo.processInfo.systemUptime + 0.001, windowNumber: window.windowNumber,
                                        context: nil, eventNumber: 2, clickCount: 1, pressure: 0) else {
            throw MorphFailure(description: "Could not create isolated test-window click")
        }
        NSApp.postEvent(down, atStart: false)
        NSApp.postEvent(up, atStart: false)
        await settle(milliseconds: 90)
    }

    @MainActor private static func settle(milliseconds: Int) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
        await Task.yield()
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw MorphFailure(description: message) }
    }
}

@MainActor private final class MorphFixtureHostingView<Content: View>: NSHostingView<Content> {
    // Offscreen accessory windows stay inactive to avoid stealing the user's
    // focus. Accept their first native click instead of discarding it solely
    // because AppKit considers it an activation click.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor private final class MorphFixtureWindow: NSWindow {
    var mouseEvents = 0
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown || event.type == .leftMouseUp { mouseEvents += 1 }
        super.sendEvent(event)
    }
}


@MainActor private final class MorphTestDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { await SearchMorphTests.runChecks() }
    }
}
