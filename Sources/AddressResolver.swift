import Foundation

enum AddressError: LocalizedError {
    case empty, invalid, unsupportedScheme
    var errorDescription: String? {
        switch self {
        case .empty: return AerL10n.string("Search or enter a website.")
        case .invalid: return AerL10n.string("Check the website address.")
        case .unsupportedScheme: return AerL10n.string("Use an HTTP or HTTPS address.")
        }
    }
}

struct AddressResolver {
    func resolveExternal(_ url: URL) -> URL? {
        // External events are addresses, never search terms or executable schemes.
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return nil }
        return try? validated(url.absoluteString)
    }

    func resolve(_ input: String, engine: String) throws -> URL {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw AddressError.empty }
        let lower = text.lowercased()
        if lower.hasPrefix("http:") || lower.hasPrefix("https:") {
            return try validated(text)
        }
        if !text.contains(where: { $0.isWhitespace }) {
            let authority = String(text.split(separator: "/", maxSplits: 1).first ?? "")
                .split(separator: "?", maxSplits: 1).first.map(String.init) ?? ""
            let host = authority.split(separator: "#", maxSplits: 1).first.map(String.init) ?? ""
            let hostName = host.hasPrefix("[") ? host : String(host.split(separator: ":", maxSplits: 1).first ?? "")
            if hostName.lowercased() == "localhost" || hostName.contains(".") || hostName.hasPrefix("[") {
                // A numeric port belongs to a hostname rather than a URI scheme.
                if let colon = host.firstIndex(of: ":"), !host.hasPrefix("[") {
                    let port = host[host.index(after: colon)...]
                    if !port.isEmpty && !port.allSatisfy(\.isNumber) { throw AddressError.invalid }
                }
                return try validated("https://" + text)
            }
        }
        if text.range(of: "^[A-Za-z][A-Za-z0-9+.-]*:", options: .regularExpression) != nil {
            throw AddressError.unsupportedScheme
        }
        var components = URLComponents()
        components.scheme = "https"
        let normalizedEngine = SearchEngine.normalized(engine)
        components.host = normalizedEngine == .google ? "www.google.com" : "yandex.com"
        components.path = normalizedEngine == .google ? "/search" : "/search/"
        components.queryItems = [URLQueryItem(name: normalizedEngine == .google ? "q" : "text", value: text)]
        // Search endpoints decode queries as form data, where a literal + means space.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw AddressError.invalid }
        return url
    }

    private func validated(_ text: String) throws -> URL {
        guard var components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty,
              !host.contains(where: { $0.isWhitespace }),
              components.user == nil, components.password == nil else { throw AddressError.invalid }
        components.scheme = scheme
        if let portRange = components.rangeOfPort, !portRange.isEmpty {
            // An overflowing numeric port has a textual range but no Int value.
            guard let port = components.port, (1...65535).contains(port) else { throw AddressError.invalid }
        }
        guard let url = components.url else { throw AddressError.invalid }
        return url
    }
}
