import AppKit
import SwiftUI

@MainActor protocol DefaultBrowserSystem {
    func applicationIdentifier(forScheme scheme: String) -> String?
    func setDefaultApplication(at applicationURL: URL, forScheme scheme: String) async throws
}

/// Resolving a handler only reads Launch Services. Consent is requested solely
/// by the settings button, through macOS's supported asynchronous API.
@MainActor private struct WorkspaceBrowserDefaults: DefaultBrowserSystem {
    func applicationIdentifier(forScheme scheme: String) -> String? {
        guard let url = URL(string: "\(scheme)://example.invalid/"),
              let application = NSWorkspace.shared.urlForApplication(toOpen: url) else { return nil }
        return Bundle(url: application)?.bundleIdentifier
    }

    func setDefaultApplication(at applicationURL: URL, forScheme scheme: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            NSWorkspace.shared.setDefaultApplication(at: applicationURL, toOpenURLsWithScheme: scheme) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
    }
}

@MainActor final class DefaultBrowserController: ObservableObject {
    @Published private(set) var isDefault = false
    @Published private(set) var isRequesting = false
    @Published private(set) var feedbackKey: String?

    private let system: DefaultBrowserSystem
    private let applicationURL: URL
    private let applicationIdentifier: String?
    private let schemes = ["http", "https"]

    init(system: DefaultBrowserSystem? = nil, applicationURL: URL = Bundle.main.bundleURL,
         applicationIdentifier: String? = Bundle.main.bundleIdentifier) {
        self.system = system ?? WorkspaceBrowserDefaults()
        self.applicationURL = applicationURL
        self.applicationIdentifier = applicationIdentifier
    }

    func refresh() {
        isDefault = schemes.allSatisfy(isOwnHandler)
        if isDefault { feedbackKey = nil }
    }

    func makeDefault() async {
        guard !isRequesting else { return }
        refresh()
        guard !isDefault else { return }
        isRequesting = true
        feedbackKey = nil
        defer { refresh(); isRequesting = false }

        for scheme in schemes {
            guard !isOwnHandler(scheme) else { continue }
            do {
                try await system.setDefaultApplication(at: applicationURL, forScheme: scheme)
                refresh()
                // Consent can be declined without a useful error. Confirm the
                // actual handler before showing success or requesting more.
                guard isOwnHandler(scheme) else {
                    feedbackKey = incompleteFeedback(cancelled: true)
                    return
                }
            } catch {
                refresh()
                if !isDefault {
                    let error = error as NSError
                    let cancelled = (error.domain == NSCocoaErrorDomain && error.code == NSUserCancelledError)
                        || (error.domain == NSOSStatusErrorDomain && error.code == -128)
                    feedbackKey = incompleteFeedback(cancelled: cancelled)
                }
                return
            }
        }
        if !isDefault { feedbackKey = incompleteFeedback(cancelled: false) }
    }

    private func isOwnHandler(_ scheme: String) -> Bool {
        guard let applicationIdentifier, !applicationIdentifier.isEmpty else { return false }
        return system.applicationIdentifier(forScheme: scheme) == applicationIdentifier
    }

    private func incompleteFeedback(cancelled: Bool) -> String {
        if schemes.contains(where: isOwnHandler) { return "Some links still open in another browser. Try again." }
        return cancelled ? "Your default browser is unchanged." : "Couldn't change the default browser. Try again."
    }
}

@MainActor struct DefaultBrowserRow: View {
    let palette: AerPalette
    @StateObject private var controller = DefaultBrowserController()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(AerL10n.string("Default browser")).font(.system(size: 14))
                    Text(AerL10n.string(controller.feedbackKey ?? "Open links from other apps in aer."))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.subtle)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if controller.isDefault {
                    HStack(spacing: 5) {
                        AerIcon(.check).frame(width: 12, height: 12)
                        Text(AerL10n.string("Default"))
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(palette.subtle)
                    .accessibilityIdentifier("aer-default-browser-status")
                } else {
                    Button {
                        Task { await controller.makeDefault() }
                    } label: {
                        HStack(spacing: 6) {
                            if controller.isRequesting { ProgressView().controlSize(.mini) }
                            Text(AerL10n.string(controller.isRequesting ? "Waiting for macOS…" : "Make Default"))
                        }
                        .font(.system(size: 13, weight: .medium))
                        .padding(.vertical, 7)
                        .foregroundStyle(palette.ink)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(controller.isRequesting)
                    .accessibilityIdentifier("aer-make-default-browser")
                }
            }
        }
        .onAppear { controller.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            controller.refresh()
        }
    }
}
