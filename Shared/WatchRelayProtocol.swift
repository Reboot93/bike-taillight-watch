import Foundation

enum WatchRelayOpcode: UInt8 {
    case pullLatest = 0x01
    case telemReply = 0x81
    case eventPush = 0x82
}

enum WatchRelayProtocol {
    static let magic0: UInt8 = 0x54 // 'T'
    static let magic1: UInt8 = 0x4C // 'L'
    static let pullRequestLength = 3
    static let snapshotFrameLength = 28
    static let defaultPollIntervalMs = 500
    static let supportedPollIntervalsMs = [200, 500, 1000]

    static let pullRequestData = Data([magic0, magic1, WatchRelayOpcode.pullLatest.rawValue])

    static func isPullRequest(_ data: Data) -> Bool {
        guard data.count >= pullRequestLength else { return false }
        let b = [UInt8](data.prefix(pullRequestLength))
        return b[0] == magic0 && b[1] == magic1 && b[2] == WatchRelayOpcode.pullLatest.rawValue
    }

    static func clampPollIntervalMs(_ ms: Int) -> Int {
        if supportedPollIntervalsMs.contains(ms) {
            return ms
        }
        return defaultPollIntervalMs
    }
}

struct WatchRelaySnapshot: Equatable {
    static let flagPhoneListening: UInt8 = 0x01
    static let flagHasPacket: UInt8 = 0x02
    static let flagFresh: UInt8 = 0x04

    let opcode: WatchRelayOpcode
    let relayFlags: UInt8
    let phoneRxHz: UInt8
    let ageMs: UInt16
    let syncedPollIntervalMs: Int?
    let payload20: Data
    let packet: TelemetryPacket

    var isPhoneListening: Bool { (relayFlags & Self.flagPhoneListening) != 0 }
    var hasReceivedPacket: Bool { (relayFlags & Self.flagHasPacket) != 0 }
    var hasFreshTelemetry: Bool { (relayFlags & Self.flagFresh) != 0 }

    init(
        opcode: WatchRelayOpcode,
        isPhoneListening: Bool,
        hasReceivedPacket: Bool,
        isFresh: Bool,
        phoneRxHz: Int,
        ageMs: Int,
        syncedPollIntervalMs: Int?,
        payload20: Data,
        packet: TelemetryPacket
    ) {
        self.opcode = opcode
        var flags: UInt8 = 0
        if isPhoneListening { flags |= Self.flagPhoneListening }
        if hasReceivedPacket { flags |= Self.flagHasPacket }
        if isFresh { flags |= Self.flagFresh }
        self.relayFlags = flags
        self.phoneRxHz = UInt8(clamping: max(0, min(255, phoneRxHz)))
        self.ageMs = UInt16(clamping: max(0, min(65535, ageMs)))
        self.syncedPollIntervalMs = syncedPollIntervalMs
        if payload20.count == TelemetryPacket.byteLength {
            self.payload20 = payload20
        } else {
            self.payload20 = Data(count: TelemetryPacket.byteLength)
        }
        self.packet = packet
    }

    init?(data: Data) {
        guard data.count >= WatchRelayProtocol.snapshotFrameLength else { return nil }
        let b = [UInt8](data.prefix(WatchRelayProtocol.snapshotFrameLength))
        guard b[0] == WatchRelayProtocol.magic0, b[1] == WatchRelayProtocol.magic1 else {
            return nil
        }
        guard let op = WatchRelayOpcode(rawValue: b[2]),
              op == .telemReply || op == .eventPush else {
            return nil
        }

        let payload = Data(b[8..<28])
        guard let pkt = TelemetryPacket(data: payload) else {
            return nil
        }

        self.opcode = op
        self.relayFlags = b[3]
        self.phoneRxHz = b[4]
        self.ageMs = UInt16(b[5]) | (UInt16(b[6]) << 8)
        let intervalDeciMs = Int(b[7])
        self.syncedPollIntervalMs = intervalDeciMs > 0 ? intervalDeciMs * 10 : nil
        self.payload20 = payload
        self.packet = pkt
    }

    func encode() -> Data {
        var bytes = [UInt8](repeating: 0, count: WatchRelayProtocol.snapshotFrameLength)
        bytes[0] = WatchRelayProtocol.magic0
        bytes[1] = WatchRelayProtocol.magic1
        bytes[2] = opcode.rawValue
        bytes[3] = relayFlags
        bytes[4] = phoneRxHz
        bytes[5] = UInt8(ageMs & 0xFF)
        bytes[6] = UInt8((ageMs >> 8) & 0xFF)
        if let ms = syncedPollIntervalMs, ms > 0 {
            bytes[7] = UInt8(clamping: min(255, max(1, ms / 10)))
        } else {
            bytes[7] = 0
        }
        let p = [UInt8](payload20.prefix(TelemetryPacket.byteLength))
        for i in 0..<min(TelemetryPacket.byteLength, p.count) {
            bytes[8 + i] = p[i]
        }
        return Data(bytes)
    }
}
