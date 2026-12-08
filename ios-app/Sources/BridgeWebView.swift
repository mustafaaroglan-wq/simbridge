import SwiftUI
import WebKit

/// Hosts the live SimBridge web interface (`https://192.168.43.1:8443`) inside WKWebView
/// while delegating incoming/outgoing call screens, ringtone, vibration, and live voice
/// to Native CallKit + NativeVoiceEngine.
struct BridgeWebView: UIViewRepresentable {
    let url: URL
    let reloadToken: UUID

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> WKWebView {
        let userContent = WKUserContentController()
        let bridgeScript = WKUserScript(
            source: "window.__SIMBRIDGE_NATIVE__ = true;",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        userContent.addUserScript(bridgeScript)
        userContent.add(context.coordinator, name: "simbridge")

        let config = WKWebViewConfiguration()
        config.userContentController = userContent
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.isOpaque = false
        webView.backgroundColor = UIColor(red: 0.067, green: 0.075, blue: 0.094, alpha: 1)
        webView.scrollView.backgroundColor = UIColor(red: 0.067, green: 0.075, blue: 0.094, alpha: 1)
        webView.scrollView.bounces = false

        context.coordinator.lastLoadedUrl = url
        context.coordinator.lastReloadToken = reloadToken
        webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        if context.coordinator.lastReloadToken != reloadToken || context.coordinator.lastLoadedUrl != url {
            context.coordinator.lastReloadToken = reloadToken
            context.coordinator.lastLoadedUrl = url
            webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15))
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var lastLoadedUrl: URL?
        var lastReloadToken: UUID?

        func webView(
            _ webView: WKWebView,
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

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "simbridge",
                  let body = message.body as? [String: Any],
                  let type = body["type"] as? String else {
                return
            }

            switch type {
            case "auth":
                if let token = body["token"] as? String, !token.isEmpty {
                    let prev = BridgeConfig.shared.authToken
                    if prev != token {
                        DispatchQueue.main.async {
                            BridgeConfig.shared.authToken = token
                            BridgeSessionManager.shared.reconnect()
                        }
                    }
                }
                if let host = body["host"] as? String, !host.isEmpty {
                    let prevHost = BridgeConfig.shared.hostUrl
                    if prevHost != host {
                        DispatchQueue.main.async {
                            BridgeConfig.shared.hostUrl = host
                            BridgeSessionManager.shared.reconnect()
                        }
                    }
                }

            case "dial":
                if let number = body["number"] as? String, !number.isEmpty {
                    let contactName = body["contactName"] as? String
                    BridgeSessionManager.shared.noteOutgoingDial(number: number, contactName: contactName)
                }

            default:
                break
            }
        }
    }
}
