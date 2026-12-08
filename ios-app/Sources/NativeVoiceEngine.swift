import AVFoundation
import Foundation
import UIKit

/// Native iOS Full-Duplex 16kHz Int16 Mono PCM Voice Bridge over wss://<host>/ws/audio.
/// Uses Apple AVAudioEngine + VoiceProcessingIO (hardware AEC & noise suppression) +
/// real iPhone earpiece routing + proximity sensor (screen turns off against your ear!).
final class NativeVoiceEngine {
    static let shared = NativeVoiceEngine()

    private let queue = DispatchQueue(label: "com.simbridge.voice.engine", qos: .userInteractive)
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var wsTask: URLSessionWebSocketTask?
    private var isRunning = false
    private var isMuted = false

    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: 16000,
        channels: 1,
        interleaved: true
    )!

    private let playbackFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16000,
        channels: 1,
        interleaved: false
    )!

    private var uplinkAccum = Data()
    private var scheduledBuffers = 0
    private let maxScheduledBuffers = 8

    private init() {}

    func setMuted(_ muted: Bool) {
        queue.async {
            self.isMuted = muted
        }
    }

    func setSpeaker(_ enabled: Bool) {
        queue.async {
            let session = AVAudioSession.sharedInstance()
            try? session.overrideOutputAudioPort(enabled ? .speaker : .none)
        }
    }

    /// Configures AVAudioSession prior to or during CallKit activation.
    func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playAndRecord,
                mode: .voiceChat,
                options: [.allowBluetooth, .allowBluetoothA2DP]
            )
            try session.setPreferredSampleRate(48000)
            try session.setPreferredIOBufferDuration(0.02)
            try session.setActive(true)
        } catch {
            NSLog("SimBridge AVAudioSession config error: %@", error.localizedDescription)
        }
    }

    /// Starts full-duplex native voice streaming after CallKit activates the audio session.
    func start() {
        queue.async {
            if self.isRunning { return }
            self.isRunning = true
            self.uplinkAccum.removeAll(keepingCapacity: true)
            self.scheduledBuffers = 0

            DispatchQueue.main.async {
                UIDevice.current.isProximityMonitoringEnabled = true
            }

            self.configureAudioSession()
            self.startAudioEngineLocked()
            self.connectAudioWebSocketLocked()
        }
    }

    func stop() {
        queue.async {
            guard self.isRunning else { return }
            self.isRunning = false

            self.wsTask?.cancel(with: .normalClosure, reason: nil)
            self.wsTask = nil

            if let eng = self.engine {
                eng.inputNode.removeTap(onBus: 0)
                self.playerNode?.stop()
                eng.stop()
            }
            self.playerNode = nil
            self.engine = nil
            self.uplinkAccum.removeAll(keepingCapacity: false)
            self.scheduledBuffers = 0

            DispatchQueue.main.async {
                UIDevice.current.isProximityMonitoringEnabled = false
            }
        }
    }

    private func startAudioEngineLocked() {
        let eng = AVAudioEngine()
        let input = eng.inputNode
        let player = AVAudioPlayerNode()

        // Enable Apple hardware acoustic echo cancellation + voice noise suppression
        try? input.setVoiceProcessingEnabled(true)

        eng.attach(player)
        eng.connect(player, to: eng.mainMixerNode, format: playbackFormat)

        let hwInputFormat = input.outputFormat(forBus: 0)
        guard hwInputFormat.sampleRate > 0, hwInputFormat.channelCount > 0 else {
            NSLog("SimBridge Voice: invalid hwInputFormat")
            return
        }

        guard let converter = AVAudioConverter(from: hwInputFormat, to: targetFormat) else {
            NSLog("SimBridge Voice: failed to create AVAudioConverter")
            return
        }

        let tapBufferSize = AVAudioFrameCount(max(512, Int(hwInputFormat.sampleRate * 0.02)))
        input.installTap(onBus: 0, bufferSize: tapBufferSize, format: hwInputFormat) { [weak self] buffer, _ in
            guard let self = self else { return }
            self.queue.async {
                self.processMicBufferLocked(buffer: buffer, converter: converter)
            }
        }

        do {
            try eng.start()
            player.play()
            self.engine = eng
            self.playerNode = player
            NSLog("SimBridge NativeVoiceEngine started (hwRate=%.0f)", hwInputFormat.sampleRate)
        } catch {
            NSLog("SimBridge AVAudioEngine start error: %@", error.localizedDescription)
        }
    }

    private func processMicBufferLocked(buffer: AVAudioPCMBuffer, converter: AVAudioConverter) {
        guard isRunning, let ws = wsTask else { return }

        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let outCapacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
            return
        }

        var consumed = false
        var convError: NSError?
        converter.convert(to: outBuf, error: &convError) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }

        guard convError == nil, outBuf.frameLength > 0, let int16Ptr = outBuf.int16ChannelData else {
            return
        }

        let sampleCount = Int(outBuf.frameLength)
        if isMuted {
            uplinkAccum.append(Data(count: sampleCount * 2))
        } else {
            // Apply modest 1.4x gain with hard clamping for clear GSM uplink level
            var scaled = [Int16](repeating: 0, count: sampleCount)
            let src = int16Ptr[0]
            for i in 0..<sampleCount {
                let v = Int32(Double(src[i]) * 1.4)
                scaled[i] = Int16(max(-32768, min(32767, v)))
            }
            scaled.withUnsafeBufferPointer { ptr in
                if let base = ptr.baseAddress {
                    uplinkAccum.append(UnsafeBufferPointer(start: base, count: sampleCount))
                }
            }
        }

        // Send exact 20ms frames (320 samples = 640 bytes @ 16kHz Int16 mono)
        let frameBytes = 640
        while uplinkAccum.count >= frameBytes {
            let chunk = uplinkAccum.prefix(frameBytes)
            uplinkAccum.removeFirst(frameBytes)
            ws.send(.data(Data(chunk))) { _ in }
        }
    }

    private func connectAudioWebSocketLocked() {
        guard let url = BridgeConfig.shared.webSocketUrl(path: "/ws/audio") else { return }
        let task = LocalLanSession.shared.webSocketTask(with: url)
        self.wsTask = task
        task.resume()

        // Send diagnostic hello to Note 8 logcat
        let hello = #"{"type":"client_debug","nativeIOS":true,"micActive":true,"sampleRate":16000}"#
        task.send(.string(hello)) { _ in }

        receiveAudioLoop(task: task)
    }

    private func receiveAudioLoop(task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let message):
                if case .data(let pcmData) = message {
                    self.queue.async {
                        self.enqueueDownlinkPcmLocked(pcmData)
                    }
                }
                self.receiveAudioLoop(task: task)
            case .failure(let err):
                NSLog("SimBridge audio WS closed: %@", err.localizedDescription)
                self.queue.async {
                    guard self.isRunning, self.wsTask === task else { return }
                    self.wsTask = nil
                    self.queue.asyncAfter(deadline: .now() + 0.6) {
                        if self.isRunning && self.wsTask == nil {
                            self.connectAudioWebSocketLocked()
                        }
                    }
                }
            }
        }
    }

    private func enqueueDownlinkPcmLocked(_ data: Data) {
        guard isRunning, let player = playerNode else { return }
        // Drop excess queued audio if jitter spikes so latency stays ultra-low (~60ms)
        if scheduledBuffers >= maxScheduledBuffers {
            return
        }

        let sampleCount = data.count / 2
        guard sampleCount > 0,
              let buf = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: AVAudioFrameCount(sampleCount)),
              let dst = buf.floatChannelData?[0] else {
            return
        }
        buf.frameLength = AVAudioFrameCount(sampleCount)

        data.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Int16.self)
            for i in 0..<sampleCount {
                dst[i] = Float(src[i]) / 32768.0
            }
        }

        scheduledBuffers += 1
        player.scheduleBuffer(buf) { [weak self] in
            self?.queue.async {
                if let self = self, self.scheduledBuffers > 0 {
                    self.scheduledBuffers -= 1
                }
            }
        }
        if !player.isPlaying {
            player.play()
        }
    }
}
