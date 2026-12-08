import Foundation

enum WiFiConnectionStatus: Equatable {
    case disconnected
    case connecting
    case streaming
    case polling
    case reconnecting

    var isConnected: Bool {
        self == .streaming || self == .polling
    }

    var label: String {
        switch self {
        case .disconnected: return "WiFi 已断开"
        case .connecting: return "WiFi 连接中..."
        case .streaming: return "WiFi 已连接"
        case .polling: return "WiFi 快推"
        case .reconnecting: return "WiFi 重连中..."
        }
    }
}

final class TaillightWiFiManager: NSObject {
    private(set) var status: WiFiConnectionStatus = .disconnected {
        didSet {
            if status != oldValue {
                onStatusChange?(status)
            }
        }
    }
    private(set) var latencyMs: Int = 0 {
        didSet {
            if latencyMs != oldValue {
                onLatencyChange?(latencyMs)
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

    var onPacket: ((TelemetryPacket) -> Void)?
    var onStatusChange: ((WiFiConnectionStatus) -> Void)?
    var onLatencyChange: ((Int) -> Void)?
    var onErrorChange: ((String?) -> Void)?

    private var session: URLSession!
    private var streamTask: URLSessionDataTask?
    private var pollTask: URLSessionDataTask?
    private var rxBuffer = Data()

    private var currentHost = "192.168.4.1"
    private var shouldRun = false
    private var isPollMode = false
    private var pollInFlight = false
    private var consecutivePollFailures = 0
    private var consecutiveReconnects = 0
    private var pollGeneration = 0

    private var lastPacketUptime: TimeInterval = 0
    private var streamWatchdogTimer: Timer?
    private var pollTimer: Timer?
    private var connectionWatchdogTimer: Timer?
    private var reconnectWorkItem: DispatchWorkItem?

    override init() {
        super.init()
        session = makeSession()
    }

    deinit {
        disconnect()
        session.invalidateAndCancel()
    }

    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.waitsForConnectivity = false
        // 允许系统评估多路径/伴生代理（iPhone 连无网 SoftAP 时蜂窝仍为默认路由，设为 false 易直接触发 -1009）
        config.allowsCellularAccess = true
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = true
        config.timeoutIntervalForRequest = 3.0
        config.httpMaximumConnectionsPerHost = 1
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }

    private func rebuildSession() {
        session.invalidateAndCancel()
        session = makeSession()
    }

    func connect(host: String) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        currentHost = trimmed.isEmpty ? "192.168.4.1" : trimmed
        shouldRun = true
        consecutiveReconnects = 0
        lastError = nil
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        stopActiveTransfers()
        startStreamAttempt()
        startConnectionWatchdog()
    }

    func disconnect() {
        shouldRun = false
        stopActiveTransfers()
        connectionWatchdogTimer?.invalidate()
        connectionWatchdogTimer = nil
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        status = .disconnected
        latencyMs = 0
        lastError = nil
    }

    private func stopActiveTransfers() {
        streamWatchdogTimer?.invalidate()
        streamWatchdogTimer = nil
        pollTimer?.invalidate()
        pollTimer = nil
        isPollMode = false
        consecutivePollFailures = 0
        pollGeneration &+= 1
        streamTask?.cancel()
        streamTask = nil
        pollTask?.cancel()
        pollTask = nil
        pollInFlight = false
        rxBuffer.removeAll(keepingCapacity: true)
    }

    private func makeURL(path: String) -> URL? {
        let base = currentHost.contains("://") ? currentHost : "http://\(currentHost)"
        return URL(string: "\(base)\(path)")
    }

    private func startStreamAttempt() {
        guard shouldRun, let url = makeURL(path: "/stream") else {
            status = .disconnected
            return
        }

        isPollMode = false
        consecutivePollFailures = 0
        rxBuffer.removeAll(keepingCapacity: true)
        status = .connecting
        lastPacketUptime = ProcessInfo.processInfo.systemUptime

        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 3.0

        let task = session.dataTask(with: req)
        streamTask = task
        task.resume()
    }

    private func startProxyFallbackWatchdog() {
        streamWatchdogTimer?.invalidate()
        streamWatchdogTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: false) { [weak self] _ in
            guard let self = self, self.shouldRun, !self.isPollMode else { return }
            // 若收到 HTTP 200 后 800ms 仍未收到首帧，自动切到 /telem Keep-Alive 轮询
            self.switchToPollMode()
        }
    }

    private func switchToPollMode() {
        guard shouldRun else { return }
        streamWatchdogTimer?.invalidate()
        streamWatchdogTimer = nil
        streamTask?.cancel()
        streamTask = nil
        rxBuffer.removeAll(keepingCapacity: true)

        isPollMode = true
        consecutivePollFailures = 0
        pollInFlight = false
        lastPacketUptime = ProcessInfo.processInfo.systemUptime

        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.10, repeats: true) { [weak self] _ in
            self?.sendPollRequest()
        }
        sendPollRequest()
    }

    private func sendPollRequest() {
        guard shouldRun, isPollMode, !pollInFlight, let url = makeURL(path: "/telem") else { return }
        pollInFlight = true
        let startUptime = ProcessInfo.processInfo.systemUptime

        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 2.5

        pollGeneration &+= 1
        let gen = pollGeneration
        let task = session.dataTask(with: req) { [weak self] data, response, error in
            guard let self = self, self.pollGeneration == gen else { return }
            self.pollInFlight = false
            guard self.shouldRun, self.isPollMode else { return }

            if let http = response as? HTTPURLResponse,
               http.statusCode == 200,
               error == nil,
               let data = data,
               let pkt = TelemetryPacket(data: data) {
                self.consecutivePollFailures = 0
                self.consecutiveReconnects = 0
                self.lastError = nil
                let rttMs = Int((ProcessInfo.processInfo.systemUptime - startUptime) * 1000.0)
                self.latencyMs = max(1, rttMs)
                self.lastPacketUptime = ProcessInfo.processInfo.systemUptime
                self.status = .polling
                self.onPacket?(pkt)
            } else {
                if let error = error as NSError?, error.code == NSURLErrorCancelled {
                    return
                }
                self.consecutivePollFailures += 1
                if let error = error as NSError? {
                    self.lastError = "WiFi(\(error.code)): \(error.localizedDescription)"
                } else if let http = response as? HTTPURLResponse {
                    self.lastError = "HTTP \(http.statusCode)"
                }
                if self.consecutivePollFailures >= 4 {
                    self.scheduleReconnect()
                }
            }
        }
        pollTask = task
        task.resume()
    }

    private func startConnectionWatchdog() {
        connectionWatchdogTimer?.invalidate()
        connectionWatchdogTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self = self, self.shouldRun else { return }
            let elapsed = ProcessInfo.processInfo.systemUptime - self.lastPacketUptime
            if elapsed > 3.5 && self.status != .reconnecting {
                if !self.isPollMode {
                    self.switchToPollMode()
                } else {
                    if self.lastError == nil {
                        self.lastError = "WiFi 超时，未收到遥测数据"
                    }
                    self.scheduleReconnect()
                }
            }
        }
    }

    private func scheduleReconnect() {
        guard shouldRun else { return }
        stopActiveTransfers()
        consecutiveReconnects += 1
        // 清理可能缓存了旧网络路径或权限拒绝状态的 URLSession
        if consecutiveReconnects >= 2 {
            rebuildSession()
        }
        status = .reconnecting
        reconnectWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.shouldRun else { return }
            self.startStreamAttempt()
        }
        reconnectWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    private func parseStreamBuffer() {
        // 定长 23 Bytes: [0xAA, 0x55] + 20B payload + 1B XOR checksum
        while rxBuffer.count >= 23 {
            if rxBuffer[0] != 0xAA || rxBuffer[1] != 0x55 {
                rxBuffer.removeFirst(1)
                continue
            }

            var csum: UInt8 = 0
            for i in 2..<22 {
                csum ^= rxBuffer[i]
            }
            if csum != rxBuffer[22] {
                rxBuffer.removeFirst(1)
                continue
            }

            let payload = Data(rxBuffer[2..<22])
            rxBuffer.removeFirst(23)

            if let pkt = TelemetryPacket(data: payload) {
                streamWatchdogTimer?.invalidate()
                streamWatchdogTimer = nil
                consecutiveReconnects = 0
                lastError = nil
                lastPacketUptime = ProcessInfo.processInfo.systemUptime
                if status != .streaming {
                    status = .streaming
                }
                onPacket?(pkt)
            }
        }
    }
}

// MARK: - URLSessionDataDelegate
extension TaillightWiFiManager: URLSessionDataDelegate {
    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard dataTask === streamTask else {
            completionHandler(.allow)
            return
        }
        if let http = response as? HTTPURLResponse, http.statusCode == 200 {
            let rttMs = Int((ProcessInfo.processInfo.systemUptime - lastPacketUptime) * 1000.0)
            latencyMs = max(1, rttMs)
            startProxyFallbackWatchdog()
            completionHandler(.allow)
        } else {
            if let http = response as? HTTPURLResponse {
                lastError = "HTTP \(http.statusCode)"
            }
            completionHandler(.cancel)
            switchToPollMode()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard dataTask === streamTask, shouldRun, !isPollMode else { return }
        rxBuffer.append(data)
        parseStreamBuffer()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard task === streamTask, shouldRun, !isPollMode else { return }
        if let err = error as NSError? {
            if err.code != NSURLErrorCancelled {
                lastError = "WiFi(\(err.code)): \(err.localizedDescription)"
            }
        }
        // /stream 失败时优先降级到 /telem 短轮询，避免无限重连 /stream
        switchToPollMode()
    }
}
