import Foundation
import WebKit

/// Every unsupported capability fails before the install review. Do not forward
/// errors from an untrusted manifest verbatim into the browser's permission UI.
enum ExtensionLimit: Error {
    case legacy, access, optional, messaging, filtering, capability, content, webKit, capture, panel, offscreen, commands, styleHost
    var message: String {
        switch self {
        case .commands: return "WebKit could not load this extension’s keyboard shortcuts."
        case .capture: return "This extension requires tab capture (tabCapture), which aer. does not support."
        case .panel: return "This side panel needs unsupported features, site access or an unverified sign-in destination."
        case .offscreen: return "This extension requires a hidden background page (offscreen), which aer. does not support."
        case .legacy: return "Only Manifest V3 extensions are supported."
        case .styleHost: return "Enter one hostname, such as example.com, without a URL or wildcard."
        case .access: return "This extension needs broader site access. aer. currently supports specific HTTPS sites only."
        case .optional: return "This extension requests additional permissions at runtime. aer. does not grant them."
        case .messaging: return "This extension needs a connection to a desktop app or a proxy. aer. does not grant that access."
        case .filtering: return "aer. can import only standalone domain blocklists. These filtering rules are not supported."
        case .capability: return "This extension needs browser APIs outside the supported set."
        case .content: return "This extension needs a page or script mode that aer. cannot host."
        case .webKit: return "The installed version of WebKit could not load this extension."
        }
    }
}

/// Explicitly reviewed destinations, not a host grant or an identity supplied
/// by an extension's markup. The caller has already verified both CRX3 proofs.
/// Receipts bind the destinations as well as the signed archive and panel path.
struct StorePanelService: Codable, Equatable {
    let publisherID: String
    let accountHost: String
    let apiHost: String
    let entryPath: String
    private static let reviewed = [
        StorePanelService(publisherID:"ldgfbffkinooeloadekpmfoklnobpien",
                          accountHost:"app.raindrop.io",apiHost:"api.raindrop.io",entryPath:"/account/extension")
    ]

    static func verified(id:String?, manifest:[String:Any]) -> Self? {
        reviewed.first { $0.publisherID == id && manifest["homepage_url"] as? String == "https://" + $0.accountHost }
    }

    var entry: String { "https://" + accountHost + entryPath }

    func allowsAccount(_ url:URL?) -> Bool {
        guard let url, let parts = URLComponents(url:url,resolvingAgainstBaseURL:false),
              parts.scheme == "https", parts.host == accountHost, parts.user == nil, parts.password == nil,
              parts.port == nil, parts.percentEncodedPath.hasPrefix("/account/") else { return false }
        return true
    }
}

@available(macOS 15.4, *)
@MainActor enum ExtensionPolicy {
    static let supported: Set<String> = ["storage", "contextMenus", "menus", "alarms", "scripting", "activeTab", "webRequest"]
    private static let reserved = ["chromewebstore.google.com", "chrome.google.com",
                                   "clients2.google.com", "clients2.googleusercontent.com"]

    static func allowedHost(_ host: String) -> Bool {
        let components = host.split(separator: ".", omittingEmptySubsequences: false)
        return components.count > 1 && host.utf8.count < 160 && !reserved.contains(host.lowercased())
            && components.allSatisfy { label in
                !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-" &&
                label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
            }
    }

    // Chrome permits an unbound _execute_action. Some WebKit versions
    // report a nonfatal invalid entry but still provide the standard action.
    // Accept only the one diagnostic about that exact empty declaration.
    // No edited resources, generated manifests or privilege substitutions.
    static func onlyUnboundActionNotice(_ ext: WKWebExtension, issues: [Error]) -> Bool {
        guard let declarations = ext.manifest["commands"] as? [String:[String:Any]],
              declarations.count == 1, declarations["_execute_action"]?.isEmpty == true,
              ext.manifest["action"] != nil, issues.count == 1,
              let issue = issues.first as NSError?,
              issue.domain == WKWebExtension.errorDomain,
              issue.code == WKWebExtension.Error.invalidManifestEntry.rawValue,
              issue.localizedDescription.contains("`commands`") else { return false }
        return true
    }

    // A declaration without a key adds no shortcut or page permission.
    // The existing popup still opens only on the native toolbar action.
    static func hostlessUnboundAction(_ ext: WKWebExtension) -> Bool {
        let m = ext.manifest
        let permissions = Set(ext.requestedPermissions.map(\.rawValue))
        return m["action"] is [String: Any] && ext.hasBackgroundContent &&
            permissions.contains("storage") && permissions.isSubset(of: ["storage", "contextMenus"]) &&
            ext.allRequestedMatchPatterns.isEmpty && ext.optionalPermissionMatchPatterns.isEmpty &&
            ext.optionalPermissions.isEmpty && !ext.hasInjectedContent && !ext.hasOptionsPage &&
            onlyUnboundActionNotice(ext, issues: ext.errors)
    }

    struct AccessPlan {
        let permissions: [String]
        let sites: [String]
        let toolbarOnly: Bool
        let optionalDenied: Bool
        var panelService: StorePanelService?
    }

    static func check(_ ext: WKWebExtension) throws -> [String] {
        try review(ext).permissions
    }

    static func review(_ ext: WKWebExtension, verifiedID:String? = nil) throws -> AccessPlan {
        let m = ext.manifest
        guard ext.manifestVersion == 3 else { throw ExtensionLimit.legacy }
        func strings(_ key: String) throws -> [String] {
            guard let values = m[key] else { return [] }
            guard let values = values as? [String] else { throw ExtensionLimit.capability }
            return values
        }
        let permissions = Set(try strings("permissions"))
        if !permissions.isDisjoint(with: ["nativeMessaging","proxy"]) || m["native_messaging_hosts"] != nil {
            throw ExtensionLimit.messaging
        }
        if permissions.contains("tabCapture") { throw ExtensionLimit.capture }
        if permissions.contains("sidePanel") || m["side_panel"] != nil {
            // This is an explicit native entry point, not chrome.sidePanel.
            // No ambient tab access or automatic grants of optional capabilities.
            let forbidden = ["content_scripts","externally_connectable","oauth2","chrome_url_overrides",
                             "chrome_settings_overrides","devtools_page","sandbox","options_page","options_ui",
                             "permissions_policy","user_scripts","declarative_net_request",
                             "web_accessible_resources","native_messaging_hosts"]
            guard forbidden.allSatisfy({ m[$0] == nil }), (try strings("host_permissions")).isEmpty,
                  ext.allRequestedMatchPatterns.isEmpty, !ext.hasInjectedContent, !ext.hasPersistentBackgroundContent,
                  m["side_panel"] is [String:String], let action = m["action"] as? [String:Any] else { throw ExtensionLimit.panel }
            let service = StorePanelService.verified(id:verifiedID,manifest:m)
            if service != nil {
                // A deliberately smaller mode: only the side page. Never expose
                // actions, menus, shortcuts, a tab adapter or optional sites.
                let ignored:Set<String> = ["activeTab","scripting","contextMenus"]
                guard permissions.subtracting(ignored) == ["sidePanel","storage"],
                      Set(ext.requestedPermissions.map(\.rawValue)) == permissions.subtracting(["sidePanel"]),
                      Set(try strings("optional_permissions")).isSubset(of:["tabs"]),
                      Set(try strings("optional_host_permissions")).isSubset(of:["*://*/*"]),
                      ext.optionalPermissions.isSubset(of:[.tabs]),
                      ext.optionalPermissionMatchPatterns.allSatisfy({ $0.string == "*://*/*" }) else { throw ExtensionLimit.panel }
                if !ext.errors.isEmpty {
                    // Known WebKit diagnostic for Chrome's empty _execute_action.
                    // Verify every entry survived parsing; none is dispatched.
                    let issue = ext.errors[0] as NSError
                    guard ext.errors.count == 1, issue.domain == WKWebExtension.errorDomain,
                          issue.code == WKWebExtension.Error.invalidManifestEntry.rawValue,
                          issue.localizedDescription.contains("`commands`"),
                          let declarations = m["commands"] as? [String:[String:Any]], declarations.count <= 8,
                          declarations["_execute_action"]?.isEmpty == true,
                          Set(WKWebExtensionContext(for:ext).commands.map(\.id)) == Set(declarations.keys)
                    else { throw ExtensionLimit.commands }
                }
            } else {
                guard permissions == ["sidePanel","storage"], m["commands"] == nil,
                      (try strings("optional_permissions")).isEmpty, (try strings("optional_host_permissions")).isEmpty,
                      ext.optionalPermissionMatchPatterns.isEmpty, ext.optionalPermissions.isEmpty,
                      ext.requestedPermissions == [.storage], action["default_popup"] == nil, ext.errors.isEmpty
                else { throw ExtensionLimit.panel }
            }
            if let background = m["background"] {
                guard let worker = background as? [String:Any], worker["service_worker"] is String,
                      Set(worker.keys).isSubset(of:["service_worker","type"]), ext.hasBackgroundContent else {
                    throw ExtensionLimit.panel
                }
            }
            return AccessPlan(permissions:["storage"],sites:[],toolbarOnly:false,optionalDenied:service != nil,panelService:service)
        }
        if permissions.contains(where: { $0.hasPrefix("declarativeNetRequest") || ($0.hasPrefix("webRequest") && $0 != "webRequest") }) ||
            m["declarative_net_request"] != nil { throw ExtensionLimit.filtering }
        // Optional downloads and *specific* extra HTTPS sites are never
        // installed permissions. Optional scripting can only be declined in
        // the narrower, hostless popup mode below.
        let optional = Set(try strings("optional_permissions"))
        let extraSites = Set(try strings("optional_host_permissions"))
        let optionalDenied = !optional.isEmpty || !extraSites.isEmpty
        guard optional.isSubset(of:["downloads","scripting"]), optional.isDisjoint(with:permissions),
              Set(ext.optionalPermissions.map(\.rawValue)).isSubset(of:optional),
              extraSites.count <= 4, Set(ext.optionalPermissionMatchPatterns.map(\.string)) == extraSites,
              ext.optionalPermissionMatchPatterns.allSatisfy({ pattern in
                  guard let host = pattern.host else { return false }
                  return allowedHost(host) && pattern.scheme == "https" && pattern.path == "/*"
              }) else { throw ExtensionLimit.optional }
        let available = Set(ext.requestedPermissions.map(\.rawValue))
        let needsOffscreen = permissions.contains("offscreen")
        guard permissions.subtracting(["offscreen"]).isSubset(of: supported),
              available == permissions.subtracting(["offscreen"]) else { throw ExtensionLimit.capability }
        let commands = m["commands"] as? [String:[String:Any]] ?? [:]
        if m["commands"] != nil {
            guard (1...8).contains(commands.count),
                  commands.allSatisfy({ key, definition in
                      guard !key.isEmpty, key.utf8.count <= 64,
                            !key.hasPrefix("_") || key == "_execute_action",
                            Set(definition.keys).isSubset(of:["description","suggested_key","global"]),
                            definition["global"] == nil || (definition["global"] as? Bool) == false else { return false }
                      return key == "_execute_action" || definition["description"] is String
                  }) else { throw ExtensionLimit.commands }
        }
        let blocked = ["externally_connectable", "chrome_url_overrides","chrome_settings_overrides","devtools_page",
                       "side_panel", "oauth2", "sandbox", "theme", "permissions_policy", "user_scripts"]
        guard blocked.allSatisfy({ m[$0] == nil }), !ext.hasPersistentBackgroundContent else { throw ExtensionLimit.content }
        if let background = m["background"] {
            guard let worker = background as? [String:Any], worker["service_worker"] is String,
                  ext.hasBackgroundContent else { throw ExtensionLimit.content }
        }
        let patterns = ext.allRequestedMatchPatterns
        let scripts = m["content_scripts"] as? [[String:Any]] ?? []
        guard scripts.allSatisfy({ entry in
            (entry["world"] as? String ?? "ISOLATED") == "ISOLATED" &&
            entry["match_origin_as_fallback"] as? Bool != true && entry["match_about_blank"] as? Bool != true
        }) else { throw ExtensionLimit.content }
        let requestedHosts = try strings("host_permissions")
        let declared = Set(requestedHosts + scripts.flatMap { $0["matches"] as? [String] ?? [] })
        // A toolbar popup can work independently of automatic injection and
        // Chrome's offscreen documents. This mode *denies* all site access,
        // even activeTab, and exposes no open tabs. Never silently downgrade
        // a background-only tool or an extension requesting native privileges.
        if needsOffscreen {
            guard commands.isEmpty, !optionalDenied, let popup = (m["action"] as? [String:Any])?["default_popup"] as? String, !popup.isEmpty,
                  requestedHosts.isEmpty, available.isSubset(of: ["storage","contextMenus","scripting","activeTab"]),
                  available.contains("storage"), declared == ["<all_urls>"],
                  Set(patterns.map(\.string)) == declared, ext.errors.isEmpty else { throw ExtensionLimit.offscreen }
            return AccessPlan(permissions:available.intersection(["storage","contextMenus"]).sorted(),
                              sites:[],toolbarOnly:true,optionalDenied:false)
        }
        // A hostless toolbar action has no standing access. Its only target
        // is the verified HTTPS document selected at the native button press.
        let onDemand = patterns.isEmpty && declared.isEmpty && scripts.isEmpty &&
            available.isSuperset(of:["activeTab","scripting"]) &&
            available.isSubset(of:["activeTab","scripting","storage"]) &&
            m["action"] != nil && ext.hasBackgroundContent
        guard declared == Set(patterns.map(\.string)), patterns.count <= 16,
              patterns.allSatisfy({ p in
                  guard let host = p.host, allowedHost(host), !p.matchesAllHosts, !p.matchesAllURLs,
                        p.scheme == "https" else { return false }
                  // Coalesce narrower content scripts only when this exact
                  // HTTPS host already includes a declared full path. A path
                  // alone must never be upgraded to whole-site access.
                  return declared.contains("https://"+host+"/*")
              }) else { throw ExtensionLimit.access }
        let sites = patterns.filter { $0.path == "/*" }.map(\.string).sorted()
        guard sites.count <= 8 else { throw ExtensionLimit.access }
        // A popup that does not require scripting can receive just the HTTPS
        // origin on a deliberate click. Never grant optional injection, host
        // permissions, named commands or any page object in this mode.
        let originPopup = patterns.isEmpty && scripts.isEmpty && extraSites.isEmpty &&
            available.contains("activeTab") && available.isSubset(of:["activeTab","storage","contextMenus"]) &&
            optional.isSubset(of:["scripting"]) && commands.isEmpty && !needsOffscreen &&
            !ext.hasInjectedContent && ext.errors.isEmpty &&
            ((m["action"] as? [String:Any])?["default_popup"] as? String)?.isEmpty == false
        if optionalDenied && !originPopup {
            guard optional.isSubset(of:["downloads"]), !sites.isEmpty, permissions.isSubset(of:["storage","contextMenus"]),
                  extraSites.isDisjoint(with:declared) else { throw ExtensionLimit.optional }
        }
        if permissions.contains("webRequest") {
            guard permissions.isSubset(of:["webRequest","storage"]), !optionalDenied,
                  (1...2).contains(sites.count), declared == Set(requestedHosts),
                  Set(sites) == declared, !scripts.isEmpty else { throw ExtensionLimit.filtering }
        }
        guard onDemand || originPopup || !patterns.isEmpty || (scripts.isEmpty && permissions.isDisjoint(with:["scripting","activeTab"])) else {
            throw ExtensionLimit.access
        }
        if !commands.isEmpty {
            let named = Set(commands.keys).subtracting(["_execute_action"])
            // Named commands must run in a tab with already-approved HTTPS
            // access, never as a substitute for an activeTab user gesture.
            guard named.isEmpty || (onDemand && !optionalDenied) || (!sites.isEmpty && permissions.isSubset(of:["storage","contextMenus"])) else {
                throw ExtensionLimit.commands
            }
            if !ext.errors.isEmpty {
                guard (onDemand || hostlessUnboundAction(ext)), onlyUnboundActionNotice(ext,issues:ext.errors) else { throw ExtensionLimit.commands }
            }
        } else if !ext.errors.isEmpty { throw ExtensionLimit.webKit }
        guard ext.hasInjectedContent || m["action"] != nil || ext.hasOptionsPage || ext.hasBackgroundContent else {
            throw ExtensionLimit.content
        }
        return AccessPlan(permissions:permissions.sorted(),sites:sites,toolbarOnly:false,optionalDenied:optionalDenied)
    }
}
