import AVFoundation
import CallKit
import Combine
import Foundation

/// Real Apple CallKit manager:
/// - Wakes locked iPhone with native full-screen Incoming Call UI ("Cevaplamak için kaydır")
/// - Uses iPhone's real system ringtone & real vibration
/// - Connects Answer / Decline / Mute / End Call actions to Note 8 + NativeVoiceEngine
final class NativeCallKitManager: NSObject, ObservableObject {
    static let shared = NativeCallKitManager()

    private let provider: CXProvider
    private let callController = CXCallController()

    @Published private(set) var activeCallUUID: UUID?
    @Published private(set) var activeCallNumber: String?
    @Published private(set) var activeCallState: String = "idle" // idle | ringing | offhook

    private var activeCallDirection: String = "incoming"
    private var endRequestedByRemote = false

    private override init() {
        let config = CXProviderConfiguration()
        config.supportsVideo = false
        config.maximumCallsPerCallGroup = 1
        config.maximumCallGroups = 1
        config.supportedHandleTypes = [.phoneNumber]
        config.includesCallsInRecents = true

        self.provider = CXProvider(configuration: config)
        super.init()
        self.provider.setDelegate(self, queue: nil)
    }

    /// Triggered when Note 8 reports an incoming GSM call (`state == "ringing"`).
    func reportIncomingCall(number: String, contactName: String?) {
        DispatchQueue.main.async {
            if self.activeCallUUID != nil && self.activeCallState == "ringing" {
                // Already ringing this call; update caller name if newly resolved
                if let uuid = self.activeCallUUID, let name = contactName, !name.isEmpty {
                    let update = CXCallUpdate()
                    update.localizedCallerName = name
                    self.provider.reportCall(with: uuid, updated: update)
                }
                return
            }

            let uuid = UUID()
            let cleanNum = number.isEmpty ? "Bilinmeyen Numara" : number
            let update = CXCallUpdate()
            update.remoteHandle = CXHandle(type: .phoneNumber, value: cleanNum)
            update.localizedCallerName = (contactName?.isEmpty == false) ? contactName : cleanNum
            update.hasVideo = false
            update.supportsHolding = false
            update.supportsGrouping = false
            update.supportsUngrouping = false
            update.supportsDTMF = true

            BackgroundKeepAlive.shared.pauseForActiveCall()

            self.activeCallUUID = uuid
            self.activeCallNumber = cleanNum
            self.activeCallState = "ringing"
            self.activeCallDirection = "incoming"
            self.endRequestedByRemote = false

            self.provider.reportNewIncomingCall(with: uuid, update: update) { [weak self] error in
                if let error = error {
                    NSLog("SimBridge CallKit reportNewIncomingCall error: %@", error.localizedDescription)
                    DispatchQueue.main.async {
                        self?.clearCallState()
                        BackgroundKeepAlive.shared.resumeAfterCall()
                    }
                } else {
                    NSLog("SimBridge CallKit ringing reported for %@", cleanNum)
                }
            }
        }
    }

    /// Triggered when user dials a number from inside the SimBridge WebView.
    func startOutgoingCall(number: String, contactName: String?) {
        DispatchQueue.main.async {
            if self.activeCallUUID != nil { return }

            let uuid = UUID()
            let cleanNum = number.isEmpty ? "Arama" : number
            let handle = CXHandle(type: .phoneNumber, value: cleanNum)
            let startAction = CXStartCallAction(call: uuid, handle: handle)
            startAction.contactIdentifier = (contactName?.isEmpty == false) ? contactName : cleanNum
            startAction.isVideo = false

            BackgroundKeepAlive.shared.pauseForActiveCall()

            self.activeCallUUID = uuid
            self.activeCallNumber = cleanNum
            self.activeCallState = "offhook"
            self.activeCallDirection = "outgoing"
            self.endRequestedByRemote = false

            let tx = CXTransaction(action: startAction)
            self.callController.request(tx) { [weak self] error in
                if let error = error {
                    NSLog("SimBridge CallKit startOutgoingCall error: %@", error.localizedDescription)
                    DispatchQueue.main.async {
                        self?.clearCallState()
                        BackgroundKeepAlive.shared.resumeAfterCall()
                    }
                } else {
                    let update = CXCallUpdate()
                    update.remoteHandle = handle
                    update.localizedCallerName = (contactName?.isEmpty == false) ? contactName : cleanNum
                    update.hasVideo = false
                    self?.provider.reportCall(with: uuid, updated: update)
                    self?.provider.reportOutgoingCall(with: uuid, startedConnectingAt: Date())
                }
            }
        }
    }

    /// Triggered when Note 8 confirms call is OFFHOOK (answered on Note 8 or outgoing connected).
    func markCallConnected(number: String, contactName: String?, direction: String) {
        DispatchQueue.main.async {
            if let uuid = self.activeCallUUID {
                self.activeCallState = "offhook"
                if self.activeCallDirection == "outgoing" {
                    self.provider.reportOutgoingCall(with: uuid, connectedAt: Date())
                }
            } else {
                // Call was started or answered directly on Note 8; attach native CallKit outgoing session
                self.startOutgoingCall(number: number, contactName: contactName)
            }
        }
    }

    /// Triggered when Note 8 reports `call_state: null` (remote caller hung up or missed call).
    func endActiveCallFromRemote() {
        DispatchQueue.main.async {
            guard let uuid = self.activeCallUUID else { return }
            self.endRequestedByRemote = true
            NativeVoiceEngine.shared.stop()
            let reason: CXCallEndedReason = (self.activeCallState == "ringing") ? .unanswered : .remoteEnded
            self.provider.reportCall(with: uuid, endedAt: Date(), reason: reason)
            self.clearCallState()
            BackgroundKeepAlive.shared.resumeAfterCall()
        }
    }

    private func clearCallState() {
        activeCallUUID = nil
        activeCallNumber = nil
        activeCallState = "idle"
    }
}

extension NativeCallKitManager: CXProviderDelegate {
    func providerDidReset(_ provider: CXProvider) {
        NativeVoiceEngine.shared.stop()
        DispatchQueue.main.async {
            self.clearCallState()
        }
        BackgroundKeepAlive.shared.resumeAfterCall()
    }

    func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        NativeVoiceEngine.shared.configureAudioSession()
        // Note: WebView's handleDial already sends /api/v1/calls/action {action: "dial"},
        // unless initiated externally; fulfill immediately so CallKit activates audio session.
        provider.reportOutgoingCall(with: action.callUUID, connectedAt: Date())
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        DispatchQueue.main.async {
            self.activeCallState = "offhook"
        }
        BackgroundKeepAlive.shared.pauseForActiveCall()
        NativeVoiceEngine.shared.configureAudioSession()
        BridgeConfig.shared.sendCallAction(action: "answer")
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        NativeVoiceEngine.shared.stop()
        if !endRequestedByRemote {
            BridgeConfig.shared.sendCallAction(action: "reject")
        }
        DispatchQueue.main.async {
            self.clearCallState()
        }
        action.fulfill()
        BackgroundKeepAlive.shared.resumeAfterCall()
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        NativeVoiceEngine.shared.setMuted(action.isMuted)
        BridgeConfig.shared.sendCallAction(action: "toggle_mute", enabled: action.isMuted)
        action.fulfill()
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        NSLog("SimBridge CallKit didActivate audioSession -> starting NativeVoiceEngine")
        NativeVoiceEngine.shared.start()
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        NSLog("SimBridge CallKit didDeactivate audioSession -> stopping NativeVoiceEngine")
        NativeVoiceEngine.shared.stop()
        BackgroundKeepAlive.shared.resumeAfterCall()
    }
}
