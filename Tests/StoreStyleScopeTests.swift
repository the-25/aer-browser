import AppKit
import Network
import WebKit

@main enum StoreStyleScopeTests {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        setbuf(stdout, nil)
        Task { @MainActor in
            do {
                if #available(macOS 15.4, *) { try await test() }
                app.terminate(nil)
            } catch { reportTestFailure(error) }
        }
        app.run()
    }

    @available(macOS 15.4, *)
    @MainActor private static func test() async throws {
        let id = "eimadpbcbfnmbkopoojfekhnkhdbieeh"
        let bytes = try Data(contentsOf: URL(fileURLWithPath:CommandLine.arguments[1]).appendingPathComponent(id+".crx"))
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        let sink = try NWListener(using:params,on:.any)
        sink.newConnectionHandler = { $0.cancel() }
        sink.start(queue:.main)
        defer { sink.cancel() }
        for _ in 0..<40 where sink.port == nil { try await Task.sleep(for:.milliseconds(50)) }
        guard let port = sink.port else { throw TestFailure(description:"Missing loopback sink") }
        func store() -> WKWebsiteDataStore {
            let store = WKWebsiteDataStore.nonPersistent()
            var proxy = ProxyConfiguration(httpCONNECTProxy:.hostPort(host:"127.0.0.1",port:port))
            proxy.allowFailover = false
            store.proxyConfigurations = [proxy]
            return store
        }
        let ds = store()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let lib = ExtensionLibrary(root:root,dataStore:ds)
        defer { lib.shutdown() }
        await lib.restore()
        let site = "style-test.invalid"
        let expected = "https://" + site + "/*"
        let url = URL(string:"https://" + site + "/test")!
        let neighbor = URL(string:"https://neighbor.invalid/test")!
        let sibling = URL(string:"https://sub." + site + "/test")!
        let http = URL(string:"http://" + site + "/test")!
        let declined = try await lib.install(id:id,fetch:{_ in bytes},isCurrent:{true},styleHost:{site}) { item in
            item.localStyleMode && !item.sites.isEmpty
        }
        try require(!declined && lib.controller.extensionContexts.isEmpty && lib.items.isEmpty)
        for invalid in ["*", "*.style-test.invalid", "http://style-test.invalid", "style-test.invalid/path", "127.0.0.1"] {
            do {
                _ = try await lib.install(id:id,fetch:{_ in bytes},isCurrent:{true},styleHost:{invalid}) { _ in true }
                throw TestFailure(description:"Accepted an invalid style site")
            } catch ExtensionLimit.styleHost {}
        }
        try require(lib.controller.extensionContexts.isEmpty && lib.items.isEmpty)
        func view(_ library:ExtensionLibrary?, store:WKWebsiteDataStore) -> WKWebView {
            let cfg=WKWebViewConfiguration();cfg.websiteDataStore=store
            library?.configure(cfg)
            return WKWebView(frame:.init(x:0,y:0,width:760,height:550),configuration:cfg)
        }
        let regular = view(lib,store:ds)
        let unrelated = view(lib,store:ds)
        let incognito = view(nil,store:store())
        let board = NSView(frame:regular.frame)
        board.addSubview(unrelated);board.addSubview(incognito);board.addSubview(regular)
        let window=NSWindow(contentRect:regular.frame,styleMask:.borderless,backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false;window.alphaValue=0.06;window.ignoresMouseEvents=true
        window.contentView=board;window.orderBack(nil)
        defer {window.orderOut(nil)}
        @MainActor func navigate(_ view:WKWebView,_ url:URL) async throws {
            view.loadSimulatedRequest(URLRequest(url:url),responseHTML:"""
              <!doctype html><meta charset=utf-8><title>Native offline style test</title>
              <style>html,body,#marker { background:rgb(250,250,250);color:rgb(31,31,31) }</style>
              <h1 id=marker>Offline style marker</h1>
              """)
            for _ in 0..<40 {
                try await Task.sleep(for:.milliseconds(60))
                if view.url == url && !view.isLoading { break }
            }
            try require(view.url == url && !view.isLoading)
        }
        @MainActor func color(_ web:WKWebView) async throws -> String {
            try await web.evaluateJavaScript("getComputedStyle(document.querySelector('#marker')).backgroundColor") as? String ?? ""
        }
        @MainActor func awaitDark(_ web:WKWebView) async throws -> Bool {
            for _ in 0..<60 {
                if (try? await web.evaluateJavaScript("""
                   document.documentElement.dataset.darkreaderMode==='dynamic' &&
                   !!document.querySelector('.darkreader--sync') &&
                   getComputedStyle(document.querySelector('#marker')).backgroundColor!=='rgb(250, 250, 250)'
                   """) as? Bool)==true { return true }
                try await Task.sleep(for:.milliseconds(100))
            }
            return false
        }
        lib.prepareStyleNavigation(regular)
        try await navigate(regular,url);lib.updateActiveWebView(regular)
        let before=try await color(regular)
        let installed = try await lib.install(id:id,fetch:{_ in bytes},isCurrent:{true},styleHost:{" STYLE-TEST.INVALID "}) { item in
            item.localStyleMode && item.sites.isEmpty && item.permissions == ["alarms","scripting","storage"]
        }
        guard installed,let cx = lib.controller.extensionContexts.first else { throw TestFailure(description:"Install failed") }
        try require(lib.items.first?.sites == [expected] && cx.hasAccess(to:url) && !cx.hasAccess(to:neighbor) &&
                    !cx.hasAccess(to:sibling) && !cx.hasAccess(to:http) && !cx.hasAccessToPrivateData &&
                    !cx.hasAccessToAllHosts && !cx.hasAccessToAllURLs &&
                    cx.commands.allSatisfy({$0.activationKey==nil && $0.modifierFlags.isEmpty}))
        try await navigate(regular,url)
        lib.updateActiveWebView(regular)
        let dark=try await awaitDark(regular)
        print("SCOPE DARK",dark,try await color(regular),cx.errors.map{$0.localizedDescription})
        try require(dark,"Dark Reader did not apply its original dynamic CSS")
        try await navigate(unrelated,neighbor)
        try await navigate(incognito,url)
        try await Task.sleep(for:.milliseconds(450))
        try require(try await color(unrelated)==before)
        try require(try await color(incognito)==before)
        try await navigate(unrelated,sibling)
        try await Task.sleep(for:.milliseconds(300))
        try require(try await color(unrelated)==before)
        try await navigate(unrelated,http)
        try await Task.sleep(for:.milliseconds(300))
        try require(try await color(unrelated)==before)
        try lib.setEnabled(false,id:id)
        try await navigate(regular,url)
        try await Task.sleep(for:.milliseconds(550))
        try require(try await color(regular)==before)
        try lib.setEnabled(true,id:id)
        guard let again=lib.controller.extensionContexts.first else { throw TestFailure(description:"Context absent after enable") }
        try require(again.hasAccess(to:url) && !again.hasAccess(to:neighbor))
        try await navigate(regular,url)
        lib.updateActiveWebView(regular)
        let immediate = try await awaitDark(regular)
        print("REENABLED FIRST",immediate,try await color(regular),again.errors.map{$0.localizedDescription})
        if !immediate {
            try await navigate(regular,neighbor)
            lib.updateActiveWebView(regular)
            try await navigate(regular,url)
            lib.updateActiveWebView(regular)
            print("REENABLED AFTER NAVIGATION",try await awaitDark(regular),try await color(regular),again.errors.map{$0.localizedDescription})
        }
        lib.shutdown()

        let freshStore=store()
        let reopened=ExtensionLibrary(root:root,dataStore:freshStore)
        defer { reopened.shutdown() }
        await reopened.restore()
        guard let restored=reopened.controller.extensionContexts.first else { throw TestFailure(description:"Scoped receipt did not restore") }
        try require(restored.hasAccess(to:url) && !restored.hasAccess(to:neighbor) && !restored.hasAccessToPrivateData,
                    "Scoped receipt changed access on restart")
        let restartedView=view(reopened,store:freshStore)
        board.addSubview(restartedView)
        reopened.prepareStyleNavigation(restartedView)
        // The production model clears normal extension focus during loading.
        reopened.updateActiveWebView(nil)
        try await navigate(restartedView,url)
        reopened.updateActiveWebView(restartedView)
        let freshDark=try await awaitDark(restartedView)
        print("RESTARTED DARK",freshDark,try await color(restartedView),restored.errors.map{$0.localizedDescription})
        try require(freshDark,"First page after a fresh session did not darken")
        reopened.updateActiveWebView(nil)
        try await navigate(restartedView,neighbor)
        try await Task.sleep(for:.milliseconds(350))
        try require(reopened.bridge.tab(for:restored)==nil && !restored.hasAccess(to:neighbor))
        try require(try await color(restartedView)==before)
        reopened.updateActiveWebView(nil)
        try await navigate(restartedView,url)
        try require(try await awaitDark(restartedView),"The approved site did not darken on a fresh navigation")
        try reopened.remove(id:id)
        try require(reopened.controller.extensionContexts.isEmpty)
        print("PASS: signed Dark Reader installation, exact HTTPS hostname, real dynamic CSS, private and nearby sites denied, disable and restore")
    }
}
