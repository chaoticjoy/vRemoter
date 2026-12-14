import CoreBluetooth
import Foundation

// MARK: - CBCentralManagerDelegate

extension BLEBridge: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard isStarted else { return }
        switch central.state {
        case .poweredOn:
            print("[\(logTag)] 蓝牙已就绪")
            guard !isSystemSleeping else {
                print("[\(logTag)] 系统休眠中，暂不触发蓝牙连接")
                return
            }
            if connectedPeripheralID == nil && peripheral == nil {
                tryDirectConnect()
            }
        case .poweredOff, .resetting:
            print("[\(logTag)] 蓝牙未开启或重置")
            let wasConnected = connectedPeripheralID != nil
            cancelPendingReconnectWork()
            stopKeepAliveTimer()
            finishAudioStreamLocally(reason: 0xFC)
            resetPeripheralState()
            if wasConnected {
                onConnectionChanged?(false)
            }
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        guard isStarted, !isSystemSleeping else { return }
        let n = peripheral.name ?? "(no name)"
        let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
        let hasATVV = services.contains(Self.serviceUUID)
        let short = services.map { String($0.uuidString.prefix(8)) }
        // Match the configured device name as well as the shared ATVV service;
        // multiple voice remotes can advertise the same service UUID.
        if matches(peripheral) {
            print("[\(logTag)] 候选: \(n) (\(peripheral.identifier)), services=\(short), rssi=\(RSSI)")
            connect(to: peripheral)
        }
        _ = hasATVV
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard isStarted, !isSystemSleeping else {
            central.cancelPeripheralConnection(peripheral)
            return
        }
        connectTimeout?.cancel()
        connectTimeout = nil
        connectedPeripheralID = peripheral.identifier
        hasResetSessionForConnection = false
        print("[\(logTag)] 已连接")
        onConnectionChanged?(true)
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        connectTimeout?.cancel()
        connectTimeout = nil
        if self.peripheral?.identifier == peripheral.identifier {
            resetPeripheralState()
        } else {
            connectedPeripheralID = nil
        }
        print("[\(logTag)] 连接失败: \(error?.localizedDescription ?? "unknown")")
        onConnectionChanged?(false)
        guard isStarted, !isSystemSleeping else { return }
        beginScan()
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        // A pending attempt cancelled by the connect timeout also lands here;
        // its timeout handler already started scanning.
        let wasConnected = connectedPeripheralID == peripheral.identifier
        connectTimeout?.cancel()
        connectTimeout = nil
        closeTimeoutWorkItem?.cancel()
        closeTimeoutWorkItem = nil
        if self.peripheral?.identifier == peripheral.identifier || wasConnected {
            resetPeripheralState()
        } else {
            connectedPeripheralID = nil
        }
        print("[\(logTag)] 断开: \(error?.localizedDescription ?? "ok")")
        onConnectionChanged?(false)
        finishAudioStreamLocally(reason: 0xFC)
        // Reconnect the way launch does: the remote usually comes back as a
        // system-connected HID device that no longer advertises.
        guard wasConnected, isStarted, !isSystemSleeping else { return }
        disconnectReconnectWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.isStarted,
                  !self.isSystemSleeping,
                  self.central.state == .poweredOn,
                  self.connectedPeripheralID == nil,
                  self.peripheral == nil
            else { return }
            self.disconnectReconnectWorkItem = nil
            self.tryDirectConnect()
        }
        disconnectReconnectWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }
}

// MARK: - CBPeripheralDelegate

extension BLEBridge: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let services = peripheral.services else {
            print("[\(logTag)] 服务发现失败: \(error?.localizedDescription ?? "?")")
            return
        }
        print("[\(logTag)] 发现 \(services.count) 个 service")
        for s in services {
            let tag = s.uuid == Self.serviceUUID ? " ←ATVV" : ""
            print("[\(logTag)]   svc \(s.uuid.uuidString.prefix(8))…\(tag)")
            // Discover ALL characteristics on every service so we can also
            // see HOGP (HID-over-GATT) button channels if they exist.
            peripheral.discoverCharacteristics(nil, for: s)
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        guard error == nil, let chars = service.characteristics else { return }
        for c in chars {
            let props = describeProperties(c.properties)
            let isATVV = service.uuid == Self.serviceUUID
            print("[\(logTag)]   char \(c.uuid.uuidString.prefix(8)) [\(props)]")
            switch c.uuid {
            case Self.audioUUID:
                audioChar = c
                peripheral.setNotifyValue(true, for: c)
                print("[\(logTag)]   → audio subscribed; isNotifying=\(c.isNotifying)")
                if isATVV { atvvCharsComplete = true }
            case Self.commandUUID:
                commandChar = c
                print("[\(logTag)]   → command stored")
                if c.properties.contains(.notify)
                    || c.properties.contains(.indicate)
                {
                    peripheral.setNotifyValue(true, for: c)
                    print(
                        "[\(logTag)]   → command response subscribed; " +
                        "isNotifying=\(c.isNotifying)"
                    )
                }
            case Self.controlUUID:
                controlChar = c
                peripheral.setNotifyValue(true, for: c)
                print("[\(logTag)]   → control subscribed; isNotifying=\(c.isNotifying)")
                if isATVV { atvvCharsComplete = true }
            default:
                // Auto-subscribe to any notify-capable characteristic on this
                // service — we may find button events on HOGP here.
                if c.properties.contains(.notify) || c.properties.contains(.indicate) {
                    peripheral.setNotifyValue(true, for: c)
                    print("[\(logTag)]   → auto-subscribed (notify); isNotifying=\(c.isNotifying)")
                }
            }
        }
        if atvvCharsComplete {
            // All three ATVV chars found: kick off capabilities handshake.
            writeCommand(protocolHandler.getCapabilitiesCommand)
            print("[\(logTag)] TX getCapabilities")
            atvvCharsComplete = false
        }
    }

    private func describeProperties(_ p: CBCharacteristicProperties) -> String {
        var parts: [String] = []
        if p.contains(.read) { parts.append("read") }
        if p.contains(.write) { parts.append("write") }
        if p.contains(.writeWithoutResponse) { parts.append("writeNoResp") }
        if p.contains(.notify) { parts.append("notify") }
        if p.contains(.indicate) { parts.append("indicate") }
        return parts.joined(separator: ",")
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let error {
            print("[\(logTag)] char update error: \(error.localizedDescription)")
            return
        }
        guard let data = characteristic.value else { return }
        let len = data.count
        switch characteristic.uuid {
        case Self.controlUUID:
            handleControl(data)
        case Self.commandUUID:
            // Some ATVV remotes, including X6, return capabilities on the
            // bidirectional command characteristic rather than control.
            handleControl(data)
        case Self.audioUUID:
            handleAudio(data)
        default:
            print("[\(logTag)] unexpected char update \(characteristic.uuid.uuidString.prefix(8)), \(len)B")
        }
    }

    private func handleControl(_ data: Data) {
        let ev = protocolHandler.parseControl(data)
        switch ev {
        case .startSearch:
            // If already streaming, or if START_SEARCH repeats immediately,
            // keep the current session instead of opening it twice.
            let now = Date()
            if isStreaming { return }
            if now.timeIntervalSince(lastStartSearchAt) < 0.5 { return }
            lastStartSearchAt = now
            openMicrophone()
            print("[\(logTag)] TX micOpen (debounced)")
        case .capabilities(let caps):
            do {
                try protocolHandler.acceptCapabilities(caps)
                print(
                    "[\(logTag)] caps ok v\(caps.version) " +
                    "codec=\(protocolHandler.codec!) " +
                    "interaction=0x\(String(format: "%02x", caps.interactionModel)) " +
                    "frame=\(caps.frameSize)"
                )
                resetStaleSessionIfNeeded()
            } catch {
                print("[\(logTag)] caps error: \(error.localizedDescription)")
            }
        case .audioStart(let reason, let codec, let sid):
            closeTimeoutWorkItem?.cancel()
            closeTimeoutWorkItem = nil
            protocolHandler.beginAudioStream(codec: codec)
            streamID = sid
            isStreaming = true
            notifyStreaming(true)
            onAudioStarted?(reason, codec.sampleRate)
            diagFrameCount = 0
            streamFrameCount = 0
            streamStartedAt = Date()
            streamSampleCount = 0
            streamPeak = 0
            streamSumSquares = 0
            streamClippedSampleCount = 0
            streamAudioSyncCount = pendingAudioSyncCount
            pendingAudioSyncCount = 0
            wavRecorder = AppStorage.recordingEnabled
                ? WavRecorder.createNext(prefix: recordingPrefix)
                : nil
            startKeepAliveTimer()
            print(
                "[\(logTag)] AUDIO_START reason=" +
                String(format: "0x%02x", reason) +
                " streamID=\(sid)"
            )
        case .audioStop(let reason):
            finishAudioStreamLocally(reason: reason)
        case .audioSync(let codec, let sequence, let pred, let stepIndex):
            protocolHandler.applyAudioSync(
                codec: codec,
                sequence: sequence,
                predictor: pred,
                stepIndex: stepIndex
            )
            if isStreaming {
                streamAudioSyncCount += 1
            } else {
                pendingAudioSyncCount += 1
            }
            print(
                "[\(logTag)] AUDIO_SYNC codec=\(codec) sequence=\(sequence) " +
                "predictor=\(pred) step=\(stepIndex) " +
                "phase=\(isStreaming ? "streaming" : "opening")"
            )
        case .micOpenError(let code):
            print("[\(logTag)] MIC_OPEN 错误: 0x\(String(format: "%04x", code))")
            onMicrophoneOpenFailed?(code)
        case .unknown(let d):
            // Capabilities-handshake uses 0x0B on the control char sometimes;
            // absorb instead of failing noisily.
            if data.first == 0x0B {
                if let caps = ATVVProtocol.parseCapabilities(data) {
                    do {
                        try protocolHandler.acceptCapabilities(caps)
                        print(
                            "[\(logTag)] caps (fallback) v\(caps.version) " +
                            "codec=\(protocolHandler.codec!) " +
                            "interaction=0x\(String(format: "%02x", caps.interactionModel)) " +
                            "frame=\(caps.frameSize)"
                        )
                        resetStaleSessionIfNeeded()
                    } catch {
                        print("[\(logTag)] caps fallback error: \(error.localizedDescription)")
                    }
                }
            }
            _ = d
        }
    }

    private func resetStaleSessionIfNeeded() {
        guard resetSessionOnConnect, !hasResetSessionForConnection else {
            return
        }
        hasResetSessionForConnection = true
        if let close = try? protocolHandler.micCloseCommand(streamID: 0) {
            writeCommand(close)
            print("[\(logTag)] TX micClose reset")
        }
    }

    private func handleAudio(_ data: Data) {
        guard isStreaming, let frame = protocolHandler.decodeAudio(data) else { return }
        if frame.samples.isEmpty { return }
        let framePeak = frame.samples.reduce(into: 0) {
            $0 = max($0, abs(Int($1)))
        }
        let frameSumSquares = frame.samples.reduce(into: Int64(0)) {
            $0 += Int64($1) * Int64($1)
        }
        streamFrameCount += 1
        if streamFrameCount == 1 {
            onFirstAudioFrame?()
        }
        streamSampleCount += frame.samples.count
        streamPeak = max(streamPeak, framePeak)
        streamSumSquares += frameSumSquares
        streamClippedSampleCount += frame.samples.reduce(into: 0) {
            if abs(Int($1)) >= 32_760 { $0 += 1 }
        }
        if streamFrameCount == 1 {
            let latency = Date().timeIntervalSince(streamStartedAt) * 1000
            print(
                "[\(logTag)] AUDIO_FRAMES count=1 " +
                "samples=\(streamSampleCount) recentPeak=\(framePeak) " +
                "firstFrameMs=\(Int(latency.rounded()))"
            )
        } else if streamFrameCount.isMultiple(of: 200) {
            print(
                "[\(logTag)] AUDIO_FRAMES count=\(streamFrameCount) " +
                "samples=\(streamSampleCount) recentPeak=\(framePeak)"
            )
        }

        // Diagnostic: dump first few raw bytes & first few decoded samples
        if Self.diagnosticsEnabled, diagFrameCount < 5 {
            let rawHex = data.prefix(16).map { String(format: "%02X", $0) }.joined(separator: " ")
            let samHex = frame.samples.prefix(8).map { String($0) }.joined(separator: ",")
            print("[AUDIO-DIAG] frame#\(diagFrameCount) raw[\(rawHex)] decoded[\(samHex)]")
            diagFrameCount += 1
        }

        // Optional developer-only recording. Production builds never create
        // a WAV because `recordingEnabled` is false.
        if let w = wavRecorder {
            w.appendSamples(frame.samples)
            w.appendRawBytes(data)
        }

        AudioPipe.shared.feed(samples: frame.samples)
        let needsLevel = onLevel != nil || Self.diagnosticsEnabled
        if needsLevel {
            levelSumSq += frame.samples.reduce(into: 0) {
                $0 += Int64($1) * Int64($1)
            }
            levelCount += frame.samples.count
            levelPeak = max(
                levelPeak,
                frame.samples.map { Int(abs(Int($0))) }.max() ?? 0
            )
        }
        if needsLevel, Date().timeIntervalSince(levelLogAt) >= 0.1 {
            let rms = levelCount > 0 ? sqrt(Double(levelSumSq) / Double(levelCount)) : 0
            let peak = levelPeak
            let db = rms > 0 ? 20.0 * log10(rms / 32768.0) : -120
            let bar = meterBar(level: db)
            if Self.diagnosticsEnabled {
                print(String(format: "[LVL] %@ ATVV rms=%.0f peak=%d  %.0f dBFS",
                             bar, rms, peak, db))
            }
            onLevel?(db, peak)
            levelSumSq = 0
            levelCount = 0
            levelPeak = 0
            levelLogAt = Date()
        }
    }

    private func meterBar(level: Double) -> String {
        let clamped = max(-60, min(0, level))
        let n = (clamped + 60) / 6
        return "[" + String(repeating: "▓", count: Int(n)) +
                     String(repeating: "░", count: 10 - Int(n)) + "]"
    }
}
