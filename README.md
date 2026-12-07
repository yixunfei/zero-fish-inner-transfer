# zero fish inner transfer

**在 Windows 和 Android 之间直连传文件、文件夹和文字。** 两台设备连上同一个局域网即可使用；没有路由器时，可以让 Android 创建临时 Wi-Fi。应用无需账号或云端中转。

## 下载和安装

首个公开版本是 **v0.1.7**（构建号 8）。请按设备选择对应的安装包。 [GitHub Releases](https://github.com/yixunfei/zero-fish-inner-transfer/releases/latest)

| 平台 | 文件 | 安装方式 |
| --- | --- | --- |
| Windows x64 | `zero-fish-inner-transfer-windows-x64-setup.exe` | 运行安装向导，可分别选择应用目录和数据目录。桌面和开始菜单快捷方式默认开启，登录后启动可选。 |
| Windows x64 | `zero-fish-inner-transfer-windows-x64.zip` | 完整解压后运行 `zero_fish_inner_transfer.exe`，保留同目录下的 DLL 和 `data`。 |
| Android 8.0 及以上，ARM64 | `zero-fish-inner-transfer-android-arm64.apk` | 在手机上打开 APK。如果系统拦截旁加载，在安装界面按提示允许当前来源。 |

Windows 程序和安装器未做 Authenticode 签名。公开 APK 使用项目发布密钥。若设备上已安装使用其他密钥签名的开发版，请先备份数据，再卸载旧版并安装公开版。Android 卸载会删除应用私有数据。可在 PowerShell 用 `Get-FileHash -Algorithm SHA256 <文件路径>` 核对下载文件，预期值见 Release 附件 `SHA256SUMS.txt`。

## 快速开始

1. 两端启动应用并加入同一个局域网。Android 要接收新消息或任务时，请让应用保持在前台。
2. 从「附近设备」选择对方，或在自动发现不可用时输入对方应用显示的 IPv4 地址和端口。首次连接在两端核对五组配对码，都选择「代码一致」。
3. 在会话中发送文字或添加附件，也可在「传输中心」准备一批文件和文本。接收方默认逐批确认，可以为已配对的设备开启自动接收。
4. 从会话附件或传输历史查看进度和逐项结果。收到的文件可在应用中定位，Android 也可另存。

## 传输和会话

- 每批最多发送 128 项、合计 64 GiB。文件夹以标准 ZIP 发送，保留根目录、子目录和空目录。Windows 支持拖放，Android 支持从系统分享菜单导入文件。
- 中断后可在任务中选择「继续传输」。发送端保留原任务时，接收端可使用七天内保存的断点。续传会校验已接收的内容和最终文件。发送端重启后可重新选择来源并重试。
- 会话支持单发、向 2 至 8 个联系人群发文字，以及发送图片和视频附件。本机跨联系人共保留最近 100 条聊天文字，文件传输回执单独保存。Windows 支持粘贴截图并用 `Ctrl+Enter` 发送，Android 可调用系统相机录制视频。
- 在「外观与聊天背景」可切换浅色或深色模式、设置主题色和聊天背景。

## 网络、数据和退出

- 自动发现使用 UDP 47590，连接和传输使用应用显示的 TCP 端口，默认 47591。附近列表为空时，可以先确认 Windows 防火墙是否允许应用访问专用网络，再尝试手动地址。访客 Wi-Fi 的客户端隔离可能同时阻断手动连接。没有路由器时，可从 Android 的「传输中心 → 临时连接」创建 Wi-Fi，再让 Windows 加入。
- Windows 点击窗口关闭按钮会收起到托盘并继续接收。单击托盘图标可恢复窗口，右键选择「退出」可结束进程。
- Windows 默认把收到的文件保存到下载目录的 `Zero 接收`。安装时选用自定义数据根目录后，`profile` 保存身份、配置和传输记录，`received` 是默认收件目录。切换到空数据目录会创建新身份，卸载 Windows 程序会保留数据。
- Android 默认保存在应用接收目录。可通过系统文件夹选择器授权其他位置，或把文件另存到系统目录。
- 两端使用 TLS 1.3 加密连接，通过核对码确认首次配对，并用 SHA-256 校验文件完整性。身份、会话、传输记录与收件保存在本机。启动时若提示身份存储不可读，可先重试。确认重建设备身份后，需要重新配对。 [传输协议](docs/传输协议.md)

## 从源码构建

需要 Flutter **3.44.1**（Dart **3.12.1**）。Windows 构建使用 Visual Studio 的「使用 C++ 的桌面开发」工作负载及其 x64 可再分发运行库，安装器需要 NSIS 3。Android 构建需要 JDK 17 或 21、Android SDK Platform 36、Build Tools 36.0.0 和 NDK 28.2.13676358。

```powershell
git clone https://github.com/yixunfei/zero-fish-inner-transfer.git
cd zero-fish-inner-transfer
flutter doctor -v
flutter pub get
flutter analyze
flutter test --concurrency=1
```

### Windows x64

```powershell
flutter build windows --release
./tools/package-windows.ps1
./tools/package-installer.ps1
```

安装包和便携 ZIP 会写入 `build/dist`。如果 NSIS 不在 PATH 中，可用 `./tools/package-installer.ps1 -MakeNsis 'C:/path/to/makensis.exe'`。便携包自带项目使用的 x64 Visual C++ 运行库。首次启动可用 [验收脚本](tools/verify-windows-release.ps1) 检查包内运行库及接收监听。

### Android ARM64

```powershell
flutter build apk --release --target-platform android-arm64 --split-per-abi
```

输出为 `build/app/outputs/flutter-apk/app-arm64-v8a-release.apk`。本地构建使用 Android 开发签名。自行分发时请用自己的发布密钥签名，并为后续更新保留同一密钥。 [Flutter Android 发布指南](https://docs.flutter.dev/deployment/android)

完成一次 Android 构建后，可以运行原生单元测试。

```powershell
cd android
./gradlew.bat :app:testDebugUnitTest -Ptarget-platform=android-arm64
```

### 源码目录

| 目录 | 内容 |
| --- | --- |
| `lib/ui`、`lib/app` | Flutter 界面、本机配置和平台桥接 |
| `lib/core` | 设备发现、配对、连接、传输和回执 |
| `windows`、`android` | 原生平台集成和构建配置 |
| `test`、`tools` | Flutter 测试、Windows 打包和验收脚本 |

## 反馈与许可证

欢迎在 [GitHub Issues](https://github.com/yixunfei/zero-fish-inner-transfer/issues) 报告问题。请注明应用版本、两端系统、连接方式和复现步骤。

项目使用 [MIT 许可证](LICENSE)。发布包中的 Flutter 依赖和 Microsoft Visual C++ 运行库适用各自的许可条款。
