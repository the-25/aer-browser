import Foundation
import Network
import WebKit

// WKWebView resolves names in a separate process. A store-scoped CONNECT
// endpoint lets Network.framework resolve failed hosts without changing
// the system resolver. WebKit still owns TLS, trust checks and the origin.
@MainActor final class DNSRecovery {
    private let store: WKWebsiteDataStore
    private var listener: NWListener?
    private var hosts = Set<String>()
    private var tunnels: [UUID: DNSTunnel] = [:]
    private let password = UUID().uuidString
    private let context = NWParameters.PrivacyContext(description: "aer DNS retry")

    init(store: WKWebsiteDataStore) { self.store = store }

    static func candidate(_ url: URL?) -> String? {
        guard let url, url.scheme?.lowercased() == "https", (url.port ?? 443) == 443,
              SiteOrigin.key(url) != nil, let host = url.host?.lowercased(),
              !host.contains("_"), !host.hasSuffix("."), host.contains("."),
              let suffix = host.split(separator: ".").last, suffix.count >= 2,
              suffix.first?.isLetter == true,
              !["arpa", "corp", "example", "home", "internal", "intranet", "invalid", "lan", "local",
                "localhost", "localdomain", "onion", "test"].contains(suffix) else { return nil }
        return host
    }

    // matchDomains may also route subdomains here. Only tunnel exact
    // authorities with a DNS retry and let WebKit fall back for other traffic.
    nonisolated static func connectHost(_ line: String, allowed: Set<String>) -> String? {
        allowed.first { line == "CONNECT \($0):443 HTTP/1.1" }
    }

    func canEnable(_ host: String) -> Bool {
        guard !hosts.contains(host), !hosts.isEmpty || store.proxyConfigurations.isEmpty else { return false }
        return Self.systemAllowsRetry
    }

    private static var systemAllowsRetry: Bool {
        // Do not replace the route selected by a system proxy or PAC file.
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else { return false }
        return !["HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable"]
            .contains { (settings[$0] as? NSNumber)?.boolValue == true }
    }

    func prepare() async throws {
        if listener == nil {
            guard let resolver = URL(string: "https://cloudflare-dns.com/dns-query") else { throw URLError(.badURL) }
            context.requireEncryptedNameResolution(true, fallbackResolver: .https(resolver, serverAddresses: [
                .hostPort(host: "1.1.1.1", port: 443), .hostPort(host: "1.0.0.1", port: 443)
            ]))
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
            let server = try NWListener(using: parameters)
            listener = server
            server.newConnectionHandler = { [weak self] client in
                MainActor.assumeIsolated { self?.accept(client) ?? client.cancel() }
            }
            server.stateUpdateHandler = { [weak self, weak server] state in
                guard case .failed = state else { return }
                MainActor.assumeIsolated {
                    if self?.listener === server { self?.stop() }
                }
            }
            server.start(queue: .main)
        }
        // An ephemeral port can be non-nil but still zero before .ready.
        for _ in 0..<40 {
            guard let listener else { break }
            if case .ready = listener.state, let port = listener.port, port != .any { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        stop()
        throw URLError(.cannotConnectToHost)
    }

    func enable(_ host: String) throws {
        // Two tabs can encounter the same error before the listener becomes ready.
        if hosts.contains(host), Self.systemAllowsRetry { return }
        guard let port = listener?.port, port != .any, canEnable(host) else { throw URLError(.cannotConnectToHost) }
        hosts.insert(host)
        // A bare site often immediately redirects to its www counterpart.
        if !host.hasPrefix("www."), host.utf8.count <= 249 { hosts.insert("www." + host) }
        var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: .ipv4(.loopback), port: port))
        proxy.matchDomains = Array(hosts)
        proxy.allowFailover = true
        proxy.applyCredential(username: "aer", password: password)
        store.proxyConfigurations = [proxy]
    }

    private func accept(_ client: NWConnection) {
        guard listener != nil, !hosts.isEmpty, tunnels.count < 64 else { client.cancel(); return }
        guard Self.systemAllowsRetry else { client.cancel(); stop(); return }
        let id = UUID()
        let tunnel = DNSTunnel(client: client, hosts: hosts, password: password, context: context) { [weak self] in
            self?.tunnels[id] = nil
        }
        tunnels[id] = tunnel
        tunnel.start()
    }

    func stopIfUnused() {
        if hosts.isEmpty { stop() }
    }

    func stop() {
        if !hosts.isEmpty { store.proxyConfigurations = [] }
        hosts.removeAll()
        listener?.cancel()
        listener = nil
        for tunnel in tunnels.values { tunnel.stop() }
        tunnels.removeAll()
    }
}

private final class DNSTunnel {
    private static let queue = DispatchQueue(label: "aer.dns.tunnels", qos: .userInitiated)
    private let client: NWConnection
    private let hosts: Set<String>
    private let authorization: String
    private let context: NWParameters.PrivacyContext
    private let finished: @MainActor () -> Void
    private var remote: NWConnection?
    private var header = Data()
    private var challenged = false
    private var connected = false
    private var closed = false

    init(client: NWConnection, hosts: Set<String>, password: String, context: NWParameters.PrivacyContext, finished: @escaping @MainActor () -> Void) {
        self.client = client
        self.hosts = hosts
        self.authorization = "Proxy-Authorization: Basic " + Data("aer:\(password)".utf8).base64EncodedString()
        self.context = context
        self.finished = finished
    }

    func start() {
        client.start(queue: Self.queue)
        Self.queue.async { self.receiveRequest() }
        Self.queue.asyncAfter(deadline: .now() + 12) { [weak self] in
            if self?.connected == false { self?.close() }
        }
    }

    func stop() { Self.queue.async { self.close() } }

    private func close() {
        guard !closed else { return }
        closed = true
        client.cancel()
        remote?.cancel()
        DispatchQueue.main.async { self.finished() }
    }

    private func receiveRequest() {
        client.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, done, error in
            guard let self, !self.closed else { return }
            guard let data, !done, error == nil, self.header.count + data.count <= 8192 else { self.close(); return }
            self.header.append(data)
            guard self.header.suffix(4) == Data("\r\n\r\n".utf8) else { self.receiveRequest(); return }
            let lines = String(decoding: self.header, as: UTF8.self).components(separatedBy: "\r\n")
            guard let line = lines.first, let host = DNSRecovery.connectHost(line, allowed: self.hosts) else {
                self.close()
                return
            }
            self.header.removeAll()
            guard lines.contains(self.authorization) else {
                guard !self.challenged else { self.close(); return }
                self.challenged = true
                let challenge = "HTTP/1.1 407 Proxy Authentication Required\r\n" +
                    "Proxy-Authenticate: Basic realm=\"aer\"\r\nContent-Length: 0\r\n\r\n"
                self.client.send(content: Data(challenge.utf8), completion: .contentProcessed { error in
                    if error != nil { self.close() } else { self.receiveRequest() }
                })
                return
            }
            self.connect(host)
        }
    }

    private func connect(_ host: String) {
        let parameters = NWParameters.tcp
        parameters.prohibitedInterfaceTypes = [.loopback]
        parameters.setPrivacyContext(context)
        let server = NWConnection(host: NWEndpoint.Host(host), port: 443, using: parameters)
        remote = server
        server.stateUpdateHandler = { [weak self, weak server] state in
            guard let self, let server, !self.closed else { return }
            switch state {
            case .ready:
                self.connected = true
                self.client.send(content: Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8), completion: .contentProcessed { error in
                    guard error == nil else { self.close(); return }
                    self.copy(self.client, to: server)
                    self.copy(server, to: self.client)
                })
            case .failed, .cancelled: self.close()
            default: break
            }
        }
        server.start(queue: Self.queue)
    }

    private func copy(_ source: NWConnection, to destination: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self, !self.closed else { return }
            guard let data, error == nil else { self.close(); return }
            destination.send(content: data, completion: .contentProcessed { error in
                if error != nil || done { self.close() }
                else { self.copy(source, to: destination) }
            })
        }
    }
}
