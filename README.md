# BikeTaillightWatch — Apple Watch 端独立应用（Stage 1 验证空壳）

本项目为智能自行车 RGB 尾灯配套的 **Apple Watch（watchOS 10+，适配 Series 10）** 独立应用仓库，采用「极简 iOS 伴生壳 + watchOS 单目标纯 SwiftUI」架构。

## 架构说明

- **iOSApp/**：极简 iOS 宿主容器，仅用于承载嵌套的 `Watch/*.app` 以便 Windows 端侧载工具识别。
- **WatchApp/**：运行在 Apple Watch 端的独立应用。当前为 **Stage 1 验证空壳**（仅含界面展示与震动反馈测试按钮），用于验证云端无签名编译与真机侧载链路；验证通过后将在 Stage 2 合入 `CoreBluetooth` 20Hz BLE 遥测仪表盘。
- **project.yml**：XcodeGen 工程描述文件，云端动态生成 `BikeTaillightWatch.xcodeproj`。
- **.github/workflows/build.yml**：GitHub Actions 在 `macos-latest` Runner 上执行无签名编译（`CODE_SIGNING_ALLOWED=NO`）并打包产出 `BikeTaillightWatch-unsigned.ipa`。

> 本仓库为公开构建仓库，不含任何 Apple ID、证书（`.p12`）、描述文件（`.mobileprovision`）及 ESP32 固件源代码。

## 云端编译与 Windows 侧载步骤（WatchBridge）

1. 将本目录推送到 GitHub **公开仓库** 的 `main` 分支，等待 Actions 中的 **Build Unsigned Watch IPA** 任务运行完成。
2. 在 Actions 运行详情页底部 **Artifacts** 下载 `BikeTaillightWatch-unsigned-ipa`，解压得到 `BikeTaillightWatch-unsigned.ipa`。
3. 在 Windows 上确保已安装桌面版 iTunes（非 Microsoft Store 版），使用 USB 数据线连接配对 Apple Watch 的 iPhone。
4. 打开开源侧载工具 **WatchBridge**（`AdminZachary/WatchBridge`），按提示开启手表的**开发者模式**。
5. 将 `BikeTaillightWatch-unsigned.ipa` 拖入 WatchBridge，使用免费 Apple ID 完成本地重签并推送安装到 Apple Watch。
6. 在 Apple Watch Series 10 上打开 **TailLight**，点击 `Haptic Test` 确认手腕震动反馈正常即可。
