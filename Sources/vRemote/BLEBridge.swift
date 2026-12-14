// BLEBridge: CoreBluetooth connection to one ATVV-capable voice remote. It
// runs the voice-stream handshake and pumps decoded mono Int16 PCM into the
// AudioPipe.
//
// State machine (matches mi-ao's ATVV flow, simplified):
//   disconnected -> connect -> discoverServices -> discoverChars
//   -> send getCapabilities -> wait for capabilities
//   -> on .startSearch (voice-key press from remote): send micOpen
//   -> audio frames flow on TX char -> ADPCM decode -> AudioPipe.feed

import CoreBluetooth
import Foundation

final class BLEBridge: NSObject {
    // ATVV service / characteristic UUIDs (Google Android TV Remote protocol).
    static let serviceUUID  = CBUUID(string: "AB5E0001-5A21-4F05-BC7D-AF01F617B664")
    static let commandUUID  = CBUUID(string: "AB5E0002-5A21-4F05-BC7D-AF01F617B664")  // host writes commands to remote
    static let audioUUID    = CBUUID(string: "AB5E0003-5A21-4F05-BC7D-AF01F617B664")  // remote sends voice data to host (notify)
    static let controlUUID  = CBUUID(string: "AB5E0004-5A21-4F05-BC7D-AF01F617B664")  // control events from remote

    let nameHint: String?
    private let savedUUIDPath: String
    let recordingPrefix: String
    let logTag: String
    let resetSessionOnConnect: Bool

    /// Where we persist a previously-discovered peripheral UUID so the next
    /// launch can attempt `retrievePeripherals` directly without scanning.
    private static let appSupportDirectory = NSString(
        string: "~/Library/Application Support/vRemote"
    ).expandingTildeInPath

    /// Called whenever the bridge produces or stops producing audio (true = streaming).
    var onStreamingChanged: ((Bool, Int /* sampleRate */) -> Void)?
    /// Raw ATVV session edges. Unlike `onStreamingChanged`, these preserve
    /// the protocol reason so X6 can distinguish a native hold-to-talk stream
    /// from a host-requested persistent stream.
    var onAudioStarted: ((UInt8 /* reason */, Int /* sampleRate */) -> Void)?
    var onAudioStopped: ((UInt8 /* reason */) -> Void)?
    /// First decoded audio frame of the current stream. An AUDIO_START ack
    /// alone does not prove the remote's microphone is actually capturing.
    var onFirstAudioFrame: (() -> Void)?
    var onMicrophoneOpenFailed: ((UInt16 /* code */) -> Void)?
    /// Called when the device connection state changes.
    var onConnectionChanged: ((Bool) -> Void)?
    /// Audio level meter update; arg is dBFS in [-60, 0].
    var onLevel: ((Double, Int /* peak */) -> Void)?

    var central: CBCentralManager!
    var isStarted = false
    var isSystemSleeping = false
    var peripheral: CBPeripheral?
    var audioChar: CBCharacteristic?
    var commandChar: CBCharacteristic?
    var controlChar: CBCharacteristic?
    var atvvCharsComplete = false
    var connectedPeripheralID: UUID?
    var connectTimeout: DispatchWorkItem?
    var wakeReconnectWorkItem: DispatchWorkItem?
    var disconnectReconnectWorkItem: DispatchWorkItem?
    /// Polls for the remote while scanning. A remote that macOS has already
    /// reconnected as HID stops advertising, so the scan alone never sees it.
    var connectedPeripheralPoll: Timer?
    var sleepObservers: [NSObjectProtocol] = []

    let protocolHandler = ATVVProtocol()
    var streamID: UInt8 = 0
    var isStreaming = false
    var levelSumSq: Int64 = 0
    var levelCount: Int = 0
    var levelPeak: Int = 0
    var levelLogAt = Date.distantPast
    var diagFrameCount = 0
    var streamFrameCount = 0
    var streamStartedAt = Date.distantPast
    var streamSampleCount = 0
    var streamPeak = 0
    var streamSumSquares: Int64 = 0
    var streamClippedSampleCount = 0
    var pendingAudioSyncCount = 0
    var streamAudioSyncCount = 0
    var wavRecorder: WavRecorder?
    // Verbose PCM diagnostics are off unless explicitly requested.
    static let diagnosticsEnabled =
        ProcessInfo.processInfo.environment["MIA_DIAGNOSTICS"] == "1"
    var lastStartSearchAt = Date.distantPast
    private var lastMicOpenAt = Date.distantPast
    var closeTimeoutWorkItem: DispatchWorkItem?
    var hasResetSessionForConnection = false
    private var keepAliveTimer: Timer?

    init(
        nameHint: String?,
        savedUUIDFilename: String,
        recordingPrefix: String,
        logTag: String,
        resetSessionOnConnect: Bool
    ) {
        self.nameHint = nameHint
        self.savedUUIDPath = URL(
            fileURLWithPath: Self.appSupportDirectory
        ).appendingPathComponent(savedUUIDFilename).path
        self.recordingPrefix = recordingPrefix
        self.logTag = logTag
        self.resetSessionOnConnect = resetSessionOnConnect
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    func start() {
        isStarted = true
        isSystemSleeping = false
        registerSleepObservers()
        if central.state == .poweredOn {
            tryDirectConnect()
        } else {
            print("[\(logTag)] 等待蓝牙就绪…")
        }
    }

    func stop() {
        isStarted = false
        isSystemSleeping = false
        removeSleepObservers()
        cancelPendingReconnectWork()
        closeTimeoutWorkItem?.cancel()
        closeTimeoutWorkItem = nil
        stopKeepAliveTimer()
        if central.state == .poweredOn {
            central.stopScan()
        }
        if isStreaming {
            if let close = try? protocolHandler.micCloseCommand(streamID: streamID) {
                writeCommand(close)
                print("[\(logTag)] TX micClose before shutdown")
            }
            finishAudioStreamLocally(reason: 0xFD)
        }
        if let peripheral {
            central.cancelPeripheralConnection(peripheral)
        }
        resetPeripheralState()
    }

    func setRecordingEnabled(_ enabled: Bool) {
        AppStorage.recordingEnabled = enabled
        if enabled, isStreaming, wavRecorder == nil {
            wavRecorder = WavRecorder.createNext(prefix: recordingPrefix)
        } else if !enabled, let recorder = wavRecorder {
            recorder.close()
            wavRecorder = nil
        }
    }

    @discardableResult
    func openMicrophone(
        bypassDebounce: Bool = false
    ) -> RemoteMicrophoneOpenResult {
        guard !isStreaming else { return .alreadyStreaming }
        guard peripheral != nil, commandChar != nil else {
            print("[\(logTag)] micOpen waiting for writable characteristic")
            return .retryAfter(0.15)
        }
        let now = Date()
        let elapsed = now.timeIntervalSince(lastMicOpenAt)
        guard bypassDebounce || elapsed >= 0.35 else {
            print("[\(logTag)] micOpen duplicate suppressed")
            return .retryAfter(max(0.01, 0.35 - elapsed))
        }
        do {
            protocolHandler.prepareForAudioStream()
            pendingAudioSyncCount = 0
            guard writeCommand(try protocolHandler.micOpenCommand()) else {
                return .retryAfter(0.15)
            }
            lastMicOpenAt = now
            print("[\(logTag)] TX micOpen requested by gesture")
            return .sent
        } catch {
            print(
                "[\(logTag)] micOpen gesture error: " +
                error.localizedDescription
            )
            return .failed(error.localizedDescription)
        }
    }

    func closeMicrophone(force: Bool = false) {
        // `isStreaming` is driven by the remote's AUDIO_START/AUDIO_STOP
        // notifications. A lost stop packet must not make the close action
        // a no-op: the remote can still be sending frames and keep-alives.
        guard force || isStreaming else {
            print("[\(logTag)] micClose ignored; local stream already idle")
            return
        }
        if !isStreaming {
            // Keep the UI and AudioPipe honest even when the peripheral's
            // start/stop notifications were lost and only a forced reset is
            // available.
            onLevel?(-120, 0)
        }
        // Stop extending the session as soon as the user finishes a gesture.
        // X6 does not reliably stop ATVV by itself; leaving keep-alive active
        // saturates its BLE link and delays/drops ordinary HID keyboard data.
        stopKeepAliveTimer()
        do {
            writeCommand(
                try protocolHandler.micCloseCommand(streamID: streamID)
            )
            print("[\(logTag)] TX micClose requested by gesture")
            closeTimeoutWorkItem?.cancel()
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, self.isStreaming else { return }
                print("[\(self.logTag)] AUDIO_STOP timeout; forcing local cleanup")
                self.finishAudioStreamLocally(reason: 0xFE)
            }
            closeTimeoutWorkItem = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: timeout)
        } catch {
            print(
                "[\(logTag)] micClose gesture error: " +
                error.localizedDescription
            )
        }
    }

    func clearRecordings() {
        if let recorder = wavRecorder {
            recorder.close()
            wavRecorder = nil
        }
        AppStorage.clearFiles(in: AppStorage.recordingsDirectory)
    }

    // MARK: - Connection & scanning

    /// If we have a saved UUID from a previous scan, ask CoreBluetooth for
    /// the peripheral directly. This works even when the device is HID-paired
    /// (advertisement scan returns nothing in that case).
    func tryDirectConnect() {
        guard isStarted, !isSystemSleeping, central.state == .poweredOn else {
            return
        }
        // Prefer the currently connected physical device over a persisted
        // UUID. This makes same-model replacement remotes work without
        // manually deleting x6-uuid.txt from the previous unit.
        let connected = central.retrieveConnectedPeripherals(
            withServices: [Self.serviceUUID]
        )
        if let candidate = connected.first(where: matches) {
            print(
                "[\(logTag)] ATVV 已连接设备直接 connect: " +
                "\(candidate.name ?? "(no name)") \(candidate.identifier)"
            )
            connect(to: candidate)
            return
        }

        if let uuidString = try? String(
            contentsOfFile: savedUUIDPath,
            encoding: .utf8
        ),
            let uuid = UUID(
                uuidString: uuidString.trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
            )
        {
            let known = central.retrievePeripherals(withIdentifiers: [uuid])
            if let candidate = known.first, matches(candidate) {
                print("[\(logTag)] 已存 UUID 直接 connect: \(candidate.identifier)")
                connect(to: candidate, allowTimeoutFallback: true)
                return
            }
        }

        print("[\(logTag)] 无已存 UUID/ATVV 连接，转扫描")
        beginScan()
    }

    func beginScan() {
        guard isStarted, !isSystemSleeping, central.state == .poweredOn else {
            return
        }
        print("[\(logTag)] 扫描中（按名字 \(nameHint ?? "?") + ATVV service 过滤）")
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        startConnectedPeripheralPoll()
    }

    private func startConnectedPeripheralPoll() {
        stopConnectedPeripheralPoll()
        connectedPeripheralPoll = Timer.scheduledTimer(
            withTimeInterval: 3.0,
            repeats: true
        ) { [weak self] _ in
            guard let self,
                  self.isStarted,
                  !self.isSystemSleeping,
                  self.central.state == .poweredOn,
                  self.connectedPeripheralID == nil,
                  self.peripheral == nil
            else { return }
            let connected = self.central.retrieveConnectedPeripherals(
                withServices: [Self.serviceUUID]
            )
            guard let candidate = connected.first(where: self.matches) else {
                return
            }
            print(
                "[\(self.logTag)] 扫描期间发现系统已连接设备，直接 connect: " +
                "\(candidate.identifier)"
            )
            self.connect(to: candidate)
        }
    }

    func stopConnectedPeripheralPoll() {
        connectedPeripheralPoll?.invalidate()
        connectedPeripheralPoll = nil
    }

    func saveUUID(_ id: UUID) {
        let url = URL(fileURLWithPath: savedUUIDPath)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? id.uuidString.write(to: url, atomically: true, encoding: .utf8)
        print("[\(logTag)] 已保存 UUID: \(id.uuidString)")
    }

    func connect(
        to p: CBPeripheral,
        allowTimeoutFallback: Bool = false
    ) {
        guard isStarted, !isSystemSleeping, matches(p) else { return }
        connectTimeout?.cancel()
        connectTimeout = nil
        wakeReconnectWorkItem?.cancel()
        wakeReconnectWorkItem = nil
        disconnectReconnectWorkItem?.cancel()
        disconnectReconnectWorkItem = nil
        stopConnectedPeripheralPoll()

        peripheral = p
        connectedPeripheralID = nil
        p.delegate = self
        central.stopScan()
        central.connect(p, options: nil)
        saveUUID(p.identifier)
        print("[\(logTag)] 连接 \(p.name ?? "(no name)") (\(p.identifier))…")

        guard allowTimeoutFallback else { return }
        let id = p.identifier
        let work = DispatchWorkItem { [weak self, weak p] in
            guard let self,
                  self.isStarted,
                  !self.isSystemSleeping,
                  self.connectedPeripheralID != id
            else { return }
            print("[\(self.logTag)] 已存 UUID 连接超时，改为扫描新设备")
            if let p {
                self.central.cancelPeripheralConnection(p)
            }
            if self.peripheral?.identifier == id {
                self.peripheral = nil
            }
            self.beginScan()
        }
        connectTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: work)
    }

    func matches(_ candidate: CBPeripheral) -> Bool {
        guard let nameHint else { return true }
        return candidate.name?.localizedCaseInsensitiveContains(nameHint)
            == true
    }

    @discardableResult
    func writeCommand(_ data: Data) -> Bool {
        guard let p = peripheral, let c = commandChar else { return false }
        if c.properties.contains(.write) {
            p.writeValue(data, for: c, type: .withResponse)
            return true
        } else if c.properties.contains(.writeWithoutResponse) {
            p.writeValue(data, for: c, type: .withoutResponse)
            return true
        } else {
            print("[\(logTag)] command characteristic is not writable")
            return false
        }
    }

    private func sendKeepAlive() {
        guard isStreaming, let s = protocolHandler.codec else { return }
        do {
            let cmd = try protocolHandler.keepAliveCommand(streamID: streamID)
            writeCommand(cmd)
        } catch {
            print("[\(logTag)] keep-alive error: \(error.localizedDescription)")
        }
        _ = s
    }

    func startKeepAliveTimer() {
        stopKeepAliveTimer()
        keepAliveTimer = Timer.scheduledTimer(
            withTimeInterval: 4.0,
            repeats: true
        ) { [weak self] _ in
            self?.sendKeepAlive()
        }
    }

    func stopKeepAliveTimer() {
        keepAliveTimer?.invalidate()
        keepAliveTimer = nil
    }

    func notifyStreaming(_ on: Bool) {
        let sr = (protocolHandler.codec == .adpcm16k) ? 16_000 : 8_000
        onStreamingChanged?(on, sr)
    }

    /// Completes the local side of an ATVV stream even when the peripheral
    /// drops the matching AUDIO_STOP notification. This is deliberately
    /// idempotent so an eventual late AUDIO_STOP is harmless.
    func finishAudioStreamLocally(reason: UInt8) {
        closeTimeoutWorkItem?.cancel()
        closeTimeoutWorkItem = nil
        let wasStreaming = isStreaming
        isStreaming = false
        protocolHandler.endAudioStream()
        stopKeepAliveTimer()
        if wasStreaming {
            notifyStreaming(false)
            onAudioStopped?(reason)
        }
        levelSumSq = 0
        levelCount = 0
        levelPeak = 0
        onLevel?(-120, 0)
        diagFrameCount = 0
        if let w = wavRecorder {
            w.close()
            print("[WAV] closed \(w.filename)")
            wavRecorder = nil
        }
        let streamRMS = streamSampleCount > 0
            ? sqrt(Double(streamSumSquares) / Double(streamSampleCount))
            : 0
        let streamDB = streamRMS > 0
            ? 20.0 * log10(streamRMS / 32768.0)
            : -120
        print(
            "[\(logTag)] AUDIO_SUMMARY streamID=\(streamID) " +
            "frames=\(streamFrameCount) samples=\(streamSampleCount) " +
            "peak=\(streamPeak) rms=\(Int(streamRMS.rounded())) " +
            "db=\(Int(streamDB.rounded())) " +
            "clipped=\(streamClippedSampleCount) syncs=\(streamAudioSyncCount)"
        )
        print("[\(logTag)] AUDIO_STOP reason=0x\(String(reason, radix: 16))")
    }
}
