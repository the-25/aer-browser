import AppKit
import CryptoKit
import Foundation
import Network
import WebKit

@main enum ClockTest {
    @MainActor static func main() async {
        do {
            guard #available(macOS 15.4, *) else { throw TestFailure(description:"WebKit unavailable") }
            _=NSApplication.shared
            NSApp.setActivationPolicy(.prohibited)
            try await check()
        } catch { reportTestFailure(error) }
    }
    @available(macOS 15.4, *)
    @MainActor static func check() async throws {
        let id="lpbilbknafkkhbnpnjhacgjfddebhlmj"
        let bytes=try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1]).appendingPathComponent(id+".crx"))
        try require(SHA256.hash(data:bytes).map{String(format:"%02x",$0)}.joined()=="8cae6a15ec5995e7d0e681417223dde11f9bdba43a599ca852b4237c683ed449")
        let parameters=NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener=try NWListener(using:parameters,on:.any)
        listener.newConnectionHandler={ $0.cancel() }
        listener.start(queue:.main)
        defer { listener.cancel() }
        for _ in 0..<40 {
            if listener.port != nil { break }
            try await Task.sleep(for:.milliseconds(50))
        }
        guard let port=listener.port else { throw TestFailure(description:"Local network sink unavailable") }
        let store=WKWebsiteDataStore.nonPersistent()
        var prox=ProxyConfiguration(httpCONNECTProxy:.hostPort(host:"127.0.0.1",port:port))
        prox.allowFailover=false
        store.proxyConfigurations=[prox]
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("aer-clock-"+UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let library=ExtensionLibrary(root:root,dataStore:store)
        defer {library.shutdown()}
        await library.restore()
        var shown=false
        let cancelled=try await library.install(id:id,fetch:{_ in bytes},isCurrent:{true}) { _ in shown=true; return false }
        try require(shown && !cancelled && library.controller.extensionContexts.isEmpty)
        let added=try await library.install(id:id,fetch:{_ in bytes},isCurrent:{true}) { item in
            item.permissions==["contextMenus","storage"] && item.sites.isEmpty && !item.hasCommands && !item.optionalDenied
        }
        try require(added)
        guard let ctx=library.controller.extensionContexts.first else {throw TestFailure(description:"Clock context missing")}
        try require(ctx.currentPermissionMatchPatterns.isEmpty && ctx.currentPermissions == [.storage,.contextMenus] &&
                    !ctx.hasAccessToPrivateData && ctx.openTabs.isEmpty)
        for _ in 0..<60 {
            if ctx.action(for:nil)?.presentsPopup==true { break }
            try await Task.sleep(for:.milliseconds(100))
        }
        let window=NSWindow(contentRect:.init(x:-13000,y:-13000,width:500,height:600),styleMask:.borderless,backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        window.alphaValue=0
        window.ignoresMouseEvents=true
        let anchor=NSView(frame:.init(x:100,y:100,width:40,height:40))
        let view=NSView(frame:.init(x:0,y:0,width:500,height:600))
        view.addSubview(anchor); window.contentView=view; window.orderBack(nil)
        defer { window.orderOut(nil) }
        try library.showAction(id:id,from:anchor)
        guard let popup=ctx.action(for:nil)?.popupWebView else {throw TestFailure(description:"Clock popup missing")}
        var ready=false
        for _ in 0..<60 {
            try await Task.sleep(for:.milliseconds(100))
            if popup.url?.lastPathComponent=="index.html", !popup.isLoading,
               try await popup.evaluateJavaScript("document.querySelector('#timezone')?.options.length > 20") as? Bool == true {ready=true;break}
        }
        try require(ready && popup.url?.host==ctx.baseURL.host)
        let result=try await popup.callAsyncJavaScript("""
            const select=document.querySelector('#timezone');
            const zones=['Africa/Nairobi','Pacific/Honolulu'];
            const getClock=zone=>[...document.querySelectorAll('.content .item[zone]')].find(el=>el.getAttribute('zone')===zone);
            if(zones.some(zone=>getClock(zone))) return 'Already added at baseline';
            for(const zone of zones){
                if(![...select.options].some(option=>option.value===zone)) return 'Option missing';
                select.value=zone;
                document.querySelector('#add').click();
                for(let n=0;n<40&&!getClock(zone);n++) await new Promise(done=>setTimeout(done,80));
                if(!getClock(zone)) return 'Clock missing: '+zone;
            }
            return zones.map(zone=>{
              const row=getClock(zone), time=row?.querySelector('.time')?.textContent ?? '';
              return /[0-9]{1,2}:[0-9]{2}/.test(time) ? row.querySelector('.name')?.textContent : 'Missing time';
            }).join('|');
            """,arguments:[:],in:nil,contentWorld:.defaultClient) as? String
        print("Clock main action:",result ?? "missing output")
        try require(result=="Nairobi|Honolulu")
        try library.setEnabled(false,id:id)
        try require(!ctx.isLoaded && library.controller.extensionContexts.isEmpty)
        try library.remove(id:id)
        try require(library.items.isEmpty)
    }
}
