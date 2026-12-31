import AppKit
import Carbon
import SwiftUI

struct AerKeyBinding: Equatable {
    private static let symbols: [(NSEvent.ModifierFlags, Character)] = [
        (.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")
    ]
    private static let functionKeyCodes: [Int: UInt16] = [6: 97, 7: 98, 8: 100, 9: 101, 10: 109, 11: 103, 12: 111]
    let key: String
    let modifiers: NSEvent.ModifierFlags

    init?(_ value: String) {
        var remainder = value[...]
        var flags: NSEvent.ModifierFlags = []
        for (flag, symbol) in Self.symbols where remainder.first == symbol {
            flags.insert(flag)
            remainder.removeFirst()
        }
        let key = remainder == "−" ? "-" : remainder.lowercased()
        if key == "tab" {
            guard flags == .control || flags == [.control, .shift] || flags == .option else { return nil }
        } else if let number = Int(key.dropFirst()), key == "f\(number)", Self.functionKeyCodes[number] != nil {
            guard flags.isEmpty else { return nil }
        } else {
            guard !flags.intersection([.command, .control]).isEmpty,
                  key.count == 1, let character = key.first, character.isASCII,
                  character.isLetter || character.isNumber || "[]\\;'/,.-=+`".contains(character) else { return nil }
        }
        self.key = key
        modifiers = flags
    }

    init?(event: NSEvent) {
        let prefix = String(Self.symbols.compactMap { event.modifierFlags.contains($0.0) ? $0.1 : nil })
        if event.keyCode == 48 {
            self.init(prefix + "Tab")
            return
        }
        if prefix.isEmpty, let fn = Self.functionKeyCodes.first(where: { $0.value == event.keyCode })?.key {
            self.init("F\(fn)")
            return
        }
        guard !event.modifierFlags.intersection([.command, .control]).isEmpty else { return nil }
        // AppKit uses the Command character for menu equivalents. Non-Latin
        // layouts can still produce a local glyph, so fall back to the Mac's
        // ASCII-capable layout for the same physical key.
        let translation = event.characters(byApplyingModifiers: event.modifierFlags.intersection(.command))
        if let translation, let binding = Self(prefix + translation) {
            self = binding
            return
        }
        self.init(prefix + (Self.asciiCharacter(for: event.keyCode) ?? ""))
    }

    private static func asciiCharacter(for keyCode: UInt16) -> String? {
        guard let inputSource = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(inputSource, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return nil }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        var deadKeyState: UInt32 = 0
        var length = 0
        var characters = [UniChar](repeating: 0, count: 4)
        let result = withExtendedLifetime(data) {
            UCKeyTranslate(layout, keyCode, UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                           OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeyState, characters.count, &length, &characters)
        }
        guard result == noErr else { return nil }
        return String(decoding: characters.prefix(length), as: UTF16.self)
    }

    private var prefix: String {
        String(Self.symbols.compactMap { modifiers.contains($0.0) ? $0.1 : nil })
    }
    var storedValue: String { prefix + key }
    var displayValue: String { prefix + (key == "tab" ? "Tab" : key.uppercased()) }
    var requiresOverviewWindowHandling: Bool { modifiers.isEmpty || (key == "tab" && modifiers == .option) }
    var menuKey: String {
        guard key == "tab" else { return key }
        return modifiers.contains(.shift) ? "\u{19}" : "\t"
    }
}

struct AerShortcutConflict: Error {
    let action: String
}

/// The shortcuts installed by AerApp, plus keys handled by the search field
/// and the pinned tabs popup. Stable IDs keep the reference usable elsewhere.
struct AerKeyboardShortcut: Identifiable, Equatable {
    let id: String
    let actionKey: String
    var action: String { AerL10n.string(actionKey) }
    let keys: String
}

struct AerKeyboardShortcutSection: Identifiable, Equatable {
    let id: String
    let title: String
    var detail: String? = nil
    let shortcuts: [AerKeyboardShortcut]
}

enum AerKeyboardShortcuts {
    static var title: String { AerText.keyboardShortcuts }
    static let reopenPageID = "reopen-page"
    static let tabOverviewID = "tab-overview"
    static var allowsOverviewKeyRecorder: Bool {
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
        true
        #else
        false
        #endif
    }
    static let editableIDs: Set<String> = Set([
        "search", "tabs", "back", "forward", "reload", "history", "downloads", "new-page", "close-page",
        reopenPageID, "next-page", "previous-page", "zoom-in", "zoom-out", "zoom-reset",
        "regular-window", "new-private-window", "settings", "find-page", "find-next", "find-previous", "print-page"
    ] + (allowsOverviewKeyRecorder ? [tabOverviewID] : []))

    private static let commands = sections.flatMap(\.shortcuts)

    private static func standardBindings(for command: AerKeyboardShortcut) -> [AerKeyBinding] {
        let values = command.keys.components(separatedBy: " / ") + (command.id == "zoom-in" ? ["⇧⌘="] : [])
        return values.compactMap(AerKeyBinding.init)
    }

    static func bindings(for id: String, overrides: [String: String]?) -> [AerKeyBinding] {
        if editableIDs.contains(id), let saved = overrides?[id], let binding = AerKeyBinding(saved),
           id == tabOverviewID || !binding.requiresOverviewWindowHandling { return [binding] }
        return commands.first { $0.id == id }.map(standardBindings(for:)) ?? []
    }

    static func displayKeys(for id: String, overrides: [String: String]?) -> String {
        if editableIDs.contains(id), let saved = overrides?[id], let binding = AerKeyBinding(saved),
           id == tabOverviewID || !binding.requiresOverviewWindowHandling {
            return binding.displayValue
        }
        return commands.first { $0.id == id }?.keys ?? ""
    }

    static func changing(_ id: String, to binding: AerKeyBinding?,
                         overrides: [String: String]?) -> Result<[String: String], AerShortcutConflict> {
        var updated = overrides ?? [:]
        guard editableIDs.contains(id), let command = commands.first(where: { $0.id == id }) else { return .success(updated) }
        let standard = standardBindings(for: command)
        let usesDefault = binding == nil || binding == standard.first
        let proposed = usesDefault ? standard : [binding].compactMap { $0 }
        for key in proposed {
            if key.requiresOverviewWindowHandling && id != tabOverviewID {
                return .failure(AerShortcutConflict(action: AerL10n.string("Choose a combination with Command or Control for this action.")))
            }
            if let owner = commands.first(where: { $0.id != id && bindings(for: $0.id, overrides: overrides).contains(key) }) {
                return .failure(AerShortcutConflict(action: owner.action))
            }
            if key.key.count == 1, ("0"..."9").contains(key.key),
               key.modifiers == [.command, .option], key.key != "0" {
                return .failure(AerShortcutConflict(action: AerL10n.string("Switch spaces")))
            }
            if key.key.count == 1, ("1"..."9").contains(key.key), key.modifiers == .command {
                return .failure(AerShortcutConflict(action: AerL10n.string("Select Tab 1–8")))
            }
            if key.modifiers == .command, key.key == "`" || key.key == "." {
                return .failure(AerShortcutConflict(action: AerL10n.string("macOS")))
            }
        }
        updated[id] = usesDefault ? nil : binding?.storedValue
        return .success(updated)
    }

    static var sections: [AerKeyboardShortcutSection] { [
        .init(id: "navigation", title: AerL10n.string("Navigation"), shortcuts: [
            .init(id: "search", actionKey: "Search", keys: "⌘L"),
            .init(id: "tabs", actionKey: "Show tabs", keys: "⇧⌘\\"),
            .init(id: "back", actionKey: "Back", keys: "⌘["),
            .init(id: "forward", actionKey: "Forward", keys: "⌘]"),
            .init(id: "reload", actionKey: "Reload or stop loading", keys: "⌘R"),
            .init(id: "history", actionKey: "History", keys: "⌘Y"),
            .init(id: "downloads", actionKey: "Downloads", keys: "⌥⌘L")
        ]),
        .init(id: "pages", title: AerText.tabs, shortcuts: [
            .init(id: "new-page", actionKey: "New Tab", keys: "⌘T"),
            .init(id: "close-page", actionKey: "Close Tab", keys: "⌘W"),
            .init(id: reopenPageID, actionKey: "Reopen Closed Tab", keys: "⇧⌘T"),
            .init(id: "next-page", actionKey: "Next Tab", keys: "⌃Tab"),
            .init(id: "previous-page", actionKey: "Previous Tab", keys: "⌃⇧Tab"),
            .init(id: "numbered-page", actionKey: "Select Tab 1–8", keys: "⌘1–8"),
            .init(id: "last-page", actionKey: "Select Last Tab", keys: "⌘9")
        ] + (allowsOverviewKeyRecorder ? [.init(id: tabOverviewID, actionKey: "Tab Overview", keys: "⇧⌘O")] : [])),
        .init(id: "zoom", title: AerL10n.string("Page zoom"), shortcuts: [
            .init(id: "zoom-in", actionKey: "Zoom In", keys: "⌘+ / ⌘="),
            .init(id: "zoom-out", actionKey: "Zoom Out", keys: "⌘−"),
            .init(id: "zoom-reset", actionKey: "Reset to default zoom", keys: "⌘0")
        ]),
        .init(id: "application", title: AerL10n.string("Window and app"), shortcuts: [
            .init(id: "regular-window", actionKey: "Regular Window", keys: "⌘N"),
            .init(id: "new-private-window", actionKey: "New Private Window", keys: "⇧⌘N"),
            .init(id: "settings", actionKey: "Settings", keys: "⌘,"),
            .init(id: "minimize", actionKey: "Minimize window", keys: "⌘M"),
            .init(id: "fullscreen", actionKey: "Toggle full screen", keys: "⌃⌘F"),
            .init(id: "hide", actionKey: "Hide aer.", keys: "⌘H"),
            .init(id: "hide-others", actionKey: "Hide other apps", keys: "⌥⌘H"),
            .init(id: "quit", actionKey: "Quit aer.", keys: "⌘Q")
        ]),
        .init(id: "editing", title: AerL10n.string("Editing"), shortcuts: [
            .init(id: "find-page", actionKey: "Find on Page", keys: "⌘F"),
            .init(id: "find-next", actionKey: "Next match", keys: "⌘G"),
            .init(id: "find-previous", actionKey: "Previous match", keys: "⇧⌘G"),
            .init(id: "print-page", actionKey: "Print…", keys: "⌘P"),
            .init(id: "undo", actionKey: "Undo", keys: "⌘Z"),
            .init(id: "cut", actionKey: "Cut", keys: "⌘X"),
            .init(id: "copy", actionKey: "Copy", keys: "⌘C"),
            .init(id: "paste", actionKey: "Paste", keys: "⌘V"),
            .init(id: "select-all", actionKey: "Select all", keys: "⌘A")
        ]),
        .init(id: "search-context", title: AerL10n.string("In Search"),
              detail: AerL10n.string("While the search field has focus. On a new tab, Esc keeps the field and your draft."), shortcuts: [
            .init(id: "search-selection", actionKey: "Select a suggestion", keys: "↑ / ↓"),
            .init(id: "search-submit", actionKey: "Open an address, search or suggestion", keys: "Enter"),
            .init(id: "search-dismiss", actionKey: "Dismiss Search", keys: "Esc")
        ]),
        .init(id: "tabs-context", title: AerL10n.string("In the tab list"),
              detail: AerL10n.string("After opening the list with its shortcut."), shortcuts: [
            .init(id: "tabs-selection", actionKey: "Select a tab", keys: "↑ / ↓"),
            .init(id: "tabs-activate", actionKey: "Switch to the selected tab", keys: "Enter"),
            .init(id: "tabs-dismiss", actionKey: "Close tabs", keys: "Esc")
        ])
    ] }
}

struct KeyboardShortcutsView: View {
    let palette: AerPalette
    @Binding var overrides: [String: String]?
    let canEdit: Bool
    var onlyShortcutID: String? = nil
    @State private var recording: AerKeyboardShortcut?
    @State private var resetConflict: String?

    var body: some View {
        Group {
            if let onlyShortcutID,
               let shortcut = AerKeyboardShortcuts.sections.flatMap(\.shortcuts).first(where: { $0.id == onlyShortcutID }) {
                HStack(spacing: 6) { shortcutControls(shortcut) }
            } else if onlyShortcutID == nil {
                allShortcuts
            }
        }
        .sheet(item: $recording) { shortcut in
            ShortcutRecorder(
                action: shortcut.action,
                currentKeys: AerKeyboardShortcuts.displayKeys(for: shortcut.id, overrides: overrides),
                allowsStandaloneKey: shortcut.id == AerKeyboardShortcuts.tabOverviewID,
                save: { change(shortcut.id, to: $0) },
                dismiss: { recording = nil }
            )
        }
        .alert(AerL10n.string("Shortcut already in use"), isPresented: Binding(
            get: { resetConflict != nil },
            set: { if !$0 { resetConflict = nil } }
        )) {
            Button(AerL10n.string("OK"), role: .cancel) {}
        } message: {
            Text(resetConflict ?? "")
        }
    }

    private var allShortcuts: some View {
        let columns = [GridItem(.adaptive(minimum: 228), spacing: 22, alignment: .leading)]
        return VStack(alignment: .leading, spacing: 18) {
            ForEach(AerKeyboardShortcuts.sections) { section in
                VStack(alignment: .leading, spacing: 5) {
                    Text(section.title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.subtle)
                        .accessibilityAddTraits(.isHeader)
                    if let detail = section.detail {
                        Text(detail)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.subtle)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    LazyVGrid(columns: columns, spacing: 0) {
                        ForEach(section.shortcuts) { shortcut in
                            HStack(spacing: 6) {
                                Text(shortcut.action)
                                    .font(.system(size: 13))
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 0)
                                HStack(spacing: 5) { shortcutControls(shortcut) }
                                    .fixedSize()
                            }
                            .padding(.vertical, 5)
                            .frame(minHeight: 34)
                            .overlay(alignment: .bottom) {
                                Rectangle().fill(palette.rule.opacity(0.55))
                                    .frame(height: 1)
                                    .allowsHitTesting(false)
                            }
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier("aer-shortcut-\(shortcut.id)")
                            .id(shortcut.id)
                        }
                    }
                }
            }
            Text("⌘ Command   ⌥ Option   ⌃ Control   ⇧ Shift")
                .font(.system(size: 11))
                .foregroundStyle(palette.subtle)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(palette.ink)
        .accessibilityLabel(AerKeyboardShortcuts.title)
    }

    @ViewBuilder private func shortcutControls(_ shortcut: AerKeyboardShortcut) -> some View {
        let keys = AerKeyboardShortcuts.displayKeys(for: shortcut.id, overrides: overrides)
        if canEdit && AerKeyboardShortcuts.editableIDs.contains(shortcut.id) {
            if overrides?[shortcut.id] != nil {
                Button {
                    resetConflict = change(shortcut.id, to: nil)
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                }
                .buttonStyle(.borderless)
                .help(AerL10n.string("Restore default shortcut"))
                .accessibilityLabel(AerL10n.format("Restore default shortcut for %@", shortcut.action))
                .accessibilityIdentifier("aer-shortcut-reset-\(shortcut.id)")
            }
            Button { recording = shortcut } label: {
                Text(keys)
                    .font(.system(size: 13, weight: .medium).monospaced())
                    .frame(minWidth: 68)
            }
            .help(AerL10n.string("Change shortcut"))
            .accessibilityLabel(AerL10n.format("Change shortcut for %@", shortcut.action))
            .accessibilityValue(keys)
            .accessibilityIdentifier("aer-shortcut-edit-\(shortcut.id)")
        } else {
            Text(keys)
                .font(.system(size: 13, weight: .medium).monospaced())
                .foregroundStyle(palette.subtle)
                .frame(minWidth: 90, alignment: .trailing)
        }
    }

    private func change(_ id: String, to binding: AerKeyBinding?) -> String? {
        switch AerKeyboardShortcuts.changing(id, to: binding, overrides: overrides) {
        case .success(let values):
            overrides = values.isEmpty ? nil : values
            return nil
        case .failure(let conflict):
            return AerL10n.format("Used by «%@».", conflict.action)
        }
    }
}

private struct ShortcutRecorder: View {
    let action: String
    let currentKeys: String
    let allowsStandaloneKey: Bool
    let save: (AerKeyBinding) -> String?
    let dismiss: () -> Void
    @State private var feedback: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(action).font(.headline)
            Text(AerL10n.string(allowsStandaloneKey ? "Press a shortcut, Option-Tab, or a function key F6–F12."
                                  : "Press a new combination with Command or Control."))
                .foregroundStyle(.secondary)
            Text(currentKeys).font(.system(.body, design: .monospaced))
            if let feedback {
                Text(feedback)
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("aer-shortcut-feedback")
            }
            Button(AerL10n.string("Cancel"), role: .cancel, action: dismiss)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(24)
        .frame(width: 340, alignment: .leading)
        .background(ShortcutKeyCapture(handle: handle).accessibilityHidden(true))
    }

    private func handle(_ event: NSEvent) {
        if event.keyCode == 53 { dismiss(); return }
        guard !event.isARepeat else { return }
        guard let binding = AerKeyBinding(event: event),
              allowsStandaloneKey || !binding.requiresOverviewWindowHandling else {
            feedback = AerL10n.string("This combination is unavailable. Try another.")
            return
        }
        feedback = save(binding)
        if feedback == nil { dismiss() }
    }
}

private struct ShortcutKeyCapture: NSViewRepresentable {
    let handle: (NSEvent) -> Void

    func makeNSView(context: Context) -> CaptureView {
        let view = CaptureView()
        view.handle = handle
        return view
    }

    func updateNSView(_ view: CaptureView, context: Context) { view.handle = handle }

    final class CaptureView: NSView {
        var handle: ((NSEvent) -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, window.isKeyWindow, event.window === window,
                      let handle = self.handle else { return event }
                handle(event)
                return nil
            }
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}
