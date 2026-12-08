import Combine
import Foundation
import UserNotifications

/// Maintains a persistent native WebSocket connection to Note 8 (`wss://192.168.43.1:8443/ws`)
/// so incoming calls, SMS messages, and battery alerts arrive even when iPhone is locked.
final class BridgeSessionManager: ObservableObject {
    static let shared = BridgeSessionManager()

    @Published private(set) var isConnected = false
    @Published private(set) var statusSummary = "Bağlanıyor..."

    private let queue = DispatchQueue(label: "com.simbridge.session", qos: .utility)
    private var wsTask: URLSessionWebSocketTask?
    private var pingTimer: DispatchSourceTimer?
    private var reconnectWork: DispatchWorkItem?
    private var started = false
    private var lastOutgoingStartAt: Date = .distantPast

    private init() {}

    func start() {
        queue.async {
            self.started = true
            self.connectLocked()
            self.startPingTimerLocked()
        }
        BackgroundKeepAlive.shared.startIfEnabled()
    }

    func reconnect() {
        queue.async {
            self.wsTask?.cancel(with: .goingAway, reason: nil)
            self.wsTask = nil
            self.started = true
            self.connectLocked()
        }
        BackgroundKeepAlive.shared.startIfEnabled()
    }

    func noteOutgoingDial(number: String, contactName: String?) {
        queue.async {
            self.lastOutgoingStartAt = Date()
        }
        NativeCallKitManager.shared.startOutgoingCall(number: number, contactName: contactName)
    }

    private func connectLocked() {
        guard started else { return }
        reconnectWork?.cancel()
        reconnectWork = nil

        let token = BridgeConfig.shared.authToken
        guard !token.isEmpty else {
            DispatchQueue.main.async {
                self.isConnected = false
                self.statusSummary = "Eşleştirme PIN bekleniyor"
            }
            scheduleReconnectLocked(delay: 3.0)
            return
        }

        guard let url = BridgeConfig.shared.webSocketUrl(path: "/ws") else {
            scheduleReconnectLocked(delay: 3.0)
            return
        }

        wsTask?.cancel(with: .goingAway, reason: nil)
        let task = LocalLanSession.shared.webSocketTask(with: url)
        self.wsTask = task
        task.resume()

        DispatchQueue.main.async {
            self.statusSummary = "Bağlanıyor..."
        }
        receiveLoop(task: task)
    }

    private func receiveLoop(task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let message):
                DispatchQueue.main.async {
                    if !self.isConnected {
                        self.isConnected = true
                        self.statusSummary = "Note 8 Bağlı • Kilit Ekranı Hazır"
                    }
                }
                if case .string(let text) = message {
                    self.handleWsText(text)
                }
                self.receiveLoop(task: task)

            case .failure(let err):
                NSLog("SimBridge WS disconnected: %@", err.localizedDescription)
                self.queue.async {
                    guard self.wsTask === task else { return }
                    self.wsTask = nil
                    DispatchQueue.main.async {
                        self.isConnected = false
                        self.statusSummary = "Note 8 Hotspot bekleniyor..."
                    }
                    self.scheduleReconnectLocked(delay: 2.5)
                }
            }
        }
    }

    private func scheduleReconnectLocked(delay: TimeInterval) {
        guard started else { return }
        reconnectWork?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.connectLocked()
        }
        reconnectWork = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func startPingTimerLocked() {
        pingTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 8, repeating: 8)
        timer.setEventHandler { [weak self] in
            guard let self = self, let task = self.wsTask else { return }
            task.sendPing { [weak self] err in
                if err != nil {
                    self?.queue.async {
                        self?.wsTask?.cancel(with: .abnormalClosure, reason: nil)
                        self?.wsTask = nil
                        DispatchQueue.main.async {
                            self?.isConnected = false
                            self?.statusSummary = "Yeniden bağlanıyor..."
                        }
                        self?.scheduleReconnectLocked(delay: 2.0)
                    }
                }
            }
        }
        timer.resume()
        self.pingTimer = timer
    }

    private func handleWsText(_ text: String) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else {
            return
        }

        switch type {
        case "call_state":
            handleCallStatePayload(obj["data"] as? [String: Any])

        case "status_update":
            if let st = obj["data"] as? [String: Any] {
                handleCallStatePayload(st["activeCall"] as? [String: Any])
            }

        case "sms_received":
            if let sms = obj["data"] as? [String: Any] {
                let sender = (sms["contactName"] as? String)?.isEmpty == false
                    ? (sms["contactName"] as! String)
                    : (sms["address"] as? String ?? "Yeni SMS")
                let body = sms["body"] as? String ?? ""
                BackgroundKeepAlive.postLocalNotification(
                    title: sender,
                    body: body,
                    identifier: "sms-\(Date().timeIntervalSince1970)"
                )
            }

        case "battery_alert":
            if let alert = obj["data"] as? [String: Any] {
                let msg = alert["message"] as? String ?? "Note 8 pili azaldı"
                let level = alert["level"] as? Int ?? 0
                BackgroundKeepAlive.postLocalNotification(
                    title: "Note 8 Pil Uyarısı (%\(level))",
                    body: msg,
                    identifier: "batt-\(level)"
                )
            }

        default:
            break
        }
    }

    private func handleCallStatePayload(_ callDict: [String: Any]?) {
        guard let call = callDict, let state = call["state"] as? String, state != "idle" else {
            // Grace period so an outgoing call we just initiated isn't immediately torn down
            if Date().timeIntervalSince(lastOutgoingStartAt) < 6.5 {
                return
            }
            NativeCallKitManager.shared.endActiveCallFromRemote()
            return
        }

        let number = call["number"] as? String ?? "Bilinmeyen Numara"
        let contactName = call["contactName"] as? String
        let direction = call["direction"] as? String ?? "incoming"

        if state == "ringing" {
            NativeCallKitManager.shared.reportIncomingCall(number: number, contactName: contactName)
        } else if state == "offhook" {
            NativeCallKitManager.shared.markCallConnected(
                number: number,
                contactName: contactName,
                direction: direction
            )
        }
    }
}
