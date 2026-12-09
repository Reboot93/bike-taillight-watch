import Foundation
import CoreBluetooth

enum WatchBLERelaySpec {
    static let serviceUUID = CBUUID(string: "FFF2")
    static let snapshotCharUUID = CBUUID(string: "FFF3")
    static let localName = "TailLight-Relay"
}

#if os(iOS)
final class PhoneBLERelayServer: NSObject {
    private(set) var isWatchConnected: Bool = false {
        didSet {
            if isWatchConnected != oldValue {
                onStateChange?()
            }
        }
    }
    private(set) var stateNote: String = "未开启" {
        didSet {
            if stateNote != oldValue {
                onStateChange?()
            }
        }
    }

    var onStateChange: (() -> Void)?

    private var peripheralManager: CBPeripheralManager?
    private var snapshotChar: CBMutableCharacteristic?
    private var subscribedCentrals: [CBCentral] = []
    private var shouldRun = false
    private var serviceAdded = false
    private var heartbeatTimer: DispatchSourceTimer?

    private var latestPayload20 = Data(count: TelemetryPacket.byteLength)
    private var latestPacket: TelemetryPacket = .empty
    private var hasReceivedPacket = false
    private var lastPacketUptime: TimeInterval = 0
    private var phoneListening = false
    private var phoneRxHz = 0
    private var desiredPollIntervalMs = WatchRelayProtocol.defaultPollIntervalMs

    private var lastNotifyUptime: TimeInterval = 0
    private var lastUrgentPushUptime: TimeInterval = 0
    private var pendingFlush = false

    deinit {
        stop()
    }

    func start(desiredPollIntervalMs: Int) {
        self.desiredPollIntervalMs = WatchRelayProtocol.clampPollIntervalMs(desiredPollIntervalMs)
        shouldRun = true
        if peripheralManager == nil {
            peripheralManager = CBPeripheralManager(delegate: self, queue: .main)
        } else {
            configureAndAdvertiseIfReady()
        }
        startHeartbeatTimer()
    }

    func stop() {
        shouldRun = false
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        pendingFlush = false
        subscribedCentrals.removeAll()
        isWatchConnected = false
        if let pm = peripheralManager {
            pm.stopAdvertising()
            pm.removeAllServices()
        }
        serviceAdded = false
        snapshotChar = nil
        stateNote = "已关闭"
    }

    func syncPollIntervalMs(_ ms: Int) {
        desiredPollIntervalMs = WatchRelayProtocol.clampPollIntervalMs(ms)
        pushSnapshot(opcode: .telemReply, force: true)
    }

    func updateServerState(isListening: Bool, rxHz: Int) {
        let changed = (phoneListening != isListening) || (phoneRxHz != max(0, rxHz))
        phoneListening = isListening
        phoneRxHz = max(0, rxHz)
        if changed {
            pushSnapshot(opcode: .telemReply, force: true)
        }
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

        let now = lastPacketUptime
        if isUrgentEvent {
            if now - lastUrgentPushUptime >= 0.04 {
                lastUrgentPushUptime = now
                pushSnapshot(opcode: .eventPush, force: true)
            }
            return
        }

        let minIntervalSec = Double(desiredPollIntervalMs) / 1000.0
        if now - lastNotifyUptime >= minIntervalSec {
            pushSnapshot(opcode: .telemReply, force: false)
        }
    }

    private func startHeartbeatTimer() {
        heartbeatTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1), leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self = self, self.shouldRun, !self.subscribedCentrals.isEmpty else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let intervalSec = max(0.5, Double(self.desiredPollIntervalMs) / 1000.0)
            if now - self.lastNotifyUptime >= intervalSec {
                self.pushSnapshot(opcode: .telemReply, force: false)
            }
        }
        timer.resume()
        heartbeatTimer = timer
    }

    private func configureAndAdvertiseIfReady() {
        guard shouldRun, let pm = peripheralManager else { return }
        switch pm.state {
        case .poweredOn:
            if !serviceAdded {
                let char = CBMutableCharacteristic(
                    type: WatchBLERelaySpec.snapshotCharUUID,
                    properties: [.read, .notify],
                    value: nil,
                    permissions: [.readable]
                )
                let service = CBMutableService(type: WatchBLERelaySpec.serviceUUID, primary: true)
                service.characteristics = [char]
                snapshotChar = char
                pm.add(service)
                stateNote = "注册 BLE 中继服务..."
            } else if !pm.isAdvertising {
                startAdvertising(pm)
            }
        case .unauthorized:
            stateNote = "无蓝牙权限"
        case .poweredOff:
            stateNote = "蓝牙已关闭"
        case .unsupported:
            stateNote = "设备不支持 BLE 从机"
        case .resetting, .unknown:
            stateNote = "初始化蓝牙中..."
        @unknown default:
            stateNote = "蓝牙状态未知"
        }
    }

    private func startAdvertising(_ pm: CBPeripheralManager) {
        pm.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [WatchBLERelaySpec.serviceUUID],
            CBAdvertisementDataLocalNameKey: WatchBLERelaySpec.localName,
        ])
    }

    private func buildSnapshotData(opcode: WatchRelayOpcode) -> Data {
        let now = ProcessInfo.processInfo.systemUptime
        let ageMs: Int
        if hasReceivedPacket {
            ageMs = min(65535, max(0, Int((now - lastPacketUptime) * 1000.0)))
        } else {
            ageMs = 65535
        }
        let isFresh = hasReceivedPacket && ageMs < 2500

        let snap = WatchRelaySnapshot(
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
        return snap.encode()
    }

    private func pushSnapshot(opcode: WatchRelayOpcode, force: Bool) {
        guard shouldRun, let pm = peripheralManager, let char = snapshotChar, pm.state == .poweredOn else {
            return
        }
        guard !subscribedCentrals.isEmpty else { return }

        let now = ProcessInfo.processInfo.systemUptime
        if !force {
            let minIntervalSec = Double(desiredPollIntervalMs) / 1000.0
            guard now - lastNotifyUptime >= minIntervalSec else { return }
        }

        let minMTU = subscribedCentrals.map(\.maximumUpdateValueLength).min() ?? 20
        let payload: Data
        if minMTU >= WatchRelayProtocol.snapshotFrameLength {
            payload = buildSnapshotData(opcode: opcode)
        } else {
            // 极端低 MTU 兼容兜底：直传 20B 遥测载荷
            payload = latestPayload20
        }

        let ok = pm.updateValue(payload, for: char, onSubscribedCentrals: nil)
        if ok {
            lastNotifyUptime = now
            pendingFlush = false
        } else {
            pendingFlush = true
        }
    }
}

extension PhoneBLERelayServer: CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        if peripheral.state != .poweredOn {
            serviceAdded = false
            subscribedCentrals.removeAll()
            isWatchConnected = false
        }
        configureAndAdvertiseIfReady()
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if let error = error {
            stateNote = "BLE 服务注册失败: \(error.localizedDescription)"
            return
        }
        serviceAdded = true
        if shouldRun {
            startAdvertising(peripheral)
        }
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        if let error = error {
            stateNote = "BLE 广播失败: \(error.localizedDescription)"
            return
        }
        stateNote = isWatchConnected ? "Watch BLE 已连接 (FFF2)" : "BLE 广播中 (FFF2)"
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        if !subscribedCentrals.contains(where: { $0.identifier == central.identifier }) {
            subscribedCentrals.append(central)
        }
        isWatchConnected = !subscribedCentrals.isEmpty
        stateNote = "Watch BLE 已连接 (FFF2)"
        pushSnapshot(opcode: .telemReply, force: true)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        subscribedCentrals.removeAll(where: { $0.identifier == central.identifier })
        isWatchConnected = !subscribedCentrals.isEmpty
        stateNote = isWatchConnected ? "Watch BLE 已连接 (FFF2)" : "BLE 广播中 (FFF2)"
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard request.characteristic.uuid == WatchBLERelaySpec.snapshotCharUUID else {
            peripheral.respond(to: request, withResult: .attributeNotFound)
            return
        }
        let data = buildSnapshotData(opcode: .telemReply)
        if request.offset > data.count {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        request.value = data.subdata(in: request.offset..<data.count)
        peripheral.respond(to: request, withResult: .success)
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        if pendingFlush {
            pushSnapshot(opcode: .telemReply, force: true)
        }
    }
}

#else

final class WatchBLERelayClient: NSObject {
    private(set) var status: WatchRelayStatus = .disconnected {
        didSet {
            if status != oldValue {
                onStatusChange?(status)
            }
        }
    }
    private(set) var phoneRxHz: Int = 0
    private(set) var ageMs: Int = 0
    private(set) var rssi: Int = -99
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

    private var central: CBCentralManager?
    private var phonePeripheral: CBPeripheral?
    private var snapshotChar: CBCharacteristic?

    private var shouldRun = false
    private var isDimmed = false
    private var reconnectFailCount = 0
    private var lastDataUptime: TimeInterval = 0
    private var watchdogTimer: DispatchSourceTimer?
    private var reconnectWorkItem: DispatchWorkItem?

    deinit {
        stop()
    }

    private func ensureCentral() -> CBCentralManager {
        if let existing = central {
            return existing
        }
        let mgr = CBCentralManager(delegate: self, queue: .main)
        central = mgr
        return mgr
    }

    func start() {
        shouldRun = true
        reconnectFailCount = 0
        lastError = nil
        lastDataUptime = 0
        startWatchdogTimer()
        beginScanOrConnect()
    }

    func stop() {
        shouldRun = false
        watchdogTimer?.cancel()
        watchdogTimer = nil
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        central?.stopScan()
        if let p = phonePeripheral {
            central?.cancelPeripheralConnection(p)
        }
        phonePeripheral = nil
        snapshotChar = nil
        phoneRxHz = 0
        ageMs = 0
        rssi = -99
        lastError = nil
        status = .disconnected
        onMetadataChange?()
    }

    func setDimmed(_ dimmed: Bool) {
        isDimmed = dimmed
        if !dimmed && shouldRun {
            kickRefresh()
        }
    }

    func kickRefresh() {
        guard shouldRun else { return }
        if let p = phonePeripheral, p.state == .connected, let ch = snapshotChar {
            p.readValue(for: ch)
            p.readRSSI()
        } else if central?.state == .poweredOn, status == .disconnected {
            beginScanOrConnect()
        }
    }

    private func startWatchdogTimer() {
        watchdogTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1), leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            self?.handleWatchdogTick()
        }
        timer.resume()
        watchdogTimer = timer
    }

    private func handleWatchdogTick() {
        guard shouldRun else { return }
        guard let p = phonePeripheral, p.state == .connected else { return }

        if !isDimmed {
            p.readRSSI()
        }

        let now = ProcessInfo.processInfo.systemUptime
        if status == .connected && lastDataUptime > 0 && (now - lastDataUptime) > 3.5 {
            if let ch = snapshotChar {
                p.readValue(for: ch)
            }
            if (now - lastDataUptime) > 5.0 {
                status = .waitingTaillight
                lastError = "超过 5s 未收到手机 BLE 中继推送"
            }
        }
    }

    private func beginScanOrConnect() {
        guard shouldRun else { return }
        reconnectWorkItem?.cancel()
        let mgr = ensureCentral()

        switch mgr.state {
        case .poweredOn:
            break
        case .unauthorized:
            status = .disconnected
            lastError = "手表无蓝牙权限，请在设置中允许"
            return
        case .poweredOff, .unsupported, .resetting, .unknown:
            status = .connecting
            lastError = "正在等待手表蓝牙就绪..."
            return
        @unknown default:
            status = .disconnected
            return
        }

        if let existing = phonePeripheral, existing.state == .connected || existing.state == .connecting {
            mgr.cancelPeripheralConnection(existing)
        }

        let connected = mgr.retrieveConnectedPeripherals(withServices: [WatchBLERelaySpec.serviceUUID])
        if let matched = connected.first {
            phonePeripheral = matched
            status = .connecting
            lastError = "正在连接手机 BLE 中继..."
            matched.delegate = self
            mgr.connect(matched, options: nil)
            return
        }

        status = .connecting
        lastError = "搜索手机 BLE 中继 (FFF2)..."
        // 必须传入 serviceUUID，才能匹配 iOS 后台/溢出的 CBPeripheralManager 广播
        mgr.scanForPeripherals(
            withServices: [WatchBLERelaySpec.serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
    }

    private func scheduleReconnect() {
        guard shouldRun, central?.state == .poweredOn else { return }
        reconnectWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.shouldRun else { return }
            if let p = self.phonePeripheral {
                self.status = .connecting
                self.lastError = "重连手机 BLE 中继..."
                self.central?.connect(p, options: nil)
            } else {
                self.beginScanOrConnect()
            }
        }
        reconnectWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    private func handleIncomingData(_ data: Data) {
        lastDataUptime = ProcessInfo.processInfo.systemUptime

        if let snapshot = WatchRelaySnapshot(data: data) {
            phoneRxHz = Int(snapshot.phoneRxHz)
            ageMs = Int(snapshot.ageMs)
            if let synced = snapshot.syncedPollIntervalMs {
                onPollIntervalSynced?(WatchRelayProtocol.clampPollIntervalMs(synced))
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

            lastError = nil
            if status != .connected {
                status = .connected
            }
            onPacket?(snapshot.packet)
            return
        }

        // 低 MTU 兼容路径：20B 原生 TelemetryPacket
        if let pkt = TelemetryPacket(data: data) {
            lastError = nil
            if status != .connected {
                status = .connected
            }
            onPacket?(pkt)
        }
    }
}

extension WatchBLERelayClient: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard shouldRun else { return }
        if central.state == .poweredOn {
            beginScanOrConnect()
        } else if central.state == .unauthorized {
            status = .disconnected
            lastError = "手表无蓝牙权限"
        } else {
            status = .disconnected
            lastError = "手表蓝牙未开启"
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        // 已按 [FFF2] 过滤扫描，切勿以设备名称过滤（iOS 常替换为设备本机蓝牙名）
        central.stopScan()
        reconnectFailCount = 0
        phonePeripheral = peripheral
        rssi = RSSI.intValue
        status = .connecting
        lastError = "发现手机中继，正在连接..."
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        reconnectFailCount = 0
        status = .waitingTaillight
        lastError = "已连手机 BLE，等待订阅数据..."
        peripheral.delegate = self
        peripheral.readRSSI()
        peripheral.discoverServices([WatchBLERelaySpec.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        reconnectFailCount += 1
        if reconnectFailCount >= 2 {
            phonePeripheral = nil
        }
        status = .disconnected
        lastError = "连接手机 BLE 失败: \(error?.localizedDescription ?? "未知")"
        scheduleReconnect()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        snapshotChar = nil
        phoneRxHz = 0
        status = .disconnected
        lastError = "手机 BLE 中继已断开"
        scheduleReconnect()
    }
}

extension WatchBLERelayClient: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        if error == nil {
            rssi = RSSI.intValue
            onMetadataChange?()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let services = peripheral.services else { return }
        for service in services where service.uuid == WatchBLERelaySpec.serviceUUID {
            peripheral.discoverCharacteristics([WatchBLERelaySpec.snapshotCharUUID], for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil, let chars = service.characteristics else { return }
        for char in chars where char.uuid == WatchBLERelaySpec.snapshotCharUUID {
            snapshotChar = char
            if char.properties.contains(.read) {
                peripheral.readValue(for: char)
            }
            if char.properties.contains(.notify) {
                peripheral.setNotifyValue(true, for: char)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, characteristic.uuid == WatchBLERelaySpec.snapshotCharUUID, let data = characteristic.value else {
            return
        }
        handleIncomingData(data)
    }
}
#endif
