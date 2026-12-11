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
    @AppStorage("wifiListenPort") var wifiListenPort: Int = 45678
    @AppStorage("watchPollIntervalMs") var watchPollIntervalMs: Int = WatchRelayProtocol.defaultPollIntervalMs
    @AppStorage("hapticOnBrake") var hapticOnBrake: Bool = true
    @AppStorage("hapticOnLaunch") var hapticOnLaunch: Bool = false

    @Published private(set) var connectionMode: ConnectionMode = .wifi
    @Published private(set) var isConnected: Bool = false
    @Published private(set) var statusLabel: String = "连接中..."
    @Published private(set) var signalLabel: String = "--"
    @Published private(set) var transportBadge: String = "WiFi"
    @Published private(set) var lastError: String? = nil

    @Published private(set) var tailLightSourceIP: String? = nil
    @Published private(set) var isWatchSupported: Bool = false
    @Published private(set) var isWatchPaired: Bool = false
    @Published private(set) var isWatchAppInstalled: Bool = false
    @Published private(set) var isWatchReachable: Bool = false
    @Published private(set) var isWatchRecentlyPolling: Bool = false
    @Published private(set) var isWatchBLERelayConnected: Bool = false
    @Published private(set) var bleRelayStatusNote: String = "未开启"
    @Published private(set) var relayPhoneRxHz: Int = 0
    @Published private(set) var relayAgeMs: Int = 0

    @Published private(set) var packet: TelemetryPacket = .empty
    @Published private(set) var packetRateHz: Int = 0
    @Published private(set) var brakeCount: Int = 0
    @Published private(set) var launchCount: Int = 0
    @Published private(set) var peakBrakeG: Double = 0.0
    @Published private(set) var lastPacketDate: Date?

    #if os(iOS)
    let logRecorder = TelemetryLogRecorder()
    private let udpServer = TaillightUDPServer()
    private let bleRelayServer = PhoneBLERelayServer()
    #else
    private let bleRelayClient = WatchBLERelayClient()
    #endif
    private let relayManager = WatchPhoneRelayManager()
    private let bleManager = TaillightBLEManager()

    private var packetsInWindow = 0
    private var rateTimer: Timer?
    private var lastBrakeSeq: UInt8?
    private var lastLaunchSeq: UInt8?
    private var wasBrakingFlag = false
    private var wasLaunchingFlag = false
    private var lastBrakeHapticTime: TimeInterval = 0
    private var hasStarted = false

    init() {
        connectionMode = ConnectionMode(rawValue: connectionModeRaw) ?? .wifi
        watchPollIntervalMs = WatchRelayProtocol.clampPollIntervalMs(watchPollIntervalMs)
        bindManagers()
        rateTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.packetRateHz = self.packetsInWindow
            self.packetsInWindow = 0
            #if os(iOS)
            let polling = self.relayManager.isWatchRecentlyActive
            if self.isWatchRecentlyPolling != polling {
                self.isWatchRecentlyPolling = polling
            }
            #endif
        }
    }

    deinit {
        rateTimer?.invalidate()
        #if os(iOS)
        udpServer.stop()
        bleRelayServer.stop()
        #else
        bleRelayClient.stop()
        relayManager.stop()
        #endif
        bleManager.stop()
    }

    func startIfNeeded() {
        guard !hasStarted else { return }
        hasStarted = true
        #if os(iOS)
        relayManager.start(desiredPollIntervalMs: watchPollIntervalMs)
        #else
        relayManager.activateSyncOnly()
        #endif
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

    func updateWiFiListenPort(_ port: Int) {
        let clamped = max(1024, min(65535, port))
        wifiListenPort = clamped
        #if os(iOS)
        if connectionMode == .wifi {
            udpServer.start(port: clamped)
            syncConnectionStatus()
        }
        #endif
        PlatformFeedback.playClick()
    }

    func updateWatchPollInterval(_ ms: Int) {
        let clamped = WatchRelayProtocol.clampPollIntervalMs(ms)
        watchPollIntervalMs = clamped
        #if os(iOS)
        relayManager.syncPollIntervalMs(clamped)
        bleRelayServer.syncPollIntervalMs(clamped)
        #else
        relayManager.updatePollIntervalMs(clamped)
        #endif
        PlatformFeedback.playClick()
    }

    func resetStats() {
        brakeCount = 0
        launchCount = 0
        peakBrakeG = 0.0
        PlatformFeedback.playClick()
    }

    #if os(watchOS)
    func setWatchDimmed(_ dimmed: Bool) {
        bleRelayClient.setDimmed(dimmed)
    }

    func handleWatchDidBecomeActive() {
        if connectionMode == .wifi {
            bleRelayClient.kickRefresh()
        }
    }
    #endif

    private func bindManagers() {
        #if os(iOS)
        udpServer.onPacket = { [weak self] pkt, payload20, sourceIP in
            guard let self = self, self.connectionMode == .wifi else { return }
            self.tailLightSourceIP = sourceIP
            self.handleIncomingPacket(pkt, rawPayload20: payload20, fromUDPServer: true)
        }
        udpServer.onStatusChange = { [weak self] st in
            guard let self = self else { return }
            let listening = (st == .waitingForTaillight || st == .receiving)
            self.relayManager.updateServerState(isListening: listening, rxHz: self.udpServer.rxHz)
            self.bleRelayServer.updateServerState(isListening: listening, rxHz: self.udpServer.rxHz)
            self.syncConnectionStatus()
        }
        udpServer.onRxHzChange = { [weak self] hz in
            guard let self = self else { return }
            let listening = (self.udpServer.status == .waitingForTaillight || self.udpServer.status == .receiving)
            self.relayManager.updateServerState(isListening: listening, rxHz: hz)
            self.bleRelayServer.updateServerState(isListening: listening, rxHz: hz)
            self.syncConnectionStatus()
        }
        udpServer.onSourceIPChange = { [weak self] ip in
            self?.tailLightSourceIP = ip
        }
        udpServer.onErrorChange = { [weak self] err in
            guard let self = self, self.connectionMode == .wifi else { return }
            self.lastError = err
        }

        bleRelayServer.onStateChange = { [weak self] in
            guard let self = self else { return }
            self.isWatchBLERelayConnected = self.bleRelayServer.isWatchConnected
            self.bleRelayStatusNote = self.bleRelayServer.stateNote
        }

        relayManager.onWatchStateChange = { [weak self] in
            guard let self = self else { return }
            self.isWatchSupported = self.relayManager.isSupported
            self.isWatchPaired = self.relayManager.isWatchPaired
            self.isWatchAppInstalled = self.relayManager.isWatchAppInstalled
            self.isWatchReachable = self.relayManager.isWatchReachable
            self.isWatchRecentlyPolling = self.relayManager.isWatchRecentlyActive
        }
        #else
        bleRelayClient.onPacket = { [weak self] pkt in
            guard let self = self, self.connectionMode == .wifi else { return }
            self.handleIncomingPacket(pkt)
        }
        bleRelayClient.onStatusChange = { [weak self] _ in
            self?.syncConnectionStatus()
        }
        bleRelayClient.onMetadataChange = { [weak self] in
            guard let self = self else { return }
            self.relayPhoneRxHz = self.bleRelayClient.phoneRxHz
            self.relayAgeMs = self.bleRelayClient.ageMs
            self.syncConnectionStatus()
        }
        bleRelayClient.onErrorChange = { [weak self] err in
            guard let self = self, self.connectionMode == .wifi else { return }
            self.lastError = err
        }
        bleRelayClient.onPollIntervalSynced = { [weak self] ms in
            guard let self = self else { return }
            self.watchPollIntervalMs = ms
        }
        relayManager.onPollIntervalSynced = { [weak self] ms in
            guard let self = self else { return }
            self.watchPollIntervalMs = ms
        }
        #endif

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
            #if os(iOS)
            if forceReconnect || udpServer.status == .stopped {
                udpServer.start(port: wifiListenPort)
            }
            bleRelayServer.start(desiredPollIntervalMs: watchPollIntervalMs)
            #else
            if forceReconnect {
                bleRelayClient.start()
            }
            #endif
        case .ble:
            #if os(iOS)
            udpServer.stop()
            bleRelayServer.stop()
            relayManager.updateServerState(isListening: false, rxHz: 0)
            tailLightSourceIP = nil
            #else
            bleRelayClient.stop()
            #endif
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
        wasLaunchingFlag = false
    }

    private func syncConnectionStatus() {
        switch connectionMode {
        case .wifi:
            #if os(iOS)
            let st = udpServer.status
            isConnected = st.isConnected
            statusLabel = st.label
            transportBadge = "UDP"
            signalLabel = st.isConnected ? ":\(wifiListenPort)" : "--"
            if !isConnected {
                packetRateHz = 0
            }
            #else
            let st = bleRelayClient.status
            isConnected = st.isConnected
            statusLabel = st.label
            transportBadge = "中继"
            if st.isConnected {
                signalLabel = bleRelayClient.rssi != -99 ? "\(bleRelayClient.rssi)dB" : "\(bleRelayClient.ageMs)ms"
            } else {
                signalLabel = "--"
                packetRateHz = 0
            }
            #endif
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

    private func handleIncomingPacket(
        _ decoded: TelemetryPacket,
        rawPayload20: Data? = nil,
        fromUDPServer: Bool = false
    ) {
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

        let brakeEntered = !wasBrakingFlag && decoded.brakeActiveDisplay
        let brakeReleased = wasBrakingFlag && !decoded.brakeActiveDisplay
        if brakeEntered && !newBrakeTriggered {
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
        var newLaunchTriggered = false
        if let prevLaunch = lastLaunchSeq {
            let delta = Int((decoded.launchSeq &- prevLaunch) & 0x0F)
            if delta > 0 {
                launchCount += delta
                newLaunchTriggered = true
                if hapticOnLaunch {
                    PlatformFeedback.playLaunch()
                }
            }
        }
        lastLaunchSeq = decoded.launchSeq

        let launchEntered = !wasLaunchingFlag && decoded.isLaunching
        wasLaunchingFlag = decoded.isLaunching

        #if os(iOS)
        if fromUDPServer, let payload20 = rawPayload20 {
            let isUrgent = newBrakeTriggered || brakeReleased || newLaunchTriggered || launchEntered
            let listening = (udpServer.status == .waitingForTaillight || udpServer.status == .receiving)
            relayManager.updateTelemetry(
                payload20: payload20,
                packet: decoded,
                isListening: listening,
                rxHz: udpServer.rxHz,
                isUrgentEvent: isUrgent
            )
            bleRelayServer.updateTelemetry(
                payload20: payload20,
                packet: decoded,
                isListening: listening,
                rxHz: udpServer.rxHz,
                isUrgentEvent: isUrgent
            )
        }
        if logRecorder.isRecording {
            logRecorder.append(
                packet: decoded,
                transport: transportBadge,
                rxHz: packetRateHz
            )
        }
        #endif

        packet = decoded
    }
}
