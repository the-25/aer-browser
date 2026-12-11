import AppKit
import Foundation
import WebKit

struct PageSleepSnapshot {
    let url: URL
    let scrollPosition: CGPoint
    fileprivate let generation: Int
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

@MainActor final class WebPage: NSObject, WKNavigationDelegate, WKUIDelegate {
    let id: String
    let webView: WKWebView
    private weak var model: BrowserModel?
    private var observations: [NSKeyValueObservation] = []
    private let iconLoader = SiteIconLoader()
    private let documentReadyHandler = DocumentReadyHandler()
    private static let documentReadyName = "aerDocumentReady"
    private static let scrollPositionName = "aerScrollPosition"
    private var documentCommitted = false
    private var documentIsReady = false
    private var navigationIsPending = false
    private var navigationGeneration = 0
    private var fetchedIconGeneration: Int?
    private var activeNavigation: WKNavigation?
    private var iconRequested = false
    private var navigationURL: URL?
    private var pendingActionURL: URL?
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
    var showsNavigationLoading: Bool { navigationIsPending && webView.isLoading }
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

    /// Query only when the model's inactivity timer expires. Failure to inspect
    /// an unresponsive page keeps it alive rather than risking an unsent draft.
    func sleepSnapshot() async -> PageSleepSnapshot? {
        guard canInspectForSleep, let url = webView.url else { return nil }
        let generation = navigationGeneration
        return await withCheckedContinuation { continuation in
            let request = PageSleepRequest(continuation)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { request.finish(nil) }
            webView.requestMediaPlaybackState { [weak self] state in
                guard !request.finished, let self, self.canInspectForSleep,
                      self.navigationGeneration == generation, state == .none else {
                    request.finish(nil); return
                }
                self.webView.evaluateJavaScript(Self.sleepInspectionScript, in: nil, in: .defaultClient) { [weak self] result in
                    guard !request.finished, let self, self.canInspectForSleep,
                          self.navigationGeneration == generation, self.webView.url == url,
                          case .success(let value) = result, let snapshot = value as? [String: Any],
                          snapshot["safe"] as? Bool == true,
                          let x = snapshot["x"] as? Double, let y = snapshot["y"] as? Double,
                          x.isFinite, y.isFinite, x >= 0, y >= 0 else {
                        request.finish(nil); return
                    }
                    request.finish(PageSleepSnapshot(url: url, scrollPosition: CGPoint(x: x, y: y), generation: generation))
                }
            }
        }
    }

    func isCurrentSleepSnapshot(_ snapshot: PageSleepSnapshot) -> Bool {
        canInspectForSleep && navigationGeneration == snapshot.generation && webView.url == snapshot.url
    }

    private var canInspectForSleep: Bool {
        !stopped && documentCommitted && documentIsReady && !navigationIsPending && !webView.isLoading &&
        currentDocumentCanReload && !hasRelatedWindow && !hasVisitedMultipleOrigins && pendingDialogSheets.isEmpty &&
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
            const activity = window.__aerSleepActivity;
            if (!activity || activity.edited || document.readyState !== 'complete' || window.opener ||
                document.designMode === 'on' || document.querySelector('iframe, frame, object, embed')) return {safe: false};
            // A new WKWebView has a different sessionStorage namespace even
            // after native history restoration. Keep tab-scoped login/drafts
            // alive rather than losing them during automatic discard.
            if (window.sessionStorage.length > 0) return {safe: false};
            for (const control of document.querySelectorAll('input, textarea, select')) {
                if (control.tagName === 'SELECT') {
                    const options = Array.from(control.options);
                    const hasDefault = options.some(option => option.defaultSelected);
                    if (options.some((option, index) => option.selected !== (hasDefault ? option.defaultSelected : !control.multiple && index === 0)))
                        return {safe: false};
                } else if (control.type === 'checkbox' || control.type === 'radio') {
                    if (control.checked !== control.defaultChecked) return {safe: false};
                } else if (control.type === 'file') {
                    if (control.files && control.files.length) return {safe: false};
                } else if (control.value !== control.defaultValue) return {safe: false};
            }
            for (const media of document.querySelectorAll('video, audio'))
                if (!media.paused && !media.ended) return {safe: false};
            return {safe: true, x: window.scrollX, y: window.scrollY};
        })();
        """

    init(id: String, model: BrowserModel, websiteDataStore: WKWebsiteDataStore? = nil,
         configuration suppliedConfiguration: WKWebViewConfiguration? = nil,
         inheritedContentBlockingURL: URL? = nil) {
        self.id = id
        self.model = model
        self.inheritedContentBlockingURL = inheritedContentBlockingURL
        self.contentBlockingURL = inheritedContentBlockingURL
        hasRelatedWindow = suppliedConfiguration != nil
        let configuration = suppliedConfiguration ?? WKWebViewConfiguration()
        if suppliedConfiguration == nil {
            configuration.websiteDataStore = websiteDataStore ?? .default()
            configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
            // Bare WKWebView omits Safari's compatibility tokens. Some sites then
            // return fallback pages. Use the installed system Safari version while
            // retaining aer's identity; the engine remains the system WebKit.
            let safariURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari")
            let version = safariURL.flatMap { Bundle(url: $0)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String }
            let validVersion = version.flatMap { value in
                value.count <= 32 && value.range(of: "^[0-9]+(?:\\.[0-9]+)*$", options: .regularExpression) != nil ? value : nil
            }
            configuration.applicationNameForUserAgent = validVersion.map { "Version/\($0) Safari/605.1.15 aer/0.1" } ?? "Safari/605.1.15 aer/0.1"
        }
        // DOM fullscreen is opt-in for WKWebView (public since macOS 12.3).
        // Normalize related website-created configurations as well as new tabs;
        // WebKit owns the fullscreen window and restores this same live view.
        configuration.preferences.isElementFullscreenEnabled = true
        // Picture in Picture is on in Safari but off in a bare WKWebView on
        // the Mac, and the switch is not public. Without it the video's own
        // PiP button and requestPictureInPicture() do nothing.
        Self.allowPictureInPicture(configuration.preferences)
        // Related popup configurations inherit the opener's controller. Each
        // page needs its own handler while preserving WebKit's related view.
        configuration.userContentController = WKUserContentController()
        webView = WKWebView(frame: .zero, configuration: configuration)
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
        documentReadyHandler.owner = self
        let controller = webView.configuration.userContentController
        controller.addUserScript(WKUserScript(source: Self.sleepActivityScript,
                                               injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient))
        controller.add(documentReadyHandler, contentWorld: .defaultClient, name: Self.documentReadyName)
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
        let changed: () -> Void = { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.model?.webStateChanged(self.id)
            }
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

    func load(_ url: URL) {
        cancelContentPolicies()
        dismissPendingDialogs()
        pendingNavigationCanReload = true
        clearPendingScrollPosition()
        navigationURL = url
        // Keep the existing document at its own zoom until another host commits.
        // A restored view can use its saved zoom before the first paint.
        if committedDocumentURL == nil { model?.applySiteZoom(id, url: url) }
        beginNavigation()
        activeNavigation = webView.load(URLRequest(url: url))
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
        updatePageDarkening(enabled: dark
                            && (model?.preferences.appearance.darkenLightPages ?? false))
    }

    private func updatePageDarkening(enabled: Bool) {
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
        documentReadyHandler.owner = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.documentReadyName, contentWorld: .defaultClient)
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.scrollPositionName, contentWorld: .defaultClient)
        webView.stopLoading()
        observations.removeAll()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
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
        model?.setPageIcon(id, image: nil)
        model?.navigationStarted(id)
    }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard navigation === activeNavigation else { return }
        websiteDialogsSuppressed = false
        mediaCaptureOrigins = MediaCaptureOrigins()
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
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard navigation === activeNavigation else { return }
        documentIsReady = true
        navigationURL = nil
        pendingActionURL = nil
        navigationIsPending = false
        model?.navigationFinished(id)
        applyAppearance(effectiveDark: webView.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        requestIconIfNeeded()
        applyPendingScrollPosition()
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
        report(error)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard navigation === activeNavigation else { return }
        endNavigation()
        restoreDocumentContentBlocking()
        model?.applySiteZoom(id, url: committedDocumentURL)
        report(error)
    }
    private func report(_ error: Error) {
        let nsError = error as NSError
        guard nsError.code != NSURLErrorCancelled else {
            navigationURL = nil
            model?.webStateChanged(id)
            return
        }
        if let failedURL = nsError.userInfo[NSURLErrorFailingURLErrorKey] as? URL {
            navigationURL = failedURL
        }
        model?.webStateChanged(id)
        model?.navigationFailed(id, message: Self.navigationFailureKey(for: error))
    }

    /// Browser status follows the app language without changing website text.
    static func navigationFailureMessage(for error: Error) -> String {
        AerL10n.string(navigationFailureKey(for: error))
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
        case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed:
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
        cancelContentPolicies()
        endNavigation()
        model?.passwords.invalidate(pageID: id, closing: true)
        model?.navigationFailed(id, message: "This page stopped responding. Reload it to try again.")
    }

    /// Update only this engine's list; other native rules remain untouched.
    /// Changing protection never reloads documents, forms, media or POST bodies.
    func applyContentBlocking() {
        let controller = webView.configuration.userContentController
        if let appliedContentRules { controller.remove(appliedContentRules); self.appliedContentRules = nil }
        guard !stopped, let model, model.shouldBlockContent(at: contentBlockingURL ?? effectiveURL),
              let list = model.contentBlocker.preparedList else { return }
        controller.add(list)
        appliedContentRules = list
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

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // WebKit's automatic-window preference rejects unsolicited script popups.
        if navigationAction.targetFrame == nil {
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
    private var continuation: CheckedContinuation<PageSleepSnapshot?, Never>?
    var finished: Bool { continuation == nil }

    init(_ continuation: CheckedContinuation<PageSleepSnapshot?, Never>) {
        self.continuation = continuation
    }

    func finish(_ snapshot: PageSleepSnapshot?) {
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


extension WebPage {
    /// WKPreferences._setAllowsPictureInPictureMediaPlayback:, the setting
    /// Safari uses. Skipped quietly should a future WebKit drop it.
    static func allowPictureInPicture(_ preferences: WKPreferences) {
        let selector = NSSelectorFromString("_setAllowsPictureInPictureMediaPlayback:")
        guard preferences.responds(to: selector),
              let method = class_getInstanceMethod(type(of: preferences), selector) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(method_getImplementation(method), to: Setter.self)(preferences, selector, true)
    }

    /// Puts the page's playing video (or its largest one) into Picture in
    /// Picture, or brings it back. Run from a menu command, which counts as
    /// the user's gesture that PiP requires.
    static let pictureInPictureScript = """
    (() => {
      const all = [...document.querySelectorAll('video')].filter(v => v.readyState > 0);
      if (document.pictureInPictureElement) { document.exitPictureInPicture(); return 'exit'; }
      const inPiP = all.find(v => v.webkitPresentationMode === 'picture-in-picture');
      if (inPiP) { inPiP.webkitSetPresentationMode('inline'); return 'exit'; }
      if (!all.length) return 'none';
      const video = all.find(v => !v.paused) ||
        all.sort((a, b) => b.clientWidth * b.clientHeight - a.clientWidth * a.clientHeight)[0];
      if (video.webkitSupportsPresentationMode && video.webkitSupportsPresentationMode('picture-in-picture')) {
        video.webkitSetPresentationMode('picture-in-picture'); return 'enter';
      }
      if (video.requestPictureInPicture) { video.requestPictureInPicture().catch(() => {}); return 'enter'; }
      return 'unsupported';
    })()
    """
}
