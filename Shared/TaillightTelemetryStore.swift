import Foundation
import SwiftUI

enum ConnectionMode: String, CaseIterable, Identifiable {
    case wifi
    case ble

    var id: String { rawValue }

    var title: String {
        switch self {
        case .wifi: return "WiFi"
        case .ble: return "BLE"
        }
    }
}

final class TaillightTelemetryStore: ObservableObject {
    @AppStorage("connectionMode") var connectionModeRaw: String = ConnectionMode.wifi.rawValue
    @AppStorage("wifiHost") var wifiHost: String = "192.168.4.1"
    @AppStorage("hapticOnBrake") var hapticOnBrake: Bool = true
    @AppStorage("hapticOnLaunch") var hapticOnLaunch: Bool = false

    @Published private(set) var connectionMode: ConnectionMode = .wifi
    @Published private(set) var isConnected: Bool = false
    @Published private(set) var statusLabel: String = "连接中..."
    @Published private(set) var signalLabel: String = "--"
    @Published private(set) var transportBadge: String = "WiFi"
    @Published private(set) var lastError: String? = nil

    @Published private(set) var packet: TelemetryPacket = .empty
    @Published private(set) var packetRateHz: Int = 0
    @Published private(set) var brakeCount: Int = 0
    @Published private(set) var launchCount: Int = 0
    @Published private(set) var peakBrakeG: Double = 0.0
    @Published private(set) var lastPacketDate: Date?

    private let wifiManager = TaillightWiFiManager()
    private let bleManager = TaillightBLEManager()

    private var packetsInWindow = 0
    private var rateTimer: Timer?
    private var lastBrakeSeq: UInt8?
    private var lastLaunchSeq: UInt8?
    private var wasBrakingFlag = false
    private var lastBrakeHapticTime: TimeInterval = 0
    private var hasStarted = false

    init() {
        connectionMode = ConnectionMode(rawValue: connectionModeRaw) ?? .wifi
        bindManagers()
        rateTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.packetRateHz = self.packetsInWindow
            self.packetsInWindow = 0
        }
    }

    deinit {
        rateTimer?.invalidate()
        wifiManager.disconnect()
        bleManager.stop()
    }

    func startIfNeeded() {
        guard !hasStarted else { return }
        hasStarted = true
        applyMode(connectionMode, forceReconnect: true)
    }

    func setMode(_ mode: ConnectionMode) {
        connectionMode = mode
        connectionModeRaw = mode.rawValue
        applyMode(mode, forceReconnect: true)
        PlatformFeedback.playClick()
    }

    func reconnect() {
        applyMode(connectionMode, forceReconnect: true)
        PlatformFeedback.playClick()
    }

    func updateWiFiHost(_ newHost: String) {
        let cleaned = newHost.trimmingCharacters(in: .whitespacesAndNewlines)
        wifiHost = cleaned.isEmpty ? "192.168.4.1" : cleaned
        if connectionMode == .wifi {
            applyMode(.wifi, forceReconnect: true)
        }
    }

    func resetDefaultWiFiHost() {
        updateWiFiHost("192.168.4.1")
        PlatformFeedback.playClick()
    }

    func resetStats() {
        brakeCount = 0
        launchCount = 0
        peakBrakeG = 0.0
        PlatformFeedback.playClick()
    }

    private func bindManagers() {
        wifiManager.onPacket = { [weak self] pkt in
            guard let self = self, self.connectionMode == .wifi else { return }
            self.handleIncomingPacket(pkt)
        }
        wifiManager.onStatusChange = { [weak self] _ in
            self?.syncConnectionStatus()
        }
        wifiManager.onLatencyChange = { [weak self] _ in
            self?.syncConnectionStatus()
        }
        wifiManager.onErrorChange = { [weak self] err in
            guard let self = self, self.connectionMode == .wifi else { return }
            self.lastError = err
        }

        bleManager.onPacket = { [weak self] pkt in
            guard let self = self, self.connectionMode == .ble else { return }
            self.handleIncomingPacket(pkt)
        }
        bleManager.onStatusChange = { [weak self] _ in
            self?.syncConnectionStatus()
        }
        bleManager.onRSSIChange = { [weak self] _ in
            self?.syncConnectionStatus()
        }
    }

    private func applyMode(_ mode: ConnectionMode, forceReconnect: Bool) {
        resetEdgeTracking()
        packetRateHz = 0
        packetsInWindow = 0
        lastError = nil

        switch mode {
        case .wifi:
            bleManager.stop()
            if forceReconnect {
                wifiManager.connect(host: wifiHost)
            }
        case .ble:
            wifiManager.disconnect()
            if forceReconnect {
                bleManager.startScan(resetAutoReconnect: true)
            }
        }
        syncConnectionStatus()
    }

    private func resetEdgeTracking() {
        lastBrakeSeq = nil
        lastLaunchSeq = nil
        wasBrakingFlag = false
    }

    private func syncConnectionStatus() {
        switch connectionMode {
        case .wifi:
            let st = wifiManager.status
            isConnected = st.isConnected
            statusLabel = st.label
            transportBadge = (st == .polling) ? "WiFi·Poll" : "WiFi"
            signalLabel = st.isConnected ? "\(wifiManager.latencyMs)ms" : "--"
            if !isConnected {
                packetRateHz = 0
            }
        case .ble:
            let st = bleManager.status
            isConnected = (st == .connected)
            statusLabel = st.label
            transportBadge = "BLE"
            signalLabel = isConnected ? "\(bleManager.rssi)dB" : "--"
            if !isConnected {
                packetRateHz = 0
            }
        }
    }

    private func handleIncomingPacket(_ decoded: TelemetryPacket) {
        packetsInWindow += 1
        lastPacketDate = Date()

        if decoded.netDecelG > peakBrakeG {
            peakBrakeG = decoded.netDecelG
        }

        // 1. 刹车边沿计数与触觉震动 (4-bit 硬件防漏检计数)
        var newBrakeTriggered = false
        if let prevBrake = lastBrakeSeq {
            let delta = Int((decoded.brakeSeq &- prevBrake) & 0x0F)
            if delta > 0 {
                brakeCount += delta
                newBrakeTriggered = true
            }
        }
        lastBrakeSeq = decoded.brakeSeq

        if !wasBrakingFlag && decoded.brakeActiveDisplay && !newBrakeTriggered {
            newBrakeTriggered = true
        }
        wasBrakingFlag = decoded.brakeActiveDisplay

        if newBrakeTriggered && hapticOnBrake {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastBrakeHapticTime >= 0.35 {
                lastBrakeHapticTime = now
                PlatformFeedback.playBrake()
            }
        }

        // 2. 起步边沿计数与可选震动
        if let prevLaunch = lastLaunchSeq {
            let delta = Int((decoded.launchSeq &- prevLaunch) & 0x0F)
            if delta > 0 {
                launchCount += delta
                if hapticOnLaunch {
                    PlatformFeedback.playLaunch()
                }
            }
        }
        lastLaunchSeq = decoded.launchSeq

        packet = decoded
    }
}
