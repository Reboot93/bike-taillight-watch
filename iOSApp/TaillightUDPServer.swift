import Foundation
#if os(iOS)
import Network

enum UDPServerStatus: Equatable {
    case stopped
    case starting
    case waitingForTaillight
    case receiving
    case error

    var isConnected: Bool {
        self == .receiving
    }

    var label: String {
        switch self {
        case .stopped: return "UDP 未启动"
        case .starting: return "启动监听中..."
        case .waitingForTaillight: return "等待尾灯连热点"
        case .receiving: return "WiFi 已连接"
        case .error: return "UDP 监听异常"
        }
    }
}

final class TaillightUDPServer {
    private(set) var status: UDPServerStatus = .stopped {
        didSet {
            if status != oldValue {
                onStatusChange?(status)
            }
        }
    }
    private(set) var rxHz: Int = 0 {
        didSet {
            if rxHz != oldValue {
                onRxHzChange?(rxHz)
            }
        }
    }
    private(set) var sourceIP: String? {
        didSet {
            if sourceIP != oldValue {
                onSourceIPChange?(sourceIP)
            }
        }
    }
    private(set) var lastError: String? {
        didSet {
            if lastError != oldValue {
                onErrorChange?(lastError)
            }
        }
    }

    var onPacket: ((TelemetryPacket, Data, String?) -> Void)?
    var onStatusChange: ((UDPServerStatus) -> Void)?
    var onRxHzChange: ((Int) -> Void)?
    var onSourceIPChange: ((String?) -> Void)?
    var onErrorChange: ((String?) -> Void)?

    private var listener: NWListener?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var shouldRun = false
    private var listenPort: UInt16 = 45678

    private var rxInWindow = 0
    private var lastPacketUptime: TimeInterval = 0
    private var rateTimer: Timer?
    private var watchdogTimer: Timer?
    private var restartWorkItem: DispatchWorkItem?

    deinit {
        stop()
    }

    func start(port: Int) {
        let clamped = UInt16(clamping: max(1024, min(65535, port)))
        listenPort = clamped
        shouldRun = true
        lastError = nil
        sourceIP = nil
        rxHz = 0
        rxInWindow = 0
        lastPacketUptime = 0
        restartWorkItem?.cancel()
        restartWorkItem = nil

        stopListenerOnly()
        startRateAndWatchdogTimers()
        startListener()
    }

    func stop() {
        shouldRun = false
        restartWorkItem?.cancel()
        restartWorkItem = nil
        rateTimer?.invalidate()
        rateTimer = nil
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        stopListenerOnly()
        rxInWindow = 0
        rxHz = 0
        sourceIP = nil
        lastError = nil
        status = .stopped
    }

    private func stopListenerOnly() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil

        for conn in activeConnections.values {
            conn.stateUpdateHandler = nil
            conn.cancel()
        }
        activeConnections.removeAll()
    }

    private func startRateAndWatchdogTimers() {
        rateTimer?.invalidate()
        rateTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.rxHz = self.rxInWindow
            self.rxInWindow = 0
        }

        watchdogTimer?.invalidate()
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self = self, self.shouldRun else { return }
            if self.status == .receiving {
                let age = ProcessInfo.processInfo.systemUptime - self.lastPacketUptime
                if age > 2.5 {
                    self.rxHz = 0
                    self.status = .waitingForTaillight
                    self.lastError = "超过 2.5s 未收到尾灯 UDP 推送，请确认热点已开启"
                }
            }
        }
    }

    private func startListener() {
        guard shouldRun, let nwPort = NWEndpoint.Port(rawValue: listenPort) else {
            status = .error
            lastError = "无效 UDP 端口: \(listenPort)"
            return
        }

        status = .starting

        // 不限制 requiredInterfaceType，确保个人热点 bridge100 与普通 Wi-Fi 均可收包
        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true

        do {
            let l = try NWListener(using: params, on: nwPort)
            listener = l

            l.stateUpdateHandler = { [weak self, weak l] state in
                guard let self = self, let l = l, self.listener === l, self.shouldRun else { return }
                switch state {
                case .ready:
                    self.lastError = nil
                    if self.status != .receiving {
                        self.status = .waitingForTaillight
                    }
                case .waiting(let err):
                    self.status = .waitingForTaillight
                    self.lastError = "等待网络就绪: \(err.localizedDescription)"
                case .failed(let err):
                    self.status = .error
                    self.lastError = self.formatNetworkError(err)
                    self.scheduleRestart()
                case .cancelled:
                    break
                default:
                    break
                }
            }

            l.newConnectionHandler = { [weak self] conn in
                self?.acceptConnection(conn)
            }

            l.start(queue: .main)
        } catch {
            status = .error
            lastError = "UDP 监听启动失败: \(error.localizedDescription)"
            scheduleRestart()
        }
    }

    private func scheduleRestart() {
        guard shouldRun else { return }
        stopListenerOnly()
        restartWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.shouldRun else { return }
            self.startListener()
        }
        restartWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private func acceptConnection(_ conn: NWConnection) {
        if activeConnections.count >= 8 {
            // 释放最早的空闲连接，避免多端口探测堆积
            if let firstKey = activeConnections.keys.first,
               let old = activeConnections.removeValue(forKey: firstKey) {
                old.stateUpdateHandler = nil
                old.cancel()
            }
        }

        let id = ObjectIdentifier(conn)
        activeConnections[id] = conn

        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self = self, let conn = conn else { return }
            switch state {
            case .failed, .cancelled:
                self.activeConnections.removeValue(forKey: ObjectIdentifier(conn))
            default:
                break
            }
        }

        conn.start(queue: .main)
        receiveNextDatagram(on: conn)
    }

    private func receiveNextDatagram(on conn: NWConnection) {
        conn.receiveMessage { [weak self, weak conn] data, _, _, error in
            guard let self = self, let conn = conn, self.shouldRun else { return }
            guard self.activeConnections[ObjectIdentifier(conn)] != nil else { return }

            if let data = data, !data.isEmpty {
                let peerIP = self.extractIP(from: conn.endpoint)
                self.processDatagram(data, peerIP: peerIP)
            }

            if error != nil {
                conn.cancel()
                self.activeConnections.removeValue(forKey: ObjectIdentifier(conn))
                return
            }

            self.receiveNextDatagram(on: conn)
        }
    }

    private func extractIP(from endpoint: NWEndpoint) -> String? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        let raw = "\(host)"
        if let pct = raw.firstIndex(of: "%") {
            return String(raw[..<pct])
        }
        return raw
    }

    private func processDatagram(_ data: Data, peerIP: String?) {
        let bytes = [UInt8](data)
        var idx = 0
        while idx + 23 <= bytes.count {
            if bytes[idx] != 0xAA || bytes[idx + 1] != 0x55 {
                idx += 1
                continue
            }

            var csum: UInt8 = 0
            for i in (idx + 2)..<(idx + 22) {
                csum ^= bytes[i]
            }
            guard csum == bytes[idx + 22] else {
                idx += 1
                continue
            }

            let payload20 = Data(bytes[(idx + 2)..<(idx + 22)])
            idx += 23

            if let pkt = TelemetryPacket(data: payload20) {
                rxInWindow += 1
                lastPacketUptime = ProcessInfo.processInfo.systemUptime
                if let ip = peerIP, !ip.isEmpty {
                    sourceIP = ip
                }
                lastError = nil
                if status != .receiving {
                    status = .receiving
                }
                onPacket?(pkt, payload20, peerIP)
            }
        }
    }

    private func formatNetworkError(_ error: NWError) -> String {
        let desc = error.localizedDescription
        if desc.localizedCaseInsensitiveContains("Policy")
            || desc.localizedCaseInsensitiveContains("denied")
            || desc.localizedCaseInsensitiveContains("-65555") {
            return "本地网络权限未开启，请到 设置→隐私与安全性→本地网络 开启 TailLight"
        }
        return "UDP 监听错误: \(desc)"
    }
}
#endif
