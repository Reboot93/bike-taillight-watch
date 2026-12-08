# BikeTaillightWatch — iPhone + Apple Watch 双端实时遥测应用

本项目为智能自行车 RGB 尾灯配套的 **iOS 17+ & watchOS 10+** 双端共源码应用（共享 `Shared/` 核心模块，维持 2 个 App ID，兼容免费 Apple ID 侧载）。支持 **WiFi HTTP（默认，抗天线衰减 + 代理自动回退）** 与 **BLE（封存备用）** 双通道实时切换。

## 通信协议（复用 20-Byte 二进制帧 `<BBhhhhhhHHH`）

- **WiFi 模式（推荐，`Config.DEBUG = True` 且 `DEBUG_TRANSPORT = "wifi"`）**：
  - 默认 SoftAP 热点：`bike-taillight`（默认开放热点，IP `192.168.4.1`，端口 `80`）
  - `GET /stream`：23 Bytes 定长帧流（`0xAA 0x55` + 20B 负载 + 1B XOR 校验），10Hz 周期推送 + 刹车/起步边沿立即补发
  - `GET /telem`：20 Bytes HTTP/1.1 Keep-Alive 单帧快取（当 watchOS 借道 iPhone 代理发生缓冲时 `600ms` 内自动无感切换至此通道）
  - `GET /status`：JSON 诊断状态
- **BLE 模式（封存备用，`Config.DEBUG = True` 且 `DEBUG_TRANSPORT = "ble"`）**：
  - 设备名称：`bike-taillight`，Service `0xFFF0`，Characteristic `0xFFF1`（20 Bytes Notify）

## 功能概览

- **Apple Watch 端（`WatchApp/`）**：
  - 第 1 页（主仪表盘）：通道角标（`WiFi` / `WiFi·Poll` / `BLE`）、包率 `Hz`、延迟/信号（`ms` / `dB`）、5 态高对比横幅（刹车全红高亮）、净减速度 G 值、`Δv` 触发进度条、刹车次数 / 峰值 G / 坡度角，适配 Series 10 常亮屏。
  - 第 2 页（连接与六轴详情）：`WiFi` / `BLE` 实时切换、IP 编辑与默认 AP 一键恢复、六轴实时数据、手腕震动开关、`WKExtendedRuntimeSession` 垂腕息屏保活、统计清零与重连。
- **iPhone 端（`iOSApp/`）**：
  - 完整同步 Watch 端全部遥测仪表盘、4 栏核心统计（刹车/起步/峰值G/坡度）、六轴实时传感器卡片、`WiFi` / `BLE` 切换与 IP 配置、手机触觉震动提醒与「骑行屏幕常亮保活」开关。

## 使用与 Windows 侧载

1. 开启尾灯调试：在 `firmware/config.py` 设置 `DEBUG = True`（日常骑行保持 `DEBUG = False`，零射频功耗）。
2. iPhone / Apple Watch 连接热点 `bike-taillight`，打开 **TailLight** 即可自动连上 `192.168.4.1`。
3. 建议在 Apple Watch **设置 → 通用 → 返回表盘** 中将 **TailLight** 设为 **1 小时**。
4. 从 GitHub Actions 下载 `BikeTaillightWatch-unsigned-ipa` 并解压，使用 **WatchBridge**（`AdminZachary/WatchBridge`）连接配对 iPhone，拖入 `.ipa` 用免费 Apple ID 重签安装。
