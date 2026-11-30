import AppKit
import Combine
import Foundation
import WebKit

/// A window-local native find session. Neither the target page nor its query is
/// retained beyond the session, and every asynchronous request has an epoch.
@MainActor
final class PageFindController: ObservableObject {
    @Published private(set) var presented = false
    @Published private(set) var query = ""
    @Published private(set) var hasMatch: Bool?
    @Published private(set) var focusToken = 0

    private weak var target: WKWebView?
    private var pendingSearch: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var stopped = false
    private var issuedFind = false

    func open(_ view: WKWebView) {
        guard !stopped else { return }
        if target !== view {
            dismiss(returnFocus: false)
            target = view
        }
        presented = true
        focusToken &+= 1
    }

    func setQuery(_ value: String) {
        guard !stopped, presented, target != nil, value != query else { return }
        cancelPendingSearch()
        query = value
        hasMatch = nil
        guard !value.isEmpty, let view = target else {
            clearHighlights(in: target)
            return
        }
        let epoch = generation
        pendingSearch = Task { @MainActor [weak self, weak view] in
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { return }
            guard let self, let view, self.isCurrent(view, query: value, generation: epoch) else { return }
            self.pendingSearch = nil
            self.find(value, in: view, backwards: false, generation: epoch)
        }
    }

    func next(backwards: Bool = false) {
        guard !stopped, presented, !query.isEmpty, let view = target else { return }
        cancelPendingSearch()
        hasMatch = nil
        find(query, in: view, backwards: backwards, generation: generation)
    }

    func close() { dismiss(returnFocus: true) }

    /// Called before a target document navigates, sleeps or is removed.
    func invalidate(_ view: WKWebView) {
        guard target === view else { return }
        dismiss(returnFocus: false)
    }

    func shutdown() {
        stopped = true
        dismiss(returnFocus: false)
    }

    private func find(_ value: String, in view: WKWebView, backwards: Bool, generation epoch: UInt64) {
        let configuration = WKFindConfiguration()
        configuration.caseSensitive = false
        configuration.wraps = true
        configuration.backwards = backwards
        issuedFind = true
        view.find(value, configuration: configuration) { [weak self, weak view] result in
            guard let self, let view, self.isCurrent(view, query: value, generation: epoch) else { return }
            self.hasMatch = result.matchFound
        }
    }

    private func isCurrent(_ view: WKWebView, query value: String, generation epoch: UInt64) -> Bool {
        !stopped && presented && target === view && query == value && generation == epoch
    }

    private func cancelPendingSearch() {
        generation &+= 1
        pendingSearch?.cancel()
        pendingSearch = nil
    }

    private func dismiss(returnFocus: Bool) {
        let view = target
        let wasPresented = presented
        cancelPendingSearch()
        target = nil
        presented = false
        query = ""
        hasMatch = nil
        clearHighlights(in: view)
        if returnFocus, wasPresented, let view, let window = view.window {
            // WebKit's internal content view may already be editing the site.
            // Refocusing its outer WKWebView collapses that existing range.
            let focusedView = window.firstResponder as? NSView
            if focusedView !== view && focusedView?.isDescendant(of: view) != true {
                window.makeFirstResponder(view)
            }
        }
    }

    private func clearHighlights(in view: WKWebView?) {
        guard issuedFind, let view else { return }
        issuedFind = false
        // WebKit's public find("") is a no-op. Clear only its document range in
        // an isolated world; native movement commands can alter an input caret.
        // This never traverses or rewrites the document and does not run search.
        view.callAsyncJavaScript("""
            const active = document.activeElement;
            // A person may return to editing the site while Find stays open.
            // WebKit exposes input selection through the document selection;
            // clearing it must not reset that field's existing caret/range.
            if (active?.isContentEditable) return;
            const editable = active instanceof HTMLInputElement || active instanceof HTMLTextAreaElement;
            const range = editable && typeof active.selectionStart === 'number'
                ? [active.selectionStart, active.selectionEnd, active.selectionDirection] : null;
            window.getSelection()?.removeAllRanges();
            if (range) active.setSelectionRange(...range);
            """, arguments: [:],
                                 in: nil, in: .defaultClient) { _ in }
    }
}
