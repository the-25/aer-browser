import AppKit
import WebKit

/// Real, unaltered Web Store packages in an isolated profile. No owner data,
/// extension network transactions, login or live browser tabs are required.
@main enum StoreSidePanelTests {
    @MainActor static func main() async {
        do {
            guard #available(macOS 15.4, *) else { return }
            setbuf(stdout,nil)
            _ = NSApplication.shared
            NSApp.setActivationPolicy(.prohibited)
            let dir = URL(fileURLWithPath:CommandLine.arguments[1])
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("aer-panels-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at:root) }
            let library = ExtensionLibrary(root:root,dataStore:.nonPersistent())
            defer { library.shutdown() }
            await library.restore()
            let calculator = "hfieifdhjogpediklbojgepkigcmdjok"
            let notes = "dfomacgelndijgnknfkglcjlhleegpnf"
            let remote = "ldgfbffkinooeloadekpmfoklnobpien"
            for id in [remote,"kihpgpdklbfggnfohdhhamnphlifielf",calculator,notes] {
                let bytes = try Data(contentsOf:dir.appendingPathComponent(id+".crx"))
                let allowed = id == calculator || id == notes || id == remote
                var reviewed = false
                do {
                    let result = try await library.install(id:id,fetch:{_ in bytes},isCurrent:{true}) { item in
                        reviewed = item.sites.isEmpty && item.permissions == ["storage"] && (item.panelService != nil) == (id == remote)
                        return false
                    }
                    try require(!result && allowed && reviewed)
                } catch ExtensionLimit.panel {
                    try require(!allowed && !reviewed,"A storage-only signed panel was rejected: " + id)
                    print("PASS: deny additional tab/site permissions",id.prefix(5))
                    continue
                }
                try require(library.items.isEmpty && library.controller.extensionContexts.isEmpty)
                if id == remote {
                    print("PASS: canceled account panel before any code or connection")
                    continue
                }
                let added = try await library.install(id:id,fetch:{_ in bytes},isCurrent:{true}) { item in
                    item.sites.isEmpty && item.permissions == ["storage"] && item.hasAction && !item.hasPopup
                }
                try require(added && library.items.first?.enabled == true && library.controller.extensionContexts.isEmpty)
                print("Reviewed",id.prefix(5))
                let win = NSWindow(contentRect:.init(x:-6500,y:-5500,width:380,height:540),
                                   styleMask:.borderless,backing:.buffered,defer:false)
                let anchor = NSView(frame:.init(x:0,y:0,width:380,height:540))
                win.contentView = anchor
                win.orderBack(nil)
                defer { win.orderOut(nil) }
                try require(library.activePanel == nil)
                @MainActor func open() async throws -> StoreSidePanel {
                    try library.showAction(id:id,from:anchor)
                    guard let panel = library.activePanel else { throw TestFailure(description:"Panel missing") }
                    panel.page.frame = anchor.bounds
                    anchor.addSubview(panel.page)
                    let cfg = panel.page.configuration
                    try require(cfg.webExtensionController !== library.controller)
                    try require(!cfg.websiteDataStore.isPersistent && library.controller.extensionContexts.isEmpty)
                    guard let ctx = cfg.webExtensionController?.extensionContexts.first else {
                        throw TestFailure(description:"Missing isolated extension context")
                    }
                    try require(!ctx.hasAccessToPrivateData && ctx.currentPermissionMatchPatterns.isEmpty &&
                                ctx.currentPermissions == [.storage] && !ctx.hasAccessToAllHosts)
                    try require(panel.accepts(panel.target) && !panel.accepts(URL(string:"https://example.org")) &&
                                !panel.accepts(panel.target.deletingLastPathComponent().appendingPathComponent("other.html")))
                    for _ in 0..<40 {
                        try await Task.sleep(for:.milliseconds(100))
                        if panel.page.url == panel.target && !panel.page.isLoading { break }
                    }
                    try await Task.sleep(for:.milliseconds(500))
                    print("Page loaded",panel.page.url == panel.target,"failed",panel.failed,"context",ctx.errors.map { ($0 as NSError).code })
                    try require(!panel.failed && panel.page.url == panel.target)
                    return panel
                }
                let active = try await open()
                if id == calculator {
                    let result = try await active.page.evaluateJavaScript("""
                        (() => {
                          const field=document.getElementById('expression');
                          field.value = '6*7';
                          field.dispatchEvent(new Event('input', {bubbles:true}));
                          return document.getElementById('preview').textContent;
                        })()
                        """)
                    print("Synthetic calculation:",result as Any)
                    try require((result as? String)?.contains("42") == true)
                } else {
                    let saved = try await active.page.callAsyncJavaScript("""
                        document.getElementById('addBtn').click();
                        document.getElementById('noteTitleInput').value = 'aer fixture';
                        document.getElementById('noteContentInput').value = 'synthetic';
                        document.getElementById('saveNoteBtn').click();
                        await new Promise(resolve=>setTimeout(resolve,500));
                        return document.body.innerText.includes('aer fixture');
                        """,arguments:[:],in:nil,contentWorld:.page)
                    print("Synthetic note saved",saved as Any)
                    try require(saved as? Bool == true)
                }
                try library.showAction(id:id,from:anchor)
                try require(active.closed && library.activePanel == nil && !active.accepts(active.target))
                let again = try await open()
                if id == notes {
                    let restored = try await again.page.evaluateJavaScript("document.body.innerText.includes('aer fixture')")
                    print("Restored on reopen",restored as Any)
                    try require(restored as? Bool == true)
                }
                try library.setEnabled(false,id:id)
                try require(again.closed && library.activePanel == nil)
                try require(again.page.configuration.webExtensionController?.extensionContexts.isEmpty == true)
                do {
                    try library.showAction(id:id,from:anchor)
                    throw TestFailure(description:"Disabled panel started")
                } catch ExtensionLimit.panel {}
                try library.setEnabled(true,id:id)
                let last = try await open()
                try library.remove(id:id)
                try require(last.closed && library.activePanel == nil && library.items.isEmpty)
                try require(last.page.configuration.webExtensionController?.extensionContexts.isEmpty == true)
                print("PASS: explicit native panel action, scope, close, disable, removal",id.prefix(5))
            }
        } catch { reportTestFailure(error) }
    }
}
