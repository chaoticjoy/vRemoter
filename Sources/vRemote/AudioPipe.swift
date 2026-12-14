// vRemote dual-microphone audio pipe.
//
// MacBook microphone -> AVCaptureSession ----┐
//                                             ├-> aligned equal mix -> vRemoteDr 2ch
// X6 ATVV ADPCM -> decoded Int16 PCM --------┘
//
// Both microphones are peers. Neither source permanently wins or ducks the
// other. The Mac path is delayed slightly to compensate for BLE transport
// latency, then the two available signals are averaged and hard-limited.
//
// Capture and output streams run only while a voice session is active so
// macOS can enter idle sleep normally when vRemoter is waiting in the
// background.

import AVFoundation
import CoreAudio
import Foundation

final class AudioPipe: NSObject {
    static let shared = AudioPipe()

    private enum InputSource {
        case mac
        case remote
    }

    static let targetDeviceName = "vRemoteDr 2ch"
    static let outputSampleRate: Double = 48_000
    static let outputChannels: AVAudioChannelCount = 2

    // X6's decoded ATVV samples are much quieter than CoreAudio microphone
    // samples. This +20 dB calibration is inherited from the proven V1 path;
    // it is input calibration, not source priority.
    private static let remoteGain: Float = 10.0

    // The Mac capture path usually arrives before BLE voice frames. Keeping a
    // small Mac backlog makes the same spoken syllable from both microphones
    // meet in the same render window. This first experimental value is shown
    // in logs and can be tuned from real recordings later.
    private static let macAlignmentDelaySeconds = 0.12
    private static let macAlignmentDelayFrames = Int(
        outputSampleRate * macAlignmentDelaySeconds
    )

    let captureSession = AVCaptureSession()
    let captureQueue = DispatchQueue(
        label: "io.github.ccc333cn.vremoter.capture",
        qos: .userInteractive
    )

    let stateLock = NSLock()
    let outputLock = NSLock()
    private var mixActive = false
    private var macInputEnabled = AppStorage.macInputEnabled
    private var remoteInputEnabled = AppStorage.remoteInputEnabled

    var outputDeviceID: AudioDeviceID?
    var outputIOProcID: AudioDeviceIOProcID?
    var outputRunning = false
    var captureConfigured = false

    private var pendingMac: [Float] = []
    private var pendingMacIndex = 0
    private var pendingRemote: [Float] = []
    private var pendingRemoteIndex = 0

    private var scheduledMacBuffers = 0
    private var scheduledRemoteBuffers = 0
    private var scheduledPeak: Float = 0
    private var renderCallbackCount = 0
    private var remoteSessionScheduledBuffers = 0
    private var remoteSessionRenderedFrames = 0
    private var loggedFirstRemoteRender = false
    private var diagnosticsTimer: Timer?

    var onMacLevel: ((Double) -> Void)?
    var onRouteChanged: ((Bool) -> Void)?
    var macLevelAt = Date.distantPast

    private override init() {
        super.init()

        prepareOutputDevice()

        if ProcessInfo.processInfo.environment["MIA_DIAGNOSTICS"] == "1" {
            startDiagnosticsTimer()
        }
        if macInputEnabled {
            requestMicPermissionIfNeeded()
        } else {
            print("[AUDIO] MacBook 麦克风未勾选，不启动采集")
        }
    }

    // MARK: - Public input API

    func feed(samples: [Int16], inputSampleRate: Double = 16_000) {
        guard !samples.isEmpty else { return }
        let state = inputState
        guard state.mixActive, state.remoteEnabled else { return }
        let floatSamples = samples.map { sample -> Float in
            let amplified = Float(sample) / 32768.0 * Self.remoteGain
            return max(-1.0, min(1.0, amplified))
        }
        schedule(
            monoSamples: floatSamples,
            sampleRate: inputSampleRate,
            source: .remote
        )
    }

    /// Kept under the V1 method name so the proven X6 session state machine
    /// remains unchanged. In vRemote, `active` means that the dual-input mix
    /// is open; it also starts/stops the audio streams on demand so macOS
    /// does not block idle sleep between voice sessions.
    func setRemoteActive(_ active: Bool) {
        stateLock.lock()
        let changed = mixActive != active
        mixActive = active
        let shouldRunMac = active && macInputEnabled
        clearPendingBuffersLocked()
        if active, changed {
            remoteSessionScheduledBuffers = 0
            remoteSessionRenderedFrames = 0
            loggedFirstRemoteRender = false
        }
        stateLock.unlock()

        if active {
            startOutputIfNeeded()
            if shouldRunMac {
                requestBuiltInMicAccessAndStartIfNeeded()
            }
        } else {
            stopBuiltInMicCapture()
            stopOutputIfNeeded()
            onMacLevel?(-120)
        }

        guard changed else { return }
        print(
            active
                ? "[AUDIO] 双麦克风混音开启 · X6 + MacBook · Mac 对齐延迟 120ms"
                : "[AUDIO] 双麦克风混音关闭"
        )
        onRouteChanged?(active)
    }

    func setInputEnabled(mac: Bool, remote: Bool) {
        stateLock.lock()
        let macChanged = macInputEnabled != mac
        let remoteChanged = remoteInputEnabled != remote
        macInputEnabled = mac
        remoteInputEnabled = remote
        let active = mixActive
        if !mac {
            pendingMac.removeAll(keepingCapacity: true)
            pendingMacIndex = 0
        }
        if !remote {
            pendingRemote.removeAll(keepingCapacity: true)
            pendingRemoteIndex = 0
        }
        stateLock.unlock()

        AppStorage.macInputEnabled = mac
        AppStorage.remoteInputEnabled = remote

        if macChanged {
            if mac {
                if active {
                    requestBuiltInMicAccessAndStartIfNeeded()
                } else {
                    requestMicPermissionIfNeeded()
                }
            } else {
                stopBuiltInMicCapture()
                onMacLevel?(-120)
            }
        }
        if macChanged || remoteChanged {
            print(
                "[AUDIO] 输入选择更新 · MacBook=\(mac ? "ON" : "OFF") " +
                "X6=\(remote ? "ON" : "OFF")"
            )
            onRouteChanged?(active)
        }
    }

    var isMacInputEnabled: Bool { inputState.macEnabled }
    var isRemoteInputEnabled: Bool { inputState.remoteEnabled }
    var isOutputDeviceAvailable: Bool {
        outputLock.lock()
        defer { outputLock.unlock() }
        return outputDeviceID != nil
    }

    func stop() {
        diagnosticsTimer?.invalidate()
        diagnosticsTimer = nil

        stateLock.lock()
        mixActive = false
        clearPendingBuffersLocked()
        stateLock.unlock()

        captureQueue.sync {
            if captureSession.isRunning {
                captureSession.stopRunning()
            }
        }

        destroyOutputDevice()
    }

    // MARK: - Queues and resampling

    var isMixActive: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return mixActive
    }

    var inputState: (mixActive: Bool, macEnabled: Bool, remoteEnabled: Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (mixActive, macInputEnabled, remoteInputEnabled)
    }

    var shouldRunMacCapture: Bool {
        let state = inputState
        return state.mixActive && state.macEnabled
    }

    func scheduleMacSamples(_ monoSamples: [Float], sampleRate: Double) {
        schedule(monoSamples: monoSamples, sampleRate: sampleRate, source: .mac)
    }

    func renderMix(frameCount: Int) -> (samples: [Float], firstRemoteLog: String?) {
        var mac = [Float](repeating: 0, count: frameCount)
        var remote = [Float](repeating: 0, count: frameCount)
        var mixed = [Float](repeating: 0, count: frameCount)
        var macTaken = 0
        var remoteTaken = 0
        var firstRemoteRenderDescription: String?

        stateLock.lock()
        if mixActive {
            let remoteAvailable = pendingRemote.count - pendingRemoteIndex
            if remoteAvailable > 0 {
                remoteTaken = min(frameCount, remoteAvailable)
                remote.replaceSubrange(
                    0..<remoteTaken,
                    with: pendingRemote[
                        pendingRemoteIndex..<(pendingRemoteIndex + remoteTaken)
                    ]
                )
                pendingRemoteIndex += remoteTaken
                remoteSessionRenderedFrames += remoteTaken
                if !loggedFirstRemoteRender {
                    loggedFirstRemoteRender = true
                    let peak = remote.reduce(0) { max($0, abs($1)) }
                    firstRemoteRenderDescription = String(
                        format: "[AUDIO] X6 首次输出 frames=%d peak=%.4f",
                        remoteTaken,
                        peak
                    )
                }
            }

            let macAvailable = pendingMac.count - pendingMacIndex
            let macReady = max(0, macAvailable - Self.macAlignmentDelayFrames)
            if macReady > 0 {
                macTaken = min(frameCount, macReady)
                mac.replaceSubrange(
                    0..<macTaken,
                    with: pendingMac[pendingMacIndex..<(pendingMacIndex + macTaken)]
                )
                pendingMacIndex += macTaken
            }

            compactRemoteBufferIfNeededLocked()
            compactMacBufferIfNeededLocked()
        }
        renderCallbackCount += 1
        stateLock.unlock()

        for frame in 0..<frameCount {
            let hasMac = frame < macTaken
            let hasRemote = frame < remoteTaken
            let value: Float
            if hasMac && hasRemote {
                // Equal, source-agnostic mix. Averaging preserves headroom and
                // prevents the +6 dB overload caused by raw summation.
                value = (mac[frame] + remote[frame]) * 0.5
            } else if hasMac {
                value = mac[frame]
            } else if hasRemote {
                value = remote[frame]
            } else {
                value = 0
            }
            mixed[frame] = max(-1.0, min(1.0, value))
        }

        return (mixed, firstRemoteRenderDescription)
    }

    private func schedule(
        monoSamples: [Float],
        sampleRate: Double,
        source: InputSource
    ) {
        guard !monoSamples.isEmpty, sampleRate > 0 else { return }
        let resampled = Self.resample(
            monoSamples,
            from: sampleRate,
            to: Self.outputSampleRate
        )
        guard !resampled.isEmpty else { return }

        stateLock.lock()
        let sourceEnabled = source == .mac ? macInputEnabled : remoteInputEnabled
        guard mixActive, sourceEnabled else {
            stateLock.unlock()
            return
        }

        var firstRemoteBufferDescription: String?
        switch source {
        case .mac:
            compactMacBufferIfNeededLocked()
            pendingMac.append(contentsOf: resampled)
            scheduledMacBuffers += 1

        case .remote:
            compactRemoteBufferIfNeededLocked()
            pendingRemote.append(contentsOf: resampled)
            scheduledRemoteBuffers += 1
            remoteSessionScheduledBuffers += 1
            if remoteSessionScheduledBuffers == 1 {
                let peak = resampled.reduce(0) { max($0, abs($1)) }
                firstRemoteBufferDescription = String(
                    format: "[AUDIO] X6 首缓冲 frames=%d peak=%.4f",
                    resampled.count,
                    peak
                )
            }
        }
        scheduledPeak = max(
            scheduledPeak,
            resampled.reduce(0) { max($0, abs($1)) }
        )
        stateLock.unlock()

        if let firstRemoteBufferDescription {
            print(firstRemoteBufferDescription)
        }
    }

    private static func resample(
        _ input: [Float],
        from inputRate: Double,
        to outputRate: Double
    ) -> [Float] {
        if abs(inputRate - outputRate) < 1 {
            return input
        }
        let ratio = outputRate / inputRate
        let outputCount = max(1, Int((Double(input.count) * ratio).rounded(.down)))
        var output = [Float](repeating: 0, count: outputCount)
        for index in 0..<outputCount {
            let position = Double(index) / ratio
            let lower = min(Int(position), input.count - 1)
            let upper = min(lower + 1, input.count - 1)
            let fraction = Float(position - Double(lower))
            output[index] = input[lower] + (input[upper] - input[lower]) * fraction
        }
        return output
    }

    private func clearPendingBuffersLocked() {
        pendingMac.removeAll(keepingCapacity: true)
        pendingMacIndex = 0
        pendingRemote.removeAll(keepingCapacity: true)
        pendingRemoteIndex = 0
    }

    private func compactMacBufferIfNeededLocked() {
        if pendingMacIndex > 4_096 {
            pendingMac.removeFirst(pendingMacIndex)
            pendingMacIndex = 0
        }
        trimBufferIfNeededLocked(
            bufferCount: pendingMac.count,
            index: &pendingMacIndex,
            extraFrames: Self.macAlignmentDelayFrames
        )
    }

    private func compactRemoteBufferIfNeededLocked() {
        if pendingRemoteIndex > 4_096 {
            pendingRemote.removeFirst(pendingRemoteIndex)
            pendingRemoteIndex = 0
        }
        trimBufferIfNeededLocked(
            bufferCount: pendingRemote.count,
            index: &pendingRemoteIndex,
            extraFrames: 0
        )
    }

    private func trimBufferIfNeededLocked(
        bufferCount: Int,
        index: inout Int,
        extraFrames: Int
    ) {
        let maximumQueuedFrames = Int(Self.outputSampleRate * 2) + extraFrames
        let available = bufferCount - index
        if available > maximumQueuedFrames {
            index += available - maximumQueuedFrames
        }
    }

    // MARK: - Diagnostics

    private func startDiagnosticsTimer() {
        diagnosticsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) {
            [weak self] _ in
            guard let self else { return }
            self.stateLock.lock()
            let active = self.mixActive
            let macBuffers = self.scheduledMacBuffers
            let remoteBuffers = self.scheduledRemoteBuffers
            let peak = self.scheduledPeak
            let renders = self.renderCallbackCount
            let macQueued = self.pendingMac.count - self.pendingMacIndex
            let remoteQueued = self.pendingRemote.count - self.pendingRemoteIndex
            self.scheduledMacBuffers = 0
            self.scheduledRemoteBuffers = 0
            self.scheduledPeak = 0
            self.renderCallbackCount = 0
            self.stateLock.unlock()
            print(String(
                format:
                    "[AUDIO-METER] mix=%@ macBuffers=%d remoteBuffers=%d " +
                    "macQueued=%d remoteQueued=%d peak=%.4f renders=%d",
                active ? "on" : "off",
                macBuffers,
                remoteBuffers,
                macQueued,
                remoteQueued,
                peak,
                renders
            ))
        }
    }
}
