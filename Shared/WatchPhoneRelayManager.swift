import Foundation
import WatchConnectivity

enum WatchRelayStatus: Equatable {
    case disconnected
    case connecting
    case waitingTaillight
    case connected

    var isConnected: Bool {
        self == .connected
    }

    var label: String {
        switch self {
        case .disconnected: return "未连接手机"
        case .connecting: return "连接中继..."
        case .waitingTaillight: return "等待尾灯"
        case .connected: return "已连接"
        }
    }
}

final class WatchPhoneRelayManager: NSObject {
    #if os(iOS)
    private(set) var isSupported: Bool = WCSession.isSupported()
    private(set) var isWatchPaired: Bool = false
    private(set) var isWatchAppInstalled: Bool = false
    private(set) var isWatchReachable: Bool = false
    private(set) var lastWatchPollUptime: TimeInterval = 0

    var isWatchRecentlyActive: Bool {
        lastWatchPollUptime > 0 && (ProcessInfo.processInfo.systemUptime - lastWatchPollUptime) < 3.0
    }

    var onWatchStateChange: (() -> Void)?

    private var latestPayload20 = Data(count: TelemetryPacket.byteLength)
    private var latestPacket: TelemetryPacket = .empty
    private var hasReceivedPacket = false
    private var lastPacketUptime: TimeInterval = 0
    private var phoneListening = false
    private var phoneRxHz = 0
    private var desiredPollIntervalMs = WatchRelayProtocol.defaultPollIntervalMs
    private var lastEventPushUptime: TimeInterval = 0
    private var hasPendingUrgentEvent = false
    private var hasActivated = false

    func start(desiredPollIntervalMs: Int) {
        self.desiredPollIntervalMs = WatchRelayProtocol.clampPollIntervalMs(desiredPollIntervalMs)
        guard WCSession.isSupported() else {
            isSupported = false
            onWatchStateChange?()
            return
        }
        let session = WCSession.default
        session.delegate = self
        if !hasActivated || session.activationState != .activated {
            session.activate()
            hasActivated = true
        } else {
            refreshSessionState(session)
            pushApplicationContextIfActivated(session)
        }
    }

    func updateServerState(isListening: Bool, rxHz: Int) {
        phoneListening = isListening
        phoneRxHz = max(0, rxHz)
    }

    func updateTelemetry(
        payload20: Data,
        packet: TelemetryPacket,
        isListening: Bool,
        rxHz: Int,
        isUrgentEvent: Bool
    ) {
        latestPayload20 = payload20
        latestPacket = packet
        hasReceivedPacket = true
        lastPacketUptime = ProcessInfo.processInfo.systemUptime
        phoneListening = isListening
        phoneRxHz = max(0, rxHz)

        guard isUrgentEvent, WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        guard session.isReachable else {
            hasPendingUrgentEvent = true
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastEventPushUptime >= 0.08 else { return }
        lastEventPushUptime = now
        hasPendingUrgentEvent = false

        let frame = buildSnapshot(opcode: .eventPush).encode()
        session.sendMessageData(frame, replyHandler: nil, errorHandler: nil)
    }

    func syncPollIntervalMs(_ ms: Int) {
        let clamped = WatchRelayProtocol.clampPollIntervalMs(ms)
        desiredPollIntervalMs = clamped
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        pushApplicationContextIfActivated(session)
        if session.isReachable {
            session.sendMessage(["watchPollIntervalMs": clamped], replyHandler: nil, errorHandler: nil)
        }
    }

    private func pushApplicationContextIfActivated(_ session: WCSession) {
        guard session.activationState == .activated, session.isPaired else { return }
        try? session.updateApplicationContext(["watchPollIntervalMs": desiredPollIntervalMs])
    }

    private func refreshSessionState(_ session: WCSession) {
        isSupported = WCSession.isSupported()
        isWatchPaired = session.isPaired
        isWatchAppInstalled = session.isWatchAppInstalled
        isWatchReachable = session.isReachable
        onWatchStateChange?()
    }

    private func buildSnapshot(opcode: WatchRelayOpcode) -> WatchRelaySnapshot {
        let now = ProcessInfo.processInfo.systemUptime
        let ageMs: Int
        if hasReceivedPacket {
            ageMs = min(65535, max(0, Int((now - lastPacketUptime) * 1000.0)))
        } else {
            ageMs = 65535
        }
        let isFresh = hasReceivedPacket && ageMs < 2500

        return WatchRelaySnapshot(
            opcode: opcode,
            isPhoneListening: phoneListening,
            hasReceivedPacket: hasReceivedPacket,
            isFresh: isFresh,
            phoneRxHz: phoneRxHz,
            ageMs: ageMs,
            syncedPollIntervalMs: desiredPollIntervalMs,
            payload20: latestPayload20,
            packet: latestPacket
        )
    }

    #else
    private(set) var status: WatchRelayStatus = .disconnected {
        didSet {
            if status != oldValue {
                onStatusChange?(status)
            }
        }
    }
    private(set) var phoneRxHz: Int = 0
    private(set) var ageMs: Int = 0
    private(set) var lastError: String? {
        didSet {
            if lastError != oldValue {
                onErrorChange?(lastError)
            }
        }
    }

    var onPacket: ((TelemetryPacket) -> Void)?
    var onStatusChange: ((WatchRelayStatus) -> Void)?
    var onErrorChange: ((String?) -> Void)?
    var onMetadataChange: (() -> Void)?
    var onPollIntervalSynced: ((Int) -> Void)?

    private var shouldRun = false
    private var pollIntervalMs: Int = WatchRelayProtocol.defaultPollIntervalMs
    private var isDimmed: Bool = false
    private var pollTimer: DispatchSourceTimer?
    private var pollInFlight = false
    private var pollGeneration = 0
    private var consecutiveFailures = 0
    private var lastFreshUptime: TimeInterval = 0
    private var hasActivated = false

    private var effectivePollIntervalMs: Int {
        if isDimmed && pollIntervalMs < 500 {
            return 500
        }
        return pollIntervalMs
    }

    private var requestTimeoutSec: TimeInterval {
        isDimmed ? 3.5 : 2.0
    }

    private var maxFailuresBeforeDisconnect: Int {
        isDimmed ? 4 : 2
    }

    deinit {
        stop()
    }

    func start(pollIntervalMs: Int) {
        self.pollIntervalMs = WatchRelayProtocol.clampPollIntervalMs(pollIntervalMs)
        shouldRun = true
        consecutiveFailures = 0
        pollInFlight = false
        lastError = nil
        status = .connecting

        guard WCSession.isSupported() else {
            status = .disconnected
            lastError = "当前设备不支持手机中继"
            return
        }

        let session = WCSession.default
        session.delegate = self
        if !hasActivated || session.activationState != .activated {
            session.activate()
            hasActivated = true
        }

        if let synced = session.receivedApplicationContext["watchPollIntervalMs"] as? Int {
            applySyncedPollInterval(synced)
        }

        schedulePollTimer()
        sendPullRequest()
    }

    func activateSyncOnly() {
        shouldRun = false
        pollTimer?.cancel()
        pollTimer = nil
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        if !hasActivated || session.activationState != .activated {
            session.activate()
            hasActivated = true
        }
        if let synced = session.receivedApplicationContext["watchPollIntervalMs"] as? Int {
            applySyncedPollInterval(synced)
        }
    }

    func stop() {
        shouldRun = false
        pollTimer?.cancel()
        pollTimer = nil
        pollInFlight = false
        pollGeneration &+= 1
        consecutiveFailures = 0
        phoneRxHz = 0
        ageMs = 0
        lastError = nil
        status = .disconnected
        onMetadataChange?()
    }

    func setDimmed(_ dimmed: Bool) {
        guard isDimmed != dimmed else { return }
        isDimmed = dimmed
        if shouldRun {
            schedulePollTimer()
            if !dimmed {
                kickImmediatePoll()
            }
        }
    }

    func kickImmediatePoll() {
        guard shouldRun else { return }
        pollInFlight = false
        pollGeneration &+= 1
        sendPullRequest()
    }

    func updatePollIntervalMs(_ ms: Int) {
        let clamped = WatchRelayProtocol.clampPollIntervalMs(ms)
        guard clamped != pollIntervalMs else { return }
        pollIntervalMs = clamped
        if shouldRun {
            schedulePollTimer()
        }
    }

    private func applySyncedPollInterval(_ ms: Int) {
        let clamped = WatchRelayProtocol.clampPollIntervalMs(ms)
        guard clamped != pollIntervalMs else { return }
        pollIntervalMs = clamped
        onPollIntervalSynced?(clamped)
        if shouldRun {
            schedulePollTimer()
        }
    }

    private func schedulePollTimer() {
        pollTimer?.cancel()
        pollTimer = nil
        let intervalMs = effectivePollIntervalMs
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(
            deadline: .now() + .milliseconds(intervalMs),
            repeating: .milliseconds(intervalMs),
            leeway: .milliseconds(50)
        )
        timer.setEventHandler { [weak self] in
            self?.sendPullRequest()
        }
        timer.resume()
        pollTimer = timer
    }

    private func sendPullRequest() {
        guard shouldRun, !pollInFlight, WCSession.isSupported() else { return }
        let session = WCSession.default

        guard session.activationState == .activated else {
            status = .connecting
            lastError = "正在激活手机中继通道..."
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        let withinGrace = lastFreshUptime > 0 && (now - lastFreshUptime) < 5.0
        guard session.isReachable || withinGrace else {
            if status != .disconnected {
                status = .disconnected
                phoneRxHz = 0
                lastError = "未连接 iPhone，请打开手机 TailLight App"
                onMetadataChange?()
            } else if lastError == nil {
                lastError = "未连接 iPhone，请打开手机 TailLight App"
            }
            return
        }

        pollInFlight = true
        pollGeneration &+= 1
        let gen = pollGeneration
        let timeoutSec = requestTimeoutSec

        // 息屏放宽至 3.5s、亮屏 2.0s 超时保护，防止蓝牙链路抖动导致 pollInFlight 卡死
        DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSec) { [weak self] in
            guard let self = self, self.pollGeneration == gen, self.pollInFlight else { return }
            self.pollInFlight = false
            self.consecutiveFailures += 1
            if self.consecutiveFailures >= self.maxFailuresBeforeDisconnect {
                self.status = .disconnected
                self.lastError = "手机中继响应超时，请确认手机 App 在前台"
            }
        }

        session.sendMessageData(
            WatchRelayProtocol.pullRequestData,
            replyHandler: { [weak self] replyData in
                DispatchQueue.main.async {
                    guard let self = self, self.pollGeneration == gen else { return }
                    self.pollInFlight = false
                    guard self.shouldRun else { return }

                    if let snapshot = WatchRelaySnapshot(data: replyData) {
                        self.handleIncomingSnapshot(snapshot)
                    } else {
                        self.consecutiveFailures += 1
                        self.lastError = "手机中继响应格式无效"
                    }
                }
            },
            errorHandler: { [weak self] error in
                DispatchQueue.main.async {
                    guard let self = self, self.pollGeneration == gen else { return }
                    self.pollInFlight = false
                    guard self.shouldRun else { return }

                    self.consecutiveFailures += 1
                    if self.consecutiveFailures >= self.maxFailuresBeforeDisconnect {
                        self.status = .disconnected
                        self.lastError = "中继通信失败: \(error.localizedDescription)"
                    }
                }
            }
        )
    }

    private func handleIncomingSnapshot(_ snapshot: WatchRelaySnapshot) {
        consecutiveFailures = 0
        phoneRxHz = Int(snapshot.phoneRxHz)
        ageMs = Int(snapshot.ageMs)
        if let synced = snapshot.syncedPollIntervalMs {
            applySyncedPollInterval(synced)
        }
        onMetadataChange?()

        if !snapshot.isPhoneListening {
            status = .waitingTaillight
            lastError = "手机端未开启 WiFi UDP 监听"
            return
        }

        if !snapshot.hasFreshTelemetry {
            status = .waitingTaillight
            lastError = "等待尾灯连入热点 (Xperia1 mark5)"
            return
        }

        lastFreshUptime = ProcessInfo.processInfo.systemUptime
        lastError = nil
        if status != .connected {
            status = .connected
        }
        onPacket?(snapshot.packet)
    }
    #endif
}

// MARK: - WCSessionDelegate
extension WatchPhoneRelayManager: WCSessionDelegate {
    func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            #if os(iOS)
            self.refreshSessionState(session)
            if activationState == .activated {
                self.pushApplicationContextIfActivated(session)
            }
            #else
            guard self.shouldRun else { return }
            if let synced = session.receivedApplicationContext["watchPollIntervalMs"] as? Int {
                self.applySyncedPollInterval(synced)
            }
            if activationState == .activated {
                self.sendPullRequest()
            } else if let error = error {
                self.status = .disconnected
                self.lastError = "中继激活失败: \(error.localizedDescription)"
            }
            #endif
        }
    }

    #if os(iOS)
    func sessionDidBecomeInactive(_ session: WCSession) {}

    func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    func sessionWatchStateDidChange(_ session: WCSession) {
        DispatchQueue.main.async { [weak self] in
            self?.refreshSessionState(session)
            self?.pushApplicationContextIfActivated(session)
        }
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        DispatchQueue.main.async { [weak self] in
            self?.refreshSessionState(session)
        }
    }

    func session(_ session: WCSession, didReceiveMessageData messageData: Data, replyHandler: @escaping (Data) -> Void) {
        guard WatchRelayProtocol.isPullRequest(messageData) else {
            replyHandler(Data())
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else {
                replyHandler(Data())
                return
            }
            let wasActive = self.isWatchRecentlyActive
            self.lastWatchPollUptime = ProcessInfo.processInfo.systemUptime
            let opcode: WatchRelayOpcode = self.hasPendingUrgentEvent ? .eventPush : .telemReply
            self.hasPendingUrgentEvent = false
            let frame = self.buildSnapshot(opcode: opcode).encode()
            replyHandler(frame)
            if !wasActive {
                self.onWatchStateChange?()
            }
        }
    }
    #else
    func sessionReachabilityDidChange(_ session: WCSession) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.shouldRun else { return }
            if session.isReachable {
                self.sendPullRequest()
            } else {
                let now = ProcessInfo.processInfo.systemUptime
                let stale = self.lastFreshUptime == 0 || (now - self.lastFreshUptime) > 5.0
                if stale && self.consecutiveFailures >= self.maxFailuresBeforeDisconnect {
                    self.status = .disconnected
                    self.lastError = "未连接 iPhone，请打开手机 TailLight App"
                }
            }
        }
    }

    func session(_ session: WCSession, didReceiveMessageData messageData: Data) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.shouldRun else { return }
            if let snapshot = WatchRelaySnapshot(data: messageData) {
                self.handleIncomingSnapshot(snapshot)
            }
        }
    }

    func session(_ session: WCSession, didReceiveMessageData messageData: Data, replyHandler: @escaping (Data) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else {
                replyHandler(Data())
                return
            }
            if self.shouldRun, let snapshot = WatchRelaySnapshot(data: messageData) {
                self.handleIncomingSnapshot(snapshot)
            }
            replyHandler(Data())
        }
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        if let ms = message["watchPollIntervalMs"] as? Int {
            DispatchQueue.main.async { [weak self] in
                self?.applySyncedPollInterval(ms)
            }
        }
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        if let ms = applicationContext["watchPollIntervalMs"] as? Int {
            DispatchQueue.main.async { [weak self] in
                self?.applySyncedPollInterval(ms)
            }
        }
    }
    #endif
}
