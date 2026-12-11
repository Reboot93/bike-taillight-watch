import SwiftUI

struct iOSContentView: View {
    @ObservedObject var store: TaillightTelemetryStore
    @ObservedObject var keepAwake: ScreenKeepAwakeManager
    @State private var portInput: String = "45678"
    @FocusState private var isPortFieldFocused: Bool

    private var watchStatusText: String {
        if store.isWatchBLERelayConnected {
            return store.isWatchReachable ? "Watch BLE 已连通" : "Watch BLE 息屏同步中"
        }
        if !store.isWatchSupported { return store.bleRelayStatusNote }
        if !store.isWatchPaired { return "未配对" }
        if !store.isWatchAppInstalled { return "未安装手表端" }
        if store.isWatchReachable { return "Watch 在线(待BLE订阅)" }
        if store.isWatchRecentlyPolling { return "Watch 息屏同步中" }
        return store.bleRelayStatusNote
    }

    private var watchStatusColor: Color {
        if store.isWatchBLERelayConnected { return store.isWatchReachable ? .green : .teal }
        if store.isWatchReachable { return .orange }
        if store.isWatchRecentlyPolling { return .teal }
        if store.isWatchPaired && store.isWatchAppInstalled { return .orange }
        return .secondary
    }

    private var stateColor: Color {
        guard store.isConnected else { return .orange }
        let p = store.packet
        if p.brakeActiveDisplay { return .red }
        if p.isLaunching { return .mint }
        if p.isStopped { return .yellow }
        return .green
    }

    private var stateTitle: String {
        guard store.isConnected else { return store.statusLabel }
        let p = store.packet
        if !p.isCalibrated { return "IMU 校准中" }
        if p.brakeActiveDisplay { return "刹 车 中" }
        if p.isLaunching { return "起 步 ↑" }
        if p.isStopped { return "静 止 待 发" }
        return "正 常 骑 行"
    }

    private var stateIcon: String {
        guard store.isConnected else { return "antenna.radiowaves.left.and.right" }
        let p = store.packet
        if p.brakeActiveDisplay { return "exclamationmark.octagon.fill" }
        if p.isLaunching { return "arrow.up.circle.fill" }
        if p.isStopped { return "pause.circle.fill" }
        return "bicycle.circle.fill"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    // 1. 顶部连接状态栏
                    statusBarCard

                    // 2. 核心状态大横幅 (刹车全红高亮警示)
                    Button {
                        if !store.isConnected {
                            store.reconnect()
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: stateIcon)
                                .font(.system(size: 32, weight: .bold))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(stateTitle)
                                    .font(.system(size: 28, weight: .heavy, design: .rounded))
                                if !store.isConnected {
                                    Text(store.lastError ?? "点击立即重连尾灯")
                                        .font(.caption)
                                        .lineLimit(2)
                                        .opacity(0.85)
                                }
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 16)
                        .foregroundColor(store.packet.brakeActiveDisplay ? .white : stateColor)
                        .background(
                            RoundedRectangle(cornerRadius: 16)
                                .fill(
                                    store.packet.brakeActiveDisplay
                                        ? Color.red
                                        : stateColor.opacity(0.18)
                                )
                        )
                    }
                    .buttonStyle(.plain)

                    // 3. 净减速度 G 值 + Δv 积分阈值进度条
                    VStack(spacing: 8) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(String(format: "%+.2f", store.packet.netDecelG))
                                .font(.system(size: 46, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundColor(store.packet.brakeActiveDisplay ? .red : .primary)
                            Text("g")
                                .font(.title3.weight(.semibold))
                                .foregroundColor(.secondary)

                            Spacer()

                            VStack(alignment: .trailing, spacing: 2) {
                                Text(String(format: "Δv %3.0f%%", store.packet.brakeProgress * 100))
                                    .font(.headline.monospacedDigit())
                                Text("包序号 #\(store.packet.packetSeq)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(.secondary)
                            }
                        }

                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(Color.secondary.opacity(0.2))
                                Capsule()
                                    .fill(barColor(progress: store.packet.brakeProgress, braking: store.packet.brakeActiveDisplay))
                                    .frame(width: max(6, geo.size.width * CGFloat(store.packet.brakeProgress)))
                            }
                        }
                        .frame(height: 10)
                    }
                    .padding(14)
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(16)

                    // 4. 4栏核心统计
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 10) {
                        iOSMetricCell(title: "刹车次数", value: "\(store.brakeCount)")
                        iOSMetricCell(title: "起步次数", value: "\(store.launchCount)")
                        iOSMetricCell(title: "峰值 G", value: String(format: "%.2f", store.peakBrakeG))
                        iOSMetricCell(title: "坡度角", value: String(format: "%+.0f°", store.packet.slopeDegrees))
                    }

                    // 4.5 遥测日志录制与导出控制台
                    TelemetryLoggerCard(recorder: store.logRecorder)

                    // 5. 六轴实时传感器卡片
                    VStack(alignment: .leading, spacing: 10) {
                        Text("六轴实时传感器")
                            .font(.subheadline.bold())
                            .foregroundColor(.secondary)

                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                            iOSSensorCell(label: "前向 Ax", value: String(format: "%+.3f g", store.packet.axG))
                            iOSSensorCell(label: "侧向 Ay", value: String(format: "%+.3f g", store.packet.ayG))
                            iOSSensorCell(label: "垂向 Az", value: String(format: "%+.3f g", store.packet.azG))
                            iOSSensorCell(label: "俯仰陀螺", value: String(format: "%+.1f °/s", store.packet.pitchRateDps))
                            iOSSensorCell(label: "重力基线", value: String(format: "%+.3f g", store.packet.gBaseG))
                            iOSSensorCell(label: "路面振动", value: String(format: "%.0f mg", store.packet.vibrationG * 1000))
                        }
                    }
                    .padding(14)
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(16)

                    // 6. 无线连接通道与热点中继控制台
                    VStack(alignment: .leading, spacing: 10) {
                        Text("热点中继控制台")
                            .font(.subheadline.bold())
                            .foregroundColor(.secondary)

                        Picker("连接模式", selection: Binding(
                            get: { store.connectionMode },
                            set: { store.setMode($0) }
                        )) {
                            ForEach(ConnectionMode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)

                        if store.connectionMode == .wifi {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text("Watch 拉取间隔")
                                        .font(.caption.weight(.medium))
                                    Spacer()
                                    Text("默认 500ms · 事件即时推送")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }

                                Picker("Watch 拉取间隔", selection: Binding(
                                    get: { store.watchPollIntervalMs },
                                    set: { store.updateWatchPollInterval($0) }
                                )) {
                                    Text("200 ms").tag(200)
                                    Text("500 ms").tag(500)
                                    Text("1000 ms").tag(1000)
                                }
                                .pickerStyle(.segmented)
                            }

                            HStack(spacing: 8) {
                                Text("UDP 端口")
                                    .font(.caption)
                                    .foregroundColor(.secondary)

                                TextField("45678", text: $portInput)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(.subheadline, design: .monospaced))
                                    .keyboardType(.numberPad)
                                    .focused($isPortFieldFocused)
                                    .onSubmit {
                                        applyPortInput()
                                    }

                                Button("应用") {
                                    isPortFieldFocused = false
                                    applyPortInput()
                                }
                                .buttonStyle(.borderedProminent)

                                Button("默认") {
                                    isPortFieldFocused = false
                                    portInput = "45678"
                                    store.updateWiFiListenPort(45678)
                                }
                                .buttonStyle(.bordered)
                            }

                            VStack(spacing: 6) {
                                HStack {
                                    Text("尾灯源 IP")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                    Spacer()
                                    Text(store.tailLightSourceIP ?? "等待推送...")
                                        .font(.system(.caption, design: .monospaced).weight(.semibold))
                                }
                                HStack {
                                    Text("Watch 中继")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                    Spacer()
                                    Text(watchStatusText)
                                        .font(.caption.weight(.semibold))
                                        .foregroundColor(watchStatusColor)
                                }
                                HStack {
                                    Text("BLE 从机广播")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                    Spacer()
                                    Text(store.bleRelayStatusNote)
                                        .font(.caption2.weight(.medium))
                                        .foregroundColor(.secondary)
                                }
                            }
                            .padding(10)
                            .background(Color(.tertiarySystemBackground))
                            .cornerRadius(10)

                            VStack(alignment: .leading, spacing: 3) {
                                Text("热点自检清单")
                                    .font(.caption2.bold())
                                    .foregroundColor(.secondary)
                                Text("1. 开启个人热点：名称 Xperia1 mark5，密码 Reboot93")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                Text("2. iPhone 个人热点需打开「最大兼容性 (2.4GHz)」")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                Text("3. 骑行时建议开启上方「屏幕常亮保活」，锁屏后可切 BLE")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        } else {
                            Text("提示: BLE 模式需固件设置 DEBUG=True 且 DEBUG_TRANSPORT=\"ble\"。")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(14)
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(16)

                    // 7. 震动反馈、屏幕常亮与操作按钮
                    VStack(spacing: 10) {
                        Toggle("刹车手机震动", isOn: $store.hapticOnBrake)
                        Toggle("起步手机震动", isOn: $store.hapticOnLaunch)
                        Toggle("骑行屏幕常亮保活", isOn: $keepAwake.keepAwakeEnabled)

                        Divider()

                        HStack(spacing: 12) {
                            Button("清零统计") {
                                store.resetStats()
                            }
                            .buttonStyle(.bordered)
                            .frame(maxWidth: .infinity)

                            Button("重新连接") {
                                store.reconnect()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.green)
                            .frame(maxWidth: .infinity)
                        }
                    }
                    .padding(14)
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(16)
                }
                .padding()
            }
            .background(
                store.packet.brakeActiveDisplay
                    ? Color.red.opacity(0.18).ignoresSafeArea()
                    : Color(.systemBackground).ignoresSafeArea()
            )
            .navigationTitle("TailLight 遥测")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                portInput = "\(store.wifiListenPort)"
                store.startIfNeeded()
                keepAwake.applyIdleTimer()
            }
        }
    }

    private var statusBarCard: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(store.isConnected ? Color.green : Color.orange)
                .frame(width: 9, height: 9)

            Text(store.transportBadge)
                .font(.caption.bold())
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    (store.connectionMode == .wifi ? Color.blue : Color.indigo).opacity(0.2)
                )
                .foregroundColor(store.connectionMode == .wifi ? .blue : .indigo)
                .cornerRadius(6)

            Text(store.isConnected ? "\(store.packetRateHz) Hz · \(store.signalLabel)" : store.statusLabel)
                .font(.subheadline.monospacedDigit())
                .foregroundColor(.secondary)

            Spacer()

            if store.packet.isShockGate && store.isConnected {
                Text("抗振")
                    .font(.caption2.bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.purple.opacity(0.25))
                    .foregroundColor(.purple)
                    .cornerRadius(5)
            }

            if store.packet.isCalibrated && store.isConnected {
                Text("已校准")
                    .font(.caption2.bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.green.opacity(0.2))
                    .foregroundColor(.green)
                    .cornerRadius(5)
            }

            Image(systemName: keepAwake.isActive ? "sun.max.fill" : "moon.zzz")
                .foregroundColor(keepAwake.isActive ? .orange : .gray)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
    }

    private func applyPortInput() {
        if let port = Int(portInput.trimmingCharacters(in: .whitespacesAndNewlines)) {
            let clamped = max(1024, min(65535, port))
            portInput = "\(clamped)"
            store.updateWiFiListenPort(clamped)
        } else {
            portInput = "\(store.wifiListenPort)"
        }
    }

    private func barColor(progress: Double, braking: Bool) -> Color {
        if braking || progress >= 0.95 { return .red }
        if progress >= 0.55 { return .orange }
        return .green
    }
}

private struct iOSMetricCell: View {
    let title: String
    let value: String

    var body: some View {
        VStack(spacing: 3) {
            Text(value)
                .font(.system(size: 18, weight: .bold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
            Text(title)
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
    }
}

private struct iOSSensorCell: View {
    let label: String
    let value: String

    var body: some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundColor(.secondary)
            Spacer()
            Text(value)
                .font(.system(.caption, design: .rounded).weight(.semibold))
                .monospacedDigit()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(.tertiarySystemBackground))
        .cornerRadius(8)
    }
}

private struct TelemetryLoggerCard: View {
    @ObservedObject var recorder: TelemetryLogRecorder
    @State private var fileToDelete: SavedLogFile? = nil

    private var formattedElapsed: String {
        let mins = recorder.elapsedSeconds / 60
        let secs = recorder.elapsedSeconds % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("遥测日志录制")
                    .font(.subheadline.bold())
                    .foregroundColor(.secondary)

                Spacer()

                if recorder.isRecording {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 8, height: 8)
                        Text("RECORDING")
                            .font(.caption2.bold())
                            .foregroundColor(.red)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.red.opacity(0.15))
                    .cornerRadius(6)
                } else if !recorder.savedFiles.isEmpty {
                    Text("\(recorder.savedFiles.count) 份日志")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.secondary)
                }
            }

            if recorder.isRecording {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(formattedElapsed)
                            .font(.system(.title3, design: .monospaced).bold())
                            .foregroundColor(.red)
                        Text("·")
                            .foregroundColor(.secondary)
                        Text("\(recorder.recordedPacketCount) 帧")
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                        Spacer()
                        Text("打点 \(recorder.recordedMarkerCount)")
                            .font(.caption.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.orange.opacity(0.2))
                            .foregroundColor(.orange)
                            .cornerRadius(6)
                    }

                    Text(recorder.currentFileName)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(10)
                .background(Color(.tertiarySystemBackground))
                .cornerRadius(10)

                Button {
                    PlatformFeedback.playClick()
                    recorder.stopRecording()
                } label: {
                    Label("停止并保存", systemImage: "stop.circle.fill")
                        .font(.subheadline.bold())
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)

                HStack(spacing: 8) {
                    markerButton(title: "标记异常", note: "MANUAL_MARK", color: .orange)
                    markerButton(title: "温和刹车未亮", note: "GENTLE_BRAKE_MISS", color: .blue)
                    markerButton(title: "过坑假刹", note: "POTHOLE_STUCK", color: .purple)
                }
            } else {
                Button {
                    PlatformFeedback.playClick()
                    recorder.startRecording()
                } label: {
                    Label("开始录制日志", systemImage: "record.circle")
                        .font(.subheadline.bold())
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)
            }

            if let err = recorder.lastError {
                Text(err)
                    .font(.caption2)
                    .foregroundColor(.red)
            }

            if !recorder.savedFiles.isEmpty {
                Divider()

                HStack {
                    Text("已保存日志")
                        .font(.caption.bold())
                        .foregroundColor(.secondary)
                    Spacer()
                    Button {
                        recorder.refreshSavedFiles()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.secondary)
                }

                VStack(spacing: 6) {
                    ForEach(recorder.savedFiles) { file in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(file.name)
                                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text("\(file.formattedSize) · \(file.formattedDate)")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }

                            Spacer()

                            ShareLink(item: file.url) {
                                Image(systemName: "square.and.arrow.up")
                                    .font(.subheadline)
                                    .padding(6)
                            }
                            .buttonStyle(.bordered)

                            Button(role: .destructive) {
                                fileToDelete = file
                            } label: {
                                Image(systemName: "trash")
                                    .font(.subheadline)
                                    .padding(6)
                            }
                            .buttonStyle(.bordered)
                            .disabled(recorder.isRecording && recorder.currentFileURL == file.url)
                        }
                        .padding(8)
                        .background(Color(.tertiarySystemBackground))
                        .cornerRadius(8)
                    }
                }
            }

            Text("日志已保存至「文件」App → 我的 iPhone → TailLight，可直接隔空投送或导出分析")
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .padding(14)
        .background(Color(.secondarySystemBackground))
        .cornerRadius(16)
        .alert("确认删除日志", isPresented: Binding(
            get: { fileToDelete != nil },
            set: { if !$0 { fileToDelete = nil } }
        )) {
            Button("取消", role: .cancel) {
                fileToDelete = nil
            }
            Button("删除", role: .destructive) {
                if let target = fileToDelete {
                    recorder.deleteFile(target)
                }
                fileToDelete = nil
            }
        } message: {
            Text(fileToDelete?.name ?? "")
        }
    }

    private func markerButton(title: String, note: String, color: Color) -> some View {
        Button {
            PlatformFeedback.playClick()
            recorder.addMarker(note: note)
        } label: {
            Text(title)
                .font(.caption2.bold())
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
        }
        .buttonStyle(.bordered)
        .tint(color)
    }
}
