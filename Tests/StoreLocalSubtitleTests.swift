import AppKit
import AVFoundation
import Network
import WebKit

@available(macOS 15.4, *)
@MainActor final class VideoFrameProbe:NSObject,WKScriptMessageHandler {
    var frames:[(WKFrameInfo,String)]=[]
    func userContentController(_ controller:WKUserContentController,didReceive message:WKScriptMessage) {
        guard !message.frameInfo.isMainFrame,message.frameInfo.securityOrigin.protocol=="webkit-extension",
              let text=message.body as? String else{return}
        frames.append((message.frameInfo,text))
    }
}

@main enum ScopedVideoTests {
 @MainActor static func main() {
   let app=NSApplication.shared
   app.setActivationPolicy(.regular)
   Task { @MainActor in
      await run()
      app.terminate(nil)
   }
   app.run()
 }
 @MainActor static func run() async {
   do {
    guard #available(macOS 15.4,*) else {return}
    setbuf(stdout,nil)
    let tmp=FileManager.default.temporaryDirectory.appendingPathComponent("aer-scoped-video-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:tmp,withIntermediateDirectories:true)
    defer{try? FileManager.default.removeItem(at:tmp)}
    let movie=try await makeMovie(tmp)
    let base=URL(fileURLWithPath:CommandLine.arguments[1])
    var failures=0
    for (name,id) in [
     ("Substital","kkkbiiikppgjdiebcabomlbidfodipjg"),
     ("Subby","igldokfoepjianhkgoojiljbbfadcmed")
    ] {
     do { try await exercise(id:id,name:name,data:Data(contentsOf:base.appendingPathComponent(id+".crx")),movie:movie,tmp:tmp) }
     catch { print("NOT VERIFIED",name,String(describing:error)); failures+=1 }
    }
    try require(failures==0,"Both signed core actions must succeed")
   }catch{reportTestFailure(error)}
 }
 @MainActor static func makeMovie(_ root:URL)async throws->String{
   let file=root.appendingPathComponent("fixture.mp4")
   let w=try AVAssetWriter(outputURL:file,fileType:.mp4)
   let input=AVAssetWriterInput(mediaType:.video,outputSettings:[AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:320,AVVideoHeightKey:192])
   let source:[String:Any]=[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,kCVPixelBufferWidthKey as String:320,kCVPixelBufferHeightKey as String:192]
   let a=AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:source)
   guard w.canAdd(input) else{throw TestFailure(description:"Video writer format")}
   w.add(input);try require(w.startWriting());w.startSession(atSourceTime:.zero)
   for i in 0..<45 {
    for _ in 0..<100 {if input.isReadyForMoreMediaData{break};try await Task.sleep(for:.milliseconds(12))}
    var buffer:CVPixelBuffer?
    guard input.isReadyForMoreMediaData,let pool=a.pixelBufferPool,CVPixelBufferPoolCreatePixelBuffer(nil,pool,&buffer)==kCVReturnSuccess,let buffer else {
      throw TestFailure(description:"Synthetic movie frame unavailable")
    }
    CVPixelBufferLockBaseAddress(buffer,[])
    if let ptr=CVPixelBufferGetBaseAddress(buffer){memset(ptr,Int32(60+i*3),CVPixelBufferGetDataSize(buffer))}
    CVPixelBufferUnlockBaseAddress(buffer,[])
    try require(a.append(buffer,withPresentationTime:CMTime(value:Int64(i),timescale:15)))
   }
   input.markAsFinished();await w.finishWriting()
   try require(w.status == .completed)
   return try Data(contentsOf:file).base64EncodedString()
 }
 @available(macOS 15.4, *)
 @MainActor static func exercise(id:String,name:String,data:Data,movie:String,tmp:URL)async throws{
   let parameters=NWParameters.tcp;parameters.requiredInterfaceType = .loopback
   let sink=try NWListener(using:parameters,on:.any);sink.newConnectionHandler={$0.cancel()};sink.start(queue:.main)
   defer{sink.cancel()}
   for _ in 0..<40{if sink.port != nil{break};try await Task.sleep(for:.milliseconds(50))}
   guard let port=sink.port else{throw TestFailure(description:"Missing offline sink")}
   let ds=WKWebsiteDataStore.nonPersistent()
   var proxy=ProxyConfiguration(httpCONNECTProxy:.hostPort(host:"127.0.0.1",port:port))
   proxy.allowFailover=false;ds.proxyConfigurations=[proxy]
   let lib=ExtensionLibrary(root:tmp.appendingPathComponent(id),dataStore:ds)
   defer{lib.shutdown()}
   await lib.restore()
   let declined=try await lib.install(id:id,fetch:{_ in data},isCurrent:{true}){_ in false}
   try require(!declined && lib.items.isEmpty && lib.controller.extensionContexts.isEmpty)
   let installed=try await lib.install(id:id,fetch:{_ in data},isCurrent:{true}){$0.localSubtitleMode && $0.sites.isEmpty && $0.onDemand && !$0.toolbarOnly}
   guard installed,let ctx=lib.controller.extensionContexts.first else{throw TestFailure(description:"Scoped installation failed")}
   let own=URL(string:"https://aer-media.invalid/watch")!,other=URL(string:"https://aer-unselected.invalid/watch")!,insecure=URL(string:"http://aer-media.invalid/watch")!
   try require(!ctx.hasAccess(to:own) && !ctx.hasAccess(to:other) && !ctx.hasAccess(to:insecure) && !ctx.hasAccessToAllHosts && !ctx.hasAccessToPrivateData)
   let cfg=WKWebViewConfiguration()
   cfg.websiteDataStore=ds;cfg.mediaTypesRequiringUserActionForPlayback=[]
   let frames=VideoFrameProbe()
   cfg.userContentController.add(frames,name:"aerVideoFixture")
   defer {cfg.userContentController.removeScriptMessageHandler(forName:"aerVideoFixture")}
   cfg.userContentController.addUserScript(WKUserScript(source:#"""
       if (location.protocol === 'webkit-extension:') {
         addEventListener('DOMContentLoaded', () => {
           const info = location.pathname + ':' + document.title;
           window.webkit.messageHandlers.aerVideoFixture.postMessage(info);
         }, {once:true});
       }
       """#,injectionTime:.atDocumentStart,forMainFrameOnly:false,in:.page))
   lib.configure(cfg)
   let screen=NSScreen.main?.visibleFrame ?? .init(x:0,y:0,width:1200,height:750)
   let win=NSWindow(contentRect:.init(x:screen.midX-270,y:screen.midY-195,width:540,height:390),styleMask:[.titled,.closable],backing:.buffered,defer:false)
   win.title="aer – synthetic subtitle fixture"
   win.isReleasedWhenClosed=false;win.alphaValue=1;win.ignoresMouseEvents=true
   win.level = .floating; win.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
   let page=WKWebView(frame:win.frame,configuration:cfg);win.contentView=page;NSApp.activate(ignoringOtherApps:true);win.makeKeyAndOrderFront(nil)
   defer{win.orderOut(nil)}
   @MainActor func navigate(_ url:URL)async throws {
    lib.updateActiveWebView(nil)
    page.loadHTMLString("""
    <!doctype html><meta http-equiv="Content-Security-Policy" content="connect-src 'none'; img-src data:; media-src data:; frame-src webkit-extension:;">
    <title>Local video fixture</title><video id="fixture" muted loop playsinline autoplay controls width="480" height="288"
    src="data:video/mp4;base64,\(movie)"></video>
    """,baseURL:url)
    for _ in 0..<40{try await Task.sleep(for:.milliseconds(80));if page.url==url && !page.isLoading{break}}
    try require(page.url==url && !page.isLoading)
    lib.updateActiveWebView(page)
   }
   try await navigate(other);try require(ctx.openTabs.isEmpty && lib.bridge.tab(for:ctx)==nil)
   try await navigate(own);try require(lib.bridge.tab(for:ctx) == nil && ctx.currentPermissionMatchPatterns.isEmpty)
   print("INSTALL + scoped site + denied neighbor + denied HTTP",name)
   for _ in 0..<35 {
    if (try? await page.evaluateJavaScript("document.querySelector('#fixture').readyState > 1") as? Bool)==true{break}
    try await Task.sleep(for:.milliseconds(120))
   }
   print("Media probe",try await page.evaluateJavaScript("[document.querySelector('video').readyState,document.querySelector('video').paused,typeof document.querySelector('video').requestPictureInPicture,document.pictureInPictureEnabled,document.querySelector('video').webkitSupportsPresentationMode?.('picture-in-picture')]") ?? "")
   try require(try await page.evaluateJavaScript("document.querySelector('video').readyState > 1") as? Bool == true)
   try lib.showAction(id:id,from:page,activePage:page)
   guard let tab=lib.bridge.tab(for:ctx), let popup=ctx.action(for:tab)?.popupWebView
   else { throw TestFailure(description:"Missing signed popup") }
   try require(ctx.hasActiveUserGesture(in:tab) && ctx.hasAccess(to:own,in:tab) &&
               !ctx.hasAccess(to:other,in:tab) && !ctx.hasAccessToAllHosts &&
               ctx.currentPermissionMatchPatterns.isEmpty, "Click access must not give host or neighbor access")

   if name == "Subby" {
      print("Subby web page visibility", try await page.evaluateJavaScript("document.visibilityState") ?? "",
            "window",win.isVisible,win.occlusionState.rawValue,"screen",String(describing:win.screen))
      for _ in 0..<48 {
        if (try? await popup.evaluateJavaScript("document.querySelector('#file') != null") as? Bool)==true { break }
        try await Task.sleep(for:.milliseconds(125))
      }
      try await Task.sleep(for:.milliseconds(900))
      _ = try await page.evaluateJavaScript("document.querySelector('video').pause();document.querySelector('video').currentTime=0.95;true")
      let marker="aer fixture subtitle 733"
      let fed=try await popup.callAsyncJavaScript("""
        const input=document.querySelector('#file'); if(!input?.isConnected)return false;
        const files=new DataTransfer(); files.items.add(new File([subtitle],'fixture.srt',{type:'application/x-subrip'}));
        input.files=files.files; input.dispatchEvent(new Event('change',{bubbles:true})); return true;
        """,arguments:["subtitle":"1\n00:00:00,000 --> 00:00:02,800\n"+marker+"\n"],in:nil,contentWorld:.page) as? Bool
      try require(fed==true,"Original Subby file picker was not available")
      var rendered=false
      for _ in 0..<48 {
        let result=try? await page.callAsyncJavaScript("""
          function found(root) {
            for(const node of root.querySelectorAll('*')) {
              if(node.shadowRoot&&found(node.shadowRoot))return true;
              if(!node.children.length&&node.getClientRects().length&&node.textContent.includes(text)&&
                 getComputedStyle(node).display!=='none'&&getComputedStyle(node).visibility!=='hidden')return true;
            }
            return false;
          }
          return found(document.body);
          """,arguments:["text":marker],in:nil,contentWorld:.page) as? Bool
        if result==true {rendered=true;break}
        try await Task.sleep(for:.milliseconds(125))
      }
      print("Subby popup status",try await popup.evaluateJavaScript("document.querySelector('#status')?.textContent || document.body.innerText.slice(0,240)") ?? "")
      print("Subby visible local SRT",rendered)
      try require(rendered,"Subby did not render the signed package's local subtitle")
   } else {
    for _ in 0..<50 {
      try await Task.sleep(for:.milliseconds(140))
      if popup.url?.lastPathComponent=="popup.html",!popup.isLoading {break}
    }
    try await Task.sleep(for:.seconds(2))
    let selected=try await popup.evaluateJavaScript("""
     (()=>{const el=[...document.querySelectorAll('li,a,button,[role=button]')].find(e=>(e.innerText||'').includes('Local video fixture'));if(!el)return false;el.click();return true})()
    """) as? Bool
    print("Substital selected actual video in its popup:",selected ?? false)
    try require(selected==true,"Popup must discover and accept a local video; no subtitle success claimed")
    try await Task.sleep(for:.seconds(2))
    guard let zone=frames.frames.first(where:{$0.1.hasPrefix("/loadZone.html:") && $0.0.securityOrigin.host==ctx.baseURL.host})?.0,
          let player=frames.frames.first(where:{$0.1.hasPrefix("/videoPlayer.html:") && $0.0.securityOrigin.host==ctx.baseURL.host})?.0 else {
          throw TestFailure(description:"Packaged load-zone/player frames absent")
    }
    let marker="aer fixture subtitle 668"
    let feed=try await page.callAsyncJavaScript("""
       const control=document.querySelector('input[type=file].file-input');
       if(!control)return false;
       const transfer=new DataTransfer();
       transfer.items.add(new File([subtitle],'fixture.srt',{type:'application/x-subrip'}));
       control.files=transfer.files;
       control.dispatchEvent(new Event('change',{bubbles:true}));
       return true;
       """,arguments:["subtitle":"1\n00:00:00,000 --> 00:00:02,800\n"+marker+"\n"],in:zone,contentWorld:.page) as? Bool
    try require(feed==true)
    for _ in 0..<42{
       try await Task.sleep(for:.milliseconds(130))
       if let state=try? await page.callAsyncJavaScript("""
          const v=document.querySelector('video'); if(!v||v.readyState<2)return '';
          if(v.currentTime<0.25||v.currentTime>2.5)v.currentTime=1;
          if(v.paused){try{await v.play()}catch{}}
          return ''+v.readyState;
          """,arguments:[:],in:player,contentWorld:.page) as? String, !state.isEmpty {break}
    }
    var shown=false
    for _ in 0..<45{
       try await Task.sleep(for:.milliseconds(120))
       for (frame,_) in frames.frames where frame.securityOrigin.host==ctx.baseURL.host {
           if (try? await page.callAsyncJavaScript("""
              const walker=document.createTreeWalker(document.body,NodeFilter.SHOW_TEXT);
              while(walker.nextNode()){
                const node=walker.currentNode;
                if(node.textContent.includes(marker)&&node.parentElement?.getClientRects().length>0) return true;
              }
              return false;
              """,arguments:["marker":marker],in:frame,contentWorld:.page)) as? Bool == true {shown=true;break}
       }
       if shown{break}
    }
    print("Official UI local fixture SRT visibly rendered:",shown)
    try require(shown,"No visible local subtitle in original extension UI")
   }
   try await navigate(other)
   try require(lib.bridge.tab(for:ctx)==nil && !ctx.hasAccess(to:other))
   try await navigate(insecure)
   try require(lib.bridge.tab(for:ctx)==nil)
   do {
      try lib.showAction(id:id,from:page,activePage:page)
      throw TestFailure(description:"HTTP tab must not activate the toolbar action")
   } catch ExtensionLimit.access {}
   let privateConfig=WKWebViewConfiguration()
   privateConfig.websiteDataStore = .nonPersistent()
   let privatePage=WKWebView(frame:.zero,configuration:privateConfig)
   lib.updateActiveWebView(privatePage)
   do {
      try lib.showAction(id:id,from:page,activePage:privatePage)
      throw TestFailure(description:"A different WebKit store must not activate the extension")
   } catch ExtensionLimit.access {}
   try lib.setEnabled(false,id:id)
   try require(lib.controller.extensionContexts.isEmpty)
   try lib.remove(id:id)
   try require(lib.items.isEmpty)
   print("CORE VERIFIED",name)
 }
}
