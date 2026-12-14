import AppKit
import CoreBluetooth
import Foundation

extension BLEBridge {
    // MARK: - Sleep / wake lifecycle

    func registerSleepObservers() {
        guard sleepObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        let sleepObserver = center.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleSystemWillSleep()
        }
        // didWakeNotification fires on FullWake only, avoiding DarkWake reconnects.
        let wakeObserver = center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleSystemDidWake()
        }
        sleepObservers = [sleepObserver, wakeObserver]
    }

    func removeSleepObservers() {
        guard !sleepObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        sleepObservers.forEach(center.removeObserver)
        sleepObservers.removeAll()
    }

    private func handleSystemWillSleep() {
        guard isStarted, !isSystemSleeping else { return }
        isSystemSleeping = true
        print("[\(logTag)] 系统即将休眠，暂停蓝牙扫描与重连")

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
            }
            finishAudioStreamLocally(reason: 0xFD)
        }

        let wasConnected = connectedPeripheralID != nil
        if let peripheral {
            central.cancelPeripheralConnection(peripheral)
        }
        resetPeripheralState()
        if wasConnected {
            onConnectionChanged?(false)
        }
    }

    private func handleSystemDidWake() {
        guard isStarted, isSystemSleeping else { return }
        isSystemSleeping = false
        print("[\(logTag)] 系统已唤醒，准备恢复蓝牙连接")

        wakeReconnectWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.isStarted,
                  !self.isSystemSleeping,
                  self.central.state == .poweredOn,
                  self.connectedPeripheralID == nil,
                  self.peripheral == nil
            else { return }
            self.wakeReconnectWorkItem = nil
            self.tryDirectConnect()
        }
        wakeReconnectWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    func cancelPendingReconnectWork() {
        connectTimeout?.cancel()
        connectTimeout = nil
        wakeReconnectWorkItem?.cancel()
        wakeReconnectWorkItem = nil
        disconnectReconnectWorkItem?.cancel()
        disconnectReconnectWorkItem = nil
        stopConnectedPeripheralPoll()
    }

    func resetPeripheralState() {
        peripheral = nil
        connectedPeripheralID = nil
        audioChar = nil
        commandChar = nil
        controlChar = nil
        atvvCharsComplete = false
    }
}
