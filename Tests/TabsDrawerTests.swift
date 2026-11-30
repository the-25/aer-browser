import AppKit
import SwiftUI
import WebKit

@MainActor private struct DrawerFixture: View {
    @ObservedObject var model: BrowserModel

    var body: some View {
        ZStack(alignment: .trailing) {
            AddressTextField(
                text: Binding(get: { model.searchText }, set: { model.searchText = $0 }),
                focusToken: "fixture:\(model.searchFocusToken)",
                wantsFocus: !model.tabsPinned,
                textColor: .labelColor,
                placeholderColor: .secondaryLabelColor,
                submit: {}, escape: {}, moveSelection: { _ in }, focusChanged: { _ in }
            )
            .frame(width: 400, height: 30)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if model.tabsPresented {
                TabsDrawer(model: model, palette: AerPalette(.light), dismiss: { model.dismissTabs() })
                    .frame(height: 400)
                    .padding(.trailing, 16)
            }
        }
        .frame(width: 800, height: 500)
    }
}

@main struct TabsDrawerTests {
    @MainActor static func main() async {
        do { try await run() }
        catch { reportTestFailure(error) }
    }

    @MainActor private static func run() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aer-drawer-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = BrowserModel(store: CoreStore(databaseURL: folder.appendingPathComponent("test.sqlite3")), websiteDataStore: .nonPersistent())
        await model.restore()
        let firstID = model.activeID
        model.newPage()
        let secondID = model.activeID
        model.newPage()
        model.activatePage(firstID)
        try require(model.livePageCount == 0, "Blank fixture pages must not create WebViews")

        let host = NSHostingView(rootView: DrawerFixture(model: model))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.orderOut(nil); window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        await settle()
        guard let field = findField(in: host) else { throw TestFailure(description: "Fixture address field did not join the native window") }
        try require(field.currentEditor() != nil, "Address should initially own native keyboard focus")

        model.searchText = "hover draft"
        model.searchEdited = true
        model.searchExpanded = true
        await settle()
        guard let originalEditor = field.currentEditor() as? NSTextView else {
            throw TestFailure(description: "Address editor was unavailable before hover")
        }
        originalEditor.setSelectedRange(NSRange(location: 3, length: 2))
        model.hoverTabsIcon(true)
        try await waitUntil("Hover should reveal the tabs popup") { model.tabsPresented }
        try require(!model.tabsPinned && model.searchExpanded && model.searchText == "hover draft" && model.searchEdited,
                    "Hover must keep the search surface and unfinished draft")
        try require(field.currentEditor() === originalEditor && originalEditor.selectedRange() == NSRange(location: 3, length: 2),
                    "Hover must preserve the native address editor and selection")
        model.hoverTabsIcon(false)
        try? await Task.sleep(for: .milliseconds(50))
        model.hoverTabsPopup(true)
        try? await Task.sleep(for: .milliseconds(220))
        try require(model.tabsPresented && field.currentEditor() === originalEditor,
                    "Moving from the icon into the popup must cancel its pending close without stealing focus")

        // A click pins the already visible popup and deliberately transfers
        // native keyboard focus; subsequent pointer exits must not close it.
        model.toggleTabs()
        model.hoverTabsPopup(false)
        model.hoverTabsIcon(false)
        await settle()
        try require(model.tabsPinned && !model.searchExpanded, "Clicking a hover popup must pin it")
        try require(field.currentEditor() == nil, "Drawer must take keyboard focus from the background address")
        try require(window.firstResponder != nil, "Drawer must have a real native responder")
        try sendKey(to: window, characters: "\u{F701}", keyCode: 125, modifiers: .command)
        try sendKey(to: window, characters: "\r", keyCode: 36)
        await settle()
        try require(model.activeID == firstID && !model.tabsPresented, "Command-modified arrows must not change the drawer selection")

        model.toggleTabs()
        await settle()
        try sendKey(to: window, characters: "\u{F701}", keyCode: 125)
        await settle()
        try require(model.activeID == firstID && model.tabsPresented, "Arrow selection must not activate a page prematurely")
        try sendKey(to: window, characters: "\r", keyCode: 36)
        await settle()
        try require(model.activeID == secondID && !model.tabsPresented, "Return must activate the highlighted page and dismiss the drawer")
        try require(field.currentEditor() != nil, "Selecting a blank page must restore address focus")

        model.toggleTabs()
        await settle()
        try sendKey(to: window, characters: "\u{F700}", keyCode: 126)
        try sendKey(to: window, characters: "\r", keyCode: 36)
        await settle()
        try require(model.activeID == firstID && !model.tabsPresented, "Up arrow must select the previous page")

        model.searchText = "unfinished query"
        model.searchEdited = true
        model.searchExpanded = true
        model.toggleTabs()
        await settle()
        try require(model.searchText == "unfinished query" && model.searchEdited, "Opening tabs must preserve the unfinished address")
        try sendKey(to: window, characters: "\u{1B}", keyCode: 53)
        await settle()
        try require(!model.tabsPresented && model.searchExpanded, "Escape must dismiss the drawer and restore the previous search surface")
        try require(model.searchText == "unfinished query" && model.searchEdited && field.currentEditor() != nil,
                    "Escape must restore the draft and native address focus")
        try require(model.livePageCount == 0, "Opening and navigating the drawer must not create WebViews for blank pages")
        model.hoverTabsIcon(true)
        model.hoverTabsIcon(false)
        try? await Task.sleep(for: .milliseconds(240))
        try require(!model.tabsPresented && field.currentEditor() != nil,
                    "A cancelled short hover must leave the popup closed and preserve input focus")
        model.hoverTabsIcon(true)
        try await waitUntil("Hover should reopen for the close-grace check") { model.tabsPresented }
        model.hoverTabsIcon(false)
        try await waitUntil("Leaving the icon and popup should dismiss hover") { !model.tabsPresented }
        try require(model.searchText == "unfinished query" && model.searchEdited && field.currentEditor() != nil,
                    "Automatic hover dismissal must preserve the unfinished draft and focus")
        print("PASS: hover dwell/cancellation/bridge, unchanged native focus and selection, hover-to-pin, drawer keyboard navigation and draft restoration")
    }

    @MainActor private static func sendKey(to window: NSWindow, characters: String, keyCode: UInt16,
                                          modifiers: NSEvent.ModifierFlags = []) throws {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                           isARepeat: false, keyCode: keyCode) else {
            throw TestFailure(description: "Could not construct the fixture key event")
        }
        // Dispatch only to this isolated window, never through the user's app.
        window.sendEvent(event)
    }

    @MainActor private static func findField(in view: NSView) -> AerTextField? {
        if let field = view as? AerTextField { return field }
        return view.subviews.lazy.compactMap { findField(in: $0) }.first
    }

    @MainActor private static func settle() async {
        try? await Task.sleep(for: .milliseconds(80))
        await Task.yield()
    }

    @MainActor private static func waitUntil(_ message: String, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !predicate(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(15))
        }
        try require(predicate(), message)
        await settle()
    }
}
