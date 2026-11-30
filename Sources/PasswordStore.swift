import Foundation
import Security
import Darwin

struct MigrationApplyCount: Sendable {
    var imported = 0
    var existing = 0
    var skipped = 0
    var failed = 0
}

struct ImportedPassword: Sendable {
    let id: SavedPasswordID
    let password: String
}

struct PasswordOrigin: Hashable, Sendable {
    let value: String

    init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user == nil, components.password == nil,
              let scheme = components.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = components.url?.host.flatMap(Self.canonicalHost),
              components.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        guard scheme == "https" || ["localhost", "127.0.0.1", "[::1]"].contains(host) else { return nil }
        let defaultPort = scheme == "https" ? 443 : 80
        let port = components.port ?? defaultPort
        value = "\(scheme)://\(host)" + (port == defaultPort ? "" : ":\(port)")
    }

    private static func canonicalHost(_ rawHost: String) -> String? {
        guard !rawHost.isEmpty else { return nil }
        if rawHost.contains(":") {
            let text = rawHost.hasPrefix("[") && rawHost.hasSuffix("]") ? String(rawHost.dropFirst().dropLast()) : rawHost
            var address = in6_addr()
            guard text.withCString({ inet_pton(AF_INET6, $0, &address) }) == 1 else { return nil }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            let converted = withUnsafePointer(to: &address) { pointer in
                buffer.withUnsafeMutableBufferPointer { output in
                    inet_ntop(AF_INET6, pointer, output.baseAddress, socklen_t(INET6_ADDRSTRLEN)) != nil
                }
            }
            guard converted else { return nil }
            return "[\(String(cString: buffer))]"
        }
        guard rawHost.utf8.count <= 253, rawHost.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        let host = rawHost.lowercased()
        let withoutFinalDot = host.hasSuffix(".") ? String(host.dropLast()) : host
        let labels = withoutFinalDot.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ label in
            !label.isEmpty && label.utf8.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-") &&
            label.utf8.allSatisfy { byte in
                (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 95
            }
        }) else { return nil }
        return host
    }
}

struct SavedPasswordID: Hashable, Sendable {
    let origin: PasswordOrigin
    let username: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.origin == rhs.origin && lhs.username.utf8.elementsEqual(rhs.username.utf8)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(origin)
        for byte in username.utf8 { hasher.combine(byte) }
    }
}

struct SavedPasswordMetadata: Identifiable, Equatable, Sendable {
    let id: SavedPasswordID
    var origin: PasswordOrigin { id.origin }
    var username: String { id.username }
}

protocol PasswordStore: Sendable {
    func list(origin: PasswordOrigin?) async throws -> [SavedPasswordMetadata]
    func password(for id: SavedPasswordID) async throws -> String?
    func save(_ password: String, for id: SavedPasswordID) async throws
    /// Atomically add a credential only if the exact account is absent.
    func insertIfAbsent(_ password: String, for id: SavedPasswordID) async throws -> Bool
    func delete(_ id: SavedPasswordID) async throws
}

enum PasswordStoreError: Error, LocalizedError {
    case invalidCredential
    case invalidData
    case keychain(OSStatus)

    var errorDescription: String? { "Couldn't access saved passwords. Try again." }
}

actor InMemoryPasswordStore: PasswordStore {
    private var passwords: [SavedPasswordID: String] = [:]

    func list(origin: PasswordOrigin?) async throws -> [SavedPasswordMetadata] {
        if let origin { try PasswordStoreValidation.validate(origin) }
        return PasswordStoreValidation.sorted(passwords.keys.compactMap { id in
            origin == nil || id.origin == origin ? SavedPasswordMetadata(id: id) : nil
        })
    }

    func password(for id: SavedPasswordID) async throws -> String? {
        try PasswordStoreValidation.validate(id)
        return passwords[id]
    }

    func save(_ password: String, for id: SavedPasswordID) async throws {
        try PasswordStoreValidation.validate(id, password: password)
        passwords[id] = password
    }

    func insertIfAbsent(_ password: String, for id: SavedPasswordID) async throws -> Bool {
        try PasswordStoreValidation.validate(id, password: password)
        guard passwords[id] == nil else { return false }
        passwords[id] = password
        return true
    }

    func delete(_ id: SavedPasswordID) async throws {
        try PasswordStoreValidation.validate(id)
        passwords.removeValue(forKey: id)
    }
}

actor KeychainPasswordStore: PasswordStore {
    private let service: String
    private var keychain: SecKeychain?

    // Resolve the production default lazily, only after an authorized password
    // action. Native fixtures always inject their own private keychain reference.
    init(service: String = "dev.aer.browser.passwords.v1", keychain: SecKeychain? = nil) {
        self.service = service
        self.keychain = keychain
    }

    func list(origin: PasswordOrigin?) async throws -> [SavedPasswordMetadata] {
        if let origin { try PasswordStoreValidation.validate(origin) }
        var query = try matchingQuery()
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        query[kSecReturnAttributes as String] = true
        // Do not request kSecReturnData: account lists never retrieve secrets.
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw PasswordStoreError.keychain(status) }
        guard let records = result as? [[String: Any]] else { throw PasswordStoreError.invalidData }
        return PasswordStoreValidation.sorted(records.compactMap { record in
            guard record[kSecAttrService as String] as? String == service,
                  let account = record[kSecAttrAccount as String] as? String,
                  let id = Self.decodeAccount(account),
                  origin == nil || id.origin == origin else { return nil }
            return SavedPasswordMetadata(id: id)
        })
    }

    func password(for id: SavedPasswordID) async throws -> String? {
        try PasswordStoreValidation.validate(id)
        var query = try matchingQuery(id: id)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw PasswordStoreError.keychain(status) }
        guard let data = result as? Data, !data.isEmpty, data.count <= PasswordStoreValidation.maximumPasswordBytes,
              let password = String(data: data, encoding: .utf8) else { throw PasswordStoreError.invalidData }
        return password
    }

    func save(_ password: String, for id: SavedPasswordID) async throws {
        try PasswordStoreValidation.validate(id, password: password)
        let query = try matchingQuery(id: id)
        let attributes: [String: Any] = [kSecValueData as String: Data(password.utf8)]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else { throw PasswordStoreError.keychain(updateStatus) }
        var addition: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: try Self.encodeAccount(id),
            kSecAttrLabel as String: "aer. · \(id.origin.value)" + (id.username.isEmpty ? "" : " · \(id.username)"),
            kSecUseDataProtectionKeychain as String: false,
            kSecUseKeychain as String: try resolvedKeychain()
        ]
        addition.merge(attributes) { _, new in new }
        let addStatus = SecItemAdd(addition as CFDictionary, nil)
        if addStatus == errSecSuccess { return }
        if addStatus == errSecDuplicateItem {
            // Another process can insert after the first update. Retry only
            // this exact account; never relax a failed Keychain query.
            let retryStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            guard retryStatus == errSecSuccess else { throw PasswordStoreError.keychain(retryStatus) }
            return
        }
        throw PasswordStoreError.keychain(addStatus)
    }

    func insertIfAbsent(_ password: String, for id: SavedPasswordID) async throws -> Bool {
        try PasswordStoreValidation.validate(id, password: password)
        let addition: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: try Self.encodeAccount(id),
            kSecAttrLabel as String: "aer. · \(id.origin.value)" + (id.username.isEmpty ? "" : " · \(id.username)"),
            kSecUseDataProtectionKeychain as String: false,
            kSecUseKeychain as String: try resolvedKeychain(),
            kSecValueData as String: Data(password.utf8)
        ]
        let status = SecItemAdd(addition as CFDictionary, nil)
        if status == errSecSuccess { return true }
        if status == errSecDuplicateItem { return false }
        throw PasswordStoreError.keychain(status)
    }

    func delete(_ id: SavedPasswordID) async throws {
        try PasswordStoreValidation.validate(id)
        let status = SecItemDelete(try matchingQuery(id: id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw PasswordStoreError.keychain(status) }
    }

    private func resolvedKeychain() throws -> SecKeychain {
        guard !service.isEmpty, service.utf8.count <= 1024 else { throw PasswordStoreError.invalidCredential }
        if let keychain { return keychain }
        var captured: SecKeychain?
        let status = SecKeychainCopyDefault(&captured)
        guard status == errSecSuccess, let captured else { throw PasswordStoreError.keychain(status) }
        keychain = captured
        return captured
    }

    private func matchingQuery(id: SavedPasswordID? = nil) throws -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecUseDataProtectionKeychain as String: false,
            kSecMatchSearchList as String: [try resolvedKeychain()]
        ]
        if let id { query[kSecAttrAccount as String] = try Self.encodeAccount(id) }
        return query
    }

    private static func encodeAccount(_ id: SavedPasswordID) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode([id.origin.value, id.username])
        guard let account = String(data: data, encoding: .utf8) else { throw PasswordStoreError.invalidData }
        return account
    }

    private static func decodeAccount(_ account: String) -> SavedPasswordID? {
        guard account.utf8.count <= 8192,
              let data = account.data(using: .utf8),
              let parts = try? JSONDecoder().decode([String].self, from: data), parts.count == 2,
              let url = URL(string: parts[0]), let origin = PasswordOrigin(url: url), origin.value == parts[0] else { return nil }
        let id = SavedPasswordID(origin: origin, username: parts[1])
        guard (try? PasswordStoreValidation.validate(id)) != nil,
              (try? encodeAccount(id)) == account else { return nil }
        return id
    }
}

private enum PasswordStoreValidation {
    static let maximumPasswordBytes = 16384

    static func validate(_ origin: PasswordOrigin) throws {
        guard let url = URL(string: origin.value), PasswordOrigin(url: url) == origin else {
            throw PasswordStoreError.invalidCredential
        }
    }

    static func validate(_ id: SavedPasswordID) throws {
        try validate(id.origin)
        guard id.username.utf8.count <= 1024 else { throw PasswordStoreError.invalidCredential }
    }

    static func validate(_ id: SavedPasswordID, password: String) throws {
        try validate(id)
        guard !password.isEmpty, password.utf8.count <= maximumPasswordBytes else {
            throw PasswordStoreError.invalidCredential
        }
    }

    static func sorted(_ metadata: [SavedPasswordMetadata]) -> [SavedPasswordMetadata] {
        metadata.sorted {
            if $0.origin.value != $1.origin.value { return $0.origin.value < $1.origin.value }
            return $0.username.utf8.lexicographicallyPrecedes($1.username.utf8)
        }
    }
}
