import AppKit
import Combine
import SwiftUI
import WebKit

#if !AER_EXTERNAL_LINK_TESTING
@main enum AerBootstrap {
    @MainActor static func main() {
        let app = NSApplication.shared
        #if AER_BUILD_PREVIEW
        let firstRun = CommandLine.arguments.contains("--first-run")
        let profile = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("aer Build Preview", isDirectory: true)
        let store = firstRun ? CoreStore(inMemory: ()) :
            CoreStore(databaseURL: profile.appendingPathComponent("aer.sqlite3"), protectsProfile: true)
        // A stable named WebKit profile keeps preview sign-ins separate from regular aer.
        let previewID = UUID(uuidString: "20CE2499-91C4-48C9-A271-E5E0245B2AC4")!
        let sites = firstRun ? WKWebsiteDataStore.nonPersistent() : WKWebsiteDataStore(forIdentifier: previewID)
        let delegate = AerAppDelegate(store: store, websiteDataStore: sites, automaticallyShowWelcome: firstRun,
                                      passwordStore: InMemoryPasswordStore())
        #elseif AER_SPACES_PREVIEW
        let delegate = AerAppDelegate(store: CoreStore(inMemory: ()), websiteDataStore: .nonPersistent(), automaticallyShowWelcome: false)
        #else
        let delegate = AerAppDelegate(passwordStore: KeychainPasswordStore())
        #endif
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}
#endif

/// In the full-height layout the right sidebar is the only safe place for
/// window controls. Keep AppKit's actual buttons, spacing and vertical position.
@MainActor struct SidebarWindowControls: NSViewRepresentable {
    let onRight: Bool

    func makeNSView(context: Context) -> PlacementView { PlacementView() }
    func updateNSView(_ view: PlacementView, context: Context) {
        view.onRight = onRight
    }

    final class PlacementView: NSView {
        var onRight = false { didSet { if oldValue != onRight { place() } } }
        private var originalX: [CGFloat] = []
        private var placing = false
        private var inFullScreen = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            NotificationCenter.default.removeObserver(self)
            restore()
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            inFullScreen = window.styleMask.contains(.fullScreen)
            let center = NotificationCenter.default
            for name in [NSWindow.didResizeNotification, NSWindow.willEnterFullScreenNotification,
                         NSWindow.didExitFullScreenNotification] {
                center.addObserver(self, selector: #selector(changed), name: name, object: window)
            }
            // AppKit can relayout the title bar independently of the content.
            for button in buttons {
                center.addObserver(self, selector: #selector(changed), name: NSView.frameDidChangeNotification, object: button)
            }
            place()
        }

        private var buttons: [NSButton] {
            [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { window?.standardWindowButton($0) }
        }

        @objc private func changed(_ note: Notification) {
            if note.name == NSWindow.willEnterFullScreenNotification { inFullScreen = true }
            if note.name == NSWindow.didExitFullScreenNotification { inFullScreen = false }
            place()
        }

        private func restore() {
            guard !originalX.isEmpty else { return }
            let positions = originalX
            originalX = []
            for (button, x) in zip(buttons, positions) {
                button.setFrameOrigin(NSPoint(x: x, y: button.frame.minY))
            }
        }

        private func place() {
            guard !placing else { return }
            placing = true
            defer { placing = false }
            guard onRight, !inFullScreen, let window,
                  !window.styleMask.contains(.fullScreen) else { restore(); return }
            let controls = buttons
            guard controls.count == 3, let parent = controls[0].superview,
                  controls.allSatisfy({ $0.superview === parent }) else { return }
            if originalX.isEmpty { originalX = controls.map { $0.frame.minX } }
            let center = (originalX[0] + originalX[2] + controls[2].frame.width) / 2
            let target = parent.convert(NSPoint(x: window.frame.width - 46, y: 0), from: nil)
            let offset = (target.x - center).rounded()
            for (button, x) in zip(controls, originalX) where button.frame.minX != x + offset {
                button.setFrameOrigin(NSPoint(x: x + offset, y: button.frame.minY))
            }
        }
    }
}

@MainActor final class BrowserWindow: NSWindow, AerToolbarDragWindow {
    weak var tabModel: BrowserModel?
    private let toolbarSurfaces = NSHashTable<AerToolbarPointerView>.weakObjects()
    private var toolbarPressInProgress = false
    private var restoresWindowDragging = false

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
        if openOverviewForSpecialShortcut(event) { return true }
        #endif
        if switchSpace(for: event) { return true }
        if cycleTabs(for: event) { return true }
        if undoTabClose(for: event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    private func undoTabClose(for event: NSEvent) -> Bool {
        guard event.type == .keyDown, isKeyWindow, attachedSheet == nil, NSApp.modalWindow == nil,
              let model = tabModel, model.canReopenClosedPage, !model.isUtilityTabSelected, model.panel == nil,
              let binding = AerKeyBinding(event: event), binding == AerKeyBinding("⌘Z") else { return false }
        // Leave the Edit menu's undo: responder chain intact for field editors,
        // web content with pending edits and input methods composing text.
        if let editor = firstResponder as? NSTextView {
            guard editor.isFieldEditor, editor.string.isEmpty, model.isNewPage, !model.searchEdited,
                  !model.searchExpanded, (editor.delegate as AnyObject?) is AerTextField else { return false }
        }
        guard firstResponder?.undoManager?.canUndo != true,
              undoManager?.canUndo != true, (firstResponder as? NSTextInputClient)?.hasMarkedText() != true
        else { return false }
        return event.isARepeat || model.reopenClosedPage()
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53, attachedSheet == nil,
           let model = tabModel, model.linkPeekURL != nil {
            model.linkPeekURL = nil
            return
        }
        // WebKit delivers navigation and menu callbacks asynchronously, after the pointer can move.
        if event.type == .rightMouseDown ||
            (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) ||
            (event.type == .leftMouseUp && event.modifierFlags.contains(.shift)) {
            tabModel?.pendingPeekClick = (event.locationInWindow, ProcessInfo.processInfo.systemUptime)
        } else if event.type == .leftMouseDown {
            tabModel?.pendingPeekClick = nil
        }
        updateToolbarWindowDragging(for: event)
        if event.type == .flagsChanged { updateChromeModifiers(event.modifierFlags) }
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
        if openOverviewForSpecialShortcut(event) { return }
        #endif
        if cycleTabs(for: event) { return }
        super.sendEvent(event)
    }

    override func becomeKey() {
        super.becomeKey()
        updateChromeModifiers(NSEvent.modifierFlags)
        refreshToolbarWindowDragging(at: mouseLocationOutsideOfEventStream)
    }

    override func resignKey() {
        super.resignKey()
        toolbarPressInProgress = false
        setToolbarDragSuppressed(false)
        if tabModel?.optionKeyDown == true { tabModel?.optionKeyDown = false }
        if tabModel?.commandKeyDown == true { tabModel?.commandKeyDown = false }
    }

    func addToolbarSurface(_ view: AerToolbarPointerView) {
        toolbarSurfaces.add(view)
        acceptsMouseMovedEvents = true
        if isKeyWindow { refreshToolbarWindowDragging(at: mouseLocationOutsideOfEventStream) }
    }

    func removeToolbarSurface(_ view: AerToolbarPointerView) {
        toolbarSurfaces.remove(view)
        refreshToolbarWindowDragging(at: mouseLocationOutsideOfEventStream)
    }

    private func updateToolbarWindowDragging(for event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .leftMouseUp, .mouseMoved:
            toolbarPressInProgress = event.type == .leftMouseDown
        case .mouseEntered, .mouseExited:
            guard !toolbarPressInProgress else { return }
        default:
            return
        }
        // The native title bar can claim a drag before the SwiftUI click.
        // Set the window's drag permission as soon as the pointer arrives.
        refreshToolbarWindowDragging(at: event.locationInWindow)
    }

    private func refreshToolbarWindowDragging(at location: CGPoint) {
        setToolbarDragSuppressed(toolbarSurfaces.allObjects.contains { $0.containsWindowPoint(location) })
    }

    private func setToolbarDragSuppressed(_ suppressed: Bool) {
        if suppressed {
            guard isMovable else { return }
            isMovable = false
            restoresWindowDragging = true
        } else if restoresWindowDragging {
            isMovable = true
            restoresWindowDragging = false
        }
    }

    private func updateChromeModifiers(_ flags: NSEvent.ModifierFlags) {
        let down = isKeyWindow && flags.intersection([.command, .control, .option, .shift]) == .command
        let option = isKeyWindow && flags.contains(.option)
        if tabModel?.optionKeyDown != option { tabModel?.optionKeyDown = option }
        if tabModel?.commandKeyDown != down { tabModel?.commandKeyDown = down }
    }

    private func switchSpace(for event: NSEvent) -> Bool {
        let keys: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28, 25]
        guard event.type == .keyDown, event.modifierFlags.intersection([.command, .control, .option, .shift]) == [.command, .option],
              isKeyWindow, attachedSheet == nil, NSApp.modalWindow == nil,
              let model = tabModel, let index = keys.firstIndex(of: event.keyCode), index < model.previewSpaces.count else { return false }
        model.previewShortcutRequest = model.previewSpaces[index].id
        return true
    }
    #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
    private func openOverviewForSpecialShortcut(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, isKeyWindow, attachedSheet == nil, NSApp.modalWindow == nil,
              let model = tabModel, model.canOpenTabOverview, !model.searchExpanded, !model.pageFind.presented,
              let binding = AerKeyBinding(event: event), binding.requiresOverviewWindowHandling,
              AerKeyboardShortcuts.bindings(for: AerKeyboardShortcuts.tabOverviewID,
                   overrides: model.preferences.appearance.shortcutOverrides).contains(binding) else { return false }
        if firstResponder is NSTextView { return false }
        if let responder = firstResponder as? NSTextInputClient,
           responder.hasMarkedText() || responder.selectedRange().location != NSNotFound { return false }
        if !event.isARepeat { model.toggleTabOverview() }
        return true
    }
    #endif

    private func cycleTabs(for event: NSEvent) -> Bool {
        // AppKit dispatches Control key equivalents before sendEvent, where
        // WebKit otherwise consumes Tab as document focus traversal.
        guard event.type == .keyDown, isKeyWindow, attachedSheet == nil, NSApp.modalWindow == nil,
              let model = tabModel, model.canSwitchPages, let binding = AerKeyBinding(event: event) else { return false }
        let overrides = model.preferences.appearance.shortcutOverrides
        if AerKeyboardShortcuts.bindings(for: "next-page", overrides: overrides).contains(binding) {
            model.selectAdjacentPage(1)
        } else if AerKeyboardShortcuts.bindings(for: "previous-page", overrides: overrides).contains(binding) {
            model.selectAdjacentPage(-1)
        } else { return false }
        return true
    }
}

@MainActor final class AerAppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSWindowDelegate {
    @MainActor private final class WindowContext {
        let window: NSWindow
        let model: BrowserModel
        let store: CoreStore
        var restoreTask: Task<Void, Never>?
        var menuPreferencesObservation: AnyCancellable?
        var externalLinkSpaceObservation: AnyCancellable?
        var settingsWindow: NSWindow?
        let settingsNavigation = SettingsNavigationState()
        init(window: NSWindow, model: BrowserModel, store: CoreStore) {
            self.window = window; self.model = model; self.store = store
        }
    }
    private var window: NSWindow?
    private(set) var model: BrowserModel?
    private var store: CoreStore?
    private let websiteDataStore: WKWebsiteDataStore?
    private let automaticallyShowWelcome: Bool
    private let passwordStore: (any PasswordStore)?
    private let usesSettingsTab: Bool
    private let automaticTabSession = BrowserModel.AutomaticTabSession()
    private var contexts: [ObjectIdentifier: WindowContext] = [:]
    private var privateWebsiteDataStore: WKWebsiteDataStore?
    private var pendingLaunchURLs: [URL] = []
    private var pendingWindowClose = Set<ObjectIdentifier>()
    private var didLaunch = false
    private var terminating = false
    private var readyToTerminate = false
    private var quitConfirmationPresented = false
    private var lastRegularQuitPreference = false
    private let updater = AppUpdater()

    init(store: CoreStore? = nil, websiteDataStore: WKWebsiteDataStore? = nil,
         automaticallyShowWelcome: Bool = true, passwordStore: (any PasswordStore)? = nil,
         usesSettingsTab: Bool = false) {
        self.store = store
        self.websiteDataStore = websiteDataStore
        self.automaticallyShowWelcome = automaticallyShowWelcome
        self.passwordStore = passwordStore
        self.usesSettingsTab = usesSettingsTab
        super.init()
    }

    private var activeContext: WindowContext? {
        for candidate in [NSApp.keyWindow?.sheetParent, NSApp.keyWindow, NSApp.mainWindow, window] {
            if let candidate {
                if let context = contexts[ObjectIdentifier(candidate)] { return context }
                if let context = contexts.values.first(where: { $0.settingsWindow === candidate }) { return context }
            }
        }
        return contexts.values.first
    }
    private var activeModel: BrowserModel? { activeContext?.model }
    private var focusedSettingsContext: WindowContext? {
        guard let key = NSApp.keyWindow?.sheetParent ?? NSApp.keyWindow else { return nil }
        return contexts.values.first { $0.settingsWindow === key }
    }
    private var browsingModel: BrowserModel? { focusedSettingsContext == nil ? activeModel : nil }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let restart = UpdateInstaller.Restart(arguments: CommandLine.arguments) {
            Task { [weak self] in
                // Let the previous process persist the session before the new one opens the profile.
                while let previous = NSRunningApplication(processIdentifier: restart.previousPID), !previous.isTerminated {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                guard let self, !self.terminating else { return }
                self.finishLaunch()
                await UpdateInstaller.removeBackup(for: Bundle.main.bundleURL.resolvingSymlinksInPath(), restart: restart)
            }
        } else {
            finishLaunch()
        }
    }

    private func finishLaunch() {
        didLaunch = true
        AppBrand.resolve(UserDefaults.standard.string(forKey: AppBrand.key)).applyDockIcon()
        let context = regularContext()
        context.model.openExternalURLs(pendingLaunchURLs)
        pendingLaunchURLs.removeAll()
        #if !AER_EXTERNAL_LINK_TESTING
        checkForUpdates(.automatic, in: context.window)
        #endif
    }

    @objc private func checkForUpdatesFromMenu() {
        guard let window = NSApp.keyWindow?.sheetParent ?? NSApp.keyWindow ?? activeContext?.window else { return }
        checkForUpdates(.manual, in: window)
    }

    private func checkForUpdates(_ request: AppUpdater.Request, in window: NSWindow) {
        guard !terminating else { return }
        updater.check(request, window: window, confirmRestart: { [weak self] in
            guard let self else { return false }
            if request == .available { return !self.hasActivePrivateDownloads }
            return self.confirmPrivateDownloadsForQuit()
        }, restart: { [weak self] in
            self?.restartAfterUpdate()
        })
    }

    private func regularContext() -> WindowContext {
        if let window, let context = contexts[ObjectIdentifier(window)] { return context }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("aer", isDirectory: true)
        let store = self.store ?? CoreStore(databaseURL: base.appendingPathComponent("aer.sqlite3"), protectsProfile: true)
        self.store = store
        let model = BrowserModel(store: store, websiteDataStore: websiteDataStore,
                                 automaticallyShowWelcome: automaticallyShowWelcome, passwordStore: passwordStore,
                                 automaticTabSession: automaticTabSession)
        #if AER_BUILD_PREVIEW
        if CommandLine.arguments.contains("--pocket-sample"),
           let bytes = NSApp.applicationIconImage.tiffRepresentation,
           let image = PocketItem(imageData: bytes) {
            model.islandPocket.insert(image)
            model.islandPocket.togglePin(image.id)
        }
        #endif
        if #available(macOS 15.4, *), let root = store.extensionDirectory {
            let library = ExtensionLibrary(root: root, dataStore: websiteDataStore ?? .default())
            library.onPresenceChanged = { [weak model] present in
                guard let model, model.hasInstalledExtensions != present else { return }
                model.hasInstalledExtensions = present
            }
            library.panelPresenceChanged = { [weak model] shown in
                model?.extensionPanelOpen = shown
            }
            model.extensionHost = library
        }
        self.model = model
        let context = makeWindow(model: model, store: store)
        window = context.window
        return context
    }

    @objc func newPrivateWindow() {
        guard !terminating else { return }
        let preferences = activeModel?.preferences ?? model?.preferences ?? Preferences()
        let dataStore: WKWebsiteDataStore
        if let shared = privateWebsiteDataStore { dataStore = shared }
        else { dataStore = .nonPersistent(); privateWebsiteDataStore = dataStore }
        let memoryStore = CoreStore(inMemory: ())
        let model = BrowserModel(store: memoryStore, websiteDataStore: dataStore,
                                 isPrivate: true, initialPreferences: preferences,
                                 contentBlocker: activeModel?.contentBlocker ?? self.model?.contentBlocker ?? .shared)
        _ = makeWindow(model: model, store: memoryStore)
    }

    @objc private func showRegularWindow() {
        guard !terminating else { return }
        regularContext().window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func makeWindow(model: BrowserModel, store: CoreStore) -> WindowContext {
        let window = BrowserWindow(contentRect: NSRect(x: 0, y: 0, width: 1160, height: 780),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.tabModel = model
        window.isReleasedWhenClosed = false
        window.title = model.isPrivate ? AerL10n.string("aer. — Private") : "aer."
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.tabbingMode = .disallowed
        window.minSize = NSSize(width: 700, height: 500)
        if !model.isPrivate { window.setFrameAutosaveName("AerMainWindow") }
        let context = WindowContext(window: window, model: model, store: store)
        let embeddedSettings = usesSettingsTab && !model.isPrivate ? makeSettingsView(for: context, embedded: true) : nil
        let updateControl = BrowserRootView.UpdateControl(status: updater.updateStatus, action: { [weak self, weak window] in
            guard let window else { return }
            self?.checkForUpdates(.available, in: window)
        }, cancel: { [weak self] in
            self?.updater.cancelInstallation()
        })
        window.contentView = NSHostingView(rootView: BrowserRootView(model: model, settings: embeddedSettings,
                                                                    updateControl: updateControl))
        if model.isPrivate || !window.setFrameUsingName("AerMainWindow") { window.center() }
        window.delegate = self
        contexts[ObjectIdentifier(window)] = context
        model.onNewPrivateWindow = { [weak self] in self?.newPrivateWindow() }
        model.onSelectExtensions = { [weak context] in
            context?.settingsNavigation.selection = .extensions
        }
        model.onOpenSettings = { [weak self, weak model] in
            guard let model else { return }
            self?.showSettings(for: model)
        }
        context.menuPreferencesObservation = model.$preferences
            .removeDuplicates { first, second in
                first.language == second.language && first.appearance.shortcutOverrides == second.appearance.shortcutOverrides
            }
            .sink { [weak self, weak model] _ in
                DispatchQueue.main.async {
                    guard let self, let model else { return }
                    for context in self.contexts.values {
                        context.settingsWindow?.title = self.settingsTitle(for: context.model)
                        if !model.isPrivate && context.model.isPrivate,
                           context.model.preferences.appearance.shortcutOverrides != model.preferences.appearance.shortcutOverrides {
                            context.model.preferences.appearance.shortcutOverrides = model.preferences.appearance.shortcutOverrides
                        } else {
                            context.model.objectWillChange.send()
                        }
                    }
                    self.installMenu()
                }
            }
        if !model.isPrivate {
            context.externalLinkSpaceObservation = model.$externalLinkSpaceRequest
                .compactMap { $0 }
                .receive(on: RunLoop.main)
                .sink { [weak self, weak context] request in
                    guard let self, let context, context.model.externalLinkSpaceRequest?.id == request.id else { return }
                    self.presentExternalLinkSpaceRequest(request, in: context)
                }
        }
        installMenu()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        context.restoreTask = Task { [weak model] in await model?.restore() }
        return context
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let accepted = urls.compactMap { AddressResolver().resolveExternal($0) }
        guard !accepted.isEmpty, !terminating else { return }
        guard didLaunch else { pendingLaunchURLs.append(contentsOf: accepted); return }
        let context = regularContext()
        context.model.openExternalURLs(accepted)
        context.window.makeKeyAndOrderFront(nil)
        application.activate(ignoringOtherApps: true)
    }

    private func presentExternalLinkSpaceRequest(_ request: BrowserModel.ExternalLinkSpaceRequest, in context: WindowContext) {
        let model = context.model
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = AerL10n.string(request.urls.count == 1
            ? "Open link in which space?" : "Open links in which space?")
        // Show hosts only; paths and queries can contain private data.
        let hosts = request.urls.prefix(3).compactMap { $0.host }.map { String($0.prefix(80)) }
        let summary = hosts.joined(separator: ", ") + (request.urls.count > 3 ? "…" : "")
        alert.informativeText = request.urls.count == 1 ? summary :
            AerL10n.format("%d links from other apps · %@", request.urls.count, summary)
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 25), pullsDown: false)
        picker.setAccessibilityLabel(AerL10n.string("Destination space"))
        let spaces = model.previewSpaces
        let names = spaces.map { $0.id == "default" && $0.name == "Личное" ? AerL10n.string("Personal") : $0.name }
        for (index, space) in spaces.enumerated() {
            let name = names[index]
            let title = names.filter { $0 == name }.count > 1 ? "\(name) (\(index + 1))" : name
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.representedObject = space.id
            picker.menu?.addItem(item)
        }
        picker.menu?.autoenablesItems = false
        if let selected = spaces.firstIndex(where: { $0.id == request.fallbackSpaceID }) { picker.selectItem(at: selected) }
        else if !spaces.isEmpty { picker.selectItem(at: 0) }
        alert.accessoryView = picker
        alert.addButton(withTitle: AerL10n.string("Open"))
        alert.addButton(withTitle: AerL10n.string("Don't Open")).keyEquivalent = "\u{1b}"
        alert.window.identifier = NSUserInterfaceItemIdentifier("aer-external-link-space-choice")
        alert.beginSheetModal(for: context.window) { [weak model] response in
            guard let model else { return }
            switch response {
            case .alertFirstButtonReturn:
                if let spaceID = picker.selectedItem?.representedObject as? String {
                    model.resolveExternalLinkSpaceRequest(request.id, spaceID: spaceID)
                }
            case .alertSecondButtonReturn:
                model.resolveExternalLinkSpaceRequest(request.id, spaceID: nil)
            default:
                break
            }
        }
    }

    func windowDidBecomeMain(_ notification: Notification) { installMenu() }

    private func settingsTitle(for model: BrowserModel) -> String {
        model.isPrivate ? AerL10n.string("Private Settings") : AerText.settings
    }

    private func showSettings(for model: BrowserModel) {
        guard !terminating, let context = contexts.values.first(where: { $0.model === model }) else { return }
        if usesSettingsTab && !model.isPrivate {
            model.showSettingsTab()
            return
        }
        if let existing = context.settingsWindow {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let settings = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 640),
                                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                backing: .buffered, defer: false)
        settings.styleMask.insert(.fullSizeContentView)
        settings.titlebarAppearsTransparent = true
        settings.titlebarSeparatorStyle = .none
        settings.isOpaque = false
        settings.backgroundColor = .clear
        settings.title = settingsTitle(for: model)
        settings.identifier = NSUserInterfaceItemIdentifier("aer-settings-window")
        settings.isReleasedWhenClosed = false
        settings.isRestorable = false
        settings.tabbingMode = .disallowed
        settings.contentMinSize = NSSize(width: 760, height: 540)
        settings.contentView = NSHostingView(rootView: makeSettingsView(for: context, embedded: false))
        settings.delegate = self
        context.settingsWindow = settings
        if model.isPrivate { settings.center() }
        else {
            settings.setFrameAutosaveName("AerSettingsWindow")
            if !settings.setFrameUsingName("AerSettingsWindow") { settings.center() }
        }
        settings.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func makeSettingsView(for context: WindowContext, embedded: Bool) -> SettingsRootView {
        let model = context.model
        return SettingsRootView(model: model, navigation: context.settingsNavigation, embedded: embedded,
            showDownloads: { [weak context, weak model] in
                guard let context, let model, !model.dataImportBusy else { return }
                if embedded { model.closeTab(BrowserModel.UtilityTab.settings.rawValue) }
                else { context.settingsWindow?.performClose(nil) }
                context.window.makeKeyAndOrderFront(nil)
                model.openDownloads()
            },
            showImport: { [weak context, weak model] in
                guard let context, let model, !model.isPrivate, !model.dataImportBusy else { return }
                if !embedded { context.settingsWindow?.performClose(nil) }
                context.window.makeKeyAndOrderFront(nil)
                model.showImport()
            }, checkForUpdates: { [weak self] in self?.checkForUpdatesFromMenu() })
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let owner = contexts.values.first(where: { $0.settingsWindow === sender }) {
            return !owner.model.dataImportBusy
        }
        guard let context = contexts[ObjectIdentifier(sender)] else { return true }
        guard !context.model.dataImportBusy else { return false }
        let identity = ObjectIdentifier(sender)
        guard !pendingWindowClose.contains(identity) else { return false }
        guard !context.model.isPrivate || context.model.downloads.activeCount > 0 || context.model.downloads.hasPendingTransfers else { return true }
        if context.model.isPrivate && context.model.downloads.activeCount > 0 {
            let alert = NSAlert()
            alert.messageText = AerL10n.string("Downloads are still running.")
            alert.informativeText = AerL10n.string("Closing this window cancels its unfinished downloads.")
            alert.addButton(withTitle: AerL10n.string("Keep Browsing"))
            alert.addButton(withTitle: AerL10n.string("Close Window"))
            guard alert.runModal() == .alertSecondButtonReturn else { return false }
        }
        pendingWindowClose.insert(identity)
        let downloads = context.model.downloads
        let closingModel = context.model
        let completed: () -> Void = { [weak self, weak sender, downloads, closingModel] in
            Task { @MainActor in
                _ = downloads
                await closingModel.prepareSessionForClosing()
                self?.pendingWindowClose.remove(identity)
                sender?.close()
            }
        }
        if context.model.isPrivate { downloads.cancelAll(completion: completed) }
        else { downloads.pauseAll(completion: completed) }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        if let owner = contexts.values.first(where: { $0.settingsWindow === closing }) {
            owner.settingsWindow = nil
            closing.contentView = nil
            closing.delegate = nil
            if !terminating { owner.window.makeKeyAndOrderFront(nil) }
            installMenu()
            return
        }
        guard let context = contexts.removeValue(forKey: ObjectIdentifier(closing)) else { return }
        if let settings = context.settingsWindow {
            context.settingsWindow = nil
            settings.delegate = nil
            settings.close()
            settings.contentView = nil
        }
        context.restoreTask?.cancel()
        context.menuPreferencesObservation?.cancel()
        context.externalLinkSpaceObservation?.cancel()
        context.model.shutdown()
        closing.contentView = nil
        closing.delegate = nil
        pendingWindowClose.remove(ObjectIdentifier(closing))
        if window === closing {
            lastRegularQuitPreference = context.model.preferences.confirmBeforeQuitting
            window = nil
            model = nil
        }
        if context.model.isPrivate && !contexts.values.contains(where: { $0.model.isPrivate }) {
            let endedSession = privateWebsiteDataStore
            privateWebsiteDataStore = nil
            endedSession?.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                                     modifiedSince: .distantPast, completionHandler: {})
        }
        installMenu()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private var hasActivePrivateDownloads: Bool {
        contexts.values.contains { $0.model.isPrivate && $0.model.downloads.activeCount > 0 }
    }

    private func confirmPrivateDownloadsForQuit() -> Bool {
        guard hasActivePrivateDownloads else { return true }
        let alert = NSAlert()
        alert.messageText = AerL10n.string("Downloads are still running.")
        alert.informativeText = AerL10n.string("Private downloads will be cancelled. Other downloads will be paused.")
        alert.addButton(withTitle: AerL10n.string("Keep Browsing"))
        alert.addButton(withTitle: AerL10n.string("Quit"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    @objc private func quitFromMenu() {
        guard !terminating, !quitConfirmationPresented else { return }
        let requiresConfirmation = model?.preferences.confirmBeforeQuitting ?? lastRegularQuitPreference
        // The termination delegate already asks for confirmation if private downloads would be cancelled.
        if requiresConfirmation && !hasActivePrivateDownloads {
            quitConfirmationPresented = true
            let alert = NSAlert()
            alert.messageText = AerL10n.string("Quit aer.?")
            alert.addButton(withTitle: AerL10n.string("Cancel"))
            alert.addButton(withTitle: AerL10n.string("Quit"))
            let response = alert.runModal()
            quitConfirmationPresented = false
            guard response == .alertSecondButtonReturn else { return }
        }
        NSApp.terminate(nil)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if readyToTerminate { return .terminateNow }
        if terminating { return updater.didLaunchReplacement ? .terminateCancel : .terminateLater }
        guard !updater.isReplacing, confirmPrivateDownloadsForQuit() else { return .terminateCancel }
        prepareToTerminate { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    private func restartAfterUpdate() {
        // AppKit runs a modal loop for .terminateLater. Complete asynchronous cleanup first.
        prepareToTerminate { [self] in
            readyToTerminate = true
            NSApp.terminate(nil)
        }
    }

    private func prepareToTerminate(completion: @escaping @MainActor () -> Void) {
        let open = Array(contexts.values)
        terminating = true
        let finishingUpdate = updater.cancelForQuit()
        let cancellation = DispatchGroup()
        for context in open {
            cancellation.enter()
            if context.model.isPrivate { context.model.downloads.cancelAll { cancellation.leave() } }
            else { context.model.downloads.pauseAll { cancellation.leave() } }
        }
        cancellation.notify(queue: .main) { [self] in Task { @MainActor in
            await finishingUpdate?.value
            await withTaskGroup(of: Void.self) { group in
                for context in open { group.addTask { await context.model.prepareSessionForClosing() } }
            }
            let flushing = DispatchGroup()
            var uniqueStores: [ObjectIdentifier: CoreStore] = [:]
            if let store { uniqueStores[ObjectIdentifier(store)] = store }
            for context in open {
                context.restoreTask?.cancel()
                context.model.shutdown()
                uniqueStores[ObjectIdentifier(context.store)] = context.store
            }
            for store in uniqueStores.values {
                flushing.enter(); store.flush { flushing.leave() }
            }
            flushing.notify(queue: .main) { completion() }
        } }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard didLaunch else { return true }
        (activeContext ?? regularContext()).window.makeKeyAndOrderFront(nil)
        return true
    }

    private func installMenu() {
        let main = NSMenu()
        func section(_ title: String) -> NSMenu {
            let item = NSMenuItem(title: AerL10n.string(title), action: nil, keyEquivalent: "")
            let menu = NSMenu(title: AerL10n.string(title)); item.submenu = menu; main.addItem(item)
            return menu
        }
        let overrides = (model ?? activeModel)?.preferences.appearance.shortcutOverrides
        func item(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String = "",
                  modifiers: NSEvent.ModifierFlags = .command, target: AnyObject? = nil, shortcutID: String? = nil) {
            let binding = shortcutID.flatMap { AerKeyboardShortcuts.bindings(for: $0, overrides: overrides).first }
            let menuKey = binding?.requiresOverviewWindowHandling == true ? "" : binding?.menuKey ?? key
            let entry = NSMenuItem(title: AerL10n.string(title), action: action, keyEquivalent: menuKey)
            entry.keyEquivalentModifierMask = binding?.modifiers ?? modifiers
            entry.target = target ?? self
            menu.addItem(entry)
        }
        let appMenu = section("aer.")
        item(appMenu, "About aer.", #selector(showAboutAer))
        item(appMenu, "Check for Updates…", #selector(checkForUpdatesFromMenu))
        item(appMenu, "Settings…", #selector(settings), shortcutID: "settings")
        appMenu.addItem(.separator())
        item(appMenu, "Hide aer.", #selector(NSApplication.hide(_:)), "h", target: NSApp)
        item(appMenu, "Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", modifiers: [.command, .option], target: NSApp)
        appMenu.addItem(.separator())
        item(appMenu, "Quit aer.", #selector(quitFromMenu), "q")
        let file = section("File")
        item(file, "Regular Window", #selector(showRegularWindow), shortcutID: "regular-window")
        item(file, "New Private Window", #selector(newPrivateWindow), shortcutID: "new-private-window")
        item(file, AerText.newPage, #selector(newPage), shortcutID: "new-page")
        item(file, "Create Space…", #selector(createSpace))
        item(file, AerText.closePage, #selector(closePage), shortcutID: "close-page")
        item(file, "Reopen Closed Tab", #selector(reopenClosedPage), shortcutID: "reopen-page")
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_SAVED_TAB_SETS_TESTING
        item(file, "Saved Tab Sets…", #selector(showSavedTabSets))
        #endif
        file.addItem(.separator())
        item(file, "Print…", #selector(printPage), shortcutID: "print-page")
        item(file, "Downloads", #selector(downloads), shortcutID: "downloads")
        let edit = section("Edit")
        for (title, action, key) in [("Undo", "undo:", "z"), ("Cut", "cut:", "x"),
                                     ("Copy", "copy:", "c"), ("Paste", "paste:", "v"),
                                     ("Select All", "selectAll:", "a")] {
            let entry = NSMenuItem(title: AerL10n.string(title), action: Selector(action), keyEquivalent: key)
            entry.target = nil; edit.addItem(entry)
        }
        edit.addItem(.separator())
        item(edit, "Find on Page", #selector(findInPage), shortcutID: "find-page")
        item(edit, "Next match", #selector(findNext), shortcutID: "find-next")
        item(edit, "Previous match", #selector(findPrevious), shortcutID: "find-previous")
        let view = section("View")
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
        item(view, "Tab Overview", #selector(tabOverview), shortcutID: AerKeyboardShortcuts.tabOverviewID)
        view.addItem(.separator())
        #endif
        item(view, "Zoom In", #selector(zoomIn), shortcutID: "zoom-in")
        for binding in AerKeyboardShortcuts.bindings(for: "zoom-in", overrides: overrides).dropFirst() {
            let alias = NSMenuItem(title: AerL10n.string("Zoom In"), action: #selector(zoomIn), keyEquivalent: binding.menuKey)
            alias.target = self
            alias.keyEquivalentModifierMask = binding.modifiers
            alias.isHidden = true
            alias.allowsKeyEquivalentWhenHidden = true
            view.addItem(alias)
        }
        item(view, "Zoom Out", #selector(zoomOut), shortcutID: "zoom-out")
        item(view, "Default page zoom", #selector(resetZoom), shortcutID: "zoom-reset")
        let navigation = section("Navigate")
        item(navigation, AerText.search, #selector(search), shortcutID: "search")
        item(navigation, AerText.tabs, #selector(tabs), shortcutID: "tabs")
        navigation.addItem(.separator())
        item(navigation, "Next Tab", #selector(nextPage), shortcutID: "next-page")
        item(navigation, "Previous Tab", #selector(previousPage), shortcutID: "previous-page")
        let numberedTabs = NSMenu(title: AerL10n.string("Go to Tab"))
        let numberedEntry = NSMenuItem(title: numberedTabs.title, action: nil, keyEquivalent: "")
        numberedEntry.submenu = numberedTabs
        navigation.addItem(numberedEntry)
        for number in 1...9 {
            let title = number == 9 ? AerL10n.string("Select Last Tab") : AerL10n.format("Select Tab %d", number)
            let entry = NSMenuItem(title: title, action: #selector(selectNumberedPage(_:)), keyEquivalent: String(number))
            entry.keyEquivalentModifierMask = .command
            entry.target = self
            entry.tag = number
            numberedTabs.addItem(entry)
        }
        navigation.addItem(.separator())
        item(navigation, AerText.back, #selector(back), shortcutID: "back")
        item(navigation, AerText.forward, #selector(forward), shortcutID: "forward")
        item(navigation, "Reload Page", #selector(reload), shortcutID: "reload")
        let library = section("History")
        item(library, "Show History", #selector(history), shortcutID: "history")
        let windowMenu = section("Window")
        item(windowMenu, "Minimize", #selector(minimizeWindow), "m")
        item(windowMenu, "Enter Full Screen", #selector(toggleFullScreen), "f", modifiers: [.command, .control])
        NSApp.windowsMenu = windowMenu
        NSApp.mainMenu = main
    }

    @objc private func newPage() { browsingModel?.newPage() }
    @objc private func createSpace() { browsingModel?.openSpaceCreator() }
    #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_SAVED_TAB_SETS_TESTING
    @objc private func showSavedTabSets() {
        guard let model = browsingModel, let window = activeContext?.window else { return }
        SavedTabSetsSheet.present(for: model, in: window)
    }
    #endif
    @objc private func closePage() {
        if let settings = focusedSettingsContext?.settingsWindow { settings.performClose(nil); return }
        guard let context = activeContext else { return }
        if context.model.linkPeekURL != nil { context.model.linkPeekURL = nil; return }
        if context.model.isUtilityTabSelected { context.model.closeTab(context.model.selectedTabID); return }
        if context.model.isPrivate && context.model.topLevelPages.count == 1 { context.window.performClose(nil) }
        else { context.model.closeTab(context.model.activeTabID) }
    }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(checkForUpdatesFromMenu) { return didLaunch && !terminating && !updater.isBusy }
        if menuItem.action == #selector(createSpace) { return browsingModel?.canOpenSpaceCreator ?? false }
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_SAVED_TAB_SETS_TESTING
        if menuItem.action == #selector(showSavedTabSets) {
            return !terminating && (browsingModel?.canManageSavedTabSets ?? false) && activeContext?.window.attachedSheet == nil
        }
        #endif
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
        if menuItem.action == #selector(tabOverview) { return browsingModel?.canOpenTabOverview ?? false }
        #endif
        let browserActions = [#selector(newPage), #selector(search), #selector(tabs), #selector(back),
                              #selector(forward), #selector(reload), #selector(history), #selector(downloads),
                              #selector(reopenClosedPage), #selector(nextPage), #selector(previousPage),
                              #selector(selectNumberedPage(_:)), #selector(zoomIn), #selector(zoomOut), #selector(resetZoom)]
            + [#selector(findInPage), #selector(findNext), #selector(findPrevious), #selector(printPage)]
        if focusedSettingsContext != nil, let action = menuItem.action, browserActions.contains(action) { return false }
        if activeModel?.isUtilityTabSelected == true,
           [#selector(back), #selector(forward), #selector(reload)].contains(menuItem.action) { return false }
        if menuItem.action == #selector(nextPage) || menuItem.action == #selector(previousPage) {
            return activeModel?.canSwitchPages ?? false
        }
        if menuItem.action == #selector(selectNumberedPage(_:)) {
            guard let model = activeModel, model.canSwitchPages else { return false }
            return menuItem.tag == 9 || ((1...8).contains(menuItem.tag) && menuItem.tag <= model.selectableTabCount)
        }
        if menuItem.action == #selector(history) { return activeModel?.isPrivate == false }
        if menuItem.action == #selector(reopenClosedPage) { return activeModel?.canReopenClosedPage ?? false }
        if menuItem.action == #selector(zoomIn) { return activeModel?.canZoomIn ?? false }
        if menuItem.action == #selector(zoomOut) { return activeModel?.canZoomOut ?? false }
        if menuItem.action == #selector(resetZoom) {
            if let model = activeModel { menuItem.title = model.resetPageZoomTitle }
            return activeModel?.canZoomPage ?? false
        }
        if menuItem.action == #selector(downloads) {
            guard let model = activeModel else { return false }
            return !model.welcomePresented && !model.preparingWelcome && !model.dataImportBusy
        }
        if menuItem.action == #selector(findInPage) || menuItem.action == #selector(printPage) {
            return activeModel?.canUsePageTools ?? false
        }
        if menuItem.action == #selector(findNext) || menuItem.action == #selector(findPrevious) {
            guard let model = activeModel else { return false }
            return model.canUsePageTools && model.pageFind.presented && !model.pageFind.query.isEmpty
        }
        return true
    }

    @objc private func reopenClosedPage() { browsingModel?.reopenClosedPage() }
    @objc private func nextPage() { browsingModel?.selectAdjacentPage(1) }
    @objc private func previousPage() { browsingModel?.selectAdjacentPage(-1) }
    @objc private func selectNumberedPage(_ sender: NSMenuItem) { browsingModel?.selectNumberedPage(sender.tag) }
    @objc private func downloads() { browsingModel?.openDownloads() }
    @objc private func search() { browsingModel?.openSearch() }
    @objc private func tabs() { browsingModel?.toggleTabs() }
    #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_TAB_OVERVIEW_TESTING
    @objc private func tabOverview() { browsingModel?.toggleTabOverview() }
    #endif
    @objc private func back() { browsingModel?.goBack() }
    @objc private func forward() { browsingModel?.goForward() }
    @objc private func reload() { browsingModel?.reloadOrStop() }
    @objc private func zoomIn() { browsingModel?.zoomIn() }
    @objc private func zoomOut() { browsingModel?.zoomOut() }
    @objc private func resetZoom() { browsingModel?.resetZoom() }
    @objc private func findInPage() { browsingModel?.findInPage() }
    @objc private func findNext() { browsingModel?.findNext() }
    @objc private func findPrevious() { browsingModel?.findNext(backwards: true) }
    @objc private func printPage() { browsingModel?.printPage() }
    @objc private func minimizeWindow() { (NSApp.keyWindow?.sheetParent ?? NSApp.keyWindow)?.performMiniaturize(nil) }
    @objc private func toggleFullScreen() { (NSApp.keyWindow?.sheetParent ?? NSApp.keyWindow)?.toggleFullScreen(nil) }
    @objc private func showAboutAer() {
        guard !terminating else { return }
        let context = activeContext ?? regularContext()
        guard !context.model.dataImportBusy else { return }
        context.settingsNavigation.selection = .about
        showSettings(for: context.model)
    }

    @objc private func settings() { activeModel?.openSettings() }
    @objc private func history() { guard let model = browsingModel, !model.isPrivate, !model.welcomePresented, !model.preparingWelcome, !model.dataImportBusy else { return }; model.dismissSearch(); model.panel = .history }
}
