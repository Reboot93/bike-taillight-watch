import Foundation
import CoreBluetooth
import SwiftUI
import WatchKit

enum BLEConnectionStatus: Equatable {
    case bluetoothOff
    case unauthorized
    case scanning
    case connecting
    case connected
    case disconnected

    var label: String {
        switch self {
        case .bluetoothOff: return "蓝牙已关闭"
        case .unauthorized: return "无蓝牙权限"
        case .scanning: return "搜索尾灯..."
        case .connecting: return "连接中..."
        case .connected: return "已连接"
        case .disconnected: return "已断开"
        }
    }
}

final class TaillightBLEManager: NSObject, ObservableObject {
    static let serviceUUID = CBUUID(string: "FFF0")
    static let telemetryCharUUID = CBUUID(string: "FFF1")
    static let legacyServiceUUID = CBUUID(string: "181A")
    static let targetName = "bike-taillight"

    @Published private(set) var status: BLEConnectionStatus = .disconnected
    @Published private(set) var packet: TelemetryPacket = .empty
    @Published private(set) var rssi: Int = -99
    @Published private(set) var packetRateHz: Int = 0
    @Published private(set) var brakeCount: Int = 0
    @Published private(set) var launchCount: Int = 0
    @Published private(set) var peakBrakeG: Double = 0.0
    @Published private(set) var lastPacketDate: Date?

    @AppStorage("hapticOnBrake") var hapticOnBrake: Bool = true
    @AppStorage("hapticOnLaunch") var hapticOnLaunch: Bool = false

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var telemetryChar: CBCharacteristic?

    private var shouldAutoReconnect = true
    private var lastBrakeSeq: UInt8?
    private var lastLaunchSeq: UInt8?
    private var wasBrakingFlag = false
    private var lastBrakeHapticTime: TimeInterval = 0

    private var packetsInWindow = 0
    private var rateTimer: Timer?
    private var rssiTimer: Timer?
    private var reconnectWorkItem: DispatchWorkItem?

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
        startTimers()
    }

    deinit {
        rateTimer?.invalidate()
        rssiTimer?.invalidate()
        reconnectWorkItem?.cancel()
    }

    private func startTimers() {
        rateTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.packetRateHz = self.packetsInWindow
            self.packetsInWindow = 0
        }
        rssiTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self = self, self.status == .connected, let p = self.peripheral else { return }
            p.readRSSI()
        }
    }

    func startScan(resetAutoReconnect: Bool = true) {
        if resetAutoReconnect {
            shouldAutoReconnect = true
        }
        reconnectWorkItem?.cancel()

        guard central.state == .poweredOn else {
            updateStateFromCentral()
            return
        }

        if let existing = peripheral, existing.state == .connected || existing.state == .connecting {
            central.cancelPeripheralConnection(existing)
        }

        status = .scanning
        // 扫描 0xFFF0 服务 (同时包含旧 0x181A 以防万一)
        central.scanForPeripherals(
            withServices: [Self.serviceUUID, Self.legacyServiceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
    }

    func disconnectManually() {
        shouldAutoReconnect = false
        reconnectWorkItem?.cancel()
        central.stopScan()
        if let p = peripheral {
            central.cancelPeripheralConnection(p)
        }
        status = .disconnected
        packetRateHz = 0
    }

    func resetStats() {
        brakeCount = 0
        launchCount = 0
        peakBrakeG = 0.0
        WKInterfaceDevice.current().play(.click)
    }

    private func updateStateFromCentral() {
        switch central.state {
        case .poweredOn:
            if shouldAutoReconnect {
                startScan(resetAutoReconnect: false)
            } else {
                status = .disconnected
            }
        case .unauthorized:
            status = .unauthorized
        case .poweredOff, .resetting, .unsupported, .unknown:
            status = .bluetoothOff
        @unknown default:
            status = .bluetoothOff
        }
    }

    private func handleIncomingData(_ data: Data) {
        guard let decoded = TelemetryPacket(data: data) else { return }

        packetsInWindow += 1
        lastPacketDate = Date()

        if decoded.netDecelG > peakBrakeG {
            peakBrakeG = decoded.netDecelG
        }

        // 1. 刹车边沿计数与触觉震动 (优先使用 4-bit 硬件边沿计数器, 绝不漏检短促点刹)
        var newBrakeTriggered = false
        if let prevBrake = lastBrakeSeq {
            let delta = Int((decoded.brakeSeq &- prevBrake) & 0x0F)
            if delta > 0 {
                brakeCount += delta
                newBrakeTriggered = true
            }
        }
        lastBrakeSeq = decoded.brakeSeq

        // 兜底: 若状态标志从非刹车跳变到刹车但边沿序号未变
        if !wasBrakingFlag && decoded.brakeActiveDisplay && !newBrakeTriggered {
            newBrakeTriggered = true
        }
        wasBrakingFlag = decoded.brakeActiveDisplay

        if newBrakeTriggered && hapticOnBrake {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastBrakeHapticTime >= 0.35 {
                lastBrakeHapticTime = now
                WKInterfaceDevice.current().play(.notification)
            }
        }

        // 2. 起步边沿计数与可选轻震动
        if let prevLaunch = lastLaunchSeq {
            let delta = Int((decoded.launchSeq &- prevLaunch) & 0x0F)
            if delta > 0 {
                launchCount += delta
                if hapticOnLaunch {
                    WKInterfaceDevice.current().play(.directionUp)
                }
            }
        }
        lastLaunchSeq = decoded.launchSeq

        packet = decoded
    }
}

// MARK: - CBCentralManagerDelegate
extension TaillightBLEManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        updateStateFromCentral()
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = advName ?? peripheral.name ?? ""
        // 已按 Service UUID 过滤; 若广播了名称则优先匹配 bike-taillight
        if !name.isEmpty && name != Self.targetName {
            return
        }

        central.stopScan()
        self.peripheral = peripheral
        self.rssi = RSSI.intValue
        self.status = .connecting
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        status = .connected
        lastBrakeSeq = nil
        lastLaunchSeq = nil
        wasBrakingFlag = false
        peripheral.delegate = self
        peripheral.readRSSI()
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        status = .disconnected
        scheduleReconnect()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        telemetryChar = nil
        packetRateHz = 0
        status = .disconnected
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        guard shouldAutoReconnect, central.state == .poweredOn else { return }
        reconnectWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.shouldAutoReconnect else { return }
            if let p = self.peripheral {
                self.status = .connecting
                self.central.connect(p, options: nil)
            } else {
                self.startScan(resetAutoReconnect: false)
            }
        }
        reconnectWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }
}

// MARK: - CBPeripheralDelegate
extension TaillightBLEManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        if error == nil {
            rssi = RSSI.intValue
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let services = peripheral.services else { return }
        for service in services where service.uuid == Self.serviceUUID {
            peripheral.discoverCharacteristics([Self.telemetryCharUUID], for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil, let chars = service.characteristics else { return }
        for char in chars where char.uuid == Self.telemetryCharUUID {
            telemetryChar = char
            if char.properties.contains(.read) {
                peripheral.readValue(for: char)
            }
            if char.properties.contains(.notify) {
                peripheral.setNotifyValue(true, for: char)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, characteristic.uuid == Self.telemetryCharUUID, let data = characteristic.value else {
            return
        }
        handleIncomingData(data)
    }
}
