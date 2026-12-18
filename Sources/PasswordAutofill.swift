import Foundation
import WebKit

struct PasswordDocumentContext: Equatable {
    let pageID: String
    let navigationEpoch: Int
    let documentToken: String
    let origin: PasswordOrigin
}

struct PasswordFillTarget: Equatable {
    let context: PasswordDocumentContext
    let formToken: String
    var windowID: ObjectIdentifier? = nil
}

enum PasswordFillWindowState { case ready, returning, invalid }

struct PasswordSubmission {
    let id: UUID
    let context: PasswordDocumentContext
    let username: String
    let password: String
    let actionOrigin: PasswordOrigin
}

/// Password functions and element references live only in this isolated world.
/// The DOM remains visible to its website; filling always needs native consent.
@MainActor final class PasswordDOMBridge: NSObject, WKScriptMessageHandler {
    private static let world = WKContentWorld.world(name: "dev.aer.passwords")
    private static let handlerName = "aerPasswordBridge"
    private let pageID: String
    private weak var webView: WKWebView?
    private let isActive: () -> Bool
    private var navigationEpoch = 0
    private var context: PasswordDocumentContext?
    private var outgoingContext: PasswordDocumentContext?
    private var formNavigation: (token: String, origin: PasswordOrigin, time: TimeInterval)?
    private var stopped = false
    private var seenSubmissions = Set<String>()
    private lazy var messageHandler = WeakPasswordMessageHandler(owner: self)

    var onFocus: ((PasswordFillTarget) -> Void)?
    var onSubmission: ((PasswordSubmission) -> Void)?
    var onInvalidate: ((Bool) -> Void)?
    var permitsSaving: (PasswordOrigin) -> Bool = { _ in true }
    var permitsFilling: () -> Bool = { true }

    init(pageID: String, webView: WKWebView, isActive: @escaping () -> Bool) {
        self.pageID = pageID
        self.webView = webView
        self.isActive = isActive
        super.init()
        let controller = webView.configuration.userContentController
        controller.add(messageHandler, contentWorld: Self.world, name: Self.handlerName)
        controller.addUserScript(WKUserScript(source: Self.script, injectionTime: .atDocumentStart,
                                               forMainFrameOnly: true, in: Self.world))
    }

    func fillWindowState(for target: PasswordFillTarget) -> PasswordFillWindowState {
        guard !stopped, permitsFilling(), context == target.context, navigationEpoch == target.context.navigationEpoch,
              let webView, !webView.isLoading, let window = webView.window, ObjectIdentifier(window) == target.windowID,
              window.isVisible, !window.isMiniaturized, !NSApp.isHidden, window.attachedSheet == nil,
              NSApp.keyWindow == nil || NSApp.keyWindow === window,
              NSApp.mainWindow == nil || NSApp.mainWindow === window else { return .invalid }
        if !NSApp.isActive || !window.isKeyWindow { return .returning }
        return isActive() ? .ready : .invalid
    }

    func inspectFillTarget() async throws -> PasswordFillTarget? {
        try await inspectFillTarget(expectedDocumentToken: nil, expectedFormToken: nil)
    }

    private func inspectFillTarget(expectedDocumentToken: String?, expectedFormToken: String?) async throws -> PasswordFillTarget? {
        guard !stopped, isActive(), permitsFilling(), let webView, !webView.isLoading,
              let window = webView.window, let origin = webView.url.flatMap({ PasswordOrigin(url: $0) }) else { return nil }
        let epoch = navigationEpoch
        let value = try await webView.callAsyncJavaScript("return window.__aerPasswordBridge?.inspect(formToken);",
                                                          arguments: ["formToken": expectedFormToken as Any? ?? NSNull()],
                                                          in: nil, contentWorld: Self.world)
        guard !stopped, isActive(), permitsFilling(), navigationEpoch == epoch, !webView.isLoading,
              webView.window === window,
              webView.url.flatMap({ PasswordOrigin(url: $0) }) == origin,
              let body = value as? [String: Any], let token = boundedString(body["documentToken"], maximum: 128),
              let formToken = boundedString(body["formToken"], maximum: 128), body["origin"] as? String == origin.value,
              expectedDocumentToken == nil || token == expectedDocumentToken,
              expectedFormToken == nil || formToken == expectedFormToken else { return nil }
        let context = PasswordDocumentContext(pageID: pageID, navigationEpoch: epoch, documentToken: token, origin: origin)
        self.context = context
        return PasswordFillTarget(context: context, formToken: formToken, windowID: ObjectIdentifier(window))
    }

    func fill(_ target: PasswordFillTarget, username: String, password: String) async throws -> Bool {
        guard !stopped, isActive(), permitsFilling(), let webView, !webView.isLoading, context == target.context,
              let window = webView.window, ObjectIdentifier(window) == target.windowID,
              navigationEpoch == target.context.navigationEpoch,
              webView.url.flatMap({ PasswordOrigin(url: $0) }) == target.context.origin,
              !username.isEmpty, username.utf8.count <= 1024, !password.isEmpty, password.utf8.count <= 16384 else { return false }
        // Token, origin and retained node checks happen atomically with the DOM
        // writes. No password is interpolated into executable JavaScript text.
        let result = try await webView.callAsyncJavaScript(
            "return window.__aerPasswordBridge?.fill(documentToken, formToken, origin, username, password) === true;",
            arguments: ["documentToken": target.context.documentToken, "formToken": target.formToken,
                        "origin": target.context.origin.value, "username": username, "password": password],
            in: nil, contentWorld: Self.world)
        return !stopped && isActive() && navigationEpoch == target.context.navigationEpoch && result as? Bool == true
    }

    /// Called before allowing a native main-frame navigation. A late queued
    /// submission may cross didStart only for this corresponding form action.
    func recordNavigation(_ action: WKNavigationAction) {
        guard action.targetFrame?.isMainFrame == true else { return }
        if action.navigationType == .formSubmitted, action.sourceFrame.isMainFrame,
           let context, let url = action.request.url, PasswordOrigin(url: url) == context.origin,
           origin(of: action.sourceFrame) == context.origin {
            formNavigation = (context.documentToken, context.origin, ProcessInfo.processInfo.systemUptime)
        } else {
            formNavigation = nil
            outgoingContext = nil
        }
    }

    func invalidateNavigation() {
        if let context { outgoingContext = context }
        context = nil
        navigationEpoch &+= 1
        onInvalidate?(false)
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        context = nil
        outgoingContext = nil
        formNavigation = nil
        seenSubmissions.removeAll()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: Self.handlerName, contentWorld: Self.world)
        onInvalidate?(true)
        onFocus = nil
        onSubmission = nil
        onInvalidate = nil
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard !stopped, let webView, message.webView === webView,
              message.name == Self.handlerName, message.frameInfo.isMainFrame,
              let origin = origin(of: message.frameInfo), let body = message.body as? [String: Any],
              body["version"] as? Int == 1,
              let token = boundedString(body["documentToken"], maximum: 128),
              let kind = body["kind"] as? String else { return }
        if kind == "hello" {
            let epoch = navigationEpoch
            Task { @MainActor [weak self, weak webView] in
                guard let self, let webView else { return }
                let value = try? await webView.callAsyncJavaScript("return window.__aerPasswordBridge?.documentToken;",
                                                                  arguments: [:], in: message.frameInfo, contentWorld: Self.world)
                guard !self.stopped, self.navigationEpoch == epoch, value as? String == token,
                      webView.url.flatMap({ PasswordOrigin(url: $0) }) == origin else { return }
                self.context = PasswordDocumentContext(pageID: self.pageID, navigationEpoch: epoch, documentToken: token, origin: origin)
            }
            return
        }
        guard isActive() else { return }
        if kind == "focus" {
            guard !webView.isLoading, webView.url.flatMap({ PasswordOrigin(url: $0) }) == origin,
                  let formToken = boundedString(body["formToken"], maximum: 128) else { return }
            // Failed/cancelled/download navigation may leave the old DOM alive
            // after invalidation. Rebind only to the exact current document and
            // retained form nodes requested by this trusted isolated-world event.
            Task { @MainActor [weak self] in
                guard let self, let target = try? await self.inspectFillTarget(expectedDocumentToken: token,
                                                                               expectedFormToken: formToken),
                      target.context.origin == origin else { return }
                self.onFocus?(target)
            }
            return
        }
        guard kind == "submit", permitsSaving(origin), let sequence = boundedString(body["submissionToken"], maximum: 128),
              !seenSubmissions.contains(sequence),
              let username = boundedString(body["username"], maximum: 1024),
              let password = boundedString(body["password"], maximum: 16384),
              body["actionOrigin"] as? String == origin.value else { return }
        let source: PasswordDocumentContext?
        if let context, context.documentToken == token, context.origin == origin { source = context }
        else if let outgoingContext, let formNavigation,
                outgoingContext.documentToken == token, outgoingContext.origin == origin,
                formNavigation.token == token, formNavigation.origin == origin,
                ProcessInfo.processInfo.systemUptime - formNavigation.time < 2 { source = outgoingContext }
        else { source = nil }
        guard let source else { return }
        // Bound the replay set without retaining passwords or form snapshots.
        if seenSubmissions.count >= 128 { seenSubmissions.removeAll() }
        seenSubmissions.insert(sequence)
        onSubmission?(PasswordSubmission(id: UUID(), context: source, username: username, password: password, actionOrigin: origin))
    }

    private func origin(of frame: WKFrameInfo) -> PasswordOrigin? {
        let security = frame.securityOrigin
        guard let key = SiteOrigin.key(protocol: security.protocol, host: security.host, port: security.port),
              let url = URL(string: key), let origin = PasswordOrigin(url: url),
              frame.request.url.flatMap({ PasswordOrigin(url: $0) }) == origin else { return nil }
        return origin
    }

    private func boundedString(_ value: Any?, maximum: Int) -> String? {
        guard let value = value as? String, !value.isEmpty, value.utf8.count <= maximum else { return nil }
        return value
    }

    private static let script = #"""
    (() => {
        if (window !== window.top || !['http:', 'https:'].includes(location.protocol) || !crypto?.getRandomValues) return;
        const randomToken = () => Array.from(crypto.getRandomValues(new Uint8Array(16)), b => b.toString(16).padStart(2, '0')).join('');
        const documentToken = randomToken();
        const entries = new Map();
        const byForm = new WeakMap();
        const editedValues = new WeakMap();
        const valueSetter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set;
        let editingIntent = null;
        let submitIntent = null;
        let tabIntentAt = -Infinity;
        const send = body => window.webkit.messageHandlers.aerPasswordBridge.postMessage({version:1, documentToken, ...body});
        const visible = input => {
            if (!(input instanceof HTMLInputElement) || !input.isConnected || input.ownerDocument !== document ||
                input.disabled || input.readOnly || input.closest('[hidden], [inert]') || !input.getClientRects().length) return false;
            for (let element = input; element; element = element.parentElement) {
                const style = getComputedStyle(element);
                if (style.display === 'none' || style.visibility !== 'visible' || Number(style.opacity) === 0) return false;
            }
            const rect = input.getBoundingClientRect();
            return rect.width > 0 && rect.height > 0;
        };
        const autocomplete = input => (input.getAttribute('autocomplete') || '').toLowerCase().split(/\s+/);
        const sameOriginAction = (form, submitter = null) => {
            try {
                if (new URL(form.action, document.baseURI).origin !== location.origin || (form.target && form.target !== '_self')) return false;
                for (const button of form.elements) {
                    if (button.hasAttribute('formaction') && new URL(button.formAction, document.baseURI).origin !== location.origin) return false;
                    if (button.hasAttribute('formtarget') && button.formTarget && button.formTarget !== '_self') return false;
                }
                return !submitter || (!submitter.formAction || new URL(submitter.formAction, document.baseURI).origin === location.origin);
            } catch { return false; }
        };
        const fields = form => {
            if (!(form instanceof HTMLFormElement) || !form.isConnected || form.ownerDocument !== document || !sameOriginAction(form)) return null;
            const inputs = Array.from(form.elements).filter(e => e instanceof HTMLInputElement);
            const passwords = inputs.filter(e => e.type === 'password');
            if (passwords.length !== 1 || inputs.some(e => autocomplete(e).includes('new-password'))) return null;
            const password = passwords[0];
            if (!visible(password)) return null;
            const candidates = inputs.filter(e => ['text', 'email', 'tel'].includes(e.type) && visible(e) &&
                !autocomplete(e).includes('one-time-code') && (e.compareDocumentPosition(password) & Node.DOCUMENT_POSITION_FOLLOWING));
            const explicit = candidates.filter(e => autocomplete(e).includes('username'));
            const usernames = explicit.length ? explicit : candidates;
            if (usernames.length !== 1) return null;
            return {username:usernames[0], password};
        };
        const entryFor = form => {
            const current = fields(form);
            if (!current) return null;
            let entry = byForm.get(form);
            if (!entry || entry.username !== current.username || entry.password !== current.password) {
                entry = {form, ...current, formToken:randomToken()};
                byForm.set(form, entry);
                if (entries.size >= 64) entries.delete(entries.keys().next().value);
                entries.set(entry.formToken, entry);
            }
            return entry;
        };
        const inspect = requestedFormToken => {
            let entry = requestedFormToken ? entries.get(requestedFormToken) : null;
            if (requestedFormToken) {
                const current = entry && fields(entry.form);
                if (!current || current.username !== entry.username || current.password !== entry.password) return null;
            } else entry = document.activeElement instanceof HTMLInputElement ? entryFor(document.activeElement.form) : null;
            if (!entry) {
                const eligible = Array.from(document.forms).map(entryFor).filter(Boolean);
                if (eligible.length !== 1) return null;
                entry = eligible[0];
            }
            return {documentToken, origin:location.origin, formToken:entry.formToken};
        };
        const fill = (expectedDocument, formToken, expectedOrigin, username, password) => {
            if (expectedDocument !== documentToken || expectedOrigin !== location.origin || typeof username !== 'string' ||
                typeof password !== 'string' || !username || !password) return false;
            const entry = entries.get(formToken);
            if (!entry) return false;
            const current = fields(entry.form);
            if (!current || current.username !== entry.username || current.password !== entry.password) return false;
            valueSetter.call(entry.username, username);
            valueSetter.call(entry.password, password);
            editedValues.delete(entry.password);
            for (const input of [entry.username, entry.password]) {
                input.dispatchEvent(new Event('input', {bubbles:true}));
                input.dispatchEvent(new Event('change', {bubbles:true}));
            }
            return true;
        };
        const setSubmitIntent = intent => {
            submitIntent = intent;
            setTimeout(() => { if (submitIntent === intent) submitIntent = null; }, 0);
        };
        window.addEventListener('pointerdown', event => {
            if (!event.isTrusted || !(event.target instanceof HTMLInputElement)) return;
            const entry = entryFor(event.target.form);
            if (entry && (event.target === entry.username || event.target === entry.password))
                send({kind:'focus', formToken:entry.formToken});
        }, true);
        window.addEventListener('focusin', event => {
            if (!event.isTrusted || performance.now() - tabIntentAt > 1000 || !(event.target instanceof HTMLInputElement)) return;
            const entry = entryFor(event.target.form);
            if (entry && (event.target === entry.username || event.target === entry.password))
                send({kind:'focus', formToken:entry.formToken});
        }, true);
        window.addEventListener('keydown', event => {
            if (!event.isTrusted || event.isComposing) return;
            if (event.key === 'Tab') tabIntentAt = performance.now();
            if (!(event.target instanceof HTMLInputElement)) return;
            const entry = entryFor(event.target.form);
            if (!entry || (event.target !== entry.username && event.target !== entry.password)) return;
            if (event.key === 'Enter' && !event.metaKey && !event.ctrlKey && !event.altKey)
                setSubmitIntent({form:entry.form, submitter:null, time:performance.now(), kind:'enter'});
            else if (event.target === entry.password && !event.metaKey && !event.ctrlKey && !event.altKey)
                editingIntent = {element:event.target, time:performance.now()};
        }, true);
        for (const name of ['paste', 'drop']) window.addEventListener(name, event => {
            if (event.isTrusted && event.target instanceof HTMLInputElement && event.target.type === 'password')
                editingIntent = {element:event.target, time:performance.now()};
        }, true);
        window.addEventListener('input', event => {
            if (event.isTrusted && editingIntent?.element === event.target && performance.now() - editingIntent.time < 1000 &&
                event.target instanceof HTMLInputElement && event.target.type === 'password')
                editedValues.set(event.target, event.target.value);
        }, true);
        window.addEventListener('click', event => {
            if (!event.isTrusted || !(event.target instanceof Element)) return;
            const button = event.target.closest('button, input[type="submit"], input[type="image"]');
            if (!button || !button.form || !['submit', 'image'].includes(button.type)) return;
            const entry = entryFor(button.form);
            if (entry && sameOriginAction(entry.form, button))
                setSubmitIntent({form:entry.form, submitter:button, time:performance.now(), kind:'click'});
        }, true);
        window.addEventListener('submit', event => {
            const intent = submitIntent;
            submitIntent = null;
            if (!event.isTrusted || !intent || intent.form !== event.target || performance.now() - intent.time > 1000 ||
                (intent.kind === 'click' && event.submitter !== intent.submitter)) return;
            const entry = entryFor(event.target);
            if (!entry || !sameOriginAction(entry.form, event.submitter) || !entry.username.value || !entry.password.value ||
                editedValues.get(entry.password) !== entry.password.value ||
                new TextEncoder().encode(entry.username.value).length > 1024 ||
                new TextEncoder().encode(entry.password.value).length > 16384) return;
            send({kind:'submit', submissionToken:randomToken(), formToken:entry.formToken, actionOrigin:location.origin,
                  username:entry.username.value, password:entry.password.value});
        }, true);
        Object.defineProperty(window, '__aerPasswordBridge', {value:Object.freeze({documentToken, inspect, fill})});
        const hello = () => send({kind:'hello'});
        if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', hello, {once:true});
        else hello();
        window.addEventListener('pageshow', hello);
    })();
    """#
}

@MainActor private final class WeakPasswordMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var owner: PasswordDOMBridge?
    init(owner: PasswordDOMBridge) { self.owner = owner }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        owner?.userContentController(controller, didReceive: message)
    }
}
