import Foundation
import WebKit

/// A data-only import, never a substitute WKWebExtension. A list is indivisible:
/// exceptions, redirects, scripts, transforms or extra conditions exclude that
/// whole list. Nothing here creates an execution context or grants a host.
@available(macOS 15.4, *)
struct StoreDomainFilters: Sendable {
    struct Entry: Decodable {
        let id: String
        let enabled: Bool
        let path: String
    }

    let names: [String]
    let domains: [String]
    let availableCount: Int

    // Version the *mode* along with the immutable CRX hash in the receipt.
    // A future importer must not quietly expand an existing consent.
    var binding: String {
        (exceptions == nil ? "third-party-assets-v1:" : "subdomain-assets-top-v1:") + names.joined(separator:",")
    }

    static func parse(_ folder: URL) throws -> StoreDomainFilters {
        let manifest = try Data(contentsOf:folder.appendingPathComponent("manifest.json"))
        guard manifest.count <= 256 * 1024,
              let m = try JSONSerialization.jsonObject(with:manifest) as? [String:Any],
              m["manifest_version"] as? Int == 3,
              let rights = m["permissions"] as? [String], rights.contains("declarativeNetRequest"),
              Set(rights).isSubset(of:["declarativeNetRequest","activeTab","alarms","scripting",
                                        "offscreen","storage","unlimitedStorage","userScripts"]),
              m["content_scripts"] == nil, m["optional_permissions"] == nil, m["optional_host_permissions"] == nil,
              m["externally_connectable"] == nil, m["side_panel"] == nil,
              m["host_permissions"] == nil || (m["host_permissions"] as? [String]) == ["<all_urls>"],
              let dnr = m["declarative_net_request"] as? [String:Any],
              let raw = dnr["rule_resources"] as? [[String:Any]], (1...100).contains(raw.count),
              let entries = try? JSONDecoder().decode([Entry].self,from:JSONSerialization.data(withJSONObject:raw)),
              Set(entries.map(\.id)).count == entries.count else { throw ExtensionLimit.filtering }
        let active = entries.filter(\.enabled)
        guard (1...16).contains(active.count) else { throw ExtensionLimit.filtering }
        var names = [String](), domains = Set<String>(), total = 0
        for entry in active {
            guard (1...48).contains(entry.id.utf8.count),
                  entry.id.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 })
            else { throw ExtensionLimit.filtering }
            let path = entry.path.hasPrefix("/") ? String(entry.path.dropFirst()) : entry.path
            let parts = try StoreArchive.components(path)
            let file = parts.reduce(folder) { $0.appendingPathComponent($1) }
            let info = try file.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true,
                  let length = info.fileSize, length > 0, length <= 4 * 1024 * 1024 else { throw ExtensionLimit.filtering }
            total += length
            guard total <= 16 * 1024 * 1024 else { throw ExtensionLimit.filtering }
            let bytes = try Data(contentsOf:file)
            guard bytes.count == length else { throw ExtensionLimit.filtering }
            guard let list = try pureList(bytes) else { continue }
            domains.formUnion(list)
            guard domains.count <= 8_000 else { throw ExtensionLimit.filtering }
            names.append(entry.id)
        }
        guard !domains.isEmpty, names.count <= 8 else { throw ExtensionLimit.filtering }
        return StoreDomainFilters(names:names.sorted(),domains:domains.sorted(),availableCount:active.count)
    }

    static func pureList(_ data:Data) throws -> Set<String>? {
        guard let rules = try JSONSerialization.jsonObject(with:data) as? [[String:Any]],
              !rules.isEmpty && rules.count <= 8_000 else { return nil }
        var ids = Set<Int>(), hosts = Set<String>()
        for rule in rules {
            guard Set(rule.keys).isSubset(of:["id","priority","condition","action"]),
                  let id = rule["id"] as? Int, id > 0, ids.insert(id).inserted,
                  rule["priority"] == nil || (rule["priority"] as? Int ?? 0) > 0,
                  let action = rule["action"] as? [String:String], action == ["type":"block"],
                  let condition = rule["condition"] as? [String:[String]], condition.count == 1,
                  let domains = condition["requestDomains"], !domains.isEmpty,
                  domains.count <= 8_000, domains.allSatisfy(validDomain) else { return nil }
            hosts.formUnion(domains)
            guard hosts.count <= 8_000 else { return nil }
        }
        return hosts
    }

    static func validDomain(_ host: String) -> Bool {
        let parts = host.split(separator:".",omittingEmptySubsequences:false)
        guard parts.count >= 2, host.utf8.count <= 160,
              let suffix = parts.last, suffix.utf8.contains(where:{ (97...122).contains($0) }),
              !["localhost","local","internal","invalid","test","onion","example"].contains(String(suffix)),
              !["google.com","googleusercontent.com","chromewebstore.google.com","chrome.google.com",
                "clients2.google.com","clients2.googleusercontent.com"].contains(host) else { return false }
        return parts.allSatisfy { part in
            (1...63).contains(part.utf8.count) && !part.hasPrefix("-") && !part.hasSuffix("-") &&
            part.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }
    }

    // This signed MV3 class can contribute data, never executable code.
    // Only extract manifest, localized display name and explicitly enabled DNR
    // resources. No scripts, images, backgrounds or broad permissions.
    struct Import: Sendable {
        let name: String
        let version: String
        let filters: StoreDomainFilters
    }

    static func readAssets(_ zip:Data) throws -> Import? {
        let first = try StoreArchive.unpack(zip,selection:["manifest.json":256*1024])
        defer { try? FileManager.default.removeItem(at:first) }
        let bytes = try Data(contentsOf:first.appendingPathComponent("manifest.json"))
        guard let manifest = try JSONSerialization.jsonObject(with:bytes) as? [String:Any],
              manifest["manifest_version"] as? Int == 3,
              let permissions = manifest["permissions"] as? [String],
              permissions.contains("declarativeNetRequestWithHostAccess"),
              manifest["host_permissions"] as? [String] == ["<all_urls>"],
              let dnr = manifest["declarative_net_request"] as? [String:Any],
              let raw = dnr["rule_resources"] as? [[String:Any]], !raw.isEmpty else { return nil }
        guard let rawName = manifest["name"] as? String, let version = manifest["version"] as? String,
              !version.isEmpty, version.utf8.count <= 32, version.utf8.allSatisfy({ $0 == 46 || (48...57).contains($0) }),
              raw.count <= 100,
              let entries = try? JSONDecoder().decode([Entry].self,from:JSONSerialization.data(withJSONObject:raw)),
              Set(entries.map(\.id)).count == entries.count else { throw ExtensionLimit.filtering }
        let active = entries.filter(\.enabled)
        guard (1...8).contains(active.count) else { throw ExtensionLimit.filtering }
        var request = [String:Int]()
        for item in active {
            _ = try StoreArchive.components(item.path)
            guard (1...48).contains(item.id.utf8.count), item.id.utf8.allSatisfy({
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
            }), request[item.path] == nil else { throw ExtensionLimit.filtering }
            request[item.path] = 10*1024*1024
        }
        var locale: String?
        if rawName.hasPrefix("__MSG_") && rawName.hasSuffix("__") {
            guard let language = manifest["default_locale"] as? String,
                  !language.isEmpty, language.utf8.count <= 20, !language.contains("/") else { throw ExtensionLimit.filtering }
            let path = "_locales/" + language + "/messages.json"
            _ = try StoreArchive.components(path)
            request[path] = 512*1024
            locale = path
        }
        let folder = try StoreArchive.unpack(zip,selection:request)
        defer { try? FileManager.default.removeItem(at:folder) }
        var name = rawName
        if let locale {
            let dictionary = try Data(contentsOf:folder.appendingPathComponent(locale))
            guard let values = try JSONSerialization.jsonObject(with:dictionary) as? [String:Any],
                  let entry = values[String(rawName.dropFirst(6).dropLast(2))] as? [String:Any],
                  let text = entry["message"] as? String else { throw ExtensionLimit.filtering }
            name = text
        }
        guard !name.isEmpty, name.count <= 100,
              !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .format || CharacterSet.controlCharacters.contains($0) })
        else { throw ExtensionLimit.filtering }
        var plan = AssetPlan()
        for entry in active {
            try Task.checkCancellation()
            let data = try Data(contentsOf:folder.appendingPathComponent(entry.path),options:.alwaysMapped)
            try plan.add(data)
        }
        guard !plan.hosts.isEmpty else { throw ExtensionLimit.filtering }
        var filters = StoreDomainFilters(names:active.map(\.id).sorted(),domains:plan.hosts.sorted(),availableCount:active.count)
        filters.exceptions = plan
        return Import(name:name,version:version,filters:filters)
    }

    /// A narrower-than-DNR asset import. Only unconditional ||a.b.c^ hosts,
    /// no one- or two-label domain rules. Broaden every exception to a mandatory literal
    /// or reject the import. Never feed extension regexes to WebKit.
    struct AssetPlan: Sendable {
        var hosts = Set<String>(), resources = Set<String>(), documents = Set<String>()
        private var count = 0

        mutating func add(_ data:Data) throws {
            // Decode one record at a time to bound Foundation allocations for
            // lengthy lists. The decoder still validates every individual object.
            var index = 0, depth = 0, quoted = false, escape = false, start = 0
            var hasValue = false, expectingValue = true, closed = false, ids = Set<Int>()
            for c in data {
                defer { index += 1 }
                if index % 65536 == 0 { try Task.checkCancellation() }
                if depth == 0 {
                    if [32,10,13,9].contains(c) { continue }
                    guard c == 91, !closed else { throw ExtensionLimit.filtering }
                    depth = 1
                } else if depth == 1 {
                    if [32,10,13,9].contains(c) { continue }
                    if c == 123 && expectingValue {
                        start = index; depth = 2
                    } else if c == 44 && !expectingValue { expectingValue = true }
                    else if c == 93 && hasValue && !expectingValue { closed = true; depth = 0 }
                    else { throw ExtensionLimit.filtering }
                } else if quoted {
                    if escape { escape = false }
                    else if c == 92 { escape = true }
                    else if c == 34 { quoted = false }
                } else if c == 34 { quoted = true }
                else if c == 123 || c == 91 { depth += 1 }
                else if c == 125 || c == 93 {
                    depth -= 1
                    if depth == 1 {
                        count += 1
                        guard count <= 90_000, index - start <= 1024*1024 else { throw ExtensionLimit.filtering }
                        try autoreleasepool {
                            let value = try JSONSerialization.jsonObject(with:data[start...index])
                            guard let rule = value as? [String:Any], let id = rule["id"] as? Int,
                                  id > 0, ids.insert(id).inserted else { throw ExtensionLimit.filtering }
                            try addRule(rule)
                        }
                        hasValue = true; expectingValue = false
                    }
                }
                guard depth <= 20 else { throw ExtensionLimit.filtering }
            }
            guard closed else { throw ExtensionLimit.filtering }
        }

        mutating func addRule(_ rule:[String:Any]) throws {
            guard let action = rule["action"] as? [String:Any], let type = action["type"] as? String,
                  let condition = rule["condition"] as? [String:Any] else { throw ExtensionLimit.filtering }
            if type == "block" {
                guard action.count == 1, condition.count == 1,
                      Set(rule.keys).isSubset(of:["id","priority","condition","action"]),
                      let pattern = condition["urlFilter"] as? String,
                      pattern.hasPrefix("||"), pattern.hasSuffix("^") else { return }
                let host = String(pattern.dropFirst(2).dropLast())
                guard host.split(separator:".").count >= 3, validDomain(host) else { return }
                hosts.insert(host)
                guard hosts.count <= 8_000 else { throw ExtensionLimit.filtering }
                return
            }
            guard ["allow","allowAllRequests","redirect","modifyHeaders","upgradeScheme"].contains(type) else {
                throw ExtensionLimit.filtering
            }
            let kinds = condition["resourceTypes"] as? [String]
            let affectsFrame = type == "allowAllRequests" ||
                (type != "allow" && (kinds == nil || kinds?.contains("main_frame") == true || kinds?.contains("sub_frame") == true))
            if let value = condition["urlFilter"] as? String, condition["regexFilter"] == nil {
                let parts = value.utf8.split(whereSeparator:{ c in
                    !((65...90).contains(c) || (97...122).contains(c) || (48...57).contains(c) || c == 45 || c == 46)
                })
                guard let longest = parts.max(by:{ $0.count < $1.count }), longest.count >= 3 else { throw ExtensionLimit.filtering }
                let text = String(decoding:longest.prefix(80),as:UTF8.self).lowercased()
                if affectsFrame { documents.insert(text) }
                if type != "allowAllRequests" { resources.insert(text) }
            } else if let regex = condition["regexFilter"] as? String, condition["urlFilter"] == nil {
                // Only a proved mandatory HTTPS host prefix is usable.
                let prefix = #"^https:\/\/"#
                guard regex.hasPrefix(prefix), !regex.contains("|"), !regex.contains("(?i") else { throw ExtensionLimit.filtering }
                let head = regex.dropFirst(prefix.count).prefix(while: { $0 != "(" })
                let token = head.replacingOccurrences(of:#"\."#,with:".")
                guard head.count < regex.count - prefix.count,
                      !head.replacingOccurrences(of:#"\."#,with:"").contains("."), validDomain(token) else { throw ExtensionLimit.filtering }
                if affectsFrame { documents.insert(token) }
                if type != "allowAllRequests" { resources.insert(token) }
            } else if condition["regexFilter"] == nil, condition["urlFilter"] == nil,
                      let targets = condition["requestDomains"] as? [String], !targets.isEmpty, targets.allSatisfy(validDomain) {
                resources.formUnion(targets)
                if affectsFrame { documents.formUnion(targets) }
            } else if condition["regexFilter"] == nil, condition["urlFilter"] == nil,
                      let sites = condition["initiatorDomains"] as? [String], !sites.isEmpty, sites.allSatisfy(validDomain),
                      type != "allowAllRequests", kinds == ["sub_frame"] {
                documents.formUnion(sites)
            } else { throw ExtensionLimit.filtering }
            guard resources.count <= 5_000, documents.count <= 1_000 else { throw ExtensionLimit.filtering }
        }
    }

    var exceptions: AssetPlan? = nil

    @MainActor func makeBlocker() -> ContentBlocker {
        ContentBlocker.temporary {
            // Match canonical HTTP(S) host boundaries, not substrings in
            // paths. No documents, frames, redirects, cookies or headers.
            var rules: [[String:Any]] = domains.map { host in
                var trigger:[String:Any] = ["url-filter":ContentBlocker.networkFilter(for:host),
                                           "resource-type":["script","image","style-sheet","font"],
                                           "load-type":["third-party"],"if-top-url":["^https?://"]]
                if exceptions != nil { trigger["load-context"] = ["top-frame"] }
                return ["trigger":trigger,"action":["type":"block"]]
            }
            if let exceptions {
                let ignore = ["type":"ignore-previous-rules"]
                func escape(_ text:String) -> String { text.replacingOccurrences(of:".",with:"\\.") }
                for token in exceptions.resources.sorted() {
                    rules.append(["trigger":["url-filter":escape(token)],"action":ignore])
                }
                if !exceptions.documents.isEmpty {
                    let documents = exceptions.documents.sorted().map(escape)
                    rules.append(["trigger":["url-filter":".*","if-top-url":documents],"action":ignore])
                }
            }
            return String(decoding:try JSONSerialization.data(withJSONObject:rules),as:UTF8.self)
        }
    }
}
