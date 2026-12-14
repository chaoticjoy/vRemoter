import AVFoundation
import CoreAudio
import CoreMedia
import Foundation

extension AudioPipe: AVCaptureAudioDataOutputSampleBufferDelegate {
    // MARK: - Built-in microphone capture (on demand)

    func requestMicPermissionIfNeeded() {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined else {
            return
        }
        print("[AUDIO] 请求 MacBook 麦克风权限…")
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            DispatchQueue.main.async {
                guard let self else { return }
                if granted {
                    if self.shouldRunMacCapture {
                        self.startBuiltInMicCaptureIfNeeded()
                    }
                } else {
                    print("[AUDIO] ⚠️ MacBook 麦克风权限被拒绝")
                }
            }
        }
    }

    func requestBuiltInMicAccessAndStartIfNeeded() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            startBuiltInMicCaptureIfNeeded()
        case .notDetermined:
            requestMicPermissionIfNeeded()
        default:
            print("[AUDIO] ⚠️ 没有 MacBook 麦克风权限；当前只能收到 X6 音频")
        }
    }

    func stopBuiltInMicCapture() {
        captureQueue.async { [weak self] in
            guard let self,
                  !self.shouldRunMacCapture,
                  self.captureSession.isRunning
            else { return }
            self.captureSession.stopRunning()
            print("[AUDIO] MacBook 麦克风采集已暂停")
        }
    }

    private func startBuiltInMicCaptureIfNeeded() {
        captureQueue.async { [weak self] in
            guard let self, self.shouldRunMacCapture else { return }
            if !self.captureConfigured {
                self.configureCaptureSessionOnQueue()
            }
            guard self.captureConfigured,
                  self.shouldRunMacCapture,
                  !self.captureSession.isRunning
            else { return }
            self.captureSession.startRunning()
            print("[AUDIO] MacBook 麦克风采集已启动: running=\(self.captureSession.isRunning)")
        }
    }

    private func configureCaptureSessionOnQueue() {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInMicrophone],
            mediaType: .audio,
            position: .unspecified
        )
        let device = discovery.devices.first {
            $0.uniqueID == "BuiltInMicrophoneDevice"
        } ?? discovery.devices.first {
            $0.localizedName.localizedCaseInsensitiveContains("MacBook")
        }
        guard let device else {
            print("[AUDIO] ⚠️ 找不到 MacBook 内置麦克风")
            return
        }

        do {
            let input = try AVCaptureDeviceInput(device: device)
            let output = AVCaptureAudioDataOutput()
            output.audioSettings = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: false,
                AVNumberOfChannelsKey: 1,
            ]
            output.setSampleBufferDelegate(self, queue: captureQueue)

            captureSession.beginConfiguration()
            guard captureSession.canAddInput(input),
                  captureSession.canAddOutput(output)
            else {
                captureSession.commitConfiguration()
                print("[AUDIO] ⚠️ 无法建立 MacBook 麦克风采集会话")
                return
            }
            captureSession.addInput(input)
            captureSession.addOutput(output)
            captureSession.commitConfiguration()
            captureConfigured = true
            print("[AUDIO] MacBook 麦克风采集会话已就绪: \(device.localizedName)")
        } catch {
            print("[AUDIO] ⚠️ MacBook 麦克风采集配置失败: \(error.localizedDescription)")
        }
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard shouldRunMacCapture,
              let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let streamDescription = CMAudioFormatDescriptionGetStreamBasicDescription(
                formatDescription
              ),
              streamDescription.pointee.mFormatID == kAudioFormatLinearPCM,
              streamDescription.pointee.mBitsPerChannel == 32,
              streamDescription.pointee.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer)
        else { return }

        let byteCount = CMBlockBufferGetDataLength(blockBuffer)
        guard byteCount >= MemoryLayout<Float>.size else { return }
        var data = Data(count: byteCount)
        let copyStatus = data.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(
                blockBuffer,
                atOffset: 0,
                dataLength: byteCount,
                destination: bytes.baseAddress!
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return }

        let channels = max(1, Int(streamDescription.pointee.mChannelsPerFrame))
        let floats: [Float] = data.withUnsafeBytes { rawBuffer in
            let values = rawBuffer.bindMemory(to: Float.self)
            if channels == 1 {
                return Array(values)
            }
            let frameCount = values.count / channels
            return (0..<frameCount).map { frame in
                var sum: Float = 0
                for channel in 0..<channels {
                    sum += values[frame * channels + channel]
                }
                return sum / Float(channels)
            }
        }

        if Date().timeIntervalSince(macLevelAt) >= 0.1 {
            let sumSquares = floats.reduce(0.0) { $0 + Double($1 * $1) }
            let rms = floats.isEmpty ? 0 : sqrt(sumSquares / Double(floats.count))
            let db = rms > 0 ? 20.0 * log10(rms) : -120
            onMacLevel?(db)
            macLevelAt = Date()
        }

        scheduleMacSamples(floats, sampleRate: streamDescription.pointee.mSampleRate)
    }

    // MARK: - CoreAudio direct output (on demand)

    func prepareOutputDevice() {
        outputLock.lock()
        defer { outputLock.unlock() }
        _ = prepareOutputDeviceLocked()
    }

    func startOutputIfNeeded() {
        outputLock.lock()
        defer { outputLock.unlock() }

        if outputDeviceID == nil || outputIOProcID == nil {
            guard prepareOutputDeviceLocked() else { return }
        }
        guard !outputRunning,
              let deviceID = outputDeviceID,
              let ioProcID = outputIOProcID
        else { return }

        var startStatus = AudioDeviceStart(deviceID, ioProcID)
        if startStatus != noErr {
            // Rebind once in case coreaudiod restarted or device ID changed across sleep/wake.
            destroyOutputDeviceLocked()
            if prepareOutputDeviceLocked(),
               let reboundDevice = outputDeviceID,
               let reboundProc = outputIOProcID
            {
                startStatus = AudioDeviceStart(reboundDevice, reboundProc)
                if startStatus == noErr {
                    outputRunning = true
                    print("[AUDIO] vRemote IOProc 重连启动: id=\(reboundDevice)")
                    return
                }
            }
            print("[AUDIO] ⚠️ 启动 vRemote IOProc 失败: OSStatus=\(startStatus)")
            return
        }

        outputRunning = true
        print("[AUDIO] vRemote IOProc 已启动: id=\(deviceID)")
    }

    func stopOutputIfNeeded() {
        outputLock.lock()
        defer { outputLock.unlock() }

        guard outputRunning,
              let deviceID = outputDeviceID,
              let ioProcID = outputIOProcID
        else { return }

        let stopStatus = AudioDeviceStop(deviceID, ioProcID)
        outputRunning = false
        print("[AUDIO] vRemote IOProc 已暂停: status=\(stopStatus)")
    }

    func destroyOutputDevice() {
        outputLock.lock()
        defer { outputLock.unlock() }
        destroyOutputDeviceLocked()
    }

    private func prepareOutputDeviceLocked() -> Bool {
        if outputDeviceID != nil && outputIOProcID != nil {
            return true
        }
        guard let deviceID = Self.findOutputDevice(named: Self.targetDeviceName) else {
            print(
                "[AUDIO] ⚠️ 找不到 \(Self.targetDeviceName)，" +
                "请确认 vRemoteDriver.driver 已安装"
            )
            return false
        }

        var ioProcID: AudioDeviceIOProcID?
        let createStatus = AudioDeviceCreateIOProcIDWithBlock(
            &ioProcID,
            deviceID,
            nil
        ) { [weak self] _, _, _, outputData, _ in
            self?.render(outputData)
        }
        guard createStatus == noErr, let ioProcID else {
            print("[AUDIO] ⚠️ 创建 vRemote IOProc 失败: OSStatus=\(createStatus)")
            return false
        }

        outputDeviceID = deviceID
        outputIOProcID = ioProcID
        outputRunning = false
        print("[AUDIO] vRemote IOProc 已就绪（按需启动）: id=\(deviceID), 48000 Hz stereo")
        return true
    }

    private func destroyOutputDeviceLocked() {
        if let deviceID = outputDeviceID, let ioProcID = outputIOProcID {
            let stopStatus = outputRunning ? AudioDeviceStop(deviceID, ioProcID) : noErr
            let destroyStatus = AudioDeviceDestroyIOProcID(deviceID, ioProcID)
            print(
                "[AUDIO] vRemote IOProc 已释放: " +
                "stop=\(stopStatus), destroy=\(destroyStatus)"
            )
        }
        outputRunning = false
        outputIOProcID = nil
        outputDeviceID = nil
    }

    private func render(_ outputData: UnsafeMutablePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(outputData)
        guard let first = buffers.first else { return }
        let firstChannels = max(1, Int(first.mNumberChannels))
        let frameCount = Int(first.mDataByteSize) /
            MemoryLayout<Float>.size /
            firstChannels
        guard frameCount > 0 else { return }

        let (mixed, firstRemoteRenderDescription) = renderMix(frameCount: frameCount)
        if let firstRemoteRenderDescription {
            print(firstRemoteRenderDescription)
        }

        for buffer in buffers {
            guard let data = buffer.mData else { continue }
            let channelCount = max(1, Int(buffer.mNumberChannels))
            let writableFrames = min(
                frameCount,
                Int(buffer.mDataByteSize) /
                    MemoryLayout<Float>.size /
                    channelCount
            )
            let output = data.assumingMemoryBound(to: Float.self)
            for frame in 0..<writableFrames {
                for channel in 0..<channelCount {
                    output[frame * channelCount + channel] = mixed[frame]
                }
            }
        }
    }

    private static func findOutputDevice(named targetName: String) -> AudioDeviceID? {
        var propertySize: UInt32 = 0
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address, 0, nil, &propertySize
        ) == noErr else { return nil }

        let count = Int(propertySize) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address, 0, nil, &propertySize, &devices
        ) == noErr else { return nil }

        for id in devices where id != 0 {
            var nameRef: Unmanaged<CFString>?
            var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var nameAddress = AudioObjectPropertyAddress(
                mSelector: kAudioObjectPropertyName,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            guard AudioObjectGetPropertyData(
                id, &nameAddress, 0, nil, &nameSize, &nameRef
            ) == noErr else { continue }
            guard let name = nameRef?.takeRetainedValue() as String? else { continue }
            if name.caseInsensitiveCompare(targetName) == .orderedSame {
                return id
            }
        }
        return nil
    }
}
