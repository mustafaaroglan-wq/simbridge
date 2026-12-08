import AVFoundation
import Foundation
import UserNotifications

/// Keeps the local Hotspot LAN WebSocket alive while the iPhone screen is locked
/// by maintaining a minimal silent audio session (.playback + .mixWithOthers).
/// Automatically pauses when CallKit activates an actual GSM voice call and resumes afterwards.
final class BackgroundKeepAlive {
    static let shared = BackgroundKeepAlive()

    private var player: AVAudioPlayer?
    private var isPausedForCall = false
    private(set) var isRunning = false

    private init() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
    }

    func startIfEnabled() {
        guard BridgeConfig.shared.keepAliveEnabled else {
            stop()
            return
        }
        guard !isPausedForCall else { return }
        if isRunning, player?.isPlaying == true { return }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)

            let wavData = Self.makeSilentWav(durationSeconds: 1, sampleRate: 8000)
            let p = try AVAudioPlayer(data: wavData)
            p.numberOfLoops = -1
            p.volume = 0.001
            p.prepareToPlay()
            p.play()
            self.player = p
            self.isRunning = true
        } catch {
            NSLog("SimBridge KeepAlive start error: %@", error.localizedDescription)
        }
    }

    func pauseForActiveCall() {
        isPausedForCall = true
        player?.stop()
        player = nil
        isRunning = false
    }

    func resumeAfterCall() {
        isPausedForCall = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.startIfEnabled()
        }
    }

    func stop() {
        isPausedForCall = false
        player?.stop()
        player = nil
        isRunning = false
    }

    @objc private func handleAudioInterruption(_ notification: Notification) {
        guard !isPausedForCall,
              let info = notification.userInfo,
              let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeVal) else {
            return
        }
        if type == .ended {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.startIfEnabled()
            }
        }
    }

    /// Posts a real native iOS Lock-Screen notification with sound & vibration for SMS or battery alerts.
    static func postLocalNotification(title: String, body: String, identifier: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }

    /// Generates an in-memory 16-bit mono silent PCM WAV file (no asset file needed).
    private static func makeSilentWav(durationSeconds: Int, sampleRate: Int) -> Data {
        let numSamples = durationSeconds * sampleRate
        let dataSize = numSamples * 2
        let fileSize = 36 + dataSize

        var d = Data(capacity: 44 + dataSize)
        d.append("RIFF".data(using: .ascii)!)
        d.append(uint32LE(UInt32(fileSize)))
        d.append("WAVE".data(using: .ascii)!)
        d.append("fmt ".data(using: .ascii)!)
        d.append(uint32LE(16)) // PCM chunk size
        d.append(uint16LE(1))  // PCM format
        d.append(uint16LE(1))  // Mono
        d.append(uint32LE(UInt32(sampleRate)))
        d.append(uint32LE(UInt32(sampleRate * 2)))
        d.append(uint16LE(2))  // Block align
        d.append(uint16LE(16)) // Bits per sample
        d.append("data".data(using: .ascii)!)
        d.append(uint32LE(UInt32(dataSize)))
        d.append(Data(count: dataSize))
        return d
    }

    private static func uint32LE(_ v: UInt32) -> Data {
        var le = v.littleEndian
        return Data(bytes: &le, count: 4)
    }

    private static func uint16LE(_ v: UInt16) -> Data {
        var le = v.littleEndian
        return Data(bytes: &le, count: 2)
    }
}
