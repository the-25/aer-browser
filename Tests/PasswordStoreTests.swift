import Foundation
import Security
import Darwin

@main enum PasswordStoreTests {
    static func main() async {
        do {
            try origins()
            try await exercise(InMemoryPasswordStore())
            try await isolatedKeychain()
            print("PASS: canonical password origins, bounded account CRUD, metadata-only listing and isolated Keychain namespaces")
        } catch { reportTestFailure(error) }
    }

    private static func origins() throws {
        // A relaxed scheme/host/port check would expose saved credentials to a different site.
        let accepted: [(String, String)] = [
            ("https://EXAMPLE.test/login?next=home#form", "https://example.test"),
            ("HTTPS://example.test:443/login", "https://example.test"),
            ("https://example.test:8443/login", "https://example.test:8443"),
            ("https://example.test./login", "https://example.test."),
            ("https://bücher.example/login", "https://xn--bcher-kva.example"),
            ("http://localhost:8123/login", "http://localhost:8123"),
            ("http://127.0.0.1:80/login", "http://127.0.0.1"),
            ("http://[::1]:8123/login", "http://[::1]:8123"),
            ("https://[2001:db8::1]:443/login", "https://[2001:db8::1]")
        ]
        for (text, expected) in accepted {
            guard let url = URL(string: text) else { throw TestFailure(description: "Accepted origin fixture is not a URL") }
            try require(PasswordOrigin(url: url)?.value == expected, "Origin must retain the exact canonical scheme, host and effective port for \(text)")
        }
        let rejected = [
            "http://example.test/login", "http://localhost.evil.test", "http://localhost.",
            "http://127.1", "http://2130706433", "http://[::ffff:127.0.0.1]",
            "ftp://example.test/login", "file:///tmp/login.html", "javascript:alert(1)",
            "https://user@example.test", "https://user:pass@example.test", "https://example.test:0", "https://example.test:65536"
        ]
        for text in rejected {
            if let url = URL(string: text) {
                try require(PasswordOrigin(url: url) == nil, "Credential origins must reject unsafe or ambiguous URL \(text)")
            }
        }
    }

    private static func origin(_ text: String) throws -> PasswordOrigin {
        guard let url = URL(string: text), let origin = PasswordOrigin(url: url) else {
            throw TestFailure(description: "Password fixture requires an accepted canonical origin")
        }
        return origin
    }

    private static func exercise(_ store: any PasswordStore) async throws {
        // Incorrect account keys, origin filters, upserts or broad deletion break these results.
        let site = try origin("https://accounts.example.test")
        let alice = SavedPasswordID(origin: site, username: "Alice")
        let bob = SavedPasswordID(origin: site, username: "bob")
        let lowerAlice = SavedPasswordID(origin: site, username: "alice")
        let subdomain = SavedPasswordID(origin: try origin("https://sub.accounts.example.test"), username: "Alice")
        let port = SavedPasswordID(origin: try origin("https://accounts.example.test:8443"), username: "Alice")
        let hostile = SavedPasswordID(origin: site, username: "name\"\\\n\u{0}é")
        let noUsername = SavedPasswordID(origin: site, username: "")
        let empty = try await store.list(origin: nil)
        try require(empty.isEmpty, "A new password store must start empty")
        try await store.save("fixture-first", for: alice)
        try await store.save("fixture-second", for: bob)
        try await store.save("fixture-lower", for: lowerAlice)
        try await store.save("fixture-subdomain", for: subdomain)
        try await store.save("fixture-port", for: port)
        try await store.save("fixture\n\u{0}🔐", for: hostile)
        try await store.save("fixture-password-only", for: noUsername)
        let importedID = SavedPasswordID(origin: site, username: "import-only")
        let added = try await store.insertIfAbsent("import-first", for: importedID)
        let duplicate = try await store.insertIfAbsent("import-replacement", for: importedID)
        let retainedImport = try await store.password(for: importedID)
        try require(added && !duplicate && retainedImport == "import-first", "Add-only import must preserve an existing password in every store")
        try await store.delete(importedID)
        let all = try await store.list(origin: nil)
        try require(Set(all.map(\.id)) == Set([alice, bob, lowerAlice, subdomain, port, hostile, noUsername]),
                    "Listing must preserve distinct origins and exact account names without exposing password data")
        let matching = try await store.list(origin: site)
        try require(Set(matching.map(\.id)) == Set([alice, bob, lowerAlice, hostile, noUsername]),
                    "Account selection must not include subdomains or different ports")
        let hostilePassword = try await store.password(for: hostile)
        try require(hostilePassword == "fixture\n\u{0}🔐", "Credential encoding must preserve password bytes and unusual account names")
        try await store.save("fixture-updated", for: alice)
        let afterUpdate = try await store.list(origin: nil)
        let updated = try await store.password(for: alice)
        let separate = try await store.password(for: lowerAlice)
        try require(afterUpdate.count == 7 && updated == "fixture-updated" && separate == "fixture-lower",
                    "Saving again must replace only the chosen origin and exact username")
        try await store.delete(alice)
        try await store.delete(alice)
        let deleted = try await store.password(for: alice)
        let retained = try await store.password(for: subdomain)
        try require(deleted == nil && retained == "fixture-subdomain", "Deletion must be idempotent and retain other origins")
        let oversizedName = SavedPasswordID(origin: site, username: String(repeating: "é", count: 513))
        try await rejectedSave(store, id: oversizedName, password: "fixture", message: "The username bound must count UTF-8 bytes")
        try await rejectedSave(store, id: bob, password: String(repeating: "🔐", count: 4097), message: "The password bound must count UTF-8 bytes")
        try await rejectedSave(store, id: bob, password: "", message: "An empty password must never replace a saved credential")
        let unchanged = try await store.password(for: bob)
        try require(unchanged == "fixture-second", "Rejected saves must not change an existing password")
        let maximum = SavedPasswordID(origin: site, username: String(repeating: "x", count: 1024))
        try await store.save(String(repeating: "x", count: 16384), for: maximum)
        let maximumValue = try await store.password(for: maximum)
        try require(maximumValue?.utf8.count == 16384, "Inclusive credential bounds must accept supported password lengths")
    }

    private static func rejectedSave(_ store: any PasswordStore, id: SavedPasswordID, password: String, message: String) async throws {
        do {
            try await store.save(password, for: id)
        } catch PasswordStoreError.invalidCredential { return }
        throw TestFailure(description: message)
    }

    private static func isolatedKeychain() async throws {
        let fixture = try TemporaryPasswordKeychain()
        do {
            let service = "dev.aer.password-tests." + UUID().uuidString
            let store = KeychainPasswordStore(service: service, keychain: fixture.keychain)
            try await exercise(store)
            let reopened = KeychainPasswordStore(service: service, keychain: fixture.keychain)
            let sentinel = SavedPasswordID(origin: try origin("https://accounts.example.test"), username: "bob")
            let value = try await reopened.password(for: sentinel)
            try require(value == "fixture-second", "A new store actor must recover the existing Keychain item")

            // A second namespace catches queries that omit the exact service constraint.
            let foreign = KeychainPasswordStore(service: service + ".unrelated", keychain: fixture.keychain)
            try await foreign.save("fixture-unrelated", for: sentinel)
            try await reopened.delete(sentinel)
            let foreignValue = try await foreign.password(for: sentinel)
            let removedValue = try await reopened.password(for: sentinel)
            try require(foreignValue == "fixture-unrelated" && removedValue == nil,
                        "Reading and deleting must remain inside the exact app namespace")

            let invalidAccount: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: "invalid-account-record",
                kSecValueData as String: Data("fixture-malformed".utf8),
                kSecUseKeychain as String: fixture.keychain
            ]
            try require(SecItemAdd(invalidAccount as CFDictionary, nil) == errSecSuccess,
                        "Malformed metadata fixture must be added only to the owned private keychain")
            let records = try await reopened.list(origin: nil)
            try require(records.count == 6, "Malformed Keychain metadata must not become a selectable account")

            // File-based Keychain attributes remain available while the secret is locked.
            try require(SecKeychainSetUserInteractionAllowed(false) == errSecSuccess,
                        "The fixture must suppress Keychain UI in its own process")
            try require(SecKeychainLock(fixture.keychain) == errSecSuccess, "Only the owned keychain must lock")
            let lockedRecords = try await reopened.list(origin: nil)
            try require(lockedRecords.count == records.count, "Metadata listing must not retrieve password data or require unlocking")
            try fixture.unlock()
            try fixture.cleanup()
        } catch {
            do { try fixture.cleanup() }
            catch { throw TestFailure(description: "Password fixture failed and owned Keychain cleanup also failed") }
            throw error
        }
    }
}

private final class TemporaryPasswordKeychain {
    let keychain: SecKeychain
    private let directory: URL
    private let password: Data
    private let previousInteractionAllowed: Bool
    private var cleaned = false

    init() throws {
        var interactionAllowed = DarwinBoolean(false)
        try require(SecKeychainGetUserInteractionAllowed(&interactionAllowed) == errSecSuccess,
                    "The fixture must read only its process's Keychain UI setting")
        previousInteractionAllowed = interactionAllowed.boolValue
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("aer-password-tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        password = Data((UUID().uuidString + UUID().uuidString).utf8)
        let path = directory.appendingPathComponent("fixture.keychain").path
        var created: SecKeychain?
        let status = password.withUnsafeBytes { bytes in
            SecKeychainCreate(path, UInt32(bytes.count), bytes.baseAddress, false, nil, &created)
        }
        guard status == errSecSuccess, let created else {
            try? FileManager.default.removeItem(at: directory)
            throw TestFailure(description: "Could not create the owned temporary keychain (status \(status))")
        }
        keychain = created
        do { try unlock() }
        catch {
            _ = SecKeychainDelete(created)
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    func unlock() throws {
        let status = password.withUnsafeBytes { bytes in
            SecKeychainUnlock(keychain, UInt32(bytes.count), bytes.baseAddress, true)
        }
        try require(status == errSecSuccess, "Only the owned temporary keychain must unlock")
    }

    func cleanup() throws {
        guard !cleaned else { return }
        let deleteStatus = SecKeychainDelete(keychain)
        let restoreStatus = SecKeychainSetUserInteractionAllowed(previousInteractionAllowed)
        try require(restoreStatus == errSecSuccess, "The fixture must restore its process's prior Keychain UI setting")
        try require(deleteStatus == errSecSuccess, "Only the owned temporary keychain must be deleted")
        cleaned = true
        try FileManager.default.removeItem(at: directory)
    }
}
