import SwiftUI
import WatchKit

struct ContentView: View {
    @ObservedObject var store: TaillightTelemetryStore
    @StateObject private var runtime = RuntimeSessionManager()
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TabView {
            DashboardPage(store: store, runtime: runtime, isDimmed: isLuminanceReduced)
            SensorSettingsPage(store: store, runtime: runtime)
        }
        .tabViewStyle(.page)
        .onAppear {
            store.startIfNeeded()
            store.setWatchDimmed(isLuminanceReduced)
            runtime.startSession()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                runtime.ensureRunningIfWanted()
                store.handleWatchDidBecomeActive()
            }
        }
        .onChange(of: isLuminanceReduced) { _, dimmed in
            store.setWatchDimmed(dimmed)
        }
    }
}

// MARK: - Page 1: 实时骑行主仪表盘
private struct DashboardPage: View {
    @ObservedObject var store: TaillightTelemetryStore
    @ObservedObject var runtime: RuntimeSessionManager
    let isDimmed: Bool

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
        VStack(spacing: 6) {
            // 1. 顶部连接与保活状态栏
            HStack(spacing: 4) {
                Circle()
                    .fill(store.isConnected ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)

                Text(store.transportBadge)
                    .font(.system(size: 9, weight: .bold, design: .rounded))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(
                        (store.connectionMode == .wifi ? Color.blue : Color.indigo).opacity(0.35)
                    )
                    .cornerRadius(4)

                if store.isConnected {
                    Text("\(store.packetRateHz)Hz")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                    Text(store.signalLabel)
                        .font(.system(size: 10, design: .rounded))
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                } else {
                    Text(store.statusLabel)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                if store.packet.isShockGate && store.isConnected {
                    Text("抗振")
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.purple.opacity(0.35))
                        .cornerRadius(4)
                }

                Image(systemName: runtime.isActive ? "bolt.shield.fill" : "bolt.slash")
                    .font(.system(size: 11))
                    .foregroundColor(runtime.expiringSoon ? .yellow : (runtime.isActive ? .cyan : .gray))
            }

            // 2. 核心状态大横幅 (刹车全红高对比提醒, 点击未连接时立即重连)
            Button {
                if !store.isConnected {
                    store.reconnect()
                } else if runtime.expiringSoon {
                    runtime.startSession()
                }
            } label: {
                VStack(spacing: 2) {
                    HStack(spacing: 6) {
                        Image(systemName: stateIcon)
                            .font(.system(size: 20, weight: .bold))
                        Text(stateTitle)
                            .font(.system(size: 18, weight: .heavy, design: .rounded))
                            .lineLimit(1)
                    }
                    if !store.isConnected, let err = store.lastError {
                        Text(err)
                            .font(.system(size: 9))
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                            .opacity(0.85)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .foregroundColor(store.packet.brakeActiveDisplay && !isDimmed ? .white : stateColor)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(
                            store.packet.brakeActiveDisplay
                                ? (isDimmed ? Color.red.opacity(0.25) : Color.red)
                                : stateColor.opacity(isDimmed ? 0.12 : 0.22)
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(
                            isDimmed && store.packet.brakeActiveDisplay ? Color.red : Color.clear,
                            lineWidth: 2
                        )
                )
            }
            .buttonStyle(.plain)

            // 3. 净减速度 G 值 + Δv 刹车积分进度条
            VStack(spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(String(format: "%+.2f", store.packet.netDecelG))
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundColor(store.packet.brakeActiveDisplay ? .red : .primary)
                    Text("g")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.secondary)

                    Spacer()

                    Text(String(format: "Δv %3.0f%%", store.packet.brakeProgress * 100))
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundColor(.secondary)
                }

                if !isDimmed {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.white.opacity(0.14))
                            Capsule()
                                .fill(barColor(progress: store.packet.brakeProgress, braking: store.packet.brakeActiveDisplay))
                                .frame(width: max(4, geo.size.width * CGFloat(store.packet.brakeProgress)))
                        }
                    }
                    .frame(height: 6)
                }
            }

            Spacer(minLength: 0)

            // 4. 底部三栏关键指标 (刹车计数 / 峰值G / 坡度角)
            HStack(spacing: 4) {
                MetricCell(title: "刹车", value: "\(store.brakeCount)")
                MetricCell(title: "峰值G", value: String(format: "%.2f", store.peakBrakeG))
                MetricCell(title: "坡度", value: String(format: "%+.0f°", store.packet.slopeDegrees))
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(
            store.packet.brakeActiveDisplay && !isDimmed
                ? Color.red.opacity(0.22)
                : Color.clear
        )
    }

    private func barColor(progress: Double, braking: Bool) -> Color {
        if braking || progress >= 0.95 { return .red }
        if progress >= 0.55 { return .orange }
        return .green
    }
}

private struct MetricCell: View {
    let title: String
    let value: String

    var body: some View {
        VStack(spacing: 1) {
            Text(value)
                .font(.system(size: 14, weight: .bold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
            Text(title)
                .font(.system(size: 9))
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 3)
        .background(Color.white.opacity(0.08))
        .cornerRadius(8)
    }
}

// MARK: - Page 2: 连接模式、六轴传感器详情与控制面板
private struct SensorSettingsPage: View {
    @ObservedObject var store: TaillightTelemetryStore
    @ObservedObject var runtime: RuntimeSessionManager

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text("无线连接通道")
                    .font(.footnote.bold())
                    .foregroundColor(.secondary)

                HStack(spacing: 6) {
                    ForEach(ConnectionMode.allCases) { mode in
                        Button {
                            store.setMode(mode)
                        } label: {
                            Text(mode.title)
                                .font(.system(size: 13, weight: .bold, design: .rounded))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(store.connectionMode == mode ? Color.blue : Color.white.opacity(0.10))
                                )
                                .foregroundColor(store.connectionMode == mode ? .white : .secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }

                if store.connectionMode == .wifi {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("手机 BLE 中继状态 (热点模式)")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(.secondary)
                        SensorRow(label: "推送间隔", value: "\(store.watchPollIntervalMs) ms")
                        SensorRow(label: "手机收包", value: "\(store.relayPhoneRxHz) Hz")
                        SensorRow(label: "数据延迟", value: store.isConnected ? "\(store.relayAgeMs) ms" : "--")
                        Text("BLE Notify 直推手表 · 息屏持续提醒")
                            .font(.system(size: 9))
                            .foregroundColor(.secondary)
                    }
                    .padding(6)
                    .background(Color.white.opacity(0.08))
                    .cornerRadius(10)
                }

                Text("传感器实时遥测")
                    .font(.footnote.bold())
                    .foregroundColor(.secondary)

                VStack(spacing: 4) {
                    SensorRow(label: "前向 Ax", value: String(format: "%+.3f g", store.packet.axG))
                    SensorRow(label: "侧向 Ay", value: String(format: "%+.3f g", store.packet.ayG))
                    SensorRow(label: "垂向 Az", value: String(format: "%+.3f g", store.packet.azG))
                    SensorRow(label: "俯仰陀螺", value: String(format: "%+.1f °/s", store.packet.pitchRateDps))
                    SensorRow(label: "重力基线", value: String(format: "%+.3f g", store.packet.gBaseG))
                    SensorRow(label: "路面振动", value: String(format: "%.0f mg", store.packet.vibrationG * 1000))
                    SensorRow(label: "起步次数", value: "\(store.launchCount) 次")
                }
                .padding(6)
                .background(Color.white.opacity(0.08))
                .cornerRadius(10)

                Text("提醒与保活设置")
                    .font(.footnote.bold())
                    .foregroundColor(.secondary)

                Toggle("刹车手腕震动", isOn: $store.hapticOnBrake)
                    .font(.footnote)

                Toggle("起步手腕震动", isOn: $store.hapticOnLaunch)
                    .font(.footnote)

                Button {
                    runtime.toggleSession()
                } label: {
                    HStack {
                        Image(systemName: runtime.isActive ? "bolt.shield.fill" : "bolt.slash")
                        VStack(alignment: .leading, spacing: 1) {
                            Text("垂腕息屏保活")
                                .font(.footnote.bold())
                            Text(runtime.statusNote)
                                .font(.system(size: 10))
                                .foregroundColor(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .tint(runtime.isActive ? .cyan : .gray)

                Text("手表设置→通用→返回时钟→TailLight 设为 1 小时")
                    .font(.system(size: 9))
                    .foregroundColor(.secondary)

                HStack(spacing: 6) {
                    Button("清零统计") {
                        store.resetStats()
                    }
                    .font(.caption2)

                    Button("重连") {
                        store.reconnect()
                    }
                    .font(.caption2)
                    .tint(.green)
                }
            }
            .padding(.horizontal, 4)
        }
    }
}

private struct SensorRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack {
            Text(label)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .monospacedDigit()
        }
    }
}
