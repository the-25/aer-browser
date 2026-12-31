import Foundation
import WebKit

// The bundled domain and cosmetic rules are adapted from Search's Shield.swift:
// https://github.com/driceroland/Search/blob/57912adc64631bb928b7af68d2172e0415bb0760/Sources/Search/Shield.swift
//
// MIT License
// Copyright (c) 2026 Office Commun
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

/// Owns only a versioned, fixed WebKit ruleset. Pages decide whether to attach
/// its result; this cache never contains site exceptions or browsing records.
@MainActor
final class ContentBlocker {
    private static let identifier = "aer-content-blocker-v1"

    static let shared: ContentBlocker = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return ContentBlocker(storeURL: caches.appendingPathComponent("dev.aer.ContentBlocker", isDirectory: true))
    }()

    /// Isolated native fixtures can own a cache without touching the app's one.
    /// Its directory lives until an in-flight native compilation has completed.
    static func temporary(rulesSource: (() throws -> String)? = nil) -> ContentBlocker {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("aer-content-blocker-\(UUID().uuidString)", isDirectory: true)
        // WebKit indexes active lists by identifier, even if their files
        // live in different directories. PGL, a custom rule and the built-in
        // blocker must be detachable without replacing each other.
        return ContentBlocker(storeURL: directory, identifier: directory.lastPathComponent,
                              rulesSource: rulesSource ?? { try ruleJSON() }, ownedDirectory: directory)
    }

    private let storeURL: URL
    private let identifier: String
    private let rulesSource: () throws -> String
    private let ownedDirectory: URL?
    // Peek can defer cosmetic rules until the final response without exposing
    // the current page's requests. This list contains no browsing data.
    private(set) lazy var networkOnly = ContentBlocker.temporary { [rulesSource] in
        let data = Data(try rulesSource().utf8)
        guard let rules = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw PreparationError.invalidEncoding
        }
        let network = rules.filter { ($0["action"] as? [String: Any])?["type"] as? String != "css-display-none" }
        return String(decoding: try JSONSerialization.data(withJSONObject: network), as: UTF8.self)
    }

    private(set) var preparedList: WKContentRuleList?
    private var preparation: Task<WKContentRuleList, Error>?

    convenience init(storeURL: URL) {
        self.init(storeURL: storeURL, identifier: Self.identifier,
                  rulesSource: { try Self.ruleJSON() }, ownedDirectory: nil)
    }

    /// The rules source is lazy: an existing compiled version never rebuilds it.
    convenience init(storeURL: URL, identifier: String, rulesSource: @escaping () throws -> String) {
        self.init(storeURL: storeURL, identifier: identifier, rulesSource: rulesSource, ownedDirectory: nil)
    }

    private init(storeURL: URL, identifier: String, rulesSource: @escaping () throws -> String,
                 ownedDirectory: URL?) {
        self.storeURL = storeURL
        self.identifier = identifier
        self.rulesSource = rulesSource
        self.ownedDirectory = ownedDirectory
    }

    deinit {
        if let ownedDirectory { try? FileManager.default.removeItem(at: ownedDirectory) }
    }

    /// Every simultaneous page awaits the same lookup/compile. A failed attempt
    /// clears before awaiters resume, so the next request can immediately retry.
    func prepare() async throws -> WKContentRuleList {
        if let preparedList { return preparedList }
        if let preparation { return try await preparation.value }
        let task = Task { @MainActor [self] in
            do {
                let list = try await Self.load(storeURL: storeURL, identifier: identifier, rulesSource: rulesSource)
                preparedList = list
                preparation = nil
                return list
            } catch {
                preparation = nil
                throw error
            }
        }
        preparation = task
        return try await task.value
    }

    private static func load(storeURL: URL, identifier: String,
                             rulesSource: () throws -> String) async throws -> WKContentRuleList {
        try FileManager.default.createDirectory(at: storeURL, withIntermediateDirectories: true)
        guard let store = WKContentRuleListStore(url: storeURL) else { throw PreparationError.storeUnavailable }
        let existing: WKContentRuleList? = await withCheckedContinuation { continuation in
            store.lookUpContentRuleList(forIdentifier: identifier) { list, _ in
                continuation.resume(returning: list)
            }
        }
        if let existing { return existing }
        let json = try rulesSource()
        return try await withCheckedThrowingContinuation { continuation in
            store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json) { list, error in
                if let list { continuation.resume(returning: list) }
                else { continuation.resume(throwing: error ?? PreparationError.compilationFailed) }
            }
        }
    }

    private enum PreparationError: LocalizedError {
        case storeUnavailable, compilationFailed, invalidEncoding

        var errorDescription: String? {
            switch self {
            case .storeUnavailable: return "WebKit could not open the content blocking cache."
            case .compilationFailed: return "WebKit could not compile the content blocking rules."
            case .invalidEncoding: return "The content blocking rules could not be encoded."
            }
        }
    }

    private static let blockedDomains = [
        "doubleclick.net", "googlesyndication.com", "googleadservices.com",
        "googletagservices.com", "google-analytics.com", "googletagmanager.com",
        "adservice.google.com", "amazon-adsystem.com", "adnxs.com", "adsrvr.org",
        "criteo.com", "criteo.net", "taboola.com", "outbrain.com",
        "rubiconproject.com", "pubmatic.com", "openx.net", "casalemedia.com",
        "smartadserver.com", "sharethrough.com", "indexww.com", "bidswitch.net",
        "33across.com", "teads.tv", "moatads.com", "adroll.com",
        "scorecardresearch.com", "quantserve.com", "chartbeat.com",
        "hotjar.com", "mouseflow.com", "fullstory.com", "clarity.ms",
        "mixpanel.com", "amplitude.com", "segment.com", "segment.io",
        "branch.io", "appsflyer.com", "adjust.com", "analytics.tiktok.com",
        "connect.facebook.net", "ads-twitter.com", "analytics.twitter.com",
    ]

    private static let slots = [
        ".adsbygoogle", "ins.adsbygoogle", "[id^=\"google_ads_\"]",
        "[id^=\"div-gpt-ad\"]", "[id^=\"taboola-\"]", "#taboola-below-article",
        "iframe[src*=\"doubleclick.net\"]", "iframe[src*=\"googlesyndication\"]",
        "iframe[src*=\"amazon-adsystem\"]",
        ".ad-slot", ".ad-slot-container", ".top-banner-ad-container",
        ".ad-leaderboard", ".ad-billboard", ".ad-giga", ".ad-mpu", ".ad-mrec",
        ".ad-unit", ".adunit", ".adslot", ".dfp-ad", ".gpt-ad", ".w_ad",
    ]

    private static let slotsBySite: [(sites: [String], selector: String)] = [
        (["as.com", "*.as.com", "elpais.com", "*.elpais.com"], ".ad"),
        (["theguardian.com", "*.theguardian.com"], ".top-fronts-banner-ad-container"),
        (["independent.co.uk", "*.independent.co.uk", "the-independent.com", "*.the-independent.com"], "#billboard-wrapper"),
        (["cnn.com", "*.cnn.com"], ".ad-slot-header__wrapper"),
    ]

    static func networkFilter(for domain: String) -> String {
        let escaped = NSRegularExpression.escapedPattern(for: domain)
        // Canonical HTTP(S) URLs have a slash after the host, or a port first.
        // Keep the boundary so doubleclick.net.example.com remains untouched.
        return "^https?://([^/:@]+\\.)?\(escaped)[:/]"
    }

    static func blocksIconRequest(_ url: URL, pageURL: URL) -> Bool {
        guard let host = url.host?.lowercased(), let pageHost = pageURL.host?.lowercased() else { return true }
        let target = host.hasSuffix(".") ? String(host.dropLast()) : host
        let source = pageHost.hasSuffix(".") ? String(pageHost.dropLast()) : pageHost
        guard target != source else { return false }
        return blockedDomains.contains { target == $0 || target.hasSuffix("." + $0) }
    }

    static func ruleJSON() throws -> String { try ruleJSON(blockedDomains: blockedDomains) }

    static func ruleJSON(blockedDomains: [String]) throws -> String {
        var rules: [[String: Any]] = blockedDomains.map { domain in
            ["trigger": ["url-filter": networkFilter(for: domain), "load-type": ["third-party"]],
             "action": ["type": "block"]]
        }
        rules.append(["trigger": ["url-filter": ".*"],
                      "action": ["type": "css-display-none", "selector": slots.joined(separator: ", ")]])
        rules += slotsBySite.map { entry in
            ["trigger": ["url-filter": ".*", "if-domain": entry.sites],
             "action": ["type": "css-display-none", "selector": entry.selector]]
        }
        let data = try JSONSerialization.data(withJSONObject: rules, options: [.sortedKeys])
        guard let json = String(data: data, encoding: .utf8) else { throw PreparationError.invalidEncoding }
        return json
    }
}
