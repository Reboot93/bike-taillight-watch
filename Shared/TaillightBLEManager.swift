import Foundation
import CoreBluetooth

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

final class TaillightBLEManager: NSObject {
    static let serviceUUID = CBUUID(string: "FFF0")
    static let telemetryCharUUID = CBUUID(string: "FFF1")
    static let legacyServiceUUID = CBUUID(string: "181A")
    static let targetName = "bike-taillight"

    private(set) var status: BLEConnectionStatus = .disconnected {
        didSet {
            if status != oldValue {
                onStatusChange?(status)
            }
        }
    }
    private(set) var rssi: Int = -99 {
        didSet {
            if rssi != oldValue {
                onRSSIChange?(rssi)
            }
        }
    }

    var onPacket: ((TelemetryPacket) -> Void)?
    var onStatusChange: ((BLEConnectionStatus) -> Void)?
    var onRSSIChange: ((Int) -> Void)?

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var telemetryChar: CBCharacteristic?

    private var shouldAutoReconnect = false
    private var rssiTimer: Timer?
    private var reconnectWorkItem: DispatchWorkItem?

    deinit {
        rssiTimer?.invalidate()
        reconnectWorkItem?.cancel()
    }

    private func ensureCentral() -> CBCentralManager {
        if let existing = central {
            return existing
        }
        let mgr = CBCentralManager(delegate: self, queue: .main)
        central = mgr
        return mgr
    }

    private func startRSSITimer() {
        rssiTimer?.invalidate()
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

        let mgr = ensureCentral()
        guard mgr.state == .poweredOn else {
            updateStateFromCentral()
            return
        }

        if let existing = peripheral, existing.state == .connected || existing.state == .connecting {
            mgr.cancelPeripheralConnection(existing)
        }

        status = .scanning
        mgr.scanForPeripherals(
            withServices: [Self.serviceUUID, Self.legacyServiceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
    }

    func stop() {
        shouldAutoReconnect = false
        reconnectWorkItem?.cancel()
        rssiTimer?.invalidate()
        rssiTimer = nil
        central?.stopScan()
        if let p = peripheral {
            central?.cancelPeripheralConnection(p)
        }
        telemetryChar = nil
        status = .disconnected
    }

    private func updateStateFromCentral() {
        guard let mgr = central else { return }
        switch mgr.state {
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
        startRSSITimer()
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
        rssiTimer?.invalidate()
        rssiTimer = nil
        status = .disconnected
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        guard shouldAutoReconnect, central?.state == .poweredOn else { return }
        reconnectWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.shouldAutoReconnect else { return }
            if let p = self.peripheral {
                self.status = .connecting
                self.central?.connect(p, options: nil)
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
        if let decoded = TelemetryPacket(data: data) {
            onPacket?(decoded)
        }
    }
}
