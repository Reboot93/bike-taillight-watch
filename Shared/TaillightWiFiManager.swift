import Foundation
#if os(iOS)
import Network
#endif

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

    private var rxBuffer = Data()
    private var currentHost = "192.168.4.1"
    private var shouldRun = false
    private var consecutiveReconnects = 0

    private var lastPacketUptime: TimeInterval = 0
    private var connectionWatchdogTimer: Timer?
    private var reconnectWorkItem: DispatchWorkItem?

    #if os(iOS)
    private var nwConnection: NWConnection?
    private var httpHeaderParsed = false
    private var useUnconstrainedInterface = false
    #else
    private var session: URLSession!
    private var streamTask: URLSessionDataTask?
    private var pollTask: URLSessionDataTask?
    private var isPollMode = false
    private var pollInFlight = false
    private var consecutivePollFailures = 0
    private var pollGeneration = 0
    private var streamWatchdogTimer: Timer?
    private var pollTimer: Timer?
    #endif

    override init() {
        super.init()
        #if os(watchOS)
        session = makeSession()
        #endif
    }

    deinit {
        disconnect()
        #if os(watchOS)
        session.invalidateAndCancel()
        #endif
    }

    func connect(host: String) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        currentHost = trimmed.isEmpty ? "192.168.4.1" : trimmed
        shouldRun = true
        consecutiveReconnects = 0
        lastError = nil
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        #if os(iOS)
        useUnconstrainedInterface = false
        #endif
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
        #if os(iOS)
        nwConnection?.stateUpdateHandler = nil
        nwConnection?.cancel()
        nwConnection = nil
        httpHeaderParsed = false
        #else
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
        #endif
        rxBuffer.removeAll(keepingCapacity: true)
    }

    private func startConnectionWatchdog() {
        connectionWatchdogTimer?.invalidate()
        connectionWatchdogTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self = self, self.shouldRun else { return }
            let elapsed = ProcessInfo.processInfo.systemUptime - self.lastPacketUptime
            #if os(iOS)
            if elapsed > 4.5 && self.status != .reconnecting {
                if self.lastError == nil {
                    self.lastError = "WiFi 连接超时，未收到尾灯数据"
                }
                self.scheduleReconnect()
            }
            #else
            if elapsed > 4.5 && self.status != .reconnecting {
                if !self.isPollMode {
                    self.switchToPollMode()
                } else {
                    if self.lastError == nil {
                        self.lastError = "WiFi 超时，未收到遥测数据"
                    }
                    self.scheduleReconnect()
                }
            }
            #endif
        }
    }

    private func scheduleReconnect() {
        guard shouldRun else { return }
        stopActiveTransfers()
        consecutiveReconnects += 1
        #if os(iOS)
        // 常规 AP 模式强制走 WiFi；若失败则在无接口约束模式下交替尝试以兼容个人热点 STA 模式
        if consecutiveReconnects >= 2 {
            useUnconstrainedInterface.toggle()
        }
        #else
        if consecutiveReconnects >= 2 {
            rebuildSession()
        }
        #endif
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
                #if os(watchOS)
                streamWatchdogTimer?.invalidate()
                streamWatchdogTimer = nil
                #endif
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

// MARK: - iOS: NWConnection 直连 WiFi TCP (/stream)
#if os(iOS)
extension TaillightWiFiManager {
    private func parseHostAndPort() -> (host: String, port: UInt16)? {
        let base = currentHost.contains("://") ? currentHost : "http://\(currentHost)"
        guard let url = URL(string: base), let host = url.host, !host.isEmpty else {
            return nil
        }
        let portVal = url.port ?? 80
        let clamped = UInt16(clamping: max(1, min(65535, portVal)))
        return (host, clamped)
    }

    private func startStreamAttempt() {
        guard shouldRun,
              let target = parseHostAndPort(),
              let nwPort = NWEndpoint.Port(rawValue: target.port) else {
            lastError = "无效的尾灯地址: \(currentHost)"
            status = .disconnected
            return
        }

        httpHeaderParsed = false
        rxBuffer.removeAll(keepingCapacity: true)
        status = .connecting
        lastPacketUptime = ProcessInfo.processInfo.systemUptime

        let params = NWParameters.tcp
        if !useUnconstrainedInterface {
            // 绕开 URLSession 无网 WiFi 预检拦截，直接绑定到 WiFi 接口 (en0)
            params.requiredInterfaceType = .wifi
            params.prohibitExpensivePaths = true
            params.prohibitConstrainedPaths = true
        }

        let conn = NWConnection(
            host: NWEndpoint.Host(target.host),
            port: nwPort,
            using: params
        )
        nwConnection = conn

        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self = self, let conn = conn, self.nwConnection === conn, self.shouldRun else { return }
            switch state {
            case .ready:
                let hostHdr = target.port == 80 ? target.host : "\(target.host):\(target.port)"
                let req = "GET /stream HTTP/1.1\r\nHost: \(hostHdr)\r\nConnection: close\r\n\r\n"
                conn.send(content: Data(req.utf8), completion: .contentProcessed { [weak self, weak conn] err in
                    guard let self = self, let conn = conn, self.nwConnection === conn, self.shouldRun else { return }
                    if let err = err {
                        self.lastError = "WiFi发送失败: \(err.localizedDescription)"
                        self.scheduleReconnect()
                    }
                })
                self.receiveNextChunk(on: conn)
            case .waiting(let err):
                if let reason = conn.currentPath?.unsatisfiedReason {
                    switch reason {
                    case .localNetworkDenied:
                        self.lastError = "本地网络权限未开启，请到 设置→隐私与安全性→本地网络 开启 TailLight"
                    case .wifiDenied:
                        self.lastError = "WiFi 权限不可用"
                    case .notAvailable:
                        self.lastError = "未连接尾灯 WiFi (\(target.host))"
                    default:
                        self.lastError = "等待 WiFi (\(err.localizedDescription))"
                    }
                } else {
                    self.lastError = "等待 WiFi (\(err.localizedDescription))"
                }
            case .failed(let err):
                self.lastError = "WiFi连接失败: \(err.localizedDescription)"
                self.scheduleReconnect()
            default:
                break
            }
        }

        conn.start(queue: .main)
    }

    private func receiveNextChunk(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self, weak conn] data, _, isComplete, error in
            guard let self = self, let conn = conn, self.nwConnection === conn, self.shouldRun else { return }

            if let data = data, !data.isEmpty {
                self.handleRawTCPBytes(data)
            }

            if let error = error {
                self.lastError = "WiFi接收失败: \(error.localizedDescription)"
                self.scheduleReconnect()
                return
            }

            if isComplete {
                self.lastError = "尾灯断开连接"
                self.scheduleReconnect()
                return
            }

            self.receiveNextChunk(on: conn)
        }
    }

    private func handleRawTCPBytes(_ data: Data) {
        rxBuffer.append(data)

        if !httpHeaderParsed {
            let separator = Data([0x0D, 0x0A, 0x0D, 0x0A])
            guard let range = rxBuffer.range(of: separator) else {
                if rxBuffer.count > 4096 {
                    lastError = "HTTP 响应头异常"
                    scheduleReconnect()
                }
                return
            }

            let headerData = rxBuffer[..<range.lowerBound]
            let headerStr = String(data: headerData, encoding: .utf8) ?? ""
            rxBuffer.removeSubrange(..<range.upperBound)
            httpHeaderParsed = true

            if !headerStr.contains(" 200 ") {
                let firstLine = headerStr.components(separatedBy: "\r\n").first ?? "HTTP 错误"
                lastError = firstLine
                scheduleReconnect()
                return
            }

            let rttMs = Int((ProcessInfo.processInfo.systemUptime - lastPacketUptime) * 1000.0)
            latencyMs = max(1, rttMs)
        }

        parseStreamBuffer()
    }
}
#endif

// MARK: - watchOS: URLSession (/stream + /telem Keep-Alive 降级)
#if os(watchOS)
extension TaillightWiFiManager: URLSessionDataDelegate {
    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        // watchOS 无外网热点/伴生代理下避免立即抛出 -1009
        config.waitsForConnectivity = true
        config.timeoutIntervalForResource = 5.0
        config.timeoutIntervalForRequest = 3.0
        config.allowsCellularAccess = true
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = true
        config.httpMaximumConnectionsPerHost = 1
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }

    private func rebuildSession() {
        session.invalidateAndCancel()
        session = makeSession()
    }

    private func makeURL(path: String) -> URL? {
        let base = currentHost.contains("://") ? currentHost : "http://\(currentHost)"
        return URL(string: "\(base)\(path)")
    }

    private func formatError(_ error: NSError) -> String {
        if error.code == NSURLErrorNotConnectedToInternet {
            if let pathObj = error.userInfo["_NSURLErrorNWPathKey"] {
                let pathDesc = String(describing: pathObj)
                if pathDesc.localizedCaseInsensitiveContains("Local network") {
                    return "WiFi(-1009): 本地网络权限被拒，请在iPhone设置开启"
                }
                return "WiFi(-1009): \(pathDesc)"
            }
            if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
                return "WiFi(-1009/\(underlying.code)): \(underlying.localizedDescription)"
            }
        }
        return "WiFi(\(error.code)): \(error.localizedDescription)"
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
                    self.lastError = self.formatError(error)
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

    func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        guard shouldRun else { return }
        if lastError == nil {
            lastError = "Watch 等待网络路径 (请确认Watch直连热点或iPhone本地网络权限)"
        }
    }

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
        if let err = error as NSError?, err.code != NSURLErrorCancelled {
            lastError = formatError(err)
        }
        switchToPollMode()
    }
}
#endif
