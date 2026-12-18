import AppKit
import WebKit

/// Opt-in: authentic installed popup + a synthetic document and one word.
/// Never use a regular profile, real browsing data, or the system pasteboard.
@main enum StoreSelectionTests {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let observer=NotificationCenter.default.addObserver(forName:NSApplication.didFinishLaunchingNotification,object:nil,queue:.main) { _ in
            Task { @MainActor in
                do { try await run(); Darwin.exit(EXIT_SUCCESS) }
                catch { reportTestFailure(error) }
            }
        }
        withExtendedLifetime(observer) { app.run() }
    }

    @MainActor static func run() async throws {
        guard #available(macOS 15.4, *) else { return }
        setbuf(stdout,nil)
        let dir = URL(fileURLWithPath:CommandLine.arguments[1])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aer-selection-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let store=WKWebsiteDataStore.nonPersistent()
        let lib = ExtensionLibrary(root:root,dataStore:store)
        defer { lib.shutdown() }
        await lib.restore()
        let id="aapbdbdomjkkjkaonfhkkikfgjllcleb"
        let bytes=try Data(contentsOf:dir.appendingPathComponent(id+".crx"))
        let added=try await lib.install(id:id,fetch:{_ in bytes},isCurrent:{true}) { item in
            item.toolbarOnly && item.sites.isEmpty && item.permissions == ["contextMenus","storage"]
        }
        guard added, let ctx=lib.controller.extensionContexts.first else {throw TestFailure(description:"No restricted popup")}
        let cfg=WKWebViewConfiguration()
        cfg.websiteDataStore=store
        lib.configure(cfg)
        let window=NSWindow(contentRect:.init(x:-5800,y:-6800,width:940,height:650),styleMask:.borderless,backing:.buffered,defer:false)
        let page=WKWebView(frame:window.contentView!.bounds,configuration:cfg)
        let anchor=NSView(frame:.init(x:500,y:560,width:28,height:28))
        window.contentView!.addSubview(page)
        window.contentView!.addSubview(anchor)
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        let site=URL(string:"https://example.org/")!
        page.loadHTMLString("""
            <!DOCTYPE html><meta http-equiv='Content-Security-Policy' content="default-src 'none'">
            <p id=sample>hello</p><div id=second>other</div>
            <input id=input value='local'><div id=editor contenteditable=true>local edit</div>
            <span id=invisible hidden>hidden</span>
            """,baseURL:site)
        for _ in 0..<40 {
            try await Task.sleep(for:.milliseconds(100))
            if !page.isLoading && page.url == site {break}
        }
        try require(page.url==site && !page.isLoading)
        lib.updateActiveWebView(page)
        @MainActor func select(_ id:String) async throws {
            _ = try await page.callAsyncJavaScript("""
                document.activeElement?.blur();
                const element=document.getElementById(target);
                window.getSelection().removeAllRanges();
                if(element instanceof HTMLInputElement) { element.focus();element.select(); }
                else {const range=document.createRange();range.selectNodeContents(element);window.getSelection().addRange(range);}
                """,arguments:["target":id],in:nil,contentWorld:.defaultClient)
        }
        try await Task.sleep(for:.milliseconds(800))
        for name in ["input","editor","invisible"] {
            try await select(name)
            do {
                _ = try await lib.shareSelection(id:id,from:anchor,page:page,isCurrent:{true}) { _ in false }
                throw TestFailure(description:"An ineligible selection reached the preview")
            } catch ExtensionLibrary.SelectionError.noText {}
        }
        try await select("sample")
        var asked = false
        let canceled = try await lib.shareSelection(id:id,from:anchor,page:page,isCurrent:{true}) { text in
            asked = text == "hello"
            return false
        }
        try require(asked && !canceled && ctx.openTabs.isEmpty && ctx.currentPermissionMatchPatterns.isEmpty)
        var current = true
        do {
            _ = try await lib.shareSelection(id:id,from:anchor,page:page,isCurrent:{current}) { _ in current = false; return true }
            throw TestFailure(description:"Stale request submitted")
        } catch ExtensionLibrary.SelectionError.stale {}
        do {
            _ = try await lib.shareSelection(id:id,from:anchor,page:page,isCurrent:{true}) { _ in
                try? await select("second")
                return true
            }
            throw TestFailure(description:"Changed selection submitted")
        } catch ExtensionLibrary.SelectionError.stale {}
        print("PASS: inputs, edited/hidden content, cancellation, stale page, changed selection")
        try await select("sample")
        let approved = try await lib.shareSelection(id:id,from:anchor,page:page,isCurrent:{true}) { $0=="hello" }
        try require(approved)
        guard let action=ctx.action(for:nil),let popup=action.popupWebView else {throw TestFailure(description:"No signed popup")}
        for _ in 0..<60 {
            try await Task.sleep(for:.milliseconds(120))
            if (try? await popup.evaluateJavaScript("!!document.querySelector('#search-bar div')")) as? Bool == true { break }
        }
        print("Signed popup",popup.url?.path == "/popup.html",popup.window?.isVisible == true)
        let transferred=try await popup.evaluateJavaScript("document.getElementById('text-input')?.value==='hello'")
        try require(transferred as? Bool == true,"The selected word was not transferred to the original Google Translate popup")
        print("PASS: explicit transfer renders only the selected word")
        try require(ctx.openTabs.isEmpty && ctx.currentPermissions == [.storage,.contextMenus] &&
                    ctx.currentPermissionMatchPatterns.isEmpty && !ctx.hasAccess(to:site) && !ctx.hasAccessToPrivateData)
        // The product stops at a prefilled field. Only this synthetic test
        // exercises the extension's final Enter action.
        var languagesReady = false
        for _ in 0..<210 {
            let ready = try await popup.callAsyncJavaScript("""
                const prefs=await chrome.storage.local.get(['gtxTargetLangList','gtxSourceLangList']);
                return !!prefs.gtxTargetLangList && !!prefs.gtxSourceLangList;
                """,arguments:[:],in:nil,contentWorld:.page)
            if ready as? Bool == true {languagesReady=true;break}
            try await Task.sleep(for:.milliseconds(100))
        }
        try require(languagesReady,"No official language lists")
        let before = try await popup.evaluateJavaScript("document.querySelector('#translation .gtx-body')===null")
        try require(before as? Bool == true,"Unexpected automatic translation")
        _ = try await popup.evaluateJavaScript("""
            document.getElementById('text-input').dispatchEvent(new KeyboardEvent('keypress',{key:'Enter',code:'Enter',bubbles:true,keyCode:13,which:13}))
            """)
        var translated = false
        for _ in 0..<100 {
            try await Task.sleep(for:.milliseconds(135))
            translated = (try await popup.evaluateJavaScript("Array.from(document.querySelectorAll('#translation .gtx-body'),e=>e.textContent).join(' ').toLowerCase().includes('привет')")) as? Bool == true
            if translated {break}
        }
        try require(translated,"The restricted popup did not render the expected translation")
        try lib.setEnabled(false,id:id)
        do {
            _ = try await lib.shareSelection(id:id,from:anchor,page:page,isCurrent:{true}) { _ in true }
            throw TestFailure(description:"Disabled translator was available")
        } catch ExtensionLibrary.SelectionError.stale {}
        try require(!ctx.isLoaded)
        print("PASS: original Translate result after Enter, no site grants, disabled access denied")
    }
}
