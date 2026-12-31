import Foundation
import WebKit

@main struct PasswordManagerTests {
    @MainActor static func main() async {
        do {
            let store = RecordingPasswordStore()
            let device = TestDeviceAuthorization()
            let manager = PasswordManager(store: store, isPrivate: false, authorization: device)
            try require(manager.enabled, "An explicitly injected ordinary password manager must enable the feature")
            guard let origin = PasswordOrigin(url: URL(string: "https://accounts.test/")!),
                  let other = PasswordOrigin(url: URL(string: "https://other.test/")!) else {
                throw TestFailure(description: "expected test origins")
            }
            let context = PasswordDocumentContext(pageID: "page", navigationEpoch: 1, documentToken: "document", origin: origin)
            let target = PasswordFillTarget(context: context, formToken: "form")
            manager.setActivePageID("page")
            let candidate = PasswordSubmission(id: UUID(), context: context, username: "local-user", password: "local-test-secret", actionOrigin: origin)
            manager.offerSave(candidate)
            try require(manager.savePrompt?.username == "local-user", "A vetted submission must display metadata for explicit Save")
            try require(await store.saves == 0, "A Save offer must never write credentials before consent")
            manager.dismiss()
            await manager.save()
            try require(await store.saves == 0 && manager.savePrompt == nil, "Dismissed candidates must not be saved later")
            manager.offerSave(candidate)
            await manager.save()
            let id = SavedPasswordID(origin: origin, username: "local-user")
            try require(await store.stored(id) == "local-test-secret" && manager.savePrompt == nil, "Explicit Save writes the selected origin/account and consumes its candidate")

            manager.offerSave(PasswordSubmission(id: UUID(), context: context, username: "foreign", password: "secret", actionOrigin: other))
            try require(manager.savePrompt == nil, "Foreign form actions cannot offer password storage")
            manager.offerSave(candidate)
            manager.invalidate(pageID: "page", closing: false)
            try require(manager.savePrompt != nil, "A submitted login offer survives its form navigation")
            manager.invalidate(pageID: "page", closing: true)
            await manager.save()
            try require(await store.saves == 1 && manager.savePrompt == nil, "Closing or sleeping a source page discards an unsaved secret")

            let client = RecordingFillClient(target)
            manager.applyOptions(PasswordOptions(offerSaving: false))
            manager.offerSave(candidate)
            try require(manager.savePrompt == nil, "Disabling saving must suppress new save prompts")
            manager.offerFill(target, bridge: client)
            try await wait { manager.fillOffer != nil }
            manager.applyOptions(PasswordOptions(offerFilling: false))
            try require(manager.fillOffer == nil, "Disabling autofill must discard a visible offer")
            manager.offerSave(candidate)
            try require(manager.savePrompt != nil, "Disabling autofill must leave saving available")
            manager.applyOptions(PasswordOptions(saveExceptions: [origin.value]))
            try require(manager.savePrompt == nil, "Adding an exception must discard the captured submission")
            manager.offerSave(candidate)
            let writesAfterExclusion = await store.saves
            try require(manager.savePrompt == nil && writesAfterExclusion == 1, "An excluded origin must not offer or write a login")
            manager.offerFill(target, bridge: client)
            try await wait { manager.fillOffer != nil }
            try require(await store.reads == 0, "Account suggestions may read metadata but never password values")
            guard let account = manager.fillOffer?.accounts.first else { throw TestFailure(description: "expected saved account") }
            let protected = try JSONDecoder().decode(PasswordOptions.self, from: Data(
                #"{"offerSaving":true,"offerFilling":true,"saveExceptions":[],"requireFillConfirmation":true}"#.utf8))
            let legacy = try JSONDecoder().decode(PasswordOptions.self, from: Data(
                #"{"offerSaving":true,"offerFilling":true,"saveExceptions":[]}"#.utf8))
            try require(!legacy.requireFillConfirmation && !PasswordOptions().requireFillConfirmation,
                        "Profiles before confirmation and new profiles retain the original default")
            manager.applyOptions(protected)
            manager.offerFill(target, bridge: client)
            try await wait { manager.fillOffer != nil }
            try require(!device.pending, "Suggestions must not request authorization")
            let denied = Task { await manager.choose(account) }
            try await wait { device.pending || client.values != nil }
            let unauthorizedReads = await store.reads
            try require(unauthorizedReads == 0 && client.values == nil,
                        "Without device authorization expected zero secret reads and fills, got \(unauthorizedReads) reads and \(client.values == nil ? 0 : 1) fills")
            await manager.choose(account)
            device.finish(false)
            await denied.value
            try require(await store.reads == 0 && client.values == nil && !manager.busy && manager.fillOffer != nil,
                        "A denied or overlapping request must not access a secret, and a retry must remain possible")
            let cancelled = Task { await manager.choose(account) }
            try await wait { device.pending }
            cancelled.cancel()
            device.finish(true)
            await cancelled.value
            try require(await store.reads == 0 && client.values == nil && !manager.busy,
                        "A cancelled request cannot use a late authorization result")
            let replaced = Task { await manager.choose(account) }
            try await wait { device.pending }
            client.target = PasswordFillTarget(context: context, formToken: "replacement")
            device.finish(true)
            await replaced.value
            try require(await store.reads == 0 && client.values == nil, "A changed form invalidates authorization before reading")
            client.target = target
            let wrongWindow = Task { await manager.choose(account) }
            try await wait { device.pending }
            client.target.windowID = ObjectIdentifier(client)
            device.finish(true)
            await wrongWindow.value
            try require(await store.reads == 0 && client.values == nil, "A reparented view cannot use another window’s approval")
            client.target = target
            let navigated = Task { await manager.choose(account) }
            try await wait { device.pending }
            manager.invalidate(pageID: "page", closing: false)
            device.finish(true)
            await navigated.value
            try require(await store.reads == 0 && client.values == nil && manager.fillOffer == nil,
                        "Navigating the document invalidates an authorization in flight")
            manager.offerFill(target, bridge: client)
            try await wait { manager.fillOffer != nil }
            let superseded = Task { await manager.choose(account) }
            try await wait { device.pending }
            manager.setActivePageID("other")
            manager.setActivePageID("page")
            device.finish(true)
            await superseded.value
            try require(await store.reads == 0 && client.values == nil && manager.fillOffer == nil,
                        "Returning to the same tab cannot revive an old authorization")
            manager.offerFill(target, bridge: client)
            try await wait { manager.fillOffer != nil }
            let changed = Task { await manager.choose(account) }
            try await wait { device.pending }
            var disabled = protected
            disabled.offerFilling = false
            manager.applyOptions(disabled)
            device.finish(true)
            await changed.value
            try require(await store.reads == 0 && client.values == nil && manager.fillOffer == nil,
                        "Turning off autofill must invalidate a pending confirmation")
            manager.applyOptions(protected)
            manager.offerFill(target, bridge: client)
            try await wait { manager.fillOffer != nil }
            let away = Task { await manager.choose(account) }
            try await wait { device.pending }
            client.hasFocus = false
            device.finish(true)
            await away.value
            client.hasFocus = true
            try require(await store.reads == 0 && client.values == nil && !manager.busy,
                        "A window that stays inactive cannot use the confirmation when it eventually returns")
            let changedDuringReturn = Task { await manager.choose(account) }
            try await wait { device.pending }
            client.hasFocus = false
            device.finish(true)
            try await Task.sleep(for: .milliseconds(20))
            manager.invalidate(pageID: "page", closing: false)
            client.hasFocus = true
            await changedDuringReturn.value
            try require(await store.reads == 0 && client.values == nil && manager.fillOffer == nil,
                        "A navigation during focus restoration invalidates the request")
            for expected in 1...2 {
                manager.offerFill(target, bridge: client)
                try await wait { manager.fillOffer != nil }
                let request = Task { await manager.choose(account) }
                try await wait { device.pending || client.values != nil }
                try require(await store.reads == expected - 1 && client.values == nil,
                            "Each explicit fill must require fresh authorization")
                // macOS can return from evaluatePolicy before the original window is key again.
                if expected == 1 { client.hasFocus = false }
                device.finish(true)
                if expected == 1 {
                    try await Task.sleep(for: .milliseconds(28))
                    try require(await store.reads == 0 && client.values == nil,
                                "A system sheet must not permit a read before focus returns")
                    client.hasFocus = true
                }
                await request.value
                try require(await store.reads == expected && client.values?.1 == "local-test-secret" && !manager.busy,
                            "After the same window regains focus each accepted request must fill once")
                client.values = nil
            }
            let removal = Task { await manager.confirmDisablingFillProtection() }
            try await wait { device.pending }
            device.finish(false)
            try require(!(await removal.value), "Failed confirmation must not permit removing protection")
            let approved = Task { await manager.confirmDisablingFillProtection() }
            try await wait { device.pending }
            device.finish(true)
            try require(await approved.value, "An explicit device confirmation permits disabling protection")
            manager.applyOptions(legacy)
            manager.offerFill(target, bridge: client)
            try await wait { manager.fillOffer != nil }
            await manager.choose(account)
            try require(client.values?.0 == "local-user" && client.values?.1 == "local-test-secret" && manager.fillOffer == nil,
                        "Choosing an account fills exactly the retained target without submission")
            manager.applyOptions(PasswordOptions())
            var excluded: PasswordOrigin?
            manager.onNeverSave = { excluded = $0 }
            manager.offerSave(candidate)
            manager.neverSave()
            try require(excluded == origin && manager.savePrompt == nil, "Never Ask must forward only the origin and consume the prompt")
            manager.onNeverSave = nil

            manager.offerFill(target, bridge: client)
            try await wait { manager.fillOffer != nil }
            await store.delayReads(true)
            let delayed = Task { await manager.choose(account) }
            try await Task.sleep(for: .milliseconds(30))
            client.values = nil
            manager.setActivePageID("another-page")
            await delayed.value
            try require(client.values == nil && manager.fillOffer == nil, "A secret fetched after a tab switch must not reach the old form")
            await store.delayReads(false)

            manager.setActivePageID("page")
            await store.failNextSave()
            manager.offerSave(candidate)
            await manager.save()
            try require(manager.savePrompt != nil && manager.error != nil && !manager.busy, "A Keychain failure must leave a retryable Save offer")
            await manager.save()
            try require(manager.savePrompt == nil && manager.error == nil, "Retry must recover without duplicate presentation")
            await manager.reloadAccounts()
            try require(manager.accounts.count == 1)
            manager.applyOptions(legacy)
            let beforeReveal = await store.reads
            let deniedReveal = Task { await manager.revealPassword(for: account) { true } }
            try await wait { device.pending }
            device.finish(false)
            try require(await deniedReveal.value == nil, "Cancelling device confirmation must not reveal a password")
            try require(await store.reads == beforeReveal, "Viewing must authenticate before reading even with unprotected autofill")
            let staleReveal = Task { await manager.revealPassword(for: account) { true } }
            try await wait { device.pending }
            await manager.reloadAccounts()
            device.finish(true)
            try require(await staleReveal.value == nil, "Replaced account lists invalidate a pending reveal")
            try require(await store.reads == beforeReveal, "Stale confirmation must not start a password read")
            let allowedReveal = Task { await manager.revealPassword(for: account) { true } }
            try await wait { device.pending }
            device.finish(true)
            try require(await allowedReveal.value == "local-test-secret", "Device confirmation reveals only the selected account")
            await store.delayReads(true)
            var visible = true
            let lateReveal = Task { await manager.revealPassword(for: account) { visible } }
            try await wait { device.pending }
            device.finish(true)
            for _ in 0..<100 {
                if await store.reads == beforeReveal + 2 { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            visible = false
            try require(await lateReveal.value == nil, "A background window must not receive a late password")
            await store.delayReads(false)
            await manager.delete(SavedPasswordMetadata(id: id))
            let deletedSecret = await store.stored(id)
            try require(manager.accounts.isEmpty && deletedSecret == nil, "Settings removal deletes only its selected account")

            let privateStore = RecordingPasswordStore()
            let privateManager = PasswordManager(store: privateStore, isPrivate: true)
            privateManager.setActivePageID("page")
            privateManager.offerSave(candidate)
            privateManager.offerFill(target, bridge: client)
            await privateManager.save(); await privateManager.choose(account); await privateManager.reloadAccounts(); await privateManager.delete(account)
            try require(await privateManager.revealPassword(for: account) { true } == nil, "Private windows cannot reveal passwords")
            let privateCalls = await privateStore.calls
            try require(!privateManager.enabled && privateManager.savePrompt == nil && privateManager.accounts.isEmpty && privateCalls == 0,
                        "Private mode must not query or write a supplied password store")
            manager.shutdown()
            print("PASS: password consent, metadata-only offers, device confirmation, cancellation, explicit fill, stale result discard, save retry, deletion and private isolation")
        } catch { reportTestFailure(error) }
    }

    @MainActor static func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw TestFailure(description: "password presentation did not settle")
    }
}

private actor RecordingPasswordStore: PasswordStore {
    var saves = 0
    var reads = 0
    var calls = 0
    private var values: [SavedPasswordID: String] = [:]
    private var delayed = false
    private var failSave = false
    func stored(_ id: SavedPasswordID) -> String? { values[id] }
    func delayReads(_ value: Bool) { delayed = value }
    func failNextSave() { failSave = true }
    func list(origin: PasswordOrigin?) async throws -> [SavedPasswordMetadata] {
        calls += 1
        return values.keys.filter { origin == nil || $0.origin == origin }.map { SavedPasswordMetadata(id: $0) }
    }
    func password(for id: SavedPasswordID) async throws -> String? {
        calls += 1; reads += 1
        if delayed { try await Task.sleep(for: .milliseconds(180)) }
        return values[id]
    }
    func save(_ password: String, for id: SavedPasswordID) async throws {
        calls += 1
        if failSave { failSave = false; throw PasswordStoreError.invalidData }
        saves += 1; values[id] = password
    }
    func insertIfAbsent(_ password: String, for id: SavedPasswordID) async throws -> Bool {
        calls += 1
        guard values[id] == nil else { return false }
        if failSave { failSave = false; throw PasswordStoreError.invalidData }
        saves += 1; values[id] = password
        return true
    }
    func delete(_ id: SavedPasswordID) async throws { calls += 1; values[id] = nil }
}

@MainActor private final class RecordingFillClient: PasswordFillClient {
    var target: PasswordFillTarget
    var values: (String, String)?
    init(_ target: PasswordFillTarget) { self.target = target }
    var hasFocus = true
    func fillWindowState(for target: PasswordFillTarget) -> PasswordFillWindowState {
        guard self.target.windowID == target.windowID else { return .invalid }
        return hasFocus ? .ready : .returning
    }
    func inspectFillTarget() async throws -> PasswordFillTarget? { hasFocus ? target : nil }
    func fill(_ target: PasswordFillTarget, username: String, password: String) async throws -> Bool {
        guard target == self.target else { return false }
        values = (username, password)
        return true
    }
}

// Replace only the physical authentication prompt. Deliver success even after
// cancellation so that a late callback must be rejected by the manager itself.
@MainActor private final class TestDeviceAuthorization: PasswordAuthorization {
    private var waiter: CheckedContinuation<Bool, Never>?
    var pending: Bool { waiter != nil }
    func confirm(reason: String) async -> Bool {
        guard waiter == nil else { return false }
        return await withCheckedContinuation { waiter = $0 }
    }
    func cancel() {}
    func finish(_ success: Bool) {
        let pending = waiter
        waiter = nil
        pending?.resume(returning: success)
    }
}
