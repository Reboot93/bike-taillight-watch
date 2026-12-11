import Combine
import Foundation

struct SavedLogFile: Identifiable, Hashable {
    var id: URL { url }
    let url: URL
    let name: String
    let sizeBytes: Int64
    let createdAt: Date

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }

    var formattedDate: String {
        Self.displayDateFormatter.string(from: createdAt)
    }

    private static let displayDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "zh_CN")
        df.dateFormat = "MM-dd HH:mm:ss"
        return df
    }()
}

final class TelemetryLogRecorder: ObservableObject {
    @Published private(set) var isRecording: Bool = false
    @Published private(set) var currentFileURL: URL? = nil
    @Published private(set) var currentFileName: String = ""
    @Published private(set) var recordedPacketCount: Int = 0
    @Published private(set) var recordedMarkerCount: Int = 0
    @Published private(set) var elapsedSeconds: Int = 0
    @Published private(set) var savedFiles: [SavedLogFile] = []
    @Published private(set) var lastError: String? = nil

    private let ioQueue = DispatchQueue(label: "com.biketaillight.logrecorder", qos: .utility)
    private let posixLocale = Locale(identifier: "en_US_POSIX")

    // 以下状态仅在 ioQueue 内读写
    private var fileHandle: FileHandle?
    private var activeFileURL: URL?
    private var recordingStartTime: Date?
    private var packetCount: Int = 0
    private var markerCount: Int = 0
    private var unsyncedCount: Int = 0
    private var prevBraking: Bool?
    private var prevBrakeLight: Bool?
    private var prevLaunching: Bool?

    private lazy var isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone.autoupdatingCurrent
        return f
    }()

    private lazy var fileNameFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = posixLocale
        df.timeZone = TimeZone.autoupdatingCurrent
        df.dateFormat = "yyyyMMdd_HHmmss"
        return df
    }()

    private var elapsedTimer: Timer?

    private static let csvHeader =
        "timestamp_iso,elapsed_s,row_type,marker_note,pkt_seq,flags_hex," +
        "is_braking,is_brake_light,is_stopped,is_launching,is_shock_gate,is_calibrated," +
        "brake_seq,launch_seq,a_net_g,ax_g,ay_g,az_g,pitch_dps,g_base_g,slope_deg," +
        "v_acc_permille,vib_mg,transport,rx_hz\n"

    init() {
        refreshSavedFiles()
    }

    deinit {
        elapsedTimer?.invalidate()
        ioQueue.sync {
            if let handle = fileHandle {
                try? handle.synchronize()
                try? handle.close()
                fileHandle = nil
            }
        }
    }

    func startRecording() {
        let now = Date()
        DispatchQueue.main.async {
            self.lastError = nil
        }

        ioQueue.async { [weak self] in
            guard let self = self else { return }
            guard self.fileHandle == nil else { return }

            guard let docsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
                DispatchQueue.main.async {
                    self.lastError = "无法访问应用 Documents 目录"
                }
                return
            }

            let fileName = "taillight_log_\(self.fileNameFormatter.string(from: now)).csv"
            let fileURL = docsURL.appendingPathComponent(fileName)

            do {
                if !FileManager.default.fileExists(atPath: docsURL.path) {
                    try FileManager.default.createDirectory(at: docsURL, withIntermediateDirectories: true)
                }
                guard FileManager.default.createFile(atPath: fileURL.path, contents: nil) else {
                    throw NSError(domain: "TelemetryLogRecorder", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "创建日志文件失败: \(fileName)"
                    ])
                }

                let handle = try FileHandle(forWritingTo: fileURL)
                if let headerData = Self.csvHeader.data(using: .utf8) {
                    try handle.write(contentsOf: headerData)
                }
                try handle.synchronize()

                self.fileHandle = handle
                self.activeFileURL = fileURL
                self.recordingStartTime = now
                self.packetCount = 0
                self.markerCount = 0
                self.unsyncedCount = 0
                self.prevBraking = nil
                self.prevBrakeLight = nil
                self.prevLaunching = nil

                let files = self.scanSavedFiles()
                DispatchQueue.main.async {
                    self.isRecording = true
                    self.currentFileURL = fileURL
                    self.currentFileName = fileName
                    self.recordedPacketCount = 0
                    self.recordedMarkerCount = 0
                    self.elapsedSeconds = 0
                    self.savedFiles = files
                    self.startElapsedTimer(startDate: now)
                }
            } catch {
                DispatchQueue.main.async {
                    self.lastError = "启动录制失败: \(error.localizedDescription)"
                }
            }
        }
    }

    func append(packet: TelemetryPacket, transport: String, rxHz: Int) {
        let now = Date()
        ioQueue.async { [weak self] in
            guard let self = self,
                  let handle = self.fileHandle,
                  let start = self.recordingStartTime else {
                return
            }

            let elapsed = max(0.0, now.timeIntervalSince(start))
            let ts = self.isoFormatter.string(from: now)
            let elapsedStr = String(format: "%.3f", locale: self.posixLocale, elapsed)
            let flagsHex = String(format: "0x%02X", locale: self.posixLocale, packet.flags)
            let aNetStr = String(format: "%+.3f", locale: self.posixLocale, packet.netDecelG)
            let axStr = String(format: "%+.3f", locale: self.posixLocale, packet.axG)
            let ayStr = String(format: "%+.3f", locale: self.posixLocale, packet.ayG)
            let azStr = String(format: "%+.3f", locale: self.posixLocale, packet.azG)
            let pitchStr = String(format: "%+.1f", locale: self.posixLocale, packet.pitchRateDps)
            let gBaseStr = String(format: "%+.3f", locale: self.posixLocale, packet.gBaseG)
            let slopeStr = String(format: "%+.1f", locale: self.posixLocale, packet.slopeDegrees)
            let safeTransport = self.csvEscape(transport)

            let line = "\(ts),\(elapsedStr),DATA,,\(packet.packetSeq),\(flagsHex)," +
                "\(packet.isBraking ? 1 : 0),\(packet.isBrakeLightOn ? 1 : 0)," +
                "\(packet.isStopped ? 1 : 0),\(packet.isLaunching ? 1 : 0)," +
                "\(packet.isShockGate ? 1 : 0),\(packet.isCalibrated ? 1 : 0)," +
                "\(packet.brakeSeq),\(packet.launchSeq)," +
                "\(aNetStr),\(axStr),\(ayStr),\(azStr),\(pitchStr),\(gBaseStr),\(slopeStr)," +
                "\(packet.vAccPermille),\(packet.vibMg),\(safeTransport),\(rxHz)\n"

            let stateJumped = (self.prevBraking != nil && self.prevBraking != packet.isBraking)
                || (self.prevBrakeLight != nil && self.prevBrakeLight != packet.isBrakeLightOn)
                || (self.prevLaunching != nil && self.prevLaunching != packet.isLaunching)

            self.prevBraking = packet.isBraking
            self.prevBrakeLight = packet.isBrakeLightOn
            self.prevLaunching = packet.isLaunching

            if let data = line.data(using: .utf8) {
                do {
                    try handle.write(contentsOf: data)
                    self.packetCount += 1
                    self.unsyncedCount += 1
                    if stateJumped || self.unsyncedCount >= 10 {
                        try handle.synchronize()
                        self.unsyncedCount = 0
                    }
                    let count = self.packetCount
                    DispatchQueue.main.async {
                        self.recordedPacketCount = count
                    }
                } catch {
                    DispatchQueue.main.async {
                        self.lastError = "写入日志失败: \(error.localizedDescription)"
                    }
                }
            }
        }
    }

    func addMarker(note: String = "MANUAL_MARK") {
        let now = Date()
        ioQueue.async { [weak self] in
            guard let self = self,
                  let handle = self.fileHandle,
                  let start = self.recordingStartTime else {
                return
            }

            let line = self.formatMarkerLine(date: now, startDate: start, note: note)
            if let data = line.data(using: .utf8) {
                do {
                    try handle.write(contentsOf: data)
                    try handle.synchronize()
                    self.unsyncedCount = 0
                    self.markerCount += 1
                    let count = self.markerCount
                    DispatchQueue.main.async {
                        self.recordedMarkerCount = count
                    }
                } catch {
                    DispatchQueue.main.async {
                        self.lastError = "写入打点失败: \(error.localizedDescription)"
                    }
                }
            }
        }
    }

    func stopRecording() {
        let now = Date()
        DispatchQueue.main.async {
            self.elapsedTimer?.invalidate()
            self.elapsedTimer = nil
        }

        ioQueue.async { [weak self] in
            guard let self = self else { return }
            if let handle = self.fileHandle {
                if let start = self.recordingStartTime {
                    let stopLine = self.formatMarkerLine(date: now, startDate: start, note: "STOP")
                    if let data = stopLine.data(using: .utf8) {
                        try? handle.write(contentsOf: data)
                    }
                }
                try? handle.synchronize()
                try? handle.close()
            }

            self.fileHandle = nil
            self.activeFileURL = nil
            self.recordingStartTime = nil
            self.unsyncedCount = 0
            self.prevBraking = nil
            self.prevBrakeLight = nil
            self.prevLaunching = nil

            let files = self.scanSavedFiles()
            DispatchQueue.main.async {
                self.isRecording = false
                self.currentFileURL = nil
                self.currentFileName = ""
                self.savedFiles = files
            }
        }
    }

    func refreshSavedFiles() {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            let files = self.scanSavedFiles()
            DispatchQueue.main.async {
                self.savedFiles = files
            }
        }
    }

    func deleteFile(_ item: SavedLogFile) {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            if self.fileHandle != nil && self.activeFileURL == item.url {
                DispatchQueue.main.async {
                    self.lastError = "当前正在录制该文件，请先停止录制再删除"
                }
                return
            }
            do {
                if FileManager.default.fileExists(atPath: item.url.path) {
                    try FileManager.default.removeItem(at: item.url)
                }
                let files = self.scanSavedFiles()
                DispatchQueue.main.async {
                    self.savedFiles = files
                    self.lastError = nil
                }
            } catch {
                DispatchQueue.main.async {
                    self.lastError = "删除日志失败: \(error.localizedDescription)"
                }
            }
        }
    }

    private func startElapsedTimer(startDate: Date) {
        elapsedTimer?.invalidate()
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self, self.isRecording else { return }
            self.elapsedSeconds = max(0, Int(Date().timeIntervalSince(startDate)))
        }
    }

    private func formatMarkerLine(date: Date, startDate: Date, note: String) -> String {
        let elapsed = max(0.0, date.timeIntervalSince(startDate))
        let ts = isoFormatter.string(from: date)
        let elapsedStr = String(format: "%.3f", locale: posixLocale, elapsed)
        let safeNote = csvEscape(note)
        // 严格保持 25 列 (4 列有效字段 + 21 个空字段 = 24 个逗号)
        return "\(ts),\(elapsedStr),MARK,\(safeNote),,,,,,,,,,,,,,,,,,,,,\n"
    }

    private func csvEscape(_ value: String) -> String {
        if value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r") {
            let escaped = value.replacingOccurrences(of: "\"", with: "\"\"")
            return "\"\(escaped)\""
        }
        return value
    }

    private func scanSavedFiles() -> [SavedLogFile] {
        guard let docsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return []
        }
        let keys: [URLResourceKey] = [.fileSizeKey, .creationDateKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: docsURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return urls
            .filter { $0.pathExtension.lowercased() == "csv" }
            .compactMap { url -> SavedLogFile? in
                let values = try? url.resourceValues(forKeys: Set(keys))
                let size = Int64(values?.fileSize ?? 0)
                let created = values?.creationDate ?? values?.contentModificationDate ?? Date.distantPast
                return SavedLogFile(
                    url: url,
                    name: url.lastPathComponent,
                    sizeBytes: size,
                    createdAt: created
                )
            }
            .sorted { $0.createdAt > $1.createdAt }
    }
}
