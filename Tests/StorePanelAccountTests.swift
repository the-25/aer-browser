import AppKit
import WebKit

/// Opt-in, real unauthenticated HTTPS integration. Only the genuine signed
/// store package and a fresh throwaway profile. Never enter or inspect secrets.
private final class AccountFixtureDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication) -> Bool { false }
}
@main enum StorePanelAccountTests {
    @MainActor static func main() {
        // Sheets require the real NSApplication event loop. A command-line
        // async main can return early while a replacement sheet is opening.
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let observer = NotificationCenter.default.addObserver(forName:NSApplication.didFinishLaunchingNotification,object:nil,queue:.main) { _ in
            Task { @MainActor in await run(); Darwin.exit(EXIT_SUCCESS) }
        }
        withExtendedLifetime(observer) { app.run() }
    }

    @MainActor static func run() async {
        do {
            guard #available(macOS 15.4, *) else { return }
            setbuf(stdout,nil)
            _ = NSApplication.shared
            NSApp.setActivationPolicy(.prohibited)
            let keeper = AccountFixtureDelegate()
            NSApp.delegate = keeper
            defer { withExtendedLifetime(keeper) {} }
            let dir = URL(fileURLWithPath:CommandLine.arguments[1])
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("aer-panel-account-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at:root) }
            let webStore = WKWebsiteDataStore.nonPersistent()
            let library = ExtensionLibrary(root:root,dataStore:webStore)
            defer { library.shutdown() }
            await library.restore()
            let id = "ldgfbffkinooeloadekpmfoklnobpien"
            let bytes = try Data(contentsOf:dir.appendingPathComponent(id+".crx"))
            let approved = try await library.install(id:id,fetch:{_ in bytes},isCurrent:{true}) { item in
                item.permissions == ["storage"] && item.sites.isEmpty && !item.hasPopup && item.hasAction &&
                    item.panelPath == "sidepanel.html" && !item.hasCommands && item.optionalDenied
            }
            try require(approved && library.items.count == 1 && library.controller.extensionContexts.isEmpty)
            let window = NSWindow(contentRect:.init(x:-7300,y:-7100,width:940,height:690),
                                  styleMask:.borderless,backing:.buffered,defer:false)
            let anchor = NSView(frame:.init(x:0,y:0,width:940,height:690))
            window.contentView = anchor
            window.orderBack(nil)
            defer { window.orderOut(nil) }
            try library.showAction(id:id,from:anchor)
            guard let panel = library.activePanel else { throw TestFailure(description:"Missing signed panel") }
            panel.page.frame = .init(x:550,y:0,width:380,height:680)
            anchor.addSubview(panel.page)
            let cfg = panel.page.configuration
            guard let ctx = cfg.webExtensionController?.extensionContexts.first else {
                throw TestFailure(description:"No dedicated extension context")
            }
            try require(cfg.webExtensionController !== library.controller && cfg.websiteDataStore !== webStore)
            try require(!cfg.websiteDataStore.isPersistent && !ctx.hasAccessToPrivateData &&
                        ctx.currentPermissions == [.storage] && ctx.currentPermissionMatchPatterns.isEmpty &&
                        !ctx.hasAccessToAllHosts && !ctx.hasAccessToAllURLs && library.controller.extensionContexts.isEmpty)
            try require(ctx.uniqueIdentifier == id && panel.target.absoluteString == "chrome-extension://" + id + "/sidepanel.html")
            var ready = false
            for _ in 0..<60 {
                try await Task.sleep(for:.milliseconds(250))
                if panel.page.isLoading || panel.page.url == nil { continue }
                ready = (try await panel.page.evaluateJavaScript("""
                    [...document.links].some(a=>a.href==='https://app.raindrop.io/account/extension' && a.target==='_blank' && a.innerText.trim().length>0)
                    """)) as? Bool == true
                if ready { break }
            }
            try require(ready && !panel.failed,"No original Sign in link")
            print("PASS: original extension sign-in view under its verified origin; no host or tab grants")
            guard let service = library.items.first?.panelService else { throw TestFailure(description:"Missing service consent") }
            try require(service.entry == "https://app.raindrop.io/account/extension")
            try require(StorePanelService.verified(id:"abcdefghijklmnopabcdefghijklmnop",manifest:ctx.webExtension.manifest) == nil)
            try require(StorePanelService.verified(id:id,manifest:["homepage_url":"https://example.org"]) == nil)
            for blocked in ["http://app.raindrop.io/account/login","https://app.raindrop.io.example.org/account/login",
                            "https://app.raindrop.io:9443/account/login","https://app.raindrop.io/",
                            "https://accounts.google.com/account/login","https://example.org@app.raindrop.io/account/login"] {
                try require(!service.allowsAccount(URL(string:blocked)))
            }
            @MainActor func request() async throws -> StorePanelAccount {
                _ = try await panel.page.evaluateJavaScript("""
                     [...document.links].find(a=>a.href==='https://app.raindrop.io/account/extension').click()
                     """)
                for _ in 0..<20 {
                    try await Task.sleep(for:.milliseconds(100))
                    if let account = panel.account, account.sheet.sheetParent === window {
                        try require(account.page == nil && account.sheet.title.contains("https://app.raindrop.io"))
                        return account
                    }
                }
                throw TestFailure(description:"Sign in did not offer native source confirmation")
            }
            let canceled = try await request()
            canceled.closeButton.performClick(nil)
            try await Task.sleep(for:.milliseconds(450))
            try require(canceled.page == nil && panel.account == nil && window.attachedSheet == nil)
            print("PASS: canceled native confirmation without starting the web login")
            let account = try await request()
            account.start.performClick(nil)
            var form = false
            for _ in 0..<80 {
                try await Task.sleep(for:.milliseconds(250))
                guard let view = account.page, view.url?.host == service.accountHost, view.url?.path == "/account/login",
                      view.hasOnlySecureContent, !view.isLoading else { continue }
                try require(view.configuration.webExtensionController == nil &&
                            view.configuration.websiteDataStore === cfg.websiteDataStore &&
                            view.configuration.userContentController.userScripts.isEmpty)
                // Inspect presence only. Never read, fill or submit any values.
                form = (try await view.evaluateJavaScript("""
                    Boolean(document.querySelector('input[type=password]')) && document.querySelectorAll('input').length>1
                    """)) as? Bool == true
                if form { break }
            }
            try require(form,"Official HTTPS sign-in form was not visible")
            print("PASS: real Raindrop login form in a separate web view without injected scripts; no credential entered")
            try library.setEnabled(false,id:id)
            try await Task.sleep(for:.milliseconds(360))
            try require(panel.closed && panel.account == nil && account.page == nil && window.attachedSheet == nil)
            try require(!ctx.isLoaded && library.activePanel == nil && library.controller.extensionContexts.isEmpty)
            try library.remove(id:id)
            try require(library.items.isEmpty)
            print("PASS: disabling the extension closes both views and unloads the controller")
        } catch { reportTestFailure(error) }
    }
}
