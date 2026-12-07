import Foundation

struct TelemetryPacket: Equatable {
    let flags: UInt8
    let eventCounters: UInt8
    let aNetMg: Int16
    let axFastMg: Int16
    let ayMg: Int16
    let azMg: Int16
    let pitchDps10: Int16
    let gBaseMg: Int16
    let vAccPermille: UInt16
    let vibMg: UInt16
    let packetSeq: UInt16

    static let byteLength = 20

    static let empty = TelemetryPacket(
        flags: 0,
        eventCounters: 0,
        aNetMg: 0,
        axFastMg: 0,
        ayMg: 0,
        azMg: 1000,
        pitchDps10: 0,
        gBaseMg: 0,
        vAccPermille: 0,
        vibMg: 0,
        packetSeq: 0
    )

    init(
        flags: UInt8,
        eventCounters: UInt8,
        aNetMg: Int16,
        axFastMg: Int16,
        ayMg: Int16,
        azMg: Int16,
        pitchDps10: Int16,
        gBaseMg: Int16,
        vAccPermille: UInt16,
        vibMg: UInt16,
        packetSeq: UInt16
    ) {
        self.flags = flags
        self.eventCounters = eventCounters
        self.aNetMg = aNetMg
        self.axFastMg = axFastMg
        self.ayMg = ayMg
        self.azMg = azMg
        self.pitchDps10 = pitchDps10
        self.gBaseMg = gBaseMg
        self.vAccPermille = vAccPermille
        self.vibMg = vibMg
        self.packetSeq = packetSeq
    }

    init?(data: Data) {
        guard data.count >= Self.byteLength else { return nil }
        let b = [UInt8](data)

        func i16(_ offset: Int) -> Int16 {
            let u = UInt16(b[offset]) | (UInt16(b[offset + 1]) << 8)
            return Int16(bitPattern: u)
        }

        func u16(_ offset: Int) -> UInt16 {
            return UInt16(b[offset]) | (UInt16(b[offset + 1]) << 8)
        }

        self.flags = b[0]
        self.eventCounters = b[1]
        self.aNetMg = i16(2)
        self.axFastMg = i16(4)
        self.ayMg = i16(6)
        self.azMg = i16(8)
        self.pitchDps10 = i16(10)
        self.gBaseMg = i16(12)
        self.vAccPermille = u16(14)
        self.vibMg = u16(16)
        self.packetSeq = u16(18)
    }

    // MARK: - Decoded Flags
    var isBraking: Bool { (flags & 0x01) != 0 }
    var isBrakeLightOn: Bool { (flags & 0x02) != 0 }
    var isStopped: Bool { (flags & 0x04) != 0 }
    var isLaunching: Bool { (flags & 0x08) != 0 }
    var isShockGate: Bool { (flags & 0x10) != 0 }
    var isCalibrated: Bool { (flags & 0x20) != 0 }

    var brakeActiveDisplay: Bool { isBraking || isBrakeLightOn }
    var brakeSeq: UInt8 { eventCounters & 0x0F }
    var launchSeq: UInt8 { (eventCounters >> 4) & 0x0F }

    // MARK: - Physical Quantities
    var netDecelG: Double { Double(aNetMg) / 1000.0 }
    var axG: Double { Double(axFastMg) / 1000.0 }
    var ayG: Double { Double(ayMg) / 1000.0 }
    var azG: Double { Double(azMg) / 1000.0 }
    var pitchRateDps: Double { Double(pitchDps10) / 10.0 }
    var gBaseG: Double { Double(gBaseMg) / 1000.0 }

    /// 根据补偿后重力基线估算当前路面俯仰坡度角 (度): 正值为下坡低头方向, 负值为上坡抬头方向
    var slopeDegrees: Double {
        let clamped = min(1.0, max(-1.0, -gBaseG))
        return asin(clamped) * 180.0 / .pi
    }

    var brakeProgress: Double {
        min(1.0, max(0.0, Double(vAccPermille) / 1000.0))
    }

    var vibrationG: Double {
        Double(vibMg) / 1000.0
    }
}
