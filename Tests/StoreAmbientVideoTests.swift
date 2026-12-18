import AppKit
import AVFoundation
import Network
import WebKit

@main enum AmbientVideoTests {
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
    let tmp=FileManager.default.temporaryDirectory.appendingPathComponent("aer-ambient-probe-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:tmp,withIntermediateDirectories:true)
    defer{try? FileManager.default.removeItem(at:tmp)}
    let movie=try await makeMovie(tmp)
    let base=URL(fileURLWithPath:CommandLine.arguments[1])
    let id="paponcgjfojgemddooebbgniglhkajkj"
    let package=try Data(contentsOf:base.appendingPathComponent(id+".crx"))
    try await exercise(id:id,data:package,movie:movie,tmp:tmp)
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
   for i in 0..<60 {
    for _ in 0..<100 {if input.isReadyForMoreMediaData{break};try await Task.sleep(for:.milliseconds(12))}
    var buffer:CVPixelBuffer?
    guard input.isReadyForMoreMediaData,let pool=a.pixelBufferPool,CVPixelBufferPoolCreatePixelBuffer(nil,pool,&buffer)==kCVReturnSuccess,let buffer else {
      throw TestFailure(description:"Synthetic movie frame unavailable")
    }
    CVPixelBufferLockBaseAddress(buffer,[])
    if let ptr=CVPixelBufferGetBaseAddress(buffer) {
      // Four-second loop: two seconds warm red, two seconds blue (little-endian BGRA).
      let color:UInt32 = i<30 ? 0xfff82010 : 0xff1020f8
      for y in 0..<192 {
        ptr.advanced(by:y*CVPixelBufferGetBytesPerRow(buffer)).assumingMemoryBound(to:UInt32.self).initialize(repeating:color,count:320)
      }
    }
    CVPixelBufferUnlockBaseAddress(buffer,[])
    try require(a.append(buffer,withPresentationTime:CMTime(value:Int64(i),timescale:15)))
   }
   input.markAsFinished();await w.finishWriting()
   try require(w.status == .completed)
   return try Data(contentsOf:file).base64EncodedString()
 }
 @available(macOS 15.4, *)
 @MainActor static func exercise(id:String,data:Data,movie:String,tmp:URL)async throws{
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
   let installed=try await lib.install(id:id,fetch:{_ in data},isCurrent:{true}) {
     $0.sites == ["https://www.youtube.com/*"] && $0.permissions == ["storage"]
   }
   guard installed,let ctx=lib.controller.extensionContexts.first else{throw TestFailure(description:"Ambient installation failed")}
   let own=URL(string:"https://www.youtube.com/watch?v=abcdefghijk")!,other=URL(string:"https://aer-unselected.invalid/watch?v=abcdefghijk")!
   try require(ctx.hasAccess(to:own) && !ctx.hasAccess(to:other) && !ctx.hasAccess(to:URL(string:"http://www.youtube.com/watch")!))
   try require(!ctx.hasAccessToAllHosts && !ctx.hasAccessToAllURLs && !ctx.hasAccessToPrivateData)
   let cfg=WKWebViewConfiguration()
   cfg.websiteDataStore=ds; cfg.mediaTypesRequiringUserActionForPlayback=[]
   lib.configure(cfg)
   let screen=NSScreen.main?.visibleFrame ?? .init(x:0,y:0,width:1200,height:750)
   let win=NSWindow(contentRect:.init(x:screen.midX-350,y:screen.midY-245,width:700,height:490),styleMask:[.titled,.closable],backing:.buffered,defer:false)
   win.title="aer – local ambient video fixture"
   win.isReleasedWhenClosed=false; win.ignoresMouseEvents=true
   win.level = .floating; win.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
   let page=WKWebView(frame:win.frame,configuration:cfg)
   win.contentView=page;NSApp.activate(ignoringOtherApps:true);win.makeKeyAndOrderFront(nil)
   defer{win.orderOut(nil)}
   @MainActor func navigate(_ url:URL)async throws {
    lib.updateActiveWebView(nil)
    page.loadHTMLString("""
    <!doctype html><html dark><head>
    <meta http-equiv="Content-Security-Policy" content="connect-src 'none'; img-src data: webkit-extension:; media-src data:; frame-src 'none'; worker-src blob:;">
    <title>Local ambient fixture</title>
    <style>
      html{background:#0f0f0f;--yt-spec-base-background:#0f0f0f}
      body{margin:0}
      ytd-app,#content,ytd-watch-flexy,ytd-player{display:block}
      #content{position:relative;isolation:isolate;min-height:100vh}
      #player-container-inner{position:absolute;top:calc(50vh - 144px);left:calc(50vw - 240px)}
      ytd-player,#movie_player,.html5-video-container,video{width:480px;height:288px;display:block}
      .ytp-right-controls{position:absolute;bottom:0;right:0}
    </style>
    <script>
      window.traces=[];
      window.addEventListener('error',e=>traces.push('error '+(e.message||e.target.tagName)),true);
      window.addEventListener('unhandledrejection',e=>traces.push('rejection '+String(e.reason)));
      document.addEventListener('ytal-message',e=>{try{const o=JSON.parse(e.detail);traces.push((o.injectedScript?'in:':'out:')+o.type)}catch{}});
    </script>
    </head><body>
    <ytd-app><div id="masthead-container"></div><div id="content" class="ytd-app"><ytd-watch-flexy>
    <div id="player-container-inner"><ytd-player><div id="movie_player" class="html5-video-player playing-mode">
    <div class="html5-video-container"><video class="html5-main-video" crossorigin="anonymous" muted loop playsinline autoplay width="480" height="288" style="width:480px;height:288px;top:0px;left:0px"
     src="data:video/mp4;base64,\(movie)"></video></div>
    <div class="ytp-right-controls"><button class="ytp-button ytp-settings-button"><svg viewBox="0 0 24 24" width="24" height="24"></svg></button></div>
    </div></ytd-player></div></ytd-watch-flexy><div id="secondary"></div></div></ytd-app>
    </body></html>
    """,baseURL:url)
    for _ in 0..<55 {try await Task.sleep(for:.milliseconds(85));if page.url==url && !page.isLoading{break}}
    try require(page.url==url && !page.isLoading)
    lib.updateActiveWebView(page)
   }
   let noEffects="!document.querySelector('html[data-ambientlight-enabled],.ambientlight,.ytp-ambientlight-settings-button,script[src*=\"injected.js\"],link[href*=\"content.css\"]')"
   try await navigate(other)
   try await Task.sleep(for:.milliseconds(500))
   try require(try await page.evaluateJavaScript(noEffects) as? Bool == true,"Unexpected effect on unrelated host")
   print("PASS Ambient signed install, refusal, scoped host, unrelated origin denied")
   try await navigate(own)
   let diagnostics = #"""
   (() => {
     const q=s=>document.querySelector(s),v=q('video'),p=q('canvas.ambientlight__projector');
     let pixel='';
     if(p?.width && p.height) {
       try {
         const c=document.createElement('canvas');c.width=c.height=16;
         const g=c.getContext('2d');g.drawImage(p,0,0,16,16);
         const d=g.getImageData(0,0,16,16).data;
         let r=0,b=0;for(let i=0;i<d.length;i+=4){r+=d[i]*d[i+3]/255;b+=d[i+2]*d[i+3]/255}
         pixel=[Math.round(r/256),Math.round(b/256)]
       }catch(e){pixel=String(e)}
     }
     return JSON.stringify({path:location.pathname,visibility:document.visibilityState,video:[v.readyState,v.paused,v.currentTime,v.videoWidth],
       css:!!q('link[href*="content.css"]')?.sheet,script:!!q('script[src*="injected.js"]'),
       button:q('.ytp-ambientlight-settings-button')?.className,enabled:!!q('html[data-ambientlight-enabled]'),
       painted:p?[p.width,p.height,p.getBoundingClientRect().width,pixel]:null,
       events:traces.slice(-12),alert:q('div[style*="999999"]')?.innerText?.slice(0,340),warning:q('.ytpa-warning')?.textContent?.slice(0,150)});
   })()
   """#
   // Sample the composited WebKit page, not just the canvas bitmap. Both bands are outside
   // the actual video rect. The synthetic page has no colored background or test lighting.
   @MainActor func sample(_ left:Double,_ right:Double,_ mid:Double) async throws -> Int {
      let snap=try await page.takeSnapshot(configuration:nil)
      guard let cg=snap.cgImage(forProposedRect:nil,context:nil,hints:nil) else {throw TestFailure(description:"Missing snapshot")}
      let rep=NSBitmapImageRep(cgImage:cg)
      let sx=Double(rep.pixelsWide)/Double(page.bounds.width),sy=Double(rep.pixelsHigh)/Double(page.bounds.height)
      var sum=0.0, count=0
      for dx in [8.0,16.0,24.0,32.0] {
        for x in [left-dx,right+dx] {
          for y in [mid-48,mid-24,mid,mid+24,mid+48] {
            let px=Int(x*sx),py=Int(y*sy)
            if px>=0 && px<rep.pixelsWide && py>=0 && py<rep.pixelsHigh,
               let color=rep.colorAt(x:px,y:py)?.usingColorSpace(.sRGB) {
               sum+=Double(color.redComponent-color.blueComponent)*255;count+=1
            }
          }
        }
      }
      try require(count==40,"Not enough off-player pixels")
      return Int(sum/Double(count))
   }
   var red=false,blue=false
   var minScore=255,maxScore = -255
   for i in 0..<95 {
     try await Task.sleep(for:.milliseconds(155))
     if i==1 || i%14==6 {print("Ambient",try await page.evaluateJavaScript(diagnostics) ?? "?",ctx.errors.map{($0 as NSError).code})}
     let probe=try await page.evaluateJavaScript(#"""
      (() => {
       const v=document.querySelector('video'),r=v.getBoundingClientRect();
       const p=document.querySelector('html[data-ambientlight-enabled] canvas.ambientlight__projector');
       if(!p||!p.width||!p.height||!p.getBoundingClientRect().width||v.paused||v.readyState<2||!r.width)return [];
       return [v.currentTime,r.left,r.right,r.top+r.height/2];
      })()
      """#)
     guard let a=probe as? [NSNumber],a.count==4 else{continue}
     let t=a[0].doubleValue
     if t<0.38 || (1.8...2.38).contains(t) || t>3.8 { continue }
     let score=try await sample(a[1].doubleValue,a[2].doubleValue,a[3].doubleValue)
     minScore=min(minScore,score);maxScore=max(maxScore,score)
     if t<2 && score>15 && !red {red=true;print("Ambient red frame",t,"outside video R-B:",score)}
     if t>2 && score < -15 && !blue {blue=true;print("Ambient blue frame",t,"outside video R-B:",score)}
     if red && blue {break}
   }
   print("Ambient outside video R-B range",minScore,maxScore,try await page.evaluateJavaScript(diagnostics) ?? "?")
   try require(red && blue,"No verified color-changing ambient light beyond the player bounds")
   _=try await page.evaluateJavaScript("history.pushState({},'', '/');document.dispatchEvent(new Event('yt-navigate-finish'));true")
   for _ in 0..<36 {
     if try await page.evaluateJavaScript("!document.documentElement.hasAttribute('data-ambientlight-enabled')") as? Bool == true { break }
     try await Task.sleep(for:.milliseconds(100))
   }
   try require(try await page.evaluateJavaScript("!document.documentElement.hasAttribute('data-ambientlight-enabled')") as? Bool == true,"Light stayed enabled after leaving watch")
   try lib.setEnabled(false,id:id)
   try require(lib.controller.extensionContexts.isEmpty)
   try await navigate(own)
   try await Task.sleep(for:.milliseconds(500))
   try require(try await page.evaluateJavaScript(noEffects) as? Bool == true,"Injection persisted after disable and reload")
   try lib.remove(id:id)
   try require(lib.items.isEmpty)
   print("CORE VERIFIED Ambient: real red/blue light outside local H.264 player, SPA hide, disable, remove")
 }
}
