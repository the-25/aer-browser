import AppKit
import Foundation
import WebKit

@main enum StoreSavvyPanelTests {
    @MainActor static func main() async {
        do {
            guard #available(macOS 15.4, *) else {return}
            _=NSApplication.shared
            NSApp.setActivationPolicy(.prohibited)
            setbuf(stdout,nil)
            try await test()
        } catch { reportTestFailure(error) }
    }

    @available(macOS 15.4, *)
    @MainActor static func test() async throws {
        let id=StoreActionPanel.id
        let store=WKWebsiteDataStore.nonPersistent()
        let path=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let library=ExtensionLibrary(root:path,dataStore:store)
        defer {library.shutdown();try? FileManager.default.removeItem(at:path)}
        await library.restore()
        let bytes=try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1]).appendingPathComponent(id+".crx"))
        var offered=false
        let declined=try await library.install(id:id,fetch:{_ in bytes},isCurrent:{true}) { item in
            offered=item.sites.isEmpty && item.optionalDenied && item.ownedPopupPanel
            return false
        }
        try require(offered && !declined && library.items.isEmpty && library.ownedPanelPopup==nil)
        let installed=try await library.install(id:id,fetch:{_ in bytes},isCurrent:{true}) { item in
            item.sites.isEmpty && item.ownedPopupPanel && item.optionalDenied && item.permissions==StoreActionPanel.permissions
        }
        try require(installed && library.controller.extensionContexts.isEmpty && library.activePanel==nil)
        let win=NSWindow(contentRect:.init(x:-16500,y:-16500,width:500,height:660),styleMask:.borderless,backing:.buffered,defer:false)
        win.isReleasedWhenClosed=false;win.alphaValue=0;win.ignoresMouseEvents=true
        let view=NSView(frame:.init(x:0,y:0,width:500,height:660))
        let anchor=NSView(frame:.init(x:150,y:525,width:25,height:25))
        view.addSubview(anchor);win.contentView=view;win.orderBack(nil)
        defer {win.orderOut(nil)}
        let privateConfig=WKWebViewConfiguration()
        privateConfig.websiteDataStore = .nonPersistent()
        let privateTab=WKWebView(frame:.zero,configuration:privateConfig)
        do {
            try library.showAction(id:id,from:anchor,activePage:privateTab)
            throw TestFailure(description:"Unrelated/private tab opened a panel")
        } catch ExtensionLimit.panel {}
        try library.showAction(id:id,from:anchor)
        guard let popup=library.ownedPanelPopup else {throw TestFailure(description:"No native popup")}
        for _ in 0..<60 {
            try await Task.sleep(for:.milliseconds(120))
            if popup.url?.lastPathComponent=="popup.html",!popup.isLoading,
               (try? await popup.evaluateJavaScript("Boolean(document.querySelector('input[placeholder]'))")) as? Bool == true {break}
        }
        try require(library.activePanel==nil && popup.url?.lastPathComponent=="popup.html")
        @MainActor func js(_ w:WKWebView,_ code:String)async throws->String {
            try await w.callAsyncJavaScript(code,arguments:[:],in:nil,contentWorld:.page) as? String ?? "-"
        }
        for _ in 0..<60 {
            try await Task.sleep(for:.milliseconds(120))
            if popup.url?.lastPathComponent=="popup.html",!popup.isLoading,
               (try? await js(popup,"return document.querySelector('input[placeholder]')?'ready':''"))=="ready" {break}
        }
        @MainActor func clickOpen()async throws->String {
            try await js(popup,#"""
            const find=()=>[...document.querySelectorAll('button')].find(el=>[el.title,el.ariaLabel,el.innerText].some(x=>x?.includes('Open in side panel')));
            let b=find();
            if(!b){
              const more=[...document.querySelectorAll('button')].find(el=>[el.title,el.ariaLabel,el.innerText].some(x=>x==='More'));
              more?.click();
              await new Promise(done=>setTimeout(done,250));
              b=find()||[...document.querySelectorAll('[role="menuitem"]')].find(el=>el.innerText.includes('Open in side panel'));
            }
            if(!b) return 'No panel action: '+[...document.querySelectorAll('button,[role="menuitem"]')].slice(0,25).map(el=>[el.title,el.ariaLabel,el.innerText].join(':')).join('|');
            b.click();return 'clicked';
            """#)
        }
        print("Original UI open:",try await clickOpen())
        for _ in 0..<55 {
            if let active=library.activePanel,active.page.url==active.target,!active.page.isLoading {break}
            try await Task.sleep(for:.milliseconds(120))
        }
        guard let active=library.activePanel else {throw TestFailure(description:"Original popup did not open the owned panel")}
        let panel=active.page
        try require(panel.url==active.target && !active.failed && library.controller.extensionContexts.isEmpty)
        let isolated=panel.configuration.webExtensionController
        guard let context=isolated?.extensionContexts.first else{throw TestFailure(description:"No panel context")}
        try require(context.currentPermissionMatchPatterns.isEmpty && !context.hasAccessToPrivateData && context.openTabs.isEmpty)
        panel.frame=win.contentView?.bounds ?? panel.frame
        view.addSubview(panel)
        for _ in 0..<35 {
            if (try? await js(panel,"return document.querySelector('input[placeholder]')?'ready':''"))=="ready"{break}
            try await Task.sleep(for:.milliseconds(150))
        }
        let result=try await js(panel,#"""
        const wait=ms=>new Promise(done=>setTimeout(done,ms));
        const has=city=>[...document.querySelectorAll('button')].some(x=>x.ariaLabel?.startsWith('Remove '+city));
        const latest=()=>[...document.querySelectorAll('button')].map(x=>x.ariaLabel||'').filter(Boolean).slice(0,30).join('|');
        const starter=[...document.querySelectorAll('button')].find(x=>x.ariaLabel==='Add Tokyo');
        if(!starter)return 'No Tokyo starter: '+latest();
        starter.click();
        for(let n=0;n<24&&!has('Tokyo');n++) await wait(90);
        if(!has('Tokyo'))return 'Tokyo quick add did not persist: '+latest();
        const input=document.querySelector('input[placeholder]');
        if(!input)return 'No input after Tokyo';
        input.focus(); input.click();
        Object.getOwnPropertyDescriptor(HTMLInputElement.prototype,"value").set.call(input,'London');
        input.dispatchEvent(new Event('input',{bubbles:true}));
        let option;
        for(let n=0;n<24&&!option;n++){
          await wait(85);
          option=[...document.querySelectorAll('[role=option]')].find(x=>x.innerText.startsWith('London')&&x.innerText.includes('United Kingdom'));
        }
        if(!option)return 'No London option: '+document.body.innerText.slice(0,500);
        for(const [type,key,code] of [['keydown','ArrowDown','ArrowDown'],['keyup','ArrowDown','ArrowDown'],['keydown','Enter','Enter'],['keyup','Enter','Enter']]){
          (document.activeElement||input).dispatchEvent(new KeyboardEvent(type,{key,code,bubbles:true,cancelable:true}));
          await wait(100);
        }
        if(!has('London') && option.isConnected){
          for(const type of ['pointerdown','mousedown','pointerup','mouseup','click']){
            const EventType=type.startsWith('pointer') ? PointerEvent : MouseEvent;
            option.dispatchEvent(new EventType(type,{button:0,buttons:type.endsWith('down')?1:0,bubbles:true,cancelable:true,pointerType:'mouse',isPrimary:true,detail:1}));
          }
          await wait(800);
        }
        if(!has('London') || !has('Tokyo')) return 'Rows not saved: '+latest()+' '+document.body.innerText.slice(0,360);
        return document.body.innerText.slice(0,750);
        """#)
        print("Signed panel main UI:",result)
        try require(result.contains("London") && result.contains("Tokyo") && result.contains("Best time")
                    && result.contains("UTC+9") && (result.contains("UTC−5") || result.contains("UTC+0")))
        try library.setEnabled(false,id:id)
        try require(library.activePanel==nil && library.ownedPanelPopup==nil)
        try require(panel.configuration.webExtensionController?.extensionContexts.isEmpty==true)
        try library.remove(id:id)
        try require(library.items.isEmpty && library.activePanel==nil)
        print("PASS original package menu opens panel via native library, two cities, disable and remove")
    }
}
