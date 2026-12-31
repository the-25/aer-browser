import Combine
import Foundation
import LocalAuthentication

@MainActor protocol PasswordAuthorization: AnyObject {
    func confirm(reason: String) async -> Bool
    func cancel()
}

@MainActor private final class MacPasswordAuthorization: PasswordAuthorization {
    private var current: LAContext?

    func confirm(reason: String) async -> Bool {
        guard current == nil, !Task.isCancelled else { return false }
        let context = LAContext()
        context.touchIDAuthenticationAllowableReuseDuration = 0
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return false }
        current = context
        defer { current = nil; context.invalidate() }
        return await withTaskCancellationHandler {
            let accepted = try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return accepted == true && !Task.isCancelled
        } onCancel: {
            context.invalidate()
        }
    }

    func cancel() { current?.invalidate() }
}

struct PasswordSavePrompt: Identifiable, Equatable {
    let id: UUID
    let origin: PasswordOrigin
    let username: String
}

struct PasswordFillOffer: Identifiable, Equatable {
    let id: UUID
    let target: PasswordFillTarget
    let accounts: [SavedPasswordMetadata]
}

@MainActor protocol PasswordFillClient: AnyObject {
    func fillWindowState(for target: PasswordFillTarget) -> PasswordFillWindowState
    func inspectFillTarget() async throws -> PasswordFillTarget?
    func fill(_ target: PasswordFillTarget, username: String, password: String) async throws -> Bool
}

extension PasswordDOMBridge: PasswordFillClient {}

@MainActor final class PasswordManager: ObservableObject {
    let enabled: Bool
    @Published private(set) var savePrompt: PasswordSavePrompt?
    @Published private(set) var fillOffer: PasswordFillOffer?
    @Published private(set) var busy = false
    @Published private(set) var error: String?
    @Published private(set) var accounts: [SavedPasswordMetadata] = []
    @Published private(set) var accountsLoading = false
    @Published private(set) var accountsError: String?
    private var options = PasswordOptions()
    var onNeverSave: ((PasswordOrigin) -> Void)?

    private let store: (any PasswordStore)?
    private let authorization: any PasswordAuthorization
    private var activePageID: String?
    // Only this private state owns a captured password. UI publications contain metadata.
    private var pendingSubmission: PasswordSubmission?
    private weak var fillClient: (any PasswordFillClient)?
    private var fillTarget: PasswordFillTarget?
    private var lookupTask: Task<Void, Never>?
    private var expiration: Timer?
    private var revision = 0
    private var listRevision = 0
    private var stopped = false

    init(store: (any PasswordStore)?, isPrivate: Bool, authorization: (any PasswordAuthorization)? = nil) {
        self.authorization = authorization ?? MacPasswordAuthorization()
        self.store = isPrivate ? nil : store
        enabled = !isPrivate && store != nil
    }

    deinit { expiration?.invalidate(); lookupTask?.cancel() }

    var offersFilling: Bool { enabled && !stopped && options.offerFilling }
    var canExcludeCurrentOrigin: Bool { savePrompt != nil && options.saveExceptions.count < 256 && onNeverSave != nil }

    func offersSaving(for origin: PasswordOrigin) -> Bool {
        enabled && !stopped && options.offerSaving && !options.saveExceptions.contains(origin.value)
    }

    func applyOptions(_ options: PasswordOptions) {
        if options != self.options && (fillTarget != nil || busy) { clearFill() }
        self.options = options
        if let submission = pendingSubmission, !offersSaving(for: submission.context.origin) {
            clearPresentation()
        }
    }

    func confirmDisablingFillProtection() async -> Bool {
        guard enabled, !stopped, !busy, options.requireFillConfirmation, !Task.isCancelled else { return false }
        clearFill()
        let token = revision
        busy = true
        defer { busy = false }
        let reason = AerL10n.string("Turn off confirmation for password autofill in aer.")
        return await authorization.confirm(reason: reason) && revision == token && !stopped && !Task.isCancelled
    }

    func neverSave() {
        guard !busy, canExcludeCurrentOrigin, let prompt = savePrompt else { return }
        onNeverSave?(prompt.origin)
        clearPresentation()
    }

    func importPasswords(_ items: [ImportedPassword]) async -> MigrationApplyCount {
        guard enabled, !stopped, !busy, let store else { return MigrationApplyCount(skipped: items.count) }
        busy = true
        clearPresentation()
        defer { busy = false }
        var count = MigrationApplyCount()
        var existing: Set<SavedPasswordID>
        do { existing = Set(try await store.list(origin: nil).map(\.id)) }
        catch { return MigrationApplyCount(failed: items.count) }
        guard !stopped else { return MigrationApplyCount(skipped: items.count) }
        for item in items {
            if stopped { count.skipped += 1; continue }
            if existing.contains(item.id) { count.existing += 1; continue }
            do {
                let inserted = try await store.insertIfAbsent(item.password, for: item.id)
                existing.insert(item.id)
                if inserted { count.imported += 1 } else { count.existing += 1 }
            } catch {
                // Never publish a storage error that might include a credential.
                count.failed += 1
            }
        }
        return count
    }

    func setActivePageID(_ id: String) {
        if id != activePageID { clearPresentation(); activePageID = id }
    }

    func offerFill(_ target: PasswordFillTarget, bridge: any PasswordFillClient) {
        guard offersFilling, !busy, savePrompt == nil, target.context.pageID == activePageID,
              fillOffer?.target != target, let store else { return }
        clearPresentation()
        fillTarget = target
        fillClient = bridge
        let token = revision
        lookupTask = Task { [weak self, weak bridge] in
            do {
                let found = try await store.list(origin: target.context.origin)
                guard !Task.isCancelled, let self, let bridge, !self.stopped,
                      self.revision == token, self.activePageID == target.context.pageID else { return }
                self.lookupTask = nil
                self.fillClient = bridge
                let matching = found.filter { $0.origin == target.context.origin }
                if !matching.isEmpty {
                    self.fillOffer = PasswordFillOffer(id: UUID(), target: target, accounts: matching)
                }
            } catch {
                guard !Task.isCancelled, let self, self.revision == token else { return }
                self.lookupTask = nil
                // A background metadata lookup must not interrupt the website.
                // Settings exposes retryable storage errors explicitly.
            }
        }
    }

    func offerSave(_ submission: PasswordSubmission) {
        guard offersSaving(for: submission.context.origin), !busy, submission.context.pageID == activePageID,
              submission.actionOrigin == submission.context.origin,
              !submission.username.isEmpty, !submission.password.isEmpty,
              submission.username.utf8.count <= 1024, submission.password.utf8.count <= 16384,
              !submission.username.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return }
        clearPresentation()
        pendingSubmission = submission
        savePrompt = PasswordSavePrompt(id: submission.id, origin: submission.context.origin, username: submission.username)
        let id = submission.id
        let timer = Timer(timeInterval: 120, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                if self?.savePrompt?.id == id { self?.clearPresentation() }
            }
        }
        expiration = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func invalidate(pageID: String, closing: Bool) {
        if closing, pendingSubmission?.context.pageID == pageID {
            clearPresentation()
        } else if fillTarget?.context.pageID == pageID {
            clearFill()
        }
    }

    func dismiss() { if !busy { clearPresentation() } }

    func save() async {
        guard !busy, let store, let submission = pendingSubmission, offersSaving(for: submission.context.origin),
              savePrompt?.id == submission.id, activePageID == submission.context.pageID else { return }
        busy = true
        error = nil
        do {
            try await store.save(submission.password, for: SavedPasswordID(origin: submission.context.origin, username: submission.username))
            if pendingSubmission?.id == submission.id { clearPresentation() }
            busy = false
            await reloadAccounts()
        } catch {
            if pendingSubmission?.id == submission.id { self.error = "Couldn't save this password. Try again." }
            busy = false
        }
    }

    func choose(_ account: SavedPasswordMetadata) async {
        guard offersFilling, !busy, let store, let offer = fillOffer,
              offer.accounts.contains(account), account.origin == offer.target.context.origin,
              activePageID == offer.target.context.pageID, let client = fillClient else { return }
        let token = revision
        busy = true
        error = nil
        defer { busy = false }
        func current() -> Bool {
            !Task.isCancelled && revision == token && offersFilling && activePageID == offer.target.context.pageID &&
                fillOffer?.id == offer.id && fillClient === client
        }
        func sameForm() async throws -> Bool {
            guard current() else { return false }
            let target = try await client.inspectFillTarget()
            guard current() else { return false }
            if target == offer.target { return true }
            error = "This form changed. Select the login field again."
            return false
        }
        do {
            guard try await sameForm() else { return }
            let protected = options.requireFillConfirmation
            if protected {
                let reason = AerL10n.string("Fill the selected saved login in aer.")
                guard await authorization.confirm(reason: reason) else {
                    if current() { error = "Login not filled. Confirm your identity to try again." }
                    return
                }
                // LocalAuthentication can reply before AppKit restores the key window.
                // Do not activate the app, retry a changed form or wait for a different window.
                let clock = ContinuousClock()
                let deadline = clock.now.advanced(by: .milliseconds(200))
                while current(), clock.now < deadline, client.fillWindowState(for: offer.target) == .returning {
                    try await Task.sleep(for: .milliseconds(10))
                }
                guard current(), clock.now < deadline, client.fillWindowState(for: offer.target) == .ready,
                      try await sameForm() else { return }
            }
            guard current(), let secret = try await store.password(for: account.id), current() else { return }
            if protected {
                guard try await sameForm() else { return }
            }
            let filled = try await client.fill(offer.target, username: account.username, password: secret)
            guard revision == token else { return }
            if filled { clearPresentation() }
            else { error = "This form changed. Select the login field again." }
        } catch {
            if revision == token { self.error = "Couldn't fill this login. Try again." }
        }
    }

    // Reveal always requires its own device confirmation, even when autofill is unprotected.
    // The selected detail view owns the result. Never publish it to other observers.
    func revealPassword(for account: SavedPasswordMetadata, isVisible: () -> Bool) async -> String? {
        guard enabled, !stopped, !busy, !accountsLoading, accountsError == nil,
              let store, accounts.contains(account), isVisible(), !Task.isCancelled else { return nil }
        clearFill()
        let token = revision
        let list = listRevision
        busy = true
        defer { busy = false }
        func current() -> Bool {
            !Task.isCancelled && !stopped && token == revision && list == listRevision &&
                !accountsLoading && accountsError == nil && accounts.contains(account)
        }
        let reason = AerL10n.string("Show this saved password in aer.")
        guard await authorization.confirm(reason: reason), current() else { return nil }
        // The system sheet can return just before the requesting window becomes key again.
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(200))
        while current(), !isVisible(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard current(), isVisible(), let secret = try? await store.password(for: account.id),
              current(), isVisible() else { return nil }
        return secret
    }

    func reloadAccounts() async {
        guard enabled, !stopped, let store else { return }
        listRevision &+= 1
        let token = listRevision
        accountsLoading = true
        accountsError = nil
        defer { if listRevision == token { accountsLoading = false } }
        do {
            let found = try await store.list(origin: nil)
            guard listRevision == token, !stopped else { return }
            accounts = found.sorted { ($0.origin.value, $0.username) < ($1.origin.value, $1.username) }
        } catch {
            if listRevision == token, !stopped { accountsError = "Couldn't access saved passwords. Try again." }
        }
    }

    func delete(_ account: SavedPasswordMetadata) async {
        guard enabled, !stopped, !accountsLoading, let store, accounts.contains(account) else { return }
        accountsLoading = true
        accountsError = nil
        do {
            try await store.delete(account.id)
            accountsLoading = false
            clearFill()
            await reloadAccounts()
        } catch {
            accountsLoading = false
            accountsError = "Couldn't remove this login. Try again."
        }
    }

    func shutdown() {
        stopped = true
        onNeverSave = nil
        clearPresentation()
        listRevision &+= 1
        accountsLoading = false
        accounts = []
        accountsError = nil
    }

    private func clearFill() {
        revision &+= 1
        authorization.cancel()
        lookupTask?.cancel()
        lookupTask = nil
        fillClient = nil
        fillTarget = nil
        fillOffer = nil
        error = nil
    }

    private func clearPresentation() {
        clearFill()
        expiration?.invalidate()
        expiration = nil
        pendingSubmission = nil
        savePrompt = nil
    }
}
