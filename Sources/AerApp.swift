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
        let delegate = AerAppDelegate(store: store, websiteDataStore: .nonPersistent(), automaticallyShowWelcome: firstRun,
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

@MainActor private final class BrowserWindow: NSWindow {
    weak var tabModel: BrowserModel?
    /// Height of aer's toolbar; the window buttons sit on its centre line.
    static let toolbarHeight: CGFloat = 56
    private var buttonObservers: [NSObjectProtocol] = []

    /// Moves the close, minimise and zoom buttons onto the toolbar's centre
    /// line, as in Safari, with the same inset from the left edge as from
    /// the top. AppKit puts them back on resize, full screen and key changes,
    /// so this runs after each of those.
    func alignWindowButtons() {
        guard !styleMask.contains(.fullScreen),
              let close = standardWindowButton(.closeButton),
              let titlebar = close.superview, let container = titlebar.superview else { return }
        let height = Self.toolbarHeight
        let containerFrame = NSRect(x: container.frame.minX, y: frame.height - height,
                                    width: container.frame.width, height: height)
        if container.frame != containerFrame { container.frame = containerFrame }
        if titlebar.frame != container.bounds { titlebar.frame = container.bounds }
        let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap(standardWindowButton)
        guard buttons.count == 3 else { return }
        // Keep the system's spacing; only the first button's place changes.
        let step = buttons[1].frame.minX - buttons[0].frame.minX
        let inset = ((height - close.frame.height) / 2).rounded()
        for (index, button) in buttons.enumerated() {
            let origin = NSPoint(x: inset + CGFloat(index) * step, y: inset)
            if button.frame.origin != origin { button.setFrameOrigin(origin) }
        }
    }

    func watchWindowButtons() {
        guard buttonObservers.isEmpty else { return }
        let names: [Notification.Name] = [
            NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification,
            NSWindow.didExitFullScreenNotification, NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification, NSWindow.didChangeScreenNotification
        ]
        buttonObservers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: self, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.alignWindowButtons() }
            }
        }
        alignWindowButtons()
        DispatchQueue.main.async { [weak self] in self?.alignWindowButtons() }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if switchSpace(for: event) { return true }
        if cycleTabs(for: event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .flagsChanged { updateTabNumberModifier(event.modifierFlags) }
        if cycleTabs(for: event) { return }
        super.sendEvent(event)
    }

    override func becomeKey() {
        super.becomeKey()
        updateTabNumberModifier(NSEvent.modifierFlags)
    }

    override func resignKey() {
        super.resignKey()
        if tabModel?.commandKeyDown == true { tabModel?.commandKeyDown = false }
    }

    private func updateTabNumberModifier(_ flags: NSEvent.ModifierFlags) {
        let down = isKeyWindow && flags.intersection([.command, .control, .option, .shift]) == .command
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
        window.watchWindowButtons()
        if model.isPrivate || !window.setFrameUsingName("AerMainWindow") { window.center() }
        window.delegate = self
        contexts[ObjectIdentifier(window)] = context
        model.onNewPrivateWindow = { [weak self] in self?.newPrivateWindow() }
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
            },
            createSpace: { [weak context] in
                guard let context, context.model.canOpenSpaceCreator else { return }
                if embedded { context.model.closeTab(BrowserModel.UtilityTab.settings.rawValue) }
                else { context.settingsWindow?.performClose(nil) }
                context.window.makeKeyAndOrderFront(nil)
                context.model.openSpaceCreator()
            })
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
            let entry = NSMenuItem(title: AerL10n.string(title), action: action, keyEquivalent: binding?.menuKey ?? key)
            entry.keyEquivalentModifierMask = binding?.modifiers ?? modifiers
            entry.target = target ?? self
            menu.addItem(entry)
        }
        let appMenu = section("aer.")
        item(appMenu, "About aer.", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), target: NSApp)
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
        view.addItem(.separator())
        item(view, "Picture in Picture", #selector(pictureInPicture), "p", modifiers: [.command, .option])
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
    @objc private func closePage() {
        if let settings = focusedSettingsContext?.settingsWindow { settings.performClose(nil); return }
        guard let context = activeContext else { return }
        if context.model.isUtilityTabSelected { context.model.closeTab(context.model.selectedTabID); return }
        if context.model.isPrivate && context.model.topLevelPages.count == 1 { context.window.performClose(nil) }
        else { context.model.closeTab(context.model.activeTabID) }
    }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(checkForUpdatesFromMenu) { return didLaunch && !terminating && !updater.isBusy }
        if menuItem.action == #selector(createSpace) { return browsingModel?.canOpenSpaceCreator ?? false }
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
    @objc private func tabs() { browsingModel?.toggleTabOverview() }
    @objc private func back() { browsingModel?.goBack() }
    @objc private func forward() { browsingModel?.goForward() }
    @objc private func reload() { browsingModel?.reloadOrStop() }
    @objc private func zoomIn() { browsingModel?.zoomIn() }
    @objc private func pictureInPicture() { browsingModel?.togglePictureInPicture() }
    @objc private func zoomOut() { browsingModel?.zoomOut() }
    @objc private func resetZoom() { browsingModel?.resetZoom() }
    @objc private func findInPage() { browsingModel?.findInPage() }
    @objc private func findNext() { browsingModel?.findNext() }
    @objc private func findPrevious() { browsingModel?.findNext(backwards: true) }
    @objc private func printPage() { browsingModel?.printPage() }
    @objc private func minimizeWindow() { (NSApp.keyWindow?.sheetParent ?? NSApp.keyWindow)?.performMiniaturize(nil) }
    @objc private func toggleFullScreen() { (NSApp.keyWindow?.sheetParent ?? NSApp.keyWindow)?.toggleFullScreen(nil) }
    @objc private func settings() { activeModel?.openSettings() }
    @objc private func history() { guard let model = browsingModel, !model.isPrivate, !model.welcomePresented, !model.preparingWelcome, !model.dataImportBusy else { return }; model.dismissSearch(); model.panel = .history }
}
