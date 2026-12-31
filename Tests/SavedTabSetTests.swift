import AppKit
import Network
import WebKit

@main enum SavedTabSetTests {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do { try await run(); print("PASS: save, reopen, restore, remove, scope and protected local storage"); app.terminate(nil) }
            catch { reportTestFailure(error) }
        }
        app.run()
    }

    @MainActor private static func run() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("aer-tab-sets-" + UUID().uuidString)
        let database = dir.appendingPathComponent("profile.sqlite3")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CoreStore(databaseURL: database, protectsProfile: true)
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let sink = try NWListener(using: parameters, on: .any)
        sink.newConnectionHandler = { $0.cancel() }
        sink.start(queue: .main)
        defer { sink.cancel() }
        for _ in 0..<30 where sink.port == nil { try await Task.sleep(for: .milliseconds(50)) }
        guard let port = sink.port else { throw TestFailure(description: "Offline test proxy didn't start") }
        func isolatedWebKit() -> WKWebsiteDataStore {
            let store = WKWebsiteDataStore.nonPersistent()
            var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: port))
            proxy.allowFailover = false
            store.proxyConfigurations = [proxy]
            return store
        }
        let model = BrowserModel(store: store, websiteDataStore: isolatedWebKit())
        await model.restore()
        try require(model.canManageSavedTabSets && model.savableTabSetCount == 0)
        func add(_ model: BrowserModel, _ url: String, _ title: String) -> String {
            model.newPage()
            guard let idx = model.pages.firstIndex(where: { $0.id == model.activeID }) else { return "" }
            model.pages[idx].url = url
            model.pages[idx].title = title
            return model.activeID
        }
        model.previewCreateSpace(name: "Reading", symbol: "", color: 0)
        let reading = model.previewSpaceID
        _ = add(model, "https://not-from-this-space.invalid/", "Other Space")
        model.previewSwitchSpace("default")
        let first = add(model, "https://example.invalid/first?q=book#p1", "First")
        _ = add(model, "file:///tmp/local.pdf", "Local file")
        _ = add(model, "https://user:password@example.invalid/", "Credentials")
        let second = add(model, "http://example.invalid/second", "Second")
        try require(!first.isEmpty && !second.isEmpty && model.savableTabSetCount == 2)
        let initialIDs = model.pages.map(\.id)
        try model.saveTabSet(named: "  Research  ")
        let groups = try model.savedTabSets()
        try require(groups.count == 1 && groups.first?.name == "Research" && groups.first?.tabs.map(\.title) == ["First", "Second"])
        try require(model.pages.map(\.id) == initialIDs && model.activeID == second, "Saving must not change the current tabs")
        guard let set = groups.first else { throw TestFailure(description: "Set missing") }

        let privateModel = BrowserModel(store: store, websiteDataStore: isolatedWebKit(), isPrivate: true)
        await privateModel.restore()
        _ = add(privateModel, "https://secret.invalid/", "Secret")
        try require(!privateModel.canManageSavedTabSets && privateModel.savableTabSetCount == 0)
        try require(try privateModel.savedTabSets().isEmpty)
        try require(try privateModel.restoreTabSet(set.id) == false)
        try require(try privateModel.deleteTabSet(set.id) == false)
        do {
            try privateModel.saveTabSet(named: "Secret")
            throw TestFailure(description: "Private window was able to save")
        } catch SavedTabSetError.unavailable {}
        privateModel.shutdown()

        let filename = database.appendingPathExtension("tab-sets.json")
        let permissions = (try FileManager.default.attributesOfItem(atPath: filename.path)[.posixPermissions] as? NSNumber)?.intValue
        try require(permissions == 0o600)
        let raw = try String(contentsOf: filename, encoding: .utf8)
        try require(!raw.contains("secret.invalid") && !raw.contains("not-from-this-space") && !raw.contains("password"))

        model.closeTab(first)
        model.closeTab(second)
        await model.prepareSessionForClosing()
        model.shutdown()
        let reopened = BrowserModel(store: CoreStore(databaseURL: database, protectsProfile: true), websiteDataStore: isolatedWebKit())
        await reopened.restore()
        let newer = add(reopened, "https://example.invalid/keep", "Keep")
        reopened.previewSwitchSpace(reading)
        let before = Set(reopened.pages.map(\.id))
        try require(try reopened.savedTabSets().first?.id == set.id)
        try require(try reopened.restoreTabSet(set.id))
        let inserted = reopened.topLevelPages.filter { !before.contains($0.id) }
        try require(inserted.map(\.url) == ["https://example.invalid/first?q=book#p1", "http://example.invalid/second"])
        try require(reopened.previewSpaceID == reading && before.isSubset(of: Set(reopened.pages.map(\.id))))
        try require(reopened.pages.contains { $0.id == newer })
        try require(reopened.activeID == inserted.last?.id)
        try require(try reopened.savedTabSets().count == 1, "Restore must keep the saved set")
        try require(try reopened.deleteTabSet(set.id))
        try require(try reopened.savedTabSets().isEmpty)
        try require(inserted.allSatisfy { tab in reopened.pages.contains { $0.id == tab.id } })
        let parent = NSWindow(contentRect: NSRect(x: 25, y: 40, width: 650, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        parent.alphaValue = 0.06
        parent.ignoresMouseEvents = true
        parent.orderBack(nil)
        defer { parent.orderOut(nil) }
        SavedTabSetsSheet.present(for: privateModel, in: parent)
        try require(privateModel.panel == nil && parent.attachedSheet == nil, "Private model must not present saved sets")
        let toolbar = AerToolbarMenuButton()
        parent.contentView = toolbar
        toolbar.savedTabSets = { window in SavedTabSetsSheet.present(for: reopened, in: window) }
        toolbar.isPrivate = true
        toolbar.refreshLocalizedLabels()
        let items = toolbar.menu?.items ?? []
        guard let entry = items.first(where: { $0.title == AerL10n.string("Saved Tab Sets…") }),
              let index = items.firstIndex(of: entry), index > 0,
              let action = entry.action else { throw TestFailure(description: "Saved tab sets missing from toolbar menu") }
        try require(entry.isHidden && !entry.isEnabled, "Private toolbar must not expose saved sets")
        _ = NSApp.sendAction(action, to: entry.target, from: entry)
        try await Task.sleep(for: .milliseconds(50))
        try require(reopened.panel == nil && parent.attachedSheet == nil, "Private toolbar action must not open saved sets")
        toolbar.isPrivate = false
        toolbar.refreshLocalizedLabels()
        try require(!entry.isHidden && entry.isEnabled)
        try require(items[index - 1].title == AerL10n.string("Reopen Closed Tab"))
        reopened.searchExpanded = true
        _ = NSApp.sendAction(action, to: entry.target, from: entry)
        for _ in 0..<20 where reopened.panel == nil { try await Task.sleep(for: .milliseconds(25)) }
        try require(reopened.panel == .savedTabSets && parent.attachedSheet == nil && !reopened.searchExpanded,
                    "Saved sets must replace search with an in-window panel without dimming the browser")
        reopened.panel = nil
        reopened.shutdown()
    }
}
