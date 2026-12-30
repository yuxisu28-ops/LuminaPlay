# LuminaPlay

![Windows CI](https://github.com/yuxisu28-ops/LuminaPlay/actions/workflows/build-windows.yml/badge.svg)
![License](https://img.shields.io/badge/License-PolyForm%20Noncommercial%201.0.0-orange)
![Platforms](https://img.shields.io/badge/%E5%B9%B3%E5%8F%B0-Windows%20%7C%20macOS%20%7C%20Android%20%7C%20Android%20TV%20%7C%20iOS%20%7C%20OHOS-0067c0)

**参照原项目设计，基于 Flutter 与适配 Flutter 的 Rust 引擎改写的跨平台插件化通用媒体播放器实践项目。**

## 下载与安装

**[→ 前往 Releases 下载最新版](https://github.com/yuxisu28-ops/LuminaPlay/releases/latest)**——推送 `vX.Y.Z` 标签时会自动通过 GitHub Actions 构建并发布全平台产物与 `SHA256SUMS.txt` 校验文件（临时调试包也可在 [Actions](https://github.com/yuxisu28-ops/LuminaPlay/actions) 获取）。

| 平台 | 产物 | 说明 |
| --- | --- | --- |
| Windows (x64) | `LuminaPlay-*-windows-x64.zip` | 便携版，完整解压后运行 `LuminaPlay.exe` |
| macOS (Universal) | `LuminaPlay-*-macos-universal.dmg` | Intel + Apple Silicon 通用 DMG（内嵌 `libovp_ffi.dylib`） |
| Android / Android TV | `LuminaPlay-*-android-arm64-v8a.apk` 等 | 分架构 APK（主流设备选 `arm64-v8a`；单包自动适配触屏与遥控器 D-pad TV 导航） |
| iOS (15+) | `LuminaPlay-*-ios-unsigned.ipa` | 未签名生产包，支持 TrollStore 或自签工具安装 |
| HarmonyOS NEXT (OHOS) | 自签 `.hap`（本地构建） | 已完整适配 `CPF-Flutter` + Rust `aarch64-unknown-linux-ohos` + 原生 `AVPlayer` + `ArkWeb` 隔离登录；通过 DevEco Studio 自动/自签安装（不上架应用市场） |
| Linux | 适配预留 | 可使用桌面 `media_kit` 构建管线自行编译 |

**应用本身不内置任何内容源，不分发第三方插件，也不提供官方源列表。** 首次使用需自行导入插件，无需注册账号；若特定来源要求登录，由对应插件在隔离窗口内提供登录入口。

## 灵感来源与致谢

- **项目改写**：LuminaPlay 参照开源项目 [Minireel/HGhub](https://github.com/Minireel/HGhub) 的架构思路与插件规范，改写为基于 Flutter 与适配 Flutter 的 Rust 引擎的跨平台客户端，**不包含原项目源码**。
- **致谢与兼容**：本项目兼容同类单文件 JS 插件接口生态，在此向原项目作者及社区贡献者致谢。
- **独立关系**：本项目独立维护，与 HGhub 原项目及各类社区编译版无官方隶属或背书关系；使用本客户端遇到的问题请直接在本仓库反馈，**请勿向原项目提交 Issue**。

## 维护范围与社区反馈

维护者主要关注 **跨平台 UI/UX、本地播放引擎集成、个人片库与隐私控制（观看历史 / 继续观看 / 内容范围联动）以及 OVP v1 插件宿主运行时**，不主动跟进任何第三方插件或外部上游接口的持续可用性，也不承诺外部接口及相关内容功能持续可用。

**任何主题的 PR 与 Issues 均可提交。** 维护者会根据时间与精力低频阅读、酌情响应，并逐项决定是否处理或合并。提交不代表一定获得回复或被采纳；接受某次社区贡献，也不代表维护者承担对特定第三方插件或外部站点的持续适配承诺。

本说明用于交代维护者的工作范围与支持边界，不构成对其他开发者的维护要求，也不代表维护者为第三方修改版、插件或独立分发副本提供持续担保。

## 非商业立场

本项目采用 [PolyForm Noncommercial 1.0.0](LICENSE) 许可证，**禁止任何商业用途**，包括销售、广告变现、卡密、VIP、付费解锁，以及作为收费产品或服务的一部分使用；具体授权范围以许可证全文为准。

维护者**不提供商业授权，不接受任何广告、推广、商务合作或其他合作洽谈**，也未授权任何个人或组织以维护者或本项目名义收费、招揽业务。社区技术贡献与问题反馈不属于商务合作。

## 项目说明与责任边界

- 本仓库记录个人跨平台技术实践，涵盖界面交互、本地视频播放、网络请求调度与沙盒插件宿主等实现。维护者不运营内容托管服务，不参与外部音视频内容的制作、上传、分发或经营。
- 项目与任何外部站点、内容提供者及其权利方不存在官方隶属、代理或背书关系。涉及第三方名称、标识或内容时，相关权利仍归各自权利人；源码公开不代表已取得任何第三方内容的使用或传播授权。
- 软件按现状提供。在适用法律允许的范围内，维护者不保证其完整性、准确性、安全性、适用性或持续可用性，也不承诺修复、更新或响应期限。
- 第三方修改、分发、插件编写、宣传或经营行为不代表维护者的意见或授权；维护者无法控制独立副本及其后续行为。本项目的信息以[本仓库](https://github.com/yuxisu28-ops/LuminaPlay)的公开记录为准。
- 以上说明用于澄清项目性质、维护范围与授权边界，不替代适用法律，也不排除依法应承担的责任。软件许可证仅涉及本仓库代码权利，不构成对任何第三方内容或服务的授权。

## 官方通知与权益反馈

维护者尊重各方合法权益，**将积极响应来自 GitHub 平台、版权方及其授权代表、有关机构或公众组织的正式通知与合理关切**。此类事项不适用普通功能反馈的低频处理安排。

可通过 [GitHub Issues](https://github.com/yuxisu28-ops/LuminaPlay/issues) 或平台正式渠道联系，说明相关主体、涉及内容、具体诉求及可核实依据。涉及个人信息或非公开材料时，可先提出联系请求，再协商适当的沟通方式。

收到通知后，维护者会尽快核实、沟通并配合处理，视具体情况采取修改或移除相关内容、暂停相关功能、停止维护、归档或调整仓库可见性等措施。处理范围限于维护者能够控制的仓库与渠道，不承诺控制已独立分发的副本。

## 技术与目录

| 层 | 技术 |
| --- | --- |
| 应用框架 | Flutter 3.50.4 / OHOS 3.41.9+ohos (`CPF-Flutter`)、Rust |
| 界面与导航 | Material 3、5 套动态主题、`dpad` TV 遥控焦点系统 |
| 播放引擎 | `media_kit`（`libmpv`，支持桌面 `auto-copy` / `auto-safe` / 软解切换） / OHOS 原生 `AVPlayer`（`TextureRegistry`） |
| 插件运行时与网络 | QuickJS（`rquickjs`）、`reqwest`、`rustls`、`axum` 本地代理服务 |

```text
crates/              零 UI 依赖的 Rust 内核工作区（model / runtime / net / store / media / manager / cli / ffi）
app/                 Flutter 跨平台客户端（Android / TV / iOS / macOS / Windows / Linux / OHOS）
scripts/             各平台 Rust 动态库 / xcframework 编译与回归脚本
docs/                OVP v1 插件协议规范、示例插件与多平台构建指南
.github/workflows/   GitHub Actions 自动构建配置（Windows x64 等）
```

## 本地开发与构建

基础环境：Rust 稳定版（含目标平台 target）、Flutter `3.50.4`（推荐使用 FVM 管理），以及对应目标平台的原生编译工具链（Xcode / CocoaPods、Android SDK / NDK、Visual Studio 2022 C++ 工作负载）。

```bash
# 1. Rust 内核测试
cargo test --workspace

# 2. Flutter 静态检查与测试
cd app
fvm flutter analyze
fvm flutter test
```

```bash
# Android（x86_64 / arm64-v8a / armeabi-v7a）
./scripts/build-android-rust.sh
cd app && fvm flutter build apk --release

# iOS（真机 + 模拟器 OvpFfi.xcframework）
./scripts/build-ios-rust.sh
cd app && fvm flutter build ios --release

# macOS（libovp_ffi.dylib）
./scripts/build-macos-rust.sh
cd app && fvm flutter build macos --release
```

```powershell
# Windows x64（PowerShell）
.\scripts\build-windows-rust.ps1
cd app
flutter build windows --release
```

```bash
# HarmonyOS NEXT（需 DevEco Studio + FVM 管理 CPF-Flutter/flutter_flutter 为 custom_ohos）
rustup target add aarch64-unknown-linux-ohos
./scripts/build-ohos-rust.sh --release
# 在 DevEco Studio 打开 app/ohos，配置「文件 → 项目结构 → Signing Configs → 自动生成签名」后执行：
cd app && cp pubspec_overrides.ohos.yaml pubspec_overrides.yaml && fvm spawn custom_ohos pub get && fvm spawn custom_ohos build hap --release
```

相关文档：
- 插件协议与类型定义：[OVP v1 协议规范](docs/protocol/README.md) · [ovp-v1.d.ts](docs/protocol/ovp-v1.d.ts)
- 多平台编译说明：[MULTIPLATFORM_BUILD.md](docs/MULTIPLATFORM_BUILD.md)
- Windows CI 工作流：[build-windows.yml](.github/workflows/build-windows.yml)

## 许可证

本项目采用 [PolyForm Noncommercial 1.0.0](LICENSE) 许可证。本页说明不替代许可证全文，也不另行增加用户或开发者行为规范。
