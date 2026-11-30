import Foundation
import WebKit

@main struct PasswordManagerTests {
    @MainActor static func main() async {
        do {
            let store = RecordingPasswordStore()
            let manager = PasswordManager(store: store, isPrivate: false)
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
            await manager.delete(SavedPasswordMetadata(id: id))
            let deletedSecret = await store.stored(id)
            try require(manager.accounts.isEmpty && deletedSecret == nil, "Settings removal deletes only its selected account")

            let privateStore = RecordingPasswordStore()
            let privateManager = PasswordManager(store: privateStore, isPrivate: true)
            privateManager.setActivePageID("page")
            privateManager.offerSave(candidate)
            privateManager.offerFill(target, bridge: client)
            await privateManager.save(); await privateManager.choose(account); await privateManager.reloadAccounts(); await privateManager.delete(account)
            let privateCalls = await privateStore.calls
            try require(!privateManager.enabled && privateManager.savePrompt == nil && privateManager.accounts.isEmpty && privateCalls == 0,
                        "Private mode must not query or write a supplied password store")
            manager.shutdown()
            print("PASS: password consent, metadata-only offers, explicit fill, stale result discard, save retry, deletion and private isolation")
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
    let target: PasswordFillTarget
    var values: (String, String)?
    init(_ target: PasswordFillTarget) { self.target = target }
    func inspectFillTarget() async throws -> PasswordFillTarget? { target }
    func fill(_ target: PasswordFillTarget, username: String, password: String) async throws -> Bool {
        guard target == self.target else { return false }
        values = (username, password)
        return true
    }
}
