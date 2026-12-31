import AppKit
import Foundation
import QuartzCore
import WebKit

enum SleepInspection {
    case ready(PageSleepSnapshot)
    case playback, unavailable
}

struct PageSleepSnapshot {
    let url: URL
    let scrollPosition: CGPoint
    fileprivate let generation: Int
    fileprivate let document: UUID
    let needsConfirmation: Bool
    let permitsWakePreview: Bool
}

/// A page can capture for a cross-origin frame. Keep the requesting origins
/// until its next document commits, including requests WebKit asks about.
struct MediaCaptureOrigins {
    private struct DeviceOrigins {
        private var origins: Set<String> = []
        private var overflowed = false
        private var revoked: Set<String> = []
        private var revokedOverflow = false

        mutating func record(_ origin: String) {
            revoked.remove(origin)
            if origins.contains(origin) { return }
            if origins.count < 128 { origins.insert(origin) }
            else { overflowed = true }
        }

        func contains(_ origin: String) -> Bool {
            // WebKit stops capture for the whole view. If a document exceeds
            // the bound, conservatively revoke that device for any origin.
            overflowed || origins.contains(origin)
        }

        mutating func revoke(_ origin: String) {
            if origins.contains(origin) { revoked.insert(origin) }
            else if overflowed { revokedOverflow = true }
        }

        var mustStop: Bool { revokedOverflow || !revoked.isEmpty }
    }

    private var camera = DeviceOrigins()
    private var microphone = DeviceOrigins()

    mutating func record(_ origin: String, type: WKMediaCaptureType, decision: WKPermissionDecision) {
        guard decision == .prompt || decision == .grant else { return }
        switch type {
        case .camera: camera.record(origin)
        case .microphone: microphone.record(origin)
        case .cameraAndMicrophone:
            camera.record(origin)
            microphone.record(origin)
        @unknown default: break
        }
    }

    func containsCamera(_ origin: String) -> Bool { camera.contains(origin) }
    func containsMicrophone(_ origin: String) -> Bool { microphone.contains(origin) }
    mutating func revokeCamera(_ origin: String) { camera.revoke(origin) }
    mutating func revokeMicrophone(_ origin: String) { microphone.revoke(origin) }
    var mustStopCamera: Bool { camera.mustStop }
    var mustStopMicrophone: Bool { microphone.mustStop }
}

@MainActor final class TabOverviewSnapshots {
    private struct Entry {
        let id: String
        let url: URL
        let image: NSImage
    }

    private var entries: [Entry] = []
    private var pending: [String: UUID] = [:]

    func invalidate(_ id: String) {
        pending[id] = nil
        entries.removeAll { $0.id == id }
    }

    func removeAll() {
        pending.removeAll()
        entries.removeAll()
    }

    func image(for id: String, url: URL?) -> NSImage? {
        guard let url else { return nil }
        return entries.first { $0.id == id && $0.url == url }?.image
    }

    func capture(id: String, view: WKWebView, completion: ((NSImage) -> Void)? = nil) {
        guard pending[id] == nil, view.window != nil, !view.isLoading,
              let url = view.url, let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              view.bounds.width >= 40, view.bounds.height >= 40 else { return }
        let config = WKSnapshotConfiguration()
        // Bound portrait and narrow panes as well as landscape windows.
        let scale = min(1, 840 / max(view.bounds.width, view.bounds.height))
        config.snapshotWidth = NSNumber(value: Double(view.bounds.width * scale))
        config.afterScreenUpdates = false
        let ticket = UUID()
        pending[id] = ticket
        view.takeSnapshot(with: config) { [weak self, weak view] image, _ in
            guard let self, self.pending[id] == ticket else { return }
            self.pending[id] = nil
            guard let view, view.url == url, let image else { return }
            self.entries.removeAll { $0.id == id }
            self.entries.append(Entry(id: id, url: url, image: image))
            if self.entries.count > 14 { self.entries.removeFirst(self.entries.count - 14) }
            completion?(image)
        }
    }
}

enum PageReveal {
    static let animationKey = "aer-page-reveal"
    // Core Animation stores CATransition under this key regardless of the caller's key.
    static let transitionKey = "transition"

    static var systemLimitsMotion: Bool {
        let info = ProcessInfo.processInfo
        return info.isLowPowerModeEnabled || info.thermalState == .serious || info.thermalState == .critical
    }

    static func enabled(_ appearance: BrowserAppearance, reduceMotion: Bool, powerLimited: Bool) -> Bool {
        appearance.interfaceAnimations && !reduceMotion && !(appearance.savePower && powerLimited)
    }

    // A short ramp on both ends avoids an abrupt jump in luminance when
    // crossing from a dark site to a light one, or back again.
    static var timing: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.34, 0.04, 0.36, 1)
    }

    static let switchDuration = 0.17

    static func crossfade(on layer: CALayer) {
        let fade = CATransition()
        fade.type = .fade
        fade.duration = switchDuration
        fade.timingFunction = timing
        layer.add(fade, forKey: transitionKey)
    }

    // Only affect the presentation layer. WebKit remains fully interactive,
    // even if a replacement navigation interrupts the animation.
    static func play(on layer: CALayer) {
        // A first paint during a tab crossfade must not dim the incoming
        // page a second time, exposing the window background mid-transition.
        guard !(layer.superlayer?.animation(forKey: transitionKey) is CATransition) else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.62
        fade.toValue = layer.opacity
        fade.duration = 0.18
        fade.timingFunction = timing
        layer.add(fade, forKey: animationKey)
    }
}

@MainActor final class WebPage: NSObject, WKNavigationDelegate, WKUIDelegate {
    let id: String
    let webView: WKWebView
    private weak var model: BrowserModel?
    #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
    func activateMusicSource() {
        guard !stopped, let model, model.activeID != id else { return }
        model.activatePage(id)
    }
    #endif
    private var observations: [NSKeyValueObservation] = []
    private var stateUpdateQueued = false

    private func queueStateUpdate() {
        guard !stateUpdateQueued, !stopped else { return }
        stateUpdateQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.stateUpdateQueued = false
            self.model?.webStateChanged(self.id)
        }
    }

    private let iconLoader = SiteIconLoader()
    private let documentReadyHandler = DocumentReadyHandler()
    private static let documentReadyName = "aerDocumentReady"
    private static let contextLinkName = "aerContextLink"
    private static let scrollPositionName = "aerScrollPosition"
    private var permitsSnapshot = false
    var canCapturePreview: Bool {
        permitsSnapshot && canInspectForSleep && model?.isPrivate == false && wakeCover == nil
    }

    private final class WakeCover: NSImageView {
        weak var owner: WebPage?

        // A click on a stale frame must not activate an unrelated live link.
        override func mouseDown(with event: NSEvent) { owner?.dismissWakeCover() }
        override func rightMouseDown(with event: NSEvent) { owner?.dismissWakeCover() }
        override func scrollWheel(with event: NSEvent) {
            owner?.dismissWakeCover()
            owner?.webView.scrollWheel(with: event)
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            owner?.wakeCover === self ? super.hitTest(point) : nil
        }
    }

    private var wakeCover: WakeCover?
    private var wakeURL: URL?
    private var wakeStartGeneration = 0

    func prepareWake(_ image: NSImage?, url: URL, icon: NSImage?) {
        let cover = WakeCover()
        cover.owner = self
        cover.setAccessibilityElement(false)
        if let image {
            cover.identifier = NSUserInterfaceItemIdentifier("aer-wake-cover")
            cover.imageScaling = .scaleAxesIndependently
            cover.image = image
        } else {
            // No screenshot is retained for sensitive pages. Use only the
            // existing tab icon, without requesting anything from the site.
            cover.identifier = NSUserInterfaceItemIdentifier("aer-wake-icon")
            cover.imageScaling = .scaleNone
            let mark = icon ?? NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
            let badge = mark?.copy() as? NSImage
            badge?.size = NSSize(width: 28, height: 28)
            cover.image = badge
        }
        cover.autoresizingMask = [.width, .height]
        cover.wantsLayer = true
        wakeURL = url
        wakeStartGeneration = navigationGeneration
        wakeCover = cover
        // A stalled or script-free document must never retain the preview.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self, weak cover] in
            if let self, self.wakeCover === cover { self.dismissWakeCover() }
        }
    }

    func mountWakeCover(in host: NSView) {
        guard let cover = wakeCover, cover.superview !== host, webView.superview === host else { return }
        cover.frame = host.bounds
        host.addSubview(cover, positioned: .above, relativeTo: webView)
    }

    func dismissWakeCover(animated: Bool = false) {
        guard let cover = wakeCover else { return }
        wakeURL = nil
        wakeCover = nil
        guard animated, cover.window != nil else { cover.removeFromSuperview(); return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = PageReveal.timing
            cover.animator().alphaValue = 0
        } completionHandler: { cover.removeFromSuperview() }
    }

    private var documentCommitted = false
    private var documentIsReady = false
    private var navigationIsPending = false
    private(set) var navigationGeneration = 0
    #if AER_BUILD_PREVIEW || AER_BACK_HISTORY_TESTING
    private var backHistorySnapshotURL: URL?
    #endif
    private var fetchedIconGeneration: Int?
    private var activeNavigation: WKNavigation?
    private var iconRequested = false
    private var navigationURL: URL?
    private var pendingActionURL: URL?
    private var preparingDNSRetry = false
    private weak var dnsRetryNavigation: WKNavigation?
    private var committedDocumentURL: URL?
    private var stopped = false
    private var contentBlockingURL: URL?
    private var committedContentBlockingURL: URL?
    private let inheritedContentBlockingURL: URL?
    var contentBlockingContextURL: URL? { contentBlockingURL }
    private var appliedContentRules: WKContentRuleList?
    private var contentPolicyRequests: [UUID: ContentBlockingDecision] = [:]
    private var pendingNavigationCanReload = false
    private var currentDocumentCanReload = false
    private var hasVisitedMultipleOrigins = false
    private let instanceID = UUID()
    private var hasRelatedWindow = false
    private var pendingDialogSheets: [NSWindow] = []
    private weak var websiteDialogSheet: NSWindow?
    private var websiteDialogTimes: [TimeInterval] = []
    private var websiteDialogsSuppressed = false
    private var pendingScrollPosition: CGPoint?
    private var pendingScrollURL: URL?
    private var pendingScrollNavigation: WKNavigation?
    private var readyDocumentToken: String?
    private var mediaCaptureOrigins = MediaCaptureOrigins()
    private var passwordBridge: PasswordDOMBridge?
    private var lastToolbarColor: NSColor?
    private var lastDocumentBackgroundColor: NSColor?

    // WebKit includes outstanding images and frames in isLoading. Chrome tracks
    // the main document becoming usable while those requests keep running.
    var showsNavigationLoading: Bool { preparingDNSRetry || (navigationIsPending && webView.isLoading) }
    var toolbarColor: NSColor? {
        guard !stopped else { return nil }
        guard documentCommitted else { return lastToolbarColor }
        if let color = webView.themeColor ?? webView.underPageBackgroundColor {
            lastToolbarColor = color
        }
        return lastToolbarColor
    }
    var documentBackgroundColor: NSColor? {
        guard !stopped else { return nil }
        if documentCommitted, let color = webView.underPageBackgroundColor {
            lastDocumentBackgroundColor = color
        }
        return lastDocumentBackgroundColor
    }
    var navigationProgress: Double { documentIsReady ? 1 : webView.estimatedProgress }
    // A failed provisional load makes WKWebView.url revert to the previous
    // document. Keep the attempted address until it commits or is cancelled.
    var effectiveURL: URL? { navigationURL ?? webView.url }
    // A local-cache placeholder does not establish ownership by this document.
    // New navigation invalidates the generation before its metadata changes.
    var hasCurrentDocumentIcon: Bool { fetchedIconGeneration == navigationGeneration }
    var zoomURL: URL? { committedDocumentURL }
    var secureSiteOrigin: String? {
        guard !stopped, documentCommitted, webView.hasOnlySecureContent,
              committedDocumentURL?.scheme?.lowercased() == "https",
              let origin = SiteOrigin.key(committedDocumentURL),
              SiteOrigin.key(effectiveURL) == origin else { return nil }
        return origin
    }

    // A manual request may include a provisional navigation. Bind consent to
    // the same renderer, navigation generation and destination, even on reload.
    func matchesSleepDocument(_ snapshot: PageSleepSnapshot) -> Bool {
        !stopped && instanceID == snapshot.document && navigationGeneration == snapshot.generation &&
            effectiveURL == snapshot.url
    }

    func sleepSnapshot(manual: Bool = false) async -> PageSleepSnapshot? {
        guard case let .ready(snapshot) = await inspectSleep(manual: manual) else { return nil }
        return snapshot
    }

    func inspectSleep(manual: Bool) async -> SleepInspection {
        guard !stopped, let url = effectiveURL,
              manual || (canInspectForSleep && !hasVisitedMultipleOrigins) else { return .unavailable }
        let generation = navigationGeneration
        return await withCheckedContinuation { continuation in
            let request = PageSleepRequest(continuation)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { request.finish(.unavailable) }
            webView.requestMediaPlaybackState { [weak self] state in
                guard !request.finished, let self, !self.stopped,
                      self.navigationGeneration == generation,
                      manual || (state == .none && self.canInspectForSleep) else {
                    request.finish(.unavailable); return
                }
                self.webView.evaluateJavaScript(Self.sleepInspectionScript, in: nil, in: .defaultClient) { [weak self] result in
                    guard !request.finished, let self, !self.stopped,
                          self.navigationGeneration == generation, self.effectiveURL == url else {
                        request.finish(.unavailable); return
                    }
                    let info = (try? result.get()) as? [String: Any]
                    // A paused WebKit session may coexist with a playing element.
                    if state == .playing || info?["playing"] as? Bool == true {
                        guard manual && info?["silentVideoOnly"] as? Bool == true else {
                            request.finish(.playback); return
                        }
                    }
                    let x = info?["x"] as? Double ?? .nan
                    let y = info?["y"] as? Double ?? .nan
                    let validPosition = x.isFinite && y.isFinite && x >= 0 && y >= 0
                    // Discarding tab-local state needs consent even when its
                    // last frame is safe to display after that consent.
                    let clean = self.canInspectForSleep && !self.hasVisitedMultipleOrigins && state == .none &&
                        info?["safe"] as? Bool == true && validPosition
                    let safe = clean && info?["temporaryState"] as? Bool == false
                    let preview = clean && info?["preview"] as? Bool == true && self.canCapturePreview
                    guard manual || safe else { request.finish(.unavailable); return }
                    let position = validPosition ? CGPoint(x: x, y: y) : .zero
                    request.finish(.ready(PageSleepSnapshot(url: url, scrollPosition: position, generation: generation,
                        document: self.instanceID, needsConfirmation: !safe, permitsWakePreview: preview)))
                }
            }
        }
    }

    func isCurrentSleepSnapshot(_ snapshot: PageSleepSnapshot) -> Bool {
        canInspectForSleep && matchesSleepDocument(snapshot)
    }

    // A provisional or POST document must never be replayed by restoring its
    // history item. After confirmation, wake it with the saved address only.
    var restorableSleepHistory: Any? {
        guard currentDocumentCanReload, documentCommitted, !navigationIsPending, navigationURL == nil else { return nil }
        return webView.interactionState
    }

    private var canInspectForSleep: Bool {
        !stopped && documentCommitted && documentIsReady && !navigationIsPending && !webView.isLoading &&
        currentDocumentCanReload && !hasRelatedWindow && pendingDialogSheets.isEmpty &&
        webView.fullscreenState == .notInFullscreen &&
        webView.cameraCaptureState == .none && webView.microphoneCaptureState == .none &&
        ["http", "https"].contains(webView.url?.scheme?.lowercased() ?? "") && navigationURL == nil
    }

    /// Native interactionState restores the history list; a separate position
    /// avoids relying on WebKit restoring the scroll of an evicted document.
    func restoreScrollPosition(_ position: CGPoint, for url: URL? = nil) {
        guard position.x.isFinite, position.y.isFinite, position.x >= 0, position.y >= 0, !stopped else { return }
        pendingScrollPosition = position
        pendingScrollURL = url ?? webView.url
        pendingScrollNavigation = activeNavigation
        if documentIsReady && !webView.isLoading { applyPendingScrollPosition() }
    }

    private func applyPendingScrollPosition() {
        guard let position = pendingScrollPosition, let documentToken = readyDocumentToken else { return }
        guard pendingScrollNavigation == nil || pendingScrollNavigation === activeNavigation else {
            clearPendingScrollPosition(); return
        }
        let expectedURL = pendingScrollURL
        clearPendingScrollPosition()
        guard webView.url == expectedURL else { return }
        // Native interactionState can apply its own scroll after didFinish.
        // Let its initial rendering settle before restoring our newer snapshot.
        webView.callAsyncJavaScript("""
            const activity = window.__aerSleepActivity;
            if (window.__aerDocumentReadyToken !== expectedToken || location.href !== restoreURL) return;
            await Promise.race([
                new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))),
                new Promise(resolve => setTimeout(resolve, 80))
            ]);
            if (!activity || window.__aerSleepActivity !== activity || activity.userInteracted || location.href !== restoreURL) return;
            window.__aerRestoringScroll = true;
            try {
                const until = performance.now() + 1800;
                do {
                    if (window.__aerSleepActivity !== activity || activity.userInteracted || location.href !== restoreURL || window.__aerDocumentReadyToken !== expectedToken) return;
                    window.scrollTo(\(position.x), \(position.y));
                    if (Math.abs(scrollX - \(position.x)) < 1 && Math.abs(scrollY - \(position.y)) < 1) break;
                    await new Promise(resolve => setTimeout(resolve, 60));
                } while (performance.now() < until);
            } finally { window.__aerRestoringScroll = false; }
            """, arguments: ["expectedToken": documentToken, "restoreURL": expectedURL?.absoluteString ?? ""], in: nil, in: .defaultClient) { _ in }
    }

    private func clearPendingScrollPosition() {
        pendingScrollPosition = nil
        pendingScrollURL = nil
        pendingScrollNavigation = nil
    }

    /// A final bounded sample catches a last scroll immediately followed by Quit.
    func captureScrollPosition() async {
        guard !stopped, model?.isPrivate == false, documentCommitted, documentIsReady,
              !navigationIsPending, pendingScrollPosition == nil,
              let url = webView.url, PageScrollPosition.permits(url) else { return }
        let generation = navigationGeneration
        await withCheckedContinuation { continuation in
            let request = ScrollCaptureRequest(continuation)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { request.finish() }
            webView.evaluateJavaScript("({x:scrollX,y:scrollY,url:location.href,restoring:window.__aerRestoringScroll===true})", in: nil, in: .defaultClient) { [weak self] result in
                defer { request.finish() }
                guard !request.finished, let self, !self.stopped, self.navigationGeneration == generation,
                      self.webView.url == url, !self.navigationIsPending,
                      case .success(let value) = result, let body = value as? [String: Any],
                      body["url"] as? String == url.absoluteString, body["restoring"] as? Bool == false,
                      let x = body["x"] as? Double, let y = body["y"] as? Double else { return }
                self.model?.pageScrollChanged(self.id, url: url, position: PageScrollPosition(x: x, y: y))
            }
        }
    }

    fileprivate func scrollPositionChanged(_ message: WKScriptMessage) {
        guard !stopped, let model, !model.isPrivate || model.preferences.appearance.showReadingProgress,
              documentCommitted, documentIsReady, !navigationIsPending,
              pendingScrollPosition == nil, message.name == Self.scrollPositionName,
              message.frameInfo.isMainFrame, message.webView === webView,
              let body = message.body as? [String: Any], let token = body["token"] as? String, token.count <= 96,
              let text = body["url"] as? String, text.utf8.count <= 32768, let url = URL(string: text),
              let x = body["x"] as? Double, let y = body["y"] as? Double,
              webView.url == url, PageScrollPosition(x: x, y: y).isValid else { return }
        let generation = navigationGeneration
        webView.evaluateJavaScript("window.__aerDocumentReadyToken", in: nil, in: .defaultClient) { [weak self] result in
            guard let self, !self.stopped, self.navigationGeneration == generation, self.webView.url == url,
                  !self.navigationIsPending, case .success(let value) = result, value as? String == token else { return }
            self.model?.pageScrollChanged(self.id, url: url, position: PageScrollPosition(x: x, y: y))
            if let extent = body["extent"] as? Double {
                self.model?.pageReadingPositionChanged(self.id, url: url, position: y, extent: extent)
            }
        }
    }

    private static let scrollPositionScript = """
        (() => {
            let timer = null;
            const publish = () => {
                timer = null;
                if (window.__aerRestoringScroll || !window.__aerDocumentReadyToken) return;
                const root = document.scrollingElement;
                const extent = root ? Math.max(0, root.scrollHeight - root.clientHeight) : 0;
                window.webkit.messageHandlers.aerScrollPosition.postMessage({token: window.__aerDocumentReadyToken,
                    url: location.href, x: Math.max(0,scrollX), y: Math.max(0,scrollY), extent});
            };
            window.addEventListener('scroll', () => { if (timer === null) timer = setTimeout(publish, 180); }, {passive:true});
            window.addEventListener('pagehide', publish, {passive:true});
        })();
        """

    private static let sleepActivityScript = """
        (() => {
            const activity = { edited: false, userInteracted: false };
            for (const event of ['beforeinput', 'input', 'change'])
                window.addEventListener(event, () => { activity.edited = true; }, true);
            for (const event of ['pointerdown', 'wheel', 'touchmove', 'keydown'])
                window.addEventListener(event, () => { activity.userInteracted = true; }, {capture: true, passive: true});
            Object.defineProperty(window, '__aerSleepActivity', {value: activity});
        })();
        """

    private static let sleepInspectionScript = """
        (() => {
            const position = {x: scrollX, y: scrollY};
            const playing = Array.from(document.querySelectorAll('video, audio')).filter(m => !m.paused && !m.ended);
            if (playing.length) {
                // Silent autoplay banners are not music. Keep ambiguous embedded players protected.
                const silentVideoOnly = playing.every(m => m.tagName === 'VIDEO' && (m.muted || m.volume === 0)) &&
                    !document.querySelector('iframe, frame, object, embed');
                return {...position, safe: false, playing: true, silentVideoOnly};
            }
            const activity = window.__aerSleepActivity;
            if (!activity || activity.edited || document.readyState !== 'complete' || window.opener ||
                document.designMode === 'on') return {...position, safe: false};
            // A new WKWebView has a different sessionStorage namespace even
            // after native history restoration. Keep tab-scoped login/drafts
            // alive rather than losing them during automatic discard.
            const embedded = !!document.querySelector('iframe, frame, object, embed');
            let temporaryState = window.sessionStorage.length > 0 || embedded;
            for (const control of document.querySelectorAll('input, textarea, select')) {
                if (control.tagName === 'SELECT') {
                    const options = Array.from(control.options);
                    const hasDefault = options.some(option => option.defaultSelected);
                    // A script may select the site's initial language. Preserve
                    // the sleep warning and keep checking for actual drafts.
                    if (options.some((option, index) => option.selected !== (hasDefault ? option.defaultSelected : !control.multiple && index === 0)))
                        temporaryState = true;
                } else if (control.type === 'checkbox' || control.type === 'radio') {
                    if (control.checked !== control.defaultChecked) temporaryState = true;
                } else if (control.type === 'file') {
                    if (control.files && control.files.length) return {...position, safe: false};
                } else if (control.value !== control.defaultValue) return {...position, safe: false};
            }
            return {safe: true, temporaryState, preview: !embedded, ...position};
        })();
        """

    private static let userAgentSuffix: String = {
        // Bare WKWebView omits Safari's compatibility tokens. Some sites then
        // return fallback pages. Use the installed system Safari version while
        // retaining aer's identity; the engine remains the system WebKit.
        let safariURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari")
        let version = safariURL.flatMap { Bundle(url: $0)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String }
        let validVersion = version.flatMap { value in
            value.count <= 32 && value.range(of: "^[0-9]+(?:\\.[0-9]+)*$", options: .regularExpression) != nil ? value : nil
        }
        return validVersion.map { "Version/\($0) Safari/605.1.15 aer/0.1" } ?? "Safari/605.1.15 aer/0.1"
    }()

    static func makeEmptyView(model: BrowserModel, websiteDataStore: WKWebsiteDataStore?,
                              configuration suppliedConfiguration: WKWebViewConfiguration? = nil) -> WKWebView {
        let configuration = suppliedConfiguration ?? WKWebViewConfiguration()
        if suppliedConfiguration == nil {
            configuration.websiteDataStore = websiteDataStore ?? .default()
            configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
            configuration.applicationNameForUserAgent = Self.userAgentSuffix
        }
        // DOM fullscreen is opt-in for WKWebView (public since macOS 12.3).
        // Normalize related website-created configurations as well as new tabs;
        // WebKit owns the fullscreen window and restores this same live view.
        configuration.preferences.isElementFullscreenEnabled = true
        // Related popup configurations inherit the opener's controller. Each
        // page needs its own handler while preserving WebKit's related view.
        configuration.userContentController = WKUserContentController()
        if !model.isPrivate { model.extensionHost?.configure(configuration) }
        return WKWebView(frame: .zero, configuration: configuration)
    }

    init(id: String, model: BrowserModel, websiteDataStore: WKWebsiteDataStore? = nil,
         preparedView: WKWebView? = nil, configuration suppliedConfiguration: WKWebViewConfiguration? = nil,
         inheritedContentBlockingURL: URL? = nil) {
        self.id = id
        self.model = model
        self.inheritedContentBlockingURL = inheritedContentBlockingURL
        self.contentBlockingURL = inheritedContentBlockingURL
        hasRelatedWindow = suppliedConfiguration != nil
        if suppliedConfiguration == nil, let preparedView {
            webView = preparedView
        } else {
            webView = Self.makeEmptyView(model: model, websiteDataStore: websiteDataStore,
                                         configuration: suppliedConfiguration)
        }
        super.init()
        if !model.isPrivate, model.passwords.enabled {
            let bridge = PasswordDOMBridge(pageID: id, webView: webView, isActive: { [weak self] in
                guard let self, !self.stopped, let model = self.model else { return false }
                return model.activeID == self.id && self.webView.window?.isKeyWindow == true
            })
            passwordBridge = bridge
            bridge.permitsSaving = { [weak model] origin in model?.passwords.offersSaving(for: origin) == true }
            bridge.permitsFilling = { [weak model] in model?.passwords.offersFilling == true }
            bridge.onFocus = { [weak model, weak bridge] target in
                guard let bridge else { return }
                model?.passwords.offerFill(target, bridge: bridge)
            }
            bridge.onSubmission = { [weak model] submission in model?.passwords.offerSave(submission) }
            bridge.onInvalidate = { [weak model] closing in model?.passwords.invalidate(pageID: id, closing: closing) }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(preparePeekMenu(_:)),
                                               name: NSMenu.didBeginTrackingNotification, object: nil)
        documentReadyHandler.owner = self
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
        if !model.isPrivate {
            model.musicPlayback.install(on: webView)
            model.islandPocket.installLinkTracking(on: webView)
        }
        #endif
        let controller = webView.configuration.userContentController
        controller.addUserScript(WKUserScript(source: Self.sleepActivityScript,
                                               injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient))
        controller.add(documentReadyHandler, contentWorld: .defaultClient, name: Self.documentReadyName)
        controller.add(documentReadyHandler, contentWorld: .defaultClient, name: Self.contextLinkName)
        // Only pass the clicked address to the native menu. No request is made on hover or right-click.
        controller.addUserScript(WKUserScript(source: """
            window.addEventListener('contextmenu', event => {
                if (!event.isTrusted) return;
                const link = event.composedPath().find(node => node.matches?.('a[href],area[href]'));
                const href = link?.href;
                window.webkit.messageHandlers.\(Self.contextLinkName).postMessage(
                    typeof href === 'string' && href.length <= 8192 ? href : '');
            }, true);
            """, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient))
        if !model.isPrivate || model.preferences.appearance.showReadingProgress {
            controller.add(documentReadyHandler, contentWorld: .defaultClient, name: Self.scrollPositionName)
            controller.addUserScript(WKUserScript(source: Self.scrollPositionScript,
                                                  injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient))
        }
        controller.addUserScript(WKUserScript(
            source: """
                window.__aerDocumentReadyToken = Date.now().toString(36) + '-' + Math.random().toString(36).slice(2);
                window.webkit.messageHandlers.\(Self.documentReadyName).postMessage(window.__aerDocumentReadyToken);
                """,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        // One navigation updates URL, title, progress and security together.
        // Read the latest values once at the end of the main-queue turn.
        let changed: () -> Void = { [weak self] in
            if Thread.isMainThread { MainActor.assumeIsolated { self?.queueStateUpdate() } }
            else { DispatchQueue.main.async { [weak self] in self?.queueStateUpdate() } }
        }
        observations = [
            webView.observe(\.cameraCaptureState, options: [.new]) { [weak self] _, _ in
                DispatchQueue.main.async { [weak self] in self?.enforceCaptureRevocations() }
            },
            webView.observe(\.microphoneCaptureState, options: [.new]) { [weak self] _, _ in
                DispatchQueue.main.async { [weak self] in self?.enforceCaptureRevocations() }
            },
            webView.observe(\.isLoading, options: [.new]) { _, _ in changed() },
            webView.observe(\.hasOnlySecureContent, options: [.new]) { _, _ in changed() },
            webView.observe(\.estimatedProgress, options: [.new]) { _, _ in changed() },
            webView.observe(\.themeColor, options: [.new]) { _, _ in changed() },
            webView.observe(\.underPageBackgroundColor, options: [.new]) { _, _ in changed() },
            webView.observe(\.canGoBack, options: [.new]) { _, _ in changed() },
            webView.observe(\.canGoForward, options: [.new]) { _, _ in changed() },
            webView.observe(\.url, options: [.new]) { _, _ in changed() },
            webView.observe(\.title, options: [.new]) { _, _ in changed() }
        ]
        // Related blank/blob windows can issue resources without a fresh HTTP
        // document navigation. Reuse the opener's already prepared base list.
        applyContentBlocking()
    }

    func load(_ url: URL) { load(URLRequest(url: url)) }

    func load(_ request: URLRequest) {
        guard let url = request.url else { return }
        cancelContentPolicies()
        dismissPendingDialogs()
        pendingNavigationCanReload = request.httpMethod == "GET"
        clearPendingScrollPosition()
        navigationURL = url
        // Keep the existing document at its own zoom until another host commits.
        // A restored view can use its saved zoom before the first paint.
        if committedDocumentURL == nil { model?.applySiteZoom(id, url: url) }
        beginNavigation()
        activeNavigation = webView.load(request)
    }

    func retryWithEncryptedDNS(_ url: URL) {
        load(url)
        // A redirect is still part of this navigation, even if the host changes.
        dnsRetryNavigation = activeNavigation
        model?.webStateChanged(id)
    }

    func finishDNSPreparation() {
        preparingDNSRetry = false
        model?.webStateChanged(id)
    }

    func reload() {
        cancelContentPolicies()
        dismissPendingDialogs()
        pendingNavigationCanReload = currentDocumentCanReload
        clearPendingScrollPosition()
        navigationURL = webView.url
        beginNavigation()
        activeNavigation = webView.reload()
        model?.webStateChanged(id)
    }

    func stopNavigation() {
        cancelContentPolicies()
        clearPendingScrollPosition()
        navigationURL = nil
        endNavigation()
        restoreDocumentContentBlocking()
        webView.stopLoading()
        model?.applySiteZoom(id, url: committedDocumentURL)
        model?.webStateChanged(id)
    }

    func applyAppearance(effectiveDark: Bool) {
        let dark = model?.isPrivate == true || effectiveDark
        webView.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        // WebKit chooses the page/overscroll background from the document.
        // A site's deliberately light canvas must remain readable in dark chrome.
        webView.underPageBackgroundColor = nil
        // Avoid starting a script evaluation in the empty initial document.
        guard webView.url != nil || hasRequestedPageDarkening else { return }
        updatePageDarkening(enabled: dark
                            && (model?.preferences.appearance.darkenLightPages ?? false))
    }

    // Once injected, a styled document may return from WebKit's back/forward
    // cache. Until then ordinary theme switches need no script evaluation.
    private var hasRequestedPageDarkening = false

    private func updatePageDarkening(enabled: Bool) {
        guard enabled || hasRequestedPageDarkening else { return }
        hasRequestedPageDarkening = true
        let script = """
        (() => {
            const marker = 'data-aer-darken-light-pages';
            document.querySelectorAll('style[' + marker + ']').forEach(style => style.remove());
            if (!\(enabled ? "true" : "false") || !document.documentElement || !document.body) return;
            const body = getComputedStyle(document.body).backgroundColor;
            const root = getComputedStyle(document.documentElement).backgroundColor;
            const parse = value => {
                const parts = value.match(/[\\d.]+/g);
                if (!parts || parts.length < 3) return null;
                if (parts.length > 3 && Number(parts[3]) < 0.5) return null;
                return parts.slice(0, 3).map(Number);
            };
            const color = parse(body) || parse(root) || [255, 255, 255];
            if (0.2126 * color[0] + 0.7152 * color[1] + 0.0722 * color[2] < 160) return;
            const style = document.createElement('style');
            style.setAttribute(marker, '');
            style.textContent = 'html { filter: invert(1) hue-rotate(180deg) !important; background: white !important; } img, video, canvas, svg, picture, iframe { filter: invert(1) hue-rotate(180deg) !important; }';
            document.documentElement.appendChild(style);
        })()
        """
        webView.evaluateJavaScript(script, in: nil, in: .defaultClient) { _ in }
    }

    func stop() {
        stopped = true
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
        model?.musicPlayback.detach(webView)
        #endif
        passwordBridge?.stop()
        passwordBridge = nil
        cancelContentPolicies()
        dismissPendingDialogs()
        if webView.cameraCaptureState != .none { webView.setCameraCaptureState(.none, completionHandler: {}) }
        if webView.microphoneCaptureState != .none { webView.setMicrophoneCaptureState(.none, completionHandler: {}) }
        mediaCaptureOrigins = MediaCaptureOrigins()
        clearPendingScrollPosition()
        iconLoader.cancel()
        navigationURL = nil
        endNavigation()
        NotificationCenter.default.removeObserver(self, name: NSMenu.didBeginTrackingNotification, object: nil)
        documentReadyHandler.owner = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.documentReadyName, contentWorld: .defaultClient)
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.contextLinkName, contentWorld: .defaultClient)
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.scrollPositionName, contentWorld: .defaultClient)
        webView.stopLoading()
        observations.removeAll()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        contextLink = nil
        if pendingScrollPosition != nil {
            if let intended = pendingScrollNavigation, intended !== navigation { clearPendingScrollPosition() }
            else { pendingScrollNavigation = navigation }
        }
        dismissPendingDialogs()
        iconLoader.cancel()
        navigationURL = pendingActionURL ?? webView.url ?? navigationURL
        pendingActionURL = nil
        beginNavigation()
        activeNavigation = navigation
        iconRequested = false
        if wakeURL == nil || navigationURL != wakeURL {
            model?.setPageIcon(id, image: nil)
        }
        model?.navigationStarted(id)
    }
    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        if navigation === activeNavigation { dismissWakeCover() }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard navigation === activeNavigation else { return }
        websiteDialogsSuppressed = false
        mediaCaptureOrigins = MediaCaptureOrigins()
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
        model?.musicPlayback.clear(webView)
        #endif
        documentCommitted = true
        currentDocumentCanReload = pendingNavigationCanReload
        // sessionStorage belongs to the whole tab, with a separate namespace
        // for each origin. An earlier origin is inaccessible from the current
        // document, so do not discard a tab after it has crossed origins.
        if let previous = SiteOrigin.key(committedDocumentURL), let current = SiteOrigin.key(webView.url), previous != current {
            hasVisitedMultipleOrigins = true
        }
        committedDocumentURL = webView.url
        contentBlockingURL = Self.contentBlockingContext(for: webView.url, inheriting: contentBlockingURL)
        committedContentBlockingURL = contentBlockingURL
        applyContentBlocking()
        navigationURL = nil
        pendingActionURL = nil
        model?.applySiteZoom(id, url: webView.url)
        model?.webStateChanged(id)
        revealOnFirstPaint()
    }

    private var canReveal: Bool {
        guard let model, !stopped, webView.window != nil, model.visiblePageIDs.contains(id),
              let scheme = webView.url?.scheme, scheme == "https" || scheme == "http" else { return false }
        return PageReveal.enabled(model.preferences.appearance,
                                  reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
                                  powerLimited: PageReveal.systemLimitsMotion)
    }

    private func revealOnFirstPaint() {
        guard wakeCover != nil || canReveal else { return }
        let generation = navigationGeneration
        let restoringPreview = wakeCover != nil
        // Commit may precede the first meaningful pixels by seconds. The signal
        // is advisory: neither loading nor interaction waits for the observer.
        webView.callAsyncJavaScript("""
            if (PerformanceObserver.supportedEntryTypes?.includes("paint")) {
                const fresh = await new Promise(resolve => {
                    const observer = new PerformanceObserver(list => {
                        const paint = list.getEntriesByName("first-contentful-paint")[0];
                        if (!paint) return;
                        observer.disconnect();
                        clearTimeout(timer);
                        resolve(performance.now() - paint.startTime < 100);
                    });
                    const timer = setTimeout(() => { observer.disconnect(); resolve(false); }, 3000);
                    observer.observe({type: "paint", buffered: true});
                });
                if (!fresh) return false;
            } else {
                if (document.readyState === "loading")
                    await new Promise(resolve => document.addEventListener("DOMContentLoaded", resolve, {once:true}));
                await new Promise(resolve => requestAnimationFrame(resolve));
            }
            return !document.hidden && !window.__aerSleepActivity?.userInteracted;
            """, arguments: [:], in: nil, in: .defaultClient) { [weak self] result in
            guard let self, generation == self.navigationGeneration else { return }
            if restoringPreview {
                self.dismissWakeCover(animated: self.canReveal)
                return
            }
            guard case .success(let painted) = result, painted as? Bool == true, self.canReveal,
                  let layer = self.webView.layer else { return }
            PageReveal.play(on: layer)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard navigation === activeNavigation else { return }
        documentIsReady = true
        navigationURL = nil
        pendingActionURL = nil
        navigationIsPending = false
        model?.navigationFinished(id)
        if let cover = wakeCover {
            // Empty documents may never publish a contentful paint.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) { [weak self, weak cover] in
                if let self, self.wakeCover === cover { self.dismissWakeCover(animated: self.canReveal) }
            }
        }
        applyAppearance(effectiveDark: webView.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        requestIconIfNeeded()
        applyPendingScrollPosition()
        #if AER_BUILD_PREVIEW || AER_BACK_HISTORY_TESTING
        if let model, model.backHistoryWebView === webView, let url = backHistorySnapshotURL {
            model.backHistorySnapshots.capture(webView, url: url)
        }
        #endif
    }

    fileprivate func documentReady(_ message: WKScriptMessage) {
        guard documentCommitted, message.name == Self.documentReadyName,
              message.frameInfo.isMainFrame, message.webView === webView,
              let token = message.body as? String else { return }
        let generation = navigationGeneration
        // Compare in the isolated world so history.replaceState cannot discard
        // readiness, and a queued message from a replaced document cannot end
        // the next navigation (including a reload of the same URL).
        webView.evaluateJavaScript("window.__aerDocumentReadyToken", in: nil, in: .defaultClient) { [weak self] result in
            guard let self, self.documentCommitted, self.navigationGeneration == generation,
                  case .success(let value) = result, let currentToken = value as? String,
                  currentToken == token else { return }
            self.documentIsReady = true
            self.navigationIsPending = false
            self.readyDocumentToken = token
            self.model?.webStateChanged(self.id)
            self.requestIconIfNeeded()
            if !self.webView.isLoading { self.applyPendingScrollPosition() }
        }
    }

    private func beginNavigation() {
        preparingDNSRetry = false
        permitsSnapshot = false
        if navigationGeneration != wakeStartGeneration || navigationURL != wakeURL { dismissWakeCover() }
        webView.layer?.removeAnimation(forKey: PageReveal.animationKey)
        #if AER_BUILD_PREVIEW || AER_BACK_HISTORY_TESTING
        backHistorySnapshotURL = nil
        #endif
        model?.pageFind.invalidate(webView)
        model?.pagePrint.invalidate(webView)
        passwordBridge?.invalidateNavigation()
        navigationGeneration &+= 1
        readyDocumentToken = nil
        documentCommitted = false
        documentIsReady = false
        navigationIsPending = true
    }

    private func endNavigation() {
        preparingDNSRetry = false
        dismissWakeCover()
        webView.layer?.removeAnimation(forKey: PageReveal.animationKey)
        model?.pageFind.invalidate(webView)
        model?.pagePrint.invalidate(webView)
        passwordBridge?.invalidateNavigation()
        navigationGeneration &+= 1
        readyDocumentToken = nil
        clearPendingScrollPosition()
        documentCommitted = false
        documentIsReady = false
        navigationIsPending = false
        activeNavigation = nil
        pendingActionURL = nil
    }

    private func requestIconIfNeeded() {
        guard !iconRequested else { return }
        iconRequested = true
        let generation = navigationGeneration
        iconLoader.load(from: webView, permitsRequest: { [weak self] url, pageURL in
            guard let self, let model = self.model, !self.stopped else { return false }
            return !model.shouldBlockContent(at: pageURL) || !ContentBlocker.blocksIconRequest(url, pageURL: pageURL)
        }) { [weak self] image in
            guard let self, self.navigationGeneration == generation else { return }
            if image != nil { self.fetchedIconGeneration = generation }
            self.model?.setPageIcon(self.id, image: image)
        }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard navigation === activeNavigation else { return }
        endNavigation()
        restoreDocumentContentBlocking()
        model?.applySiteZoom(id, url: committedDocumentURL)
        report(error, provisional: true, isRetry: navigation === dnsRetryNavigation)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard navigation === activeNavigation else { return }
        endNavigation()
        restoreDocumentContentBlocking()
        model?.applySiteZoom(id, url: committedDocumentURL)
        report(error)
    }
    private func report(_ error: Error, provisional: Bool = false, isRetry: Bool = false) {
        let nsError = error as NSError
        guard nsError.code != NSURLErrorCancelled else {
            navigationURL = nil
            model?.webStateChanged(id)
            return
        }
        if let failedURL = nsError.userInfo[NSURLErrorFailingURLErrorKey] as? URL {
            navigationURL = failedURL
            #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_DNS_TESTING
            if Self.allowsDNSRetry(nsError, provisional: provisional, canReload: pendingNavigationCanReload, isRetry: isRetry),
               model?.startDNSRetry(for: self, url: failedURL, failureMessage: Self.navigationFailureKey(for: error)) == true {
                preparingDNSRetry = true
                model?.webStateChanged(id)
                return
            }
            #endif
        }
        model?.webStateChanged(id)
        model?.navigationFailed(id, message: Self.navigationFailureKey(for: error))
    }

    /// Browser status follows the app language without changing website text.
    static func navigationFailureMessage(for error: Error) -> String {
        AerL10n.string(navigationFailureKey(for: error))
    }

    static func allowsDNSRetry(_ error: NSError, provisional: Bool, canReload: Bool, isRetry: Bool = false) -> Bool {
        provisional && canReload && !isRetry && error.domain == NSURLErrorDomain &&
            [NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed].contains(error.code)
    }

    private static func navigationFailureKey(for error: Error) -> String {
        let error = error as NSError
        guard error.domain == NSURLErrorDomain else {
            return "Couldn't load this page. Check the address or try again."
        }
        switch error.code {
        case NSURLErrorTimedOut:
            return "This page took too long to respond. Try again."
        case NSURLErrorNotConnectedToInternet:
            return "You're offline. Check your internet connection and try again."
        case NSURLErrorNetworkConnectionLost:
            return "The connection was interrupted. Try again."
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
            return "DNS couldn't find this website. Check the address or try another network."
        case NSURLErrorCannotConnectToHost:
            return "Couldn't connect to this website. Check the address and try again."
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
             NSURLErrorServerCertificateNotYetValid, NSURLErrorClientCertificateRejected,
             NSURLErrorClientCertificateRequired:
            return "Couldn't establish a secure connection to this website."
        case NSURLErrorHTTPTooManyRedirects:
            return "This website redirected too many times."
        case NSURLErrorCannotDecodeRawData, NSURLErrorCannotDecodeContentData, NSURLErrorCannotParseResponse:
            return "Couldn't read this website's response. Try again."
        default:
            return "Couldn't load this page. Check the address or try again."
        }
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        #if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
        model?.musicPlayback.clear(webView)
        #endif
        cancelContentPolicies()
        endNavigation()
        model?.passwords.invalidate(pageID: id, closing: true)
        model?.navigationFailed(id, message: "This page stopped responding. Reload it to try again.")
    }

    /// Update only this engine's list; other native rules remain untouched.
    /// Changing protection never reloads documents, forms, media or POST bodies.
    func applyContentBlocking() {
        let enabled = !stopped && model?.shouldBlockContent(at: contentBlockingURL ?? effectiveURL) == true
        let desired = enabled ? model?.contentBlocker.preparedList : nil
        guard desired !== appliedContentRules else { return }
        let controller = webView.configuration.userContentController
        if let appliedContentRules { controller.remove(appliedContentRules) }
        if let desired { controller.add(desired) }
        appliedContentRules = desired
    }

    private func restoreDocumentContentBlocking() {
        contentBlockingURL = committedDocumentURL == nil ? inheritedContentBlockingURL : committedContentBlockingURL
        applyContentBlocking()
    }

    private static func contentBlockingContext(for url: URL?, inheriting origin: URL?) -> URL? {
        guard let url else { return nil }
        if let key = SiteOrigin.key(url) { return URL(string: key) }
        if url.scheme?.lowercased() == "blob" {
            // A blob carries its creator's origin, not the top-level blob scheme.
            return SiteOrigin.key(URL(string: String(url.absoluteString.dropFirst(5)))).flatMap(URL.init(string:))
        }
        if ["about:blank", "about:srcdoc"].contains(url.absoluteString) { return origin }
        return nil
    }

    private func prepareContentBlocking(for url: URL, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        cancelContentPolicies()
        guard !stopped, let model else { decisionHandler(.cancel); return }
        // Prepare the shared base even for an exempt initial address: a redirect
        // may finish on a protected origin. Keep the current document's policy
        // until the final response, so provisional failures cannot exempt it.
        guard model.preferences.blockAds else { decisionHandler(.allow); return }
        let blocker = model.contentBlocker
        if blocker.preparedList != nil { decisionHandler(.allow); return }
        let token = UUID()
        let request = ContentBlockingDecision(decisionHandler)
        contentPolicyRequests[token] = request
        // Do not hold the page/view while WebKit compiles. Closing the tab
        // resolves the pending handler immediately; the shared compile continues.
        Task { @MainActor [weak self] in
            do {
                _ = try await blocker.prepare()
                guard let self, !self.stopped, self.contentPolicyRequests.removeValue(forKey: token) != nil else {
                    request.finish(.cancel); return
                }
                self.model?.contentBlockingPrepared()
                self.applyContentBlocking()
                request.finish(.allow)
            } catch {
                guard let self, !self.stopped, self.contentPolicyRequests.removeValue(forKey: token) != nil else {
                    request.finish(.cancel); return
                }
                self.model?.contentBlockingFailed()
                // A rule-store failure must not prevent ordinary browsing.
                request.finish(.allow)
            }
        }
    }

    private func cancelContentPolicies() {
        let requests = Array(contentPolicyRequests.values)
        contentPolicyRequests.removeAll()
        requests.forEach { $0.finish(.cancel) }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { decisionHandler(.cancel); return }
        passwordBridge?.recordNavigation(navigationAction)
        if navigationAction.shouldPerformDownload {
            if navigationAction.targetFrame?.isMainFrame != false { finishDownloadNavigation() }
            decisionHandler(.download)
            return
        }
        if navigationAction.targetFrame?.isMainFrame == true,
           peekLink(navigationAction) || appendBackgroundLink(navigationAction) {
            decisionHandler(.cancel)
            return
        }
        let scheme = url.scheme?.lowercased() ?? ""
        if ["http", "https", "about", "blob"].contains(scheme) {
            // Fragment/history actions can change URL without starting a new
            // document. Promote this address only for a provisional load.
            if navigationAction.targetFrame?.isMainFrame == true {
                pendingActionURL = url
                pendingNavigationCanReload = ["http", "https"].contains(scheme) &&
                    navigationAction.request.httpMethod?.uppercased() == "GET" &&
                    navigationAction.navigationType != .formResubmitted
            }
            if navigationAction.targetFrame?.isMainFrame == true && ["http", "https"].contains(scheme) {
                prepareContentBlocking(for: url, decisionHandler: decisionHandler)
            } else { decisionHandler(.allow) }
        } else if navigationAction.targetFrame?.isMainFrame == false && ["data", "blob"].contains(scheme) {
            decisionHandler(.allow)
        } else {
            if navigationAction.navigationType == .linkActivated, ["mailto", "tel"].contains(scheme) {
                NSWorkspace.shared.open(url)
            }
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let disposition = (navigationResponse.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition")?
            .split(separator: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !navigationResponse.canShowMIMEType || disposition == "attachment" {
            // WebKit reports its policy interruption before didBecome. End the
            // page navigation now so that expected interruption is not an error.
            if navigationResponse.isForMainFrame { finishDownloadNavigation() }
            decisionHandler(.download)
        } else {
            // The final redirect destination controls subresources. Downloads
            // leave the visible document's existing protection unchanged.
            if navigationResponse.isForMainFrame {
                #if AER_BUILD_PREVIEW || AER_BACK_HISTORY_TESTING
                backHistorySnapshotURL = model?.isPrivate == false && BackHistorySnapshots.permits(navigationResponse.response)
                    ? navigationResponse.response.url : nil
                #endif
                if let http = navigationResponse.response as? HTTPURLResponse {
                    permitsSnapshot = (200..<300).contains(http.statusCode) &&
                        http.value(forHTTPHeaderField: "Cache-Control")?.lowercased().contains("no-store") != true
                }
                if wakeURL != navigationResponse.response.url ||
                    (!permitsSnapshot && wakeCover?.identifier?.rawValue == "aer-wake-cover") {
                    dismissWakeCover()
                }
                contentBlockingURL = Self.contentBlockingContext(for: navigationResponse.response.url, inheriting: contentBlockingURL)
                applyContentBlocking()
            }
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        if navigationAction.targetFrame?.isMainFrame != false { finishDownloadNavigation() }
        model?.downloads.adopt(download, from: webView)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        if navigationResponse.isForMainFrame { finishDownloadNavigation() }
        model?.downloads.adopt(download, from: webView)
    }

    // macOS context-menu downloads bypass both public navigation didBecome
    // callbacks. WebKit delivers the same public WKDownload through this SPI
    // delegate selector; retain its native request, image bytes and frame context.
    // Recheck this bridge with system WebKit updates (not an App Store API).
    @objc(_webView:contextMenuDidCreateDownload:)
    func contextMenuDidCreateDownload(_ webView: WKWebView, download: WKDownload) {
        guard !stopped, webView === self.webView, let model else { download.cancel(nil); return }
        model.downloads.adopt(download, from: webView, explicitlyRequested: true)
    }

    private func finishDownloadNavigation() {
        navigationURL = nil
        endNavigation()
        restoreDocumentContentBlocking()
        model?.webStateChanged(id)
    }

    private struct ContextLink {
        let url: URL
        let origin: CGPoint?
        let time = ProcessInfo.processInfo.systemUptime
    }

    private var contextLink: ContextLink?

    private func takePeekOrigin() -> CGPoint? {
        guard let click = model?.pendingPeekClick else { return nil }
        model?.pendingPeekClick = nil
        guard ProcessInfo.processInfo.systemUptime - click.time < 1,
              let content = webView.window?.contentView,
              webView.visibleRect.contains(webView.convert(click.point, from: nil)) else { return nil }
        let local = content.convert(click.point, from: nil)
        return CGPoint(x: local.x, y: content.isFlipped ? local.y : content.bounds.maxY - local.y)
    }

    fileprivate func recordContextLink(_ message: WKScriptMessage) {
        guard !stopped, message.name == Self.contextLinkName, message.webView === webView else { return }
        contextLink = nil
        guard let raw = message.body as? String, let url = URL(string: raw), BrowserModel.canPeek(url) else { return }
        contextLink = ContextLink(url: url, origin: takePeekOrigin())
    }

    // WebKit tracks its own menu rather than asking WKWebView for an NSView menu.
    @objc private func preparePeekMenu(_ notification: Notification) {
        guard let link = contextLink else { return }
        contextLink = nil
        guard !stopped, webView.window?.isKeyWindow == true,
              ProcessInfo.processInfo.systemUptime - link.time < 1,
              let menu = notification.object as? NSMenu,
              menu.items.contains(where: { $0.identifier?.rawValue.contains("CopyLink") == true }) else { return }
        let item = NSMenuItem(title: AerL10n.string("Peek Link"), action: #selector(peekFromMenu(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = link
        item.identifier = NSUserInterfaceItemIdentifier("aer-peek-link")
        item.image = NSImage(systemSymbolName: "eye", accessibilityDescription: nil)
        menu.insertItem(item, at: 0)
    }

    @objc private func peekFromMenu(_ item: NSMenuItem) {
        guard !stopped, let link = item.representedObject as? ContextLink else { return }
        model?.showLinkPeek(link.url, openerID: id, origin: link.origin)
    }

    private func peekLink(_ action: WKNavigationAction) -> Bool {
        guard !stopped, action.navigationType == .linkActivated, action.buttonNumber == 1,
              action.modifierFlags.intersection([.command, .shift, .option, .control]) == .shift,
              !action.shouldPerformDownload, action.request.httpMethod == "GET",
              action.request.httpBody == nil, action.request.httpBodyStream == nil,
              let url = action.request.url else { return false }
        return model?.showLinkPeek(url, openerID: id, origin: takePeekOrigin()) == true
    }

    private func appendBackgroundLink(_ action: WKNavigationAction) -> Bool {
        let flags = action.modifierFlags.intersection([.command, .shift, .option, .control])
        // WKNavigationAction uses button masks, not NSEvent's button indexes.
        let primaryButton = 1 << 0
        let middleButton = 1 << 2
        let backgroundGesture = (action.buttonNumber == primaryButton && flags == .command) ||
            (action.buttonNumber == middleButton && flags.isEmpty)
        // Preserve scripted popups, forms, subframes and downloads.
        guard !stopped, backgroundGesture, action.navigationType == .linkActivated,
              action.sourceFrame.isMainFrame, !action.shouldPerformDownload else { return false }
        return model?.appendBackgroundLink(action.request, openerID: id) == true
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // WebKit's automatic-window preference rejects unsolicited script popups.
        if navigationAction.targetFrame == nil {
            // Only handle modified links after WebKit has allowed the new window.
            if peekLink(navigationAction) || appendBackgroundLink(navigationAction) { return nil }
            hasRelatedWindow = true
            return model?.openFromWebsite(configuration: configuration, request: navigationAction.request, openerID: id,
                                          sourceOrigin: navigationAction.sourceFrame.securityOrigin)
        }
        return nil
    }

    func webViewDidClose(_ webView: WKWebView) {
        model?.closePage(id)
    }

    func revokeMediaCapture(forOrigin origin: String, camera: Bool, microphone: Bool) {
        guard !stopped, SiteOrigin.key(URL(string: origin)) == origin else { return }
        let topLevelMatches = SiteOrigin.key(webView.url) == origin
        if camera, topLevelMatches || mediaCaptureOrigins.containsCamera(origin) {
            if topLevelMatches { mediaCaptureOrigins.record(origin, type: .camera, decision: .prompt) }
            mediaCaptureOrigins.revokeCamera(origin)
        }
        if microphone, topLevelMatches || mediaCaptureOrigins.containsMicrophone(origin) {
            if topLevelMatches { mediaCaptureOrigins.record(origin, type: .microphone, decision: .prompt) }
            mediaCaptureOrigins.revokeMicrophone(origin)
        }
        enforceCaptureRevocations()
    }

    private func enforceCaptureRevocations() {
        guard !stopped else { return }
        // A system prompt can finish after the setting changes. The capture
        // state observer also applies revocations to that late-starting stream.
        if mediaCaptureOrigins.mustStopCamera && webView.cameraCaptureState != .none {
            webView.setCameraCaptureState(.none, completionHandler: {})
        }
        if mediaCaptureOrigins.mustStopMicrophone && webView.microphoneCaptureState != .none {
            webView.setMicrophoneCaptureState(.none, completionHandler: {})
        }
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        guard !stopped else { decisionHandler(.deny); return }
        let key = SiteOrigin.key(protocol: origin.protocol, host: origin.host, port: origin.port)
        let decision = model?.mediaCaptureDecision(forOrigin: key, type: type) ?? .deny
        if let key { mediaCaptureOrigins.record(key, type: type, decision: decision) }
        decisionHandler(decision)
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        guard let window = websiteDialogWindow() else { completionHandler(); return }
        let alert = siteAlert(message, frame: frame)
        alert.addButton(withTitle: AerL10n.string("OK"))
        presentWebsiteDialog(alert, in: window) { _ in completionHandler() }
    }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        guard let window = websiteDialogWindow() else { completionHandler(false); return }
        let alert = siteAlert(message, frame: frame)
        alert.addButton(withTitle: AerL10n.string("OK")); alert.addButton(withTitle: AerL10n.string("Cancel"))
        presentWebsiteDialog(alert, in: window) { response in completionHandler(response == .alertFirstButtonReturn) }
    }
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        guard let window = websiteDialogWindow() else { completionHandler(nil); return }
        let alert = siteAlert(prompt, frame: frame)
        let input = NSTextField(string: String((defaultText ?? "").unicodeScalars.prefix(4000)))
        input.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        alert.accessoryView = input
        alert.addButton(withTitle: AerL10n.string("OK")); alert.addButton(withTitle: AerL10n.string("Cancel"))
        presentWebsiteDialog(alert, in: window) { response in completionHandler(response == .alertFirstButtonReturn ? input.stringValue : nil) }
    }

    private func websiteDialogWindow() -> NSWindow? {
        guard !stopped, !websiteDialogsSuppressed, let model, model.activeID == id, !model.isUtilityTabSelected,
              let window = webView.window, window.isKeyWindow, window.attachedSheet == nil else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        websiteDialogTimes.removeAll { now - $0 >= 10 }
        guard websiteDialogTimes.count < 6 else { return nil }
        websiteDialogTimes.append(now)
        return window
    }

    private func presentWebsiteDialog(_ alert: NSAlert, in window: NSWindow,
                                      completion: @escaping (NSApplication.ModalResponse) -> Void) {
        let suppressionResponse: NSApplication.ModalResponse =
            alert.buttons.count == 1 ? .alertSecondButtonReturn : .alertThirdButtonReturn
        alert.addButton(withTitle: AerL10n.string("Stop Website Dialogs"))
        let sheet = alert.window
        websiteDialogSheet = sheet
        pendingDialogSheets.append(sheet)
        alert.beginSheetModal(for: window) { [weak self] response in
            self?.pendingDialogSheets.removeAll { $0 === sheet }
            if self?.websiteDialogSheet === sheet { self?.websiteDialogSheet = nil }
            if response == suppressionResponse { self?.websiteDialogsSuppressed = true }
            completion(response)
        }
    }

    func dismissWebsiteDialog() {
        guard let sheet = websiteDialogSheet else { return }
        sheet.sheetParent?.endSheet(sheet, returnCode: .cancel)
    }

    private func siteAlert(_ message: String, frame: WKFrameInfo) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = frame.securityOrigin.host
        alert.informativeText = String(message.unicodeScalars.prefix(4000))
        return alert
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        guard !stopped else { completionHandler(nil); return }
        let panel = NSOpenPanel()
        panel.title = AerL10n.string("Choose a file")
        panel.prompt = AerL10n.string("Open")
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = !parameters.allowsDirectories
        if let window = webView.window {
            pendingDialogSheets.append(panel)
            panel.beginSheetModal(for: window) { [weak self] response in
                self?.pendingDialogSheets.removeAll { $0 === panel }
                completionHandler(response == .OK ? panel.urls : nil)
            }
        } else { completionHandler(nil) }
    }

    private func dismissPendingDialogs() {
        let sheets = pendingDialogSheets
        pendingDialogSheets.removeAll()
        for sheet in sheets {
            if let panel = sheet as? NSOpenPanel { panel.cancel(nil) }
            else { sheet.sheetParent?.endSheet(sheet, returnCode: .cancel) }
        }
    }
}

@MainActor private final class PageSleepRequest {
    private var continuation: CheckedContinuation<SleepInspection, Never>?
    var finished: Bool { continuation == nil }

    init(_ continuation: CheckedContinuation<SleepInspection, Never>) {
        self.continuation = continuation
    }

    func finish(_ snapshot: SleepInspection) {
        let completion = continuation
        continuation = nil
        completion?.resume(returning: snapshot)
    }
}

// WKUserContentController retains its handlers. This forwarder keeps the
// document-ready signal from creating a WebPage/WebView retain cycle.
@MainActor private final class DocumentReadyHandler: NSObject, WKScriptMessageHandler {
    weak var owner: WebPage?
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        owner?.recordContextLink(message)
        owner?.documentReady(message)
        owner?.scrollPositionChanged(message)
    }
}

@MainActor private final class ScrollCaptureRequest {
    private var continuation: CheckedContinuation<Void, Never>?
    var finished: Bool { continuation == nil }
    init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }
    func finish() {
        let pending = continuation
        continuation = nil
        pending?.resume()
    }
}

/// WebKit policy handlers must be resolved exactly once, including tab closure
/// while an engine task is in flight. This object owns no page or native view.
@MainActor private final class ContentBlockingDecision {
    private var handler: ((WKNavigationActionPolicy) -> Void)?
    init(_ handler: @escaping (WKNavigationActionPolicy) -> Void) { self.handler = handler }
    func finish(_ policy: WKNavigationActionPolicy) {
        let callback = handler
        handler = nil
        callback?(policy)
    }
}
