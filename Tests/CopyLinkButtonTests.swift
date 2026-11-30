import AppKit
import SwiftUI

@MainActor private final class CopyFixtureState: ObservableObject {
    @Published var link = "https://example.test/original"
    @Published var presented = true
    @Published var style: AerPaletteStyle = .milk
    @Published var draft = "unfinished search"
    @Published var language = "en" {
        didSet { AerL10n.language = language }
    }
    var copySucceeds = true
    var attempts = 0
    weak var buttonBoundsProbe: NSView?

    func copy() -> Bool {
        attempts += 1
        return copySucceeds
    }
}

private final class CopyProbeView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct CopyButtonBoundsProbe: NSViewRepresentable {
    let state: CopyFixtureState
    func makeNSView(context: Context) -> NSView {
        let view = CopyProbeView()
        state.buttonBoundsProbe = view
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

@MainActor private struct CopyFixture: View {
    @ObservedObject var state: CopyFixtureState

    var body: some View {
        ZStack {
            AerPalette(.light, style: state.style).canvas
            CopyLinkButton(link: state.link, presented: state.presented,
                           palette: AerPalette(.light, style: state.style), copy: state.copy)
                .background(CopyButtonBoundsProbe(state: state))
                .opacity(state.presented ? 1 : 0)
                .allowsHitTesting(state.presented)
                .accessibilityHidden(!state.presented)
                .position(x: 200, y: 70)
            AddressTextField(text: $state.draft, focusToken: "copy-fixture",
                             wantsFocus: true, textColor: .labelColor,
                             placeholderColor: .secondaryLabelColor, submit: {},
                             escape: {}, moveSelection: { _ in }, focusChanged: { _ in })
                .frame(width: 340, height: 30)
                .position(x: 200, y: 145)
        }
        .frame(width: 400, height: 200)
        .environment(\.locale, Locale(identifier: state.language == "ru" ? "ru_RU" : "en_US"))
    }
}

@MainActor private final class CopyFixtureHostingView: NSHostingView<CopyFixture> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@main struct CopyLinkButtonTests {
    @MainActor static func main() {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        let delegate = CopyTestDelegate()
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
        let originalLanguage = AerL10n.language
        AerL10n.language = "en"
        defer { AerL10n.language = originalLanguage }
        let state = CopyFixtureState()
        let host = CopyFixtureHostingView(rootView: CopyFixture(state: state))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 400, height: 200),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        await settle(100)
        guard let field = findField(in: host), let editor = field.currentEditor() as? NSTextView else {
            throw TestFailure(description: "Copy fixture must retain a native address editor")
        }
        editor.setSelectedRange(NSRange(location: 3, length: 4))
        try require(!hasSuccessInk(in: host), "Copy button should initially use its neutral palette")

        state.copySucceeds = false
        try await click(in: host, window: window)
        try require(state.attempts == 1 && !hasSuccessInk(in: host),
                    "A failed copy must not report success")
        try require(state.draft == "unfinished search", "Copying must not alter the native search draft")

        state.copySucceeds = true
        try await click(in: host, window: window)
        await settle(180)
        try require(state.attempts == 2 && hasSuccessInk(in: host), "Successful copy should show green confirmation")
        await settle(500)
        try await click(in: host, window: window)
        await settle(430)
        try require(hasSuccessInk(in: host), "Repeated copying must cancel the original timeout")
        await settle(500)
        try require(!hasSuccessInk(in: host), "Copy feedback should reset after its latest timeout")

        try await click(in: host, window: window)
        await settle(200)
        state.presented = false
        await settle(40)
        state.presented = true
        await settle(40)
        try require(!hasSuccessInk(in: host), "Reopening search must not retain success from its previous presentation")
        try await click(in: host, window: window)
        await settle(630)
        try require(hasSuccessInk(in: host), "A cancelled hidden feedback task must not clear the new presentation's success")

        state.link = "https://example.test/another-page"
        await settle(40)
        try require(!hasSuccessInk(in: host), "A different page link must reset stale copy confirmation")
        state.style = .graphite
        await settle(40)
        try await click(in: host, window: window)
        await settle(180)
        try require(hasSuccessInk(in: host), "Graphite must still show green copy confirmation")
        await settle(950)
        try require(!hasSuccessInk(in: host), "Feedback must retain its timed reset after a palette change")
        try require(findField(in: host) === field && state.draft == "unfinished search",
                    "Success, timeout, visibility and palette changes must preserve the original native field and draft")
        for language in ["en", "ru", "en"] {
            state.language = language
            await settle(60)
            guard let probe = state.buttonBoundsProbe else {
                throw TestFailure(description: "Copy button must expose its hosted bounds")
            }
            let neutralBounds = probe.convert(probe.bounds, to: host)
            // At the intended 11-point font, the Russian label is 109 points;
            // it needs at least 130 with the 14-point icon and its spacing.
            try require((language == "ru" ? neutralBounds.width >= 130 : abs(neutralBounds.width - 94) < 0.5)
                        && abs(neutralBounds.height - 28) < 0.5,
                        "The \(language) copy label and icon must fit on one line in the short capsule; actual bounds: \(neutralBounds)")
            let attempts = state.attempts
            try await click(NSPoint(x: neutralBounds.minX + 10, y: neutralBounds.midY), in: host, window: window)
            try require(state.attempts == attempts + 1,
                        "The left end of the visible \(language) copy capsule must dispatch a copy")
            await settle(180)
            let successBounds = probe.convert(probe.bounds, to: host)
            try require(abs(successBounds.width - neutralBounds.width) < 0.5 && abs(successBounds.height - neutralBounds.height) < 0.5,
                        "The \(language) button must retain its width and height while displaying copied feedback")
            try await click(NSPoint(x: neutralBounds.maxX - 10, y: neutralBounds.midY), in: host, window: window)
            try require(state.attempts == attempts + 2,
                        "The right end of the visible \(language) copied capsule must retain its copy hit target")
            await settle(950)
        }
        try await click(in: host, window: window)
        await settle(180)
        for language in ["ru", "en"] {
            state.language = language
            await settle(60)
            try require(hasSuccessInk(in: host), "Changing language must retain the active copied feedback")
            guard let probe = state.buttonBoundsProbe else {
                throw TestFailure(description: "Localized copied feedback must retain the hosted bounds probe")
            }
            let bounds = probe.convert(probe.bounds, to: host)
            try require(language == "ru" ? bounds.width >= 130 : abs(bounds.width - 94) < 0.5,
                        "Copied feedback must immediately fit the \(language) labels without a palette or link change")
        }
        try require(findField(in: host) === field && state.draft == "unfinished search",
                    "Localized one-line copy feedback must preserve the native field and draft")
        print("PASS: native copy button success/failure, repeated timeout cancellation, hide/reopen and link reset, palette changes, stable one-line EN/RU feedback, persistent search field and draft")
    }

    @MainActor private static func findField(in view: NSView) -> AerTextField? {
        if let field = view as? AerTextField { return field }
        return view.subviews.lazy.compactMap { findField(in: $0) }.first
    }

    @MainActor private static func hasSuccessInk(in view: NSView) -> Bool {
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        var greenPixels = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                if color.greenComponent > color.redComponent + 0.06 && color.greenComponent > color.blueComponent + 0.06 {
                    greenPixels += 1
                    if greenPixels > 10 { return true }
                }
            }
        }
        return false
    }

    @MainActor private static func click(_ point: NSPoint = NSPoint(x: 200, y: 70), in host: NSView, window: NSWindow) async throws {
        let location = host.convert(point, to: nil)
        let timestamp = ProcessInfo.processInfo.systemUptime
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [],
                                          timestamp: timestamp, windowNumber: window.windowNumber,
                                          context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [],
                                        timestamp: timestamp + 0.001, windowNumber: window.windowNumber,
                                        context: nil, eventNumber: 2, clickCount: 1, pressure: 0) else {
            throw TestFailure(description: "Could not construct the isolated copy button click")
        }
        NSApp.postEvent(down, atStart: false)
        NSApp.postEvent(up, atStart: false)
        await settle(60)
    }

    @MainActor private static func settle(_ milliseconds: Int) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
        await Task.yield()
    }
}

@MainActor private final class CopyTestDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { await CopyLinkButtonTests.runChecks() }
    }
}
