import AppKit
import CryptoKit
import Network
import WebKit

@main enum EyeDropperCommandTests {
 @MainActor static func main() async {
  do {
   guard #available(macOS 15.4,*) else{return}
   _=NSApplication.shared
   NSApp.setActivationPolicy(.prohibited)
   try await test()
  } catch {reportTestFailure(error)}
 }
 @available(macOS 15.4, *)
 @MainActor static func test() async throws {
  let root=FileManager.default.temporaryDirectory.appendingPathComponent("aer-eyedropper-"+UUID().uuidString)
  let id="hmdcmlfkchdmnmnmheododdhjedfccka"
  let bytes=try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1]).appendingPathComponent(id+".crx"))
  try require(SHA256.hash(data:bytes).map{String(format:"%02x",$0)}.joined()=="831f62cc5abb38d8e2f2be3616ba1a445f27655cf7ecdd444718647ad54e512f")
  let params=NWParameters.tcp
  params.requiredInterfaceType = .loopback
  let sink=try NWListener(using:params,on:.any)
  sink.newConnectionHandler={$0.cancel()};sink.start(queue:.main)
  defer {sink.cancel()}
  for _ in 0..<40{if sink.port != nil {break};try await Task.sleep(for:.milliseconds(50))}
  guard let port=sink.port else {throw TestFailure(description:"No offline sink")}
  let store=WKWebsiteDataStore.nonPersistent()
  var proxy=ProxyConfiguration(httpCONNECTProxy:.hostPort(host:"127.0.0.1",port:port));proxy.allowFailover=false
  store.proxyConfigurations=[proxy]
  let lib=ExtensionLibrary(root:root,dataStore:store)
  defer{lib.shutdown();try? FileManager.default.removeItem(at:root)}
  await lib.restore()
  let added=try await lib.install(id:id,fetch:{_ in bytes},isCurrent:{true}){item in
   item.onDemand && item.hasCommands && item.sites.isEmpty && item.permissions == ["activeTab","scripting","storage"]
  }
  guard added,let ctx=lib.controller.extensionContexts.first else{throw TestFailure(description:"Eye Dropper not reviewed")}
  let cfg=WKWebViewConfiguration();cfg.websiteDataStore=store;lib.configure(cfg)
  let page=WKWebView(frame:.init(x:0,y:0,width:720,height:520),configuration:cfg)
  let win=NSWindow(contentRect:.init(x:-12500,y:-12500,width:720,height:520),styleMask:.borderless,backing:.buffered,defer:false)
  win.isReleasedWhenClosed=false;win.alphaValue=0;win.ignoresMouseEvents=true;win.contentView=page;win.orderBack(nil)
  defer{win.orderOut(nil)}
  @MainActor func show(_ url:URL) async throws {
   lib.updateActiveWebView(nil)
   page.loadHTMLString("<!doctype html><meta http-equiv='Content-Security-Policy' content=\"default-src 'none'; style-src 'unsafe-inline'; img-src data:\"><body style='background:#22aa55;width:100vw;height:100vh;margin:0'>Synthetic swatch</body>",baseURL:url)
   for _ in 0..<40 {try await Task.sleep(for:.milliseconds(75));if page.url==url && !page.isLoading{break}}
   try require(page.url==url && !page.isLoading)
   lib.updateActiveWebView(page)
  }
  let first=URL(string:"https://example.org/")!,second=URL(string:"https://example.net/")!
  try await show(URL(string:"https://chromewebstore.google.com/")!)
  try require(lib.menuItems(id:id).isEmpty)
  try await show(first)
  guard let m=lib.menuItems(id:id).first,let a=m.action,let t=m.target else {throw TestFailure(description:"No scoped command")}
  try require(m.keyEquivalent.isEmpty && ctx.openTabs.isEmpty && !ctx.hasAccess(to:first))
  try require(NSApp.sendAction(a,to:t,from:m))
  var observed=""
  for _ in 0..<80 {
   try await Task.sleep(for:.milliseconds(150))
   observed=(try? await page.evaluateJavaScript("""
   document.dispatchEvent(new MouseEvent('mousemove',{bubbles:true,clientX:120,clientY:120}));
   (document.querySelector('#eye-dropper-overlay')?'overlay ':'')+(document.querySelector('#color-tooltip')?.style.backgroundColor||'');
   """) as? String) ?? ""
   if observed.contains("34, 170, 85"){break}
  }
  print("Actual color result:",observed,"WebKit:",ctx.errors.map{($0 as NSError).localizedDescription})
  try require(observed.contains("34, 170, 85"),"Original picker must sample the synthetic color")
  try require(!ctx.hasAccess(to:first) && ctx.currentPermissionMatchPatterns.isEmpty)
  try await show(second)
  _=NSApp.sendAction(a,to:t,from:m)
  try await Task.sleep(for:.milliseconds(300))
  let overlay=try await page.evaluateJavaScript("Boolean(document.querySelector('#eye-dropper-overlay'))") as? Bool
  try require(overlay==false && ctx.openTabs.isEmpty && !ctx.hasAccessToPrivateData)
  try lib.setEnabled(false,id:id)
  try require(lib.menuItems(id:id).isEmpty && lib.controller.extensionContexts.isEmpty)
  try lib.remove(id:id)
  print("PASS fixed synthetic color, no shortcut, no stale-page access, disable and remove")
 }
}
