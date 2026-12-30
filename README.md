<p align="center">
  <img src="app/macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_256.png" width="88" alt="LuminaPlay" />
</p>

<h1 align="center">LuminaPlay</h1>

<p align="center">
  兼容 <strong>HGhub</strong> 插件生态的 <strong>Flutter + Rust</strong> 原生跨平台媒体播放器 — 全平台开箱即用安装包<br />
  <sub>Cross-platform Flutter &amp; Rust media player compatible with HGhub plugins (Windows / macOS / Android / Android TV / iOS / HarmonyOS NEXT)</sub>
</p>

<p align="center">
  <a href="https://github.com/yuxisu28-ops/LuminaPlay/releases/latest"><img src="https://img.shields.io/github/v/release/yuxisu28-ops/LuminaPlay" alt="Latest Release" /></a>
  <a href="https://github.com/yuxisu28-ops/LuminaPlay/actions/workflows/release.yml"><img src="https://github.com/yuxisu28-ops/LuminaPlay/actions/workflows/release.yml/badge.svg" alt="Release Workflow" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-PolyForm%20Noncommercial%201.0.0-orange" alt="License" /></a>
  <img src="https://img.shields.io/badge/Platforms-Windows%20%7C%20macOS%20%7C%20Android%20%7C%20TV%20%7C%20iOS%20%7C%20HarmonyOS%20NEXT-0067c0" alt="Platforms" />
</p>

<p align="center">
  <a href="#下载与安装">下载与安装</a> ·
  <a href="#核心亮点">核心亮点</a> ·
  <a href="#灵感来源许可证与声明">声明与许可</a> ·
  <a href="#本地构建与文档">构建文档</a> ·
  <a href="https://github.com/yuxisu28-ops/LuminaPlay/issues">反馈问题</a>
</p>

## 核心亮点

- **全 6 端原生支持 & 开箱即用**：覆盖 Windows (x64)、macOS（Apple Silicon + Intel 通用）、Android、Android TV（遥控器 D-pad）、iOS 与 HarmonyOS NEXT（鸿蒙原生），Releases 直接提供多端安装包。
- **原生高性能播放内核**：桌面与移动端基于 `media_kit`（`libmpv`，支持硬解 / 软解切换），鸿蒙端使用原生 `AVPlayer`（`TextureRegistry`）。
- **影院级 UI 与播放交互**：暗黑影院视觉与多套动态主题；支持选集、换线、跨源换源、全屏 / 竖屏播放、触控与快捷控制。
- **隐私可控的个人片库**：收藏、观看历史与继续观看支持设置页独立开关并与内容范围联动；站点登录走独立隔离窗口。
- **兼容 HGhub 插件生态**：参照原项目架构，修改为适配 Flutter 的 Rust 引擎（`QuickJS` + `reqwest` / `rustls` + 本地代理），兼容同类单文件 JS 插件接口。

## 下载与安装

**[→ 前往 Releases 下载最新版](https://github.com/yuxisu28-ops/LuminaPlay/releases/latest)**（提供 `SHA256SUMS.txt` 校验文件；临时构建产物可在 [Actions](https://github.com/yuxisu28-ops/LuminaPlay/actions) 获取）。

| 平台 | 产物 | 说明 |
| --- | --- | --- |
| Windows (x64) | `LuminaPlay-*-windows-x64.zip` | 便携版，完整解压后运行 `LuminaPlay.exe` |
| macOS (Universal) | `LuminaPlay-*-macos-universal.dmg` | Apple Silicon + Intel 通用 DMG |
| Android / Android TV | `LuminaPlay-*-android-arm64-v8a.apk` 等 | 分架构 APK，单包自动适配触屏与 TV 遥控器 |
| iOS (15+) | `LuminaPlay-*-ios-unsigned.ipa` | 未签名包，支持免签或自签安装 |
| HarmonyOS NEXT (arm64) | `LuminaPlay-*-ohos-arm64-unsigned.hap` | 未签名包，自签后安装 |
| Linux | 自行编译 | 可按 [多平台编译指南](docs/MULTIPLATFORM_BUILD.md) 构建 |

### 各平台安装说明

- **macOS**：将应用拖入「应用程序」；若首次打开提示“已损坏”或无法验证，请在终端执行以下命令放行（或在「系统设置 → 隐私与安全性」中允许打开）：
  ```bash
  sudo xattr -rd com.apple.quarantine /Applications/LuminaPlay.app
  ```
- **iOS**：为未签名 `.ipa`，支持 **TrollStore（巨魔商店）** 永久免签安装，或通过 AltStore / SideStore / Sideloadly / 轻松签等工具自签安装。
- **Android / Android TV**：主流手机、平板与较新电视盒子优先选择 `arm64-v8a`；单包自动适配触屏与 TV 遥控器 D-pad 导航。
- **Windows**：完整解压压缩包后运行 `LuminaPlay.exe`；若个别显卡硬解异常或画面闪烁，可在设置中切换解码模式。
- **HarmonyOS NEXT（鸿蒙）**：使用未签名 `.hap`，通过 DevEco Studio 配置自动签名 / 自签后安装（不上架应用市场）。

> **提示：本应用不内置任何内容源，不分发第三方插件，也不提供官方源列表。** 首次使用请前往「插件中心」自行导入插件；若特定来源要求登录，由对应插件在隔离窗口内提供入口。

## 灵感来源、许可证与声明

- **项目来源与独立声明**：LuminaPlay 参照开源项目 [Minireel/HGhub](https://github.com/Minireel/HGhub) 的架构思路与插件规范，改写为基于 Flutter 与适配 Flutter 的 Rust 引擎的跨平台客户端，**不包含原项目源码**。本项目独立维护，与原项目及各类社区分支无官方隶属或背书关系；使用问题请直接在本仓库 [Issues](https://github.com/yuxisu28-ops/LuminaPlay/issues) 反馈，**请勿向原项目提交 Issue**。
- **非商业许可证**：本项目采用 [PolyForm Noncommercial 1.0.0](LICENSE) 许可证，**严禁任何商业用途**（含销售、广告变现、卡密、VIP、付费解锁及作为收费产品或服务的一部分使用），不提供商业授权，也不接受商务合作。
- **免责与权益反馈**：本仓库为个人跨平台技术实践，不运营内容托管服务，不承诺第三方插件或外部站点可用性，软件按现状提供；维护者仅关注播放器宿主与跨平台体验，不主动跟进第三方插件可用性，Issues / PR 低频酌情处理。维护者尊重各方合法权益，积极响应来自 GitHub 平台、版权方及有关机构的正式通知与核实请求，请通过 [Issues](https://github.com/yuxisu28-ops/LuminaPlay/issues) 或平台正式渠道联系。

## 本地构建与文档

技术栈：`Flutter 3.50.4` / `CPF-Flutter OHOS` · `Rust` · `media_kit` / `AVPlayer` · `QuickJS`（`rquickjs`）· `reqwest` / `rustls` · `axum`

```bash
# Rust 内核测试
cargo test --workspace

# Flutter 静态检查与测试
cd app
fvm flutter analyze
fvm flutter test
```

相关文档：
- 插件协议与类型定义：[OVP v1 协议规范](docs/protocol/README.md) · [ovp-v1.d.ts](docs/protocol/ovp-v1.d.ts)
- 各平台详细编译步骤：[多平台编译指南](docs/MULTIPLATFORM_BUILD.md)
- CI 自动构建与发布：[多平台发布工作流](.github/workflows/release.yml)
