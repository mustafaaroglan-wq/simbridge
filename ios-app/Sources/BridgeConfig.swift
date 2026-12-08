import Combine
import Foundation

/// Shared configuration and local-LAN TLS trust helper for SimBridge iOS.
final class BridgeConfig: ObservableObject {
    static let shared = BridgeConfig()

    private let hostKey = "simbridge_ios_host_url"
    private let tokenKey = "simbridge_ios_auth_token"
    private let keepAliveKey = "simbridge_ios_keep_alive"

    @Published var hostUrl: String {
        didSet {
            let cleaned = hostUrl.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            UserDefaults.standard.set(cleaned, forKey: hostKey)
        }
    }

    @Published var authToken: String {
        didSet {
            UserDefaults.standard.set(authToken.trimmingCharacters(in: .whitespacesAndNewlines), forKey: tokenKey)
        }
    }

    @Published var keepAliveEnabled: Bool {
        didSet {
            UserDefaults.standard.set(keepAliveEnabled, forKey: keepAliveKey)
        }
    }

    private init() {
        let savedHost = UserDefaults.standard.string(forKey: hostKey) ?? "https://192.168.43.1:8443"
        let savedToken = UserDefaults.standard.string(forKey: tokenKey) ?? ""
        let savedKeepAlive = UserDefaults.standard.object(forKey: keepAliveKey) as? Bool ?? true
        self.hostUrl = savedHost.isEmpty ? "https://192.168.43.1:8443" : savedHost
        self.authToken = savedToken
        self.keepAliveEnabled = savedKeepAlive
    }

    var normalizedBaseUrl: String {
        let trimmed = hostUrl.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed.isEmpty { return "https://192.168.43.1:8443" }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return trimmed
        }
        return "https://\(trimmed)"
    }

    func webSocketUrl(path: String) -> URL? {
        let base = normalizedBaseUrl
        let wsBase: String
        if base.hasPrefix("https://") {
            wsBase = "wss://" + base.dropFirst("https://".count)
        } else if base.hasPrefix("http://") {
            wsBase = "ws://" + base.dropFirst("http://".count)
        } else {
            wsBase = "wss://" + base
        }
        let encodedToken = authToken.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? authToken
        return URL(string: "\(wsBase)\(path)?token=\(encodedToken)")
    }

    func restUrl(path: String) -> URL? {
        return URL(string: "\(normalizedBaseUrl)\(path)")
    }

    func webAppUrl() -> URL {
        let base = normalizedBaseUrl
        if !authToken.isEmpty {
            let encoded = authToken.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? authToken
            if let url = URL(string: "\(base)/?token=\(encoded)") {
                return url
            }
        }
        return URL(string: "\(base)/") ?? URL(string: "https://192.168.43.1:8443/")!
    }

    func sendCallAction(
        action: String,
        number: String? = nil,
        enabled: Bool? = nil,
        completion: ((Bool) -> Void)? = nil
    ) {
        guard let url = restUrl(path: "/api/v1/calls/action") else {
            completion?(false)
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 6
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !authToken.isEmpty {
            req.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        }
        var body: [String: Any] = ["action": action]
        if let number = number { body["number"] = number }
        if let enabled = enabled { body["enabled"] = enabled }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        LocalLanSession.shared.dataTask(with: req) { _, resp, err in
            let ok = (err == nil) && ((resp as? HTTPURLResponse)?.statusCode ?? 500) < 300
            completion?(ok)
        }.resume()
    }
}

/// URLSession that trusts self-signed TLS certificates ONLY on private LAN IPs (e.g. 192.168.43.1).
final class LocalLanTrustDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate {
    static let shared = LocalLanTrustDelegate()

    static func isPrivateLanHost(_ host: String) -> Bool {
        return host.hasPrefix("192.168.")
            || host.hasPrefix("10.")
            || host.hasPrefix("172.")
            || host == "localhost"
            || host == "127.0.0.1"
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust,
           LocalLanTrustDelegate.isPrivateLanHost(challenge.protectionSpace.host) {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

enum LocalLanSession {
    static let shared: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 60
        return URLSession(configuration: cfg, delegate: LocalLanTrustDelegate.shared, delegateQueue: nil)
    }()
}
