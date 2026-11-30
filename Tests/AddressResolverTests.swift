import Foundation

@main struct AddressResolverTests {
    static func main() {
        do { try run() }
        catch { reportTestFailure(error) }
    }

    static func run() throws {
        let resolver = AddressResolver()
        try require(try resolver.resolve("example.net", engine: "google").absoluteString == "https://example.net", "domain needs HTTPS")
        try require(try resolver.resolve("  https://example.net/a?q=1  ", engine: "google").absoluteString == "https://example.net/a?q=1", "trim explicit URL")
        try require(try resolver.resolve("HTTP://example.net", engine: "google").scheme?.lowercased() == "http", "case-insensitive HTTP")
        try require(try resolver.resolve("localhost:8080/path", engine: "yandex").host == "localhost", "localhost with port")
        try require(try resolver.resolve("127.0.0.1:8080", engine: "yandex").port == 8080, "IP with port")
        try require(try resolver.resolve("[::1]:8080", engine: "yandex").port == 8080, "IPv6 address")
        for (engine, host, path, parameter) in [("google", "www.google.com", "/search", "q"), ("yandex", "yandex.com", "/search/", "text")] {
            let query = try resolver.resolve("погода в Москве & сегодня #100%", engine: engine)
            let components = URLComponents(url: query, resolvingAgainstBaseURL: false)
            try require(query.scheme == "https" && query.host == host && components?.path == path, "search must use the selected engine HTTPS endpoint")
            try require(components?.queryItems == [URLQueryItem(name: parameter, value: "погода в Москве & сегодня #100%")], "query must retain Unicode, ampersands, hashes, and percent characters without adding parameters")
            let plusQuery = try resolver.resolve("C++ examples + notes", engine: engine)
            try require(URLComponents(url: plusQuery, resolvingAgainstBaseURL: false)?.percentEncodedQuery == "\(parameter)=C%2B%2B%20examples%20%2B%20notes", "literal plus must survive search endpoint form decoding")
        }
        try require(try resolver.resolve("why example.net fails", engine: "yandex").host == "yandex.com", "spaces should search")
        try require(try resolver.resolve("пример.рф", engine: "google").scheme == "https", "international domain should navigate")
        for engine in ["unknown", "duckduckgo", "bing"] {
            let fallback = try resolver.resolve("test query", engine: engine)
            try require(fallback.absoluteString == "https://www.google.com/search?q=test%20query", "unknown and retired engines use the complete Google fallback")
        }
        for text in ["", "   ", "javascript:alert(1)", "file:///etc/passwd", "https://", "mailto:a@example.net",
                     "https://example.net:0", "https://example.net:65536",
                     "https://example.net:99999999999999999999999999999/",
                     "https://[::1]:99999999999999999999999999999/"] {
            do { _ = try resolver.resolve(text, engine: "google"); throw TestFailure(description: "must reject \(text)") }
            catch is AddressError { }
        }
        print("PASS: address validation, Google/Yandex HTTPS routing, query escaping, and retired-engine fallbacks")
    }
}
