# BikeTaillightWatch — Apple Watch 端独立应用（Stage 2 实时 BLE 遥测仪表盘）

本项目为智能自行车 RGB 尾灯配套的 **Apple Watch（watchOS 10+，适配 Series 10）** 独立应用仓库，采用「极简 iOS 伴生壳 + watchOS 单目标纯 SwiftUI」架构，无需依赖 iPhone 端即可由手表通过 `CoreBluetooth` 直连尾灯。

## BLE 通信协议（20 Bytes @ 20Hz）

- **设备名称**：`bike-taillight`
- **Service UUID**：`0xFFF0`
- **Characteristic UUID**：`0xFFF1`（`Read + Notify`，小端序 `<BBhhhhhhHHH`，共 20 字节）
  - Byte `0` (`UInt8` `flags`)：实时刹车 / 刹车灯保持 / 静止预备 / 起步箭头 / 抗振门控 / IMU 校准完成
  - Byte `1` (`UInt8` `event_seq`)：低 4 位刹车边沿计数 (`0..15`)、高 4 位起步边沿计数 (`0..15`)，防漏检短促点刹
  - Bytes `2..13` (`Int16 * 6`)：`a_net_mg`、`ax_fast_mg`、`ay_mg`、`az_mg`、`pitch_dps10`、`g_base_mg`
  - Bytes `14..19` (`UInt16 * 3`)：`v_acc_permille`（`Δv` 触发进度 `0..1000`）、`vib_mg`、`pkt_seq`

## 功能页面

- **第 1 页（主仪表盘）**：BLE 连接率（`Hz`）与信号（`dB`）、高对比度状态横幅（刹车全红 / 起步青绿 / 静止琥珀 / 骑行绿）、净减速度 G 值、`Δv` 触发进度条、刹车次数 / 峰值 G / 坡度角，并支持 Series 10 常亮屏 `isLuminanceReduced` 降噪显示。
- **第 2 页（六轴详情与设置）**：`Ax / Ay / Az`、俯仰陀螺角速度、重力基线、路面振动、起步次数；刹车/起步手腕震动开关、`WKExtendedRuntimeSession`（`physical-therapy` 模式，最长 1 小时）垂腕息屏保活开关、统计清零与重连。

## 使用建议与 Windows 侧载

1. 建议在 Apple Watch 的 **设置 → 通用 → 返回表盘** 中将 **TailLight** 设为 **1 小时**，配合内置保活会话实现骑行期间垂腕不断连。
2. 从 GitHub Actions 下载 `BikeTaillightWatch-unsigned-ipa` 并解压得到 `BikeTaillightWatch-unsigned.ipa`。
3. 使用 **WatchBridge**（`AdminZachary/WatchBridge`）连接配对 iPhone，拖入 `.ipa` 用免费 Apple ID 重签覆盖安装即可。
