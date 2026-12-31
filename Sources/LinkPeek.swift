import SwiftUI
import WebKit

/// Peek owns one transient web view. Never register it as a tab or share the opener's cookies.
@MainActor final class LinkPeekSession: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    let view: WKWebView
    private weak var model: BrowserModel?
    private var appliedRules: WKContentRuleList?
    private var activeNavigation: WKNavigation?
    @Published private(set) var destination: URL
    @Published private(set) var loading = true
    @Published private(set) var failed = false
    @Published private(set) var canGoBack = false

    init(url: URL) {
        destination = url
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.mediaTypesRequiringUserActionForPlayback = .all
        view = WKWebView(frame: .zero, configuration: config)
        super.init()
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsLinkPreview = false
        view.identifier = NSUserInterfaceItemIdentifier("aer-link-peek")
    }

    func start(model: BrowserModel) {
        guard !Task.isCancelled, model.linkPeekURL == destination else { return }
        self.model = model
        view.window?.makeFirstResponder(view)
        load()
    }

    func load() {
        guard BrowserModel.canPeek(destination) else { return }
        failed = false
        loading = true
        view.load(URLRequest(url: destination))
    }

    func stop() {
        model = nil
        activeNavigation = nil
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.stopLoading()
        view.pauseAllMediaPlayback()
    }

    private func applyContentBlocking(at url: URL?) {
        guard let model else { return }
        setRules(model.shouldBlockContent(at: url) ? model.contentBlocker.preparedList : nil)
    }

    private func setRules(_ rules: WKContentRuleList?) {
        guard rules !== appliedRules else { return }
        let controller = view.configuration.userContentController
        if let rules { controller.add(rules) }
        if let appliedRules { controller.remove(appliedRules) }
        appliedRules = rules
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url, let target = action.targetFrame,
              !action.shouldPerformDownload, action.request.httpMethod == "GET",
              BrowserModel.canPeek(url) || (!target.isMainFrame && ["about", "data", "blob"].contains(url.scheme ?? "")) else {
            return .cancel
        }
        guard target.isMainFrame else { return .allow }
        guard let model else { return .cancel }
        guard model.preferences.blockAds else {
            setRules(nil)
            return .allow
        }
        do {
            let blocker = model.contentBlocker
            _ = try await blocker.prepare()
            // WebKit snapshots cosmetic rules before redirects. Keep network
            // protection for the visible page until the final origin is known.
            if appliedRules != nil, !model.preferences.adBlockExceptions.isEmpty {
                let network = try await blocker.networkOnly.prepare()
                guard self.model === model else { return .cancel }
                setRules(network)
            }
            model.contentBlockingPrepared()
        } catch {
            model.contentBlockingFailed()
        }
        guard self.model === model else { return .cancel }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
        let allowed = response.canShowMIMEType && disposition?.lowercased().hasPrefix("attachment") != true
        if response.isForMainFrame {
            if allowed { applyContentBlocking(at: response.response.url) }
            else {
                applyContentBlocking(at: destination)
                showFailure()
            }
        }
        decisionHandler(allowed ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.deny)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        activeNavigation = navigation
        failed = false
        loading = true
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if let url = webView.url, BrowserModel.canPeek(url) { destination = url }
        // A back/forward cache restore can commit without a response callback.
        applyContentBlocking(at: destination)
        canGoBack = webView.canGoBack
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading = false
        canGoBack = webView.canGoBack
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard navigation === activeNavigation else { return }
        applyContentBlocking(at: destination)
        if (error as NSError).code != NSURLErrorCancelled { showFailure() }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled { showFailure() }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { showFailure() }

    private func showFailure() {
        loading = false
        failed = true
    }
}

private struct PeekPage: NSViewRepresentable {
    let session: LinkPeekSession
    func makeNSView(context: Context) -> WKWebView { session.view }
    func updateNSView(_ view: WKWebView, context: Context) {}
}

struct PeekPocketAnchor: PreferenceKey {
    static var defaultValue: Anchor<CGRect>?
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

@MainActor struct PeekOverlay: View {
    @ObservedObject var model: BrowserModel
    let palette: AerPalette
    let glass: AerGlass
    let animated: Bool
    let pocket: Anchor<CGRect>?

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                if let url = model.linkPeekURL {
                    Color.black.opacity(0.28).ignoresSafeArea()
                        .onTapGesture { model.linkPeekURL = nil }
                        .transition(.opacity)
                    LinkPeek(model: model, url: url, palette: palette, glass: glass,
                             animated: animated, pocketFrame: pocket.map { proxy[$0] })
                        .id(url)
                        .transition(transition(in: proxy))
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .animation(animated ? .smooth(duration: 0.25) : nil, value: model.linkPeekURL)
        }
        .allowsHitTesting(model.linkPeekURL != nil)
    }

    private func transition(in proxy: GeometryProxy) -> AnyTransition {
        guard animated, let origin = model.linkPeekOrigin else { return .opacity }
        let frame = proxy.frame(in: .global)
        guard frame.contains(origin) else { return .opacity }
        let anchor = UnitPoint(x: (origin.x - frame.minX) / frame.width,
                               y: (origin.y - frame.minY) / frame.height)
        return .scale(scale: 0.04, anchor: anchor).combined(with: .opacity)
    }
}

private enum PeekDrop: Equatable {
    case pocket, left, right
}

private struct PeekTargets {
    let size: CGSize
    let canSplit: Bool
    let pocket: CGRect?
    var edge: CGFloat { min(90, size.width * 0.10) }

    init(size: CGSize, canSplit: Bool, canPocket: Bool, button: CGRect?) {
        self.size = size
        self.canSplit = canSplit
        if !canPocket {
            pocket = nil
        } else if let button, button.height >= 30, button.width >= 100,
                  CGRect(origin: .zero, size: size).contains(button) {
            pocket = button.insetBy(dx: 8, dy: -6)
        } else {
            pocket = CGRect(x: size.width / 2 - 100, y: size.height - 84, width: 200, height: 56)
        }
    }

    func target(at point: CGPoint) -> PeekDrop? {
        guard CGRect(origin: .zero, size: size).contains(point) else { return nil }
        if pocket?.insetBy(dx: -8, dy: -8).contains(point) == true { return .pocket }
        guard canSplit else { return nil }
        if point.x < edge { return .left }
        if point.x > size.width - edge { return .right }
        return nil
    }
}

@MainActor struct LinkPeek: View {
    let model: BrowserModel
    let palette: AerPalette
    let glass: AerGlass
    let animated: Bool
    let pocketFrame: CGRect?
    @GestureState private var drag: DragGesture.Value?
    @StateObject private var session: LinkPeekSession

    init(model: BrowserModel, url: URL, palette: AerPalette, glass: AerGlass, animated: Bool, pocketFrame: CGRect?) {
        self.model = model
        self.palette = palette
        self.glass = glass
        self.animated = animated
        self.pocketFrame = pocketFrame
        _session = StateObject(wrappedValue: LinkPeekSession(url: url))
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let targets = PeekTargets(size: size, canSplit: model.canSplitLinkPeek,
                                      canPocket: model.canPocketLinkPeek, button: pocketFrame)
            let selected = drag.flatMap { targets.target(at: $0.location) }
            ZStack {
                VStack(spacing: 0) {
                    header(targets)
                    PeekPage(session: session)
                        .overlay {
                            if session.failed {
                                VStack(spacing: 16) {
                                    Image(systemName: "globe").font(.system(size: 32)).foregroundStyle(palette.subtle)
                                    Text(AerL10n.string("This page couldn't load")).font(.headline)
                                    Button(AerL10n.string("Try again")) { session.load() }
                                }
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(palette.canvas)
                            }
                        }
                        .background(palette.canvas)
                        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .padding([.horizontal, .bottom], 7)
                }
                .frame(width: min(1000, proxy.size.width * 0.82), height: min(920, proxy.size.height * 0.84))
                .modifier(FloatingSurface(palette: palette, glass: glass))
                .accessibilityElement(children: .contain)
                .accessibilityLabel(AerL10n.string("Link Preview"))
                .frame(width: size.width, height: size.height)
                .scaleEffect(drag == nil ? 1 : 0.34, anchor: dragAnchor(size))
                .animation(animated ? .smooth(duration: 0.18) : nil, value: drag != nil)
                .offset(drag?.translation ?? .zero)
                if drag != nil {
                    guides(targets, selected: selected)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .coordinateSpace(name: "peek-drag")
        }
        .task { session.start(model: model) }
        .onDisappear { session.stop() }
        .allowsHitTesting(model.linkPeekURL != nil)
    }

    private func dragAnchor(_ size: CGSize) -> UnitPoint {
        guard let start = drag?.startLocation else { return .center }
        return UnitPoint(x: start.x / max(size.width, 1), y: start.y / max(size.height, 1))
    }

    private var currentURL: URL {
        session.view.url.flatMap { BrowserModel.canPeek($0) ? $0 : nil } ?? session.destination
    }

    private func move(_ targets: PeekTargets) -> some Gesture {
        DragGesture(minimumDistance: 5, coordinateSpace: .named("peek-drag"))
            .updating($drag) { value, state, _ in state = value }
            .onEnded { value in
                guard let target = targets.target(at: value.location) else { return }
                // Completing a drop should not fly back to the original link.
                var transaction = Transaction()
                transaction.disablesAnimations = true
                _ = withTransaction(transaction) {
                    switch target {
                    case .pocket: model.pocketLinkPeek(currentURL)
                    case .left, .right: model.splitLinkPeek(currentURL, on: target == .left ? .left : .right)
                    }
                }
            }
    }

    private func guides(_ targets: PeekTargets, selected: PeekDrop?) -> some View {
        let size = targets.size
        return ZStack {
            if targets.canSplit {
                ForEach([PeekDrop.left, .right], id: \.self) { side in
                    let left = side == .left
                    let active = selected == side
                    let width = active ? size.width / 2 : targets.edge
                    let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
                    ZStack {
                        shape.fill(palette.controlAccent.opacity(active ? 0.18 : 0.06))
                        shape.strokeBorder(active ? palette.controlAccent : palette.floating.opacity(0.8), lineWidth: 2)
                        VStack(spacing: 10) {
                            Image(systemName: left ? "rectangle.lefthalf.filled" : "rectangle.righthalf.filled")
                                .font(.system(size: 22, weight: .medium))
                            if active { Text(AerL10n.string("Release to split")).font(.headline) }
                        }
                        .padding(12)
                        .background(palette.floating, in: RoundedRectangle(cornerRadius: 14))
                    }
                    .padding(10)
                    .frame(width: width, height: size.height)
                    .position(x: left ? width / 2 : size.width - width / 2, y: size.height / 2)
                }
            }
            if let rect = targets.pocket {
                let active = selected == .pocket
                Label(AerL10n.string("Pocket"), systemImage: active ? "tray.and.arrow.down.fill" : "tray.and.arrow.down")
                    .font(.headline)
                    .frame(width: rect.width, height: rect.height)
                    .background(palette.floating, in: Capsule())
                    .overlay(Capsule().strokeBorder(active ? palette.controlAccent : palette.rule, lineWidth: active ? 3 : 1))
                    .scaleEffect(active && animated ? 1.05 : 1)
                    .inspectTabsLayout("peek-pocket")
                    .position(x: rect.midX, y: rect.midY)
            }
        }
        .foregroundStyle(palette.ink)
        .frame(width: size.width, height: size.height)
        .animation(animated ? .smooth(duration: 0.15) : nil, value: selected)
    }

    private func header(_ targets: PeekTargets) -> some View {
        HStack(spacing: 8) {
            Button(action: dismiss) {
                Image(systemName: "xmark").frame(width: 28, height: 28)
            }
            .accessibilityLabel(AerL10n.string("Close"))
            .help(AerL10n.string("Close") + " · Esc")
            if session.canGoBack {
                Button { session.view.goBack() } label: {
                    Image(systemName: "chevron.left").frame(width: 28, height: 28)
                }.accessibilityLabel(AerL10n.string("Back"))
            }
            HStack(spacing: 8) {
                if session.loading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "globe").foregroundStyle(palette.subtle)
                }
                Text(verbatim: SiteOrigin.key(session.destination) ?? "")
                    .lineLimit(1).truncationMode(.middle)
                    .help(session.destination.absoluteString)
                Spacer(minLength: 0)
            }
            .frame(height: 44)
            .overlay(alignment: .top) {
                Capsule().fill(palette.ink.opacity(0.32)).frame(width: 32, height: 4).padding(.top, 3)
            }
            .contentShape(Rectangle())
            .gesture(move(targets))
            .help(AerL10n.string(targets.pocket == nil ? "Drag to either edge to split" : "Drag to Pocket or to either edge to split"))
            .inspectTabsLayout("peek-handle")
            Button {
                model.openLinkPeekInTab(currentURL)
            } label: {
                HStack(spacing: 6) {
                    Text(AerL10n.string("Open in New Tab"))
                    Image(systemName: "arrow.up.right").font(.system(size: 11, weight: .semibold))
                }
                .padding(.horizontal, 12).frame(height: 28)
                .background(palette.ink.opacity(0.08), in: Capsule())
            }
            .inspectTabsLayout("peek-open")
            .accessibilityIdentifier("aer-peek-open")
        }
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(palette.ink)
        .buttonStyle(AerControlButtonStyle(palette: palette, cornerRadius: 14))
        .padding(.horizontal, 12).frame(height: 48)
    }

    private func dismiss() { model.linkPeekURL = nil }
}
