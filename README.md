<p align="center">
  <img src="app/assets/icon/app_icon.png" width="92" height="92" alt="LuminaPlay 图标" />
</p>

<h1 align="center">LuminaPlay</h1>

<p align="center">一个基于 Flutter 与自研 Rust 内核的跨平台插件化通用视频播放器。</p>

<p align="center">
  <a href="#核心体验">核心体验</a> ·
  <a href="#平台支持">平台支持</a> ·
  <a href="#开始使用">开始使用</a> ·
  <a href="#文档与架构">文档与架构</a> ·
  <a href="#从源码构建">从源码构建</a> ·
  <a href="https://github.com/yuxisu28-ops/LuminaPlay/issues">反馈问题</a>
</p>

LuminaPlay 将浏览、搜索、播放和个人片库整合在同一个轻量客户端中。通过导入单文件 JavaScript 插件，你可以接入不同内容来源，并在手机、平板、桌面电脑与电视端获得统一且适配各端交互习惯的观影体验。

**应用本身不内置任何内容源，不分发第三方插件，也不提供官方源列表。** 首次使用需自行导入插件，无需注册账号；若来源要求登录，由对应插件在隔离窗口内提供登录入口。

## 核心体验

- **全端沉浸式与分栏播放**：
  - **移动端**：手势控制（双击播放/暂停、横向拖动 20s 精确定位、左右侧亮度/音量、长按 2x 倍速锁定）、沉浸式竖屏全屏与顶部安全区适配。
  - **桌面端**：详情页宽屏左右分栏剧场布局（右侧常驻播放线路、清晰度与分页选集面板），鼠标悬停唤起控制栏，支持音量滑块与快捷键（`Space` / `←` `→` / `M` / `F` / `Esc` / `P` `N`）。
  - **TV 端**：遥控器方向键焦点导航、侧边栏、大屏快捷抽屉（选集/倍速/线路）以及局域网手机扫码推送插件与搜片。
- **多来源浏览与聚合搜索**：支持推荐分区、多级分类、筛选与排序、按标签过滤片源、跨源聚合搜索与本地搜索历史；首页源不可用时自动按 `feed.list` → `home.getSections` → `catalog.list` 回退探测。
- **灵活的播放与线路控制**：支持 HLS 与直连视频流、本地代理与资源解密转换、选集/换线/清晰度/倍速切换与跨源换源；桌面端提供 **自动硬解（`auto-copy` / `auto-safe`）/ 软解 + GPU 渲染 / 原生硬解** 可选解码模式。
- **可控的个人片库与内容范围联动**：本地管理收藏、追更、观看历史与继续观看；在设置中提供「观看历史」「继续观看」独立开关，以及「跟随内容范围 / 仅标准内容 / 全部来源」联动策略，关闭后不记录且不展示历史。
- **按需扩展与运维**：支持通过文件、粘贴代码、URL 或清单批量导入插件，支持检查更新、失败回滚、失效插件与 KV 缓存一键清理，以及 5 套可切换 UI 主题风格。
- **更多内容形态**：除点播外，插件还可接入竖屏信息流、直播频道（含 EPG 节目单与换流）以及图文资讯。

具体内容、账号、评论与互动能力取决于你所安装的插件。

## 平台支持

| 平台 | 当前状态 | 关键特性 |
| --- | --- | --- |
| **Android 移动端** | 已实测验证 | `media_kit`（`libmpv`）播放、竖屏全屏、边到边安全区、隔离 WebView 登录 |
| **Android TV** | 已实测验证 | 遥控器焦点导航、默认不静音开播、内容范围默认标准且可切换、扫码推源 |
| **iOS** | 已实测验证 | 通用 `OvpFfi.xcframework`（真机 + 模拟器）、`AVAudioSession`、隔离 `WKWebView` 登录 |
| **macOS** | 已实测验证 | Release AOT、`libovp_ffi.dylib`、系统代理热检测、VideoToolbox 硬解、分栏剧场 |
| **Windows (x64)** | 已实测验证 | GitHub Actions 自动产出绿色 zip、Win32 注册表系统代理、`auto-copy` 防闪烁解码 |
| **Linux / HarmonyOS (OHOS)** | 协议与桥接已预留 | 预留 FFI 动态库命名、OHOS `AVPlayer` 适配层与 NDK 构建脚本，待真机验证 |

## 开始使用

1. **获取应用**：Windows 用户可前往仓库 [Actions](https://github.com/yuxisu28-ops/LuminaPlay/actions) 下载最新 **`LuminaPlay-windows-x64.zip`**，完整解压后双击 `LuminaPlay.exe` 即可运行（其他平台请参考下方[从源码构建](#从源码构建)）。
2. **导入插件**：打开 **插件中心**（移动端从「我的」进入），通过本地文件、粘贴代码、插件 URL 或清单 URL 导入并启用。
3. **开始播放与个性化**：从首页、搜索或分类进入观看；可在 **设置** 中切换主题风格、首页片源模式、内容范围、观看历史/继续观看开关、代理模式以及桌面视频解码模式。

LuminaPlay 仅维护播放器与插件宿主接口，第三方插件与上游站点的可用性由相应来源决定。

## 文档与架构

| 我想…… | 查看文档 |
| --- | --- |
| 了解插件文件结构、宿主 API 与内容模型 | [OVP v1 插件协议规范](docs/protocol/README.md) |
| 获取协议 TypeScript 类型定义 | [ovp-v1.d.ts](docs/protocol/ovp-v1.d.ts) |
| 参考示例插件与清单格式 | [demo-vod.js](docs/examples/demo-vod.js) · [manifest.json](docs/examples/manifest.json) |
| 查看多平台编译与打包说明 | [多平台构建指南](docs/MULTIPLATFORM_BUILD.md) |
| 查看 Windows 自动打包工作流 | [build-windows.yml](.github/workflows/build-windows.yml) |

客户端基于 **Flutter 3.50.4 · Rust · `media_kit` (`libmpv`)** 构建：

- `crates/` — 零 UI 依赖的 Rust 内核工作区（`ovp-model`、`ovp-runtime`、`ovp-net`、`ovp-store`、`ovp-media`、`ovp-manager`、`ovp-cli`、`ovp-ffi`）
- `app/` — Flutter 跨平台客户端（Android / TV / iOS / macOS / Windows / Linux / OHOS 适配）
- `scripts/` — 各平台 Rust 动态库/静态库编译与回归脚本
- `docs/` — OVP v1 插件协议、示例插件与多平台构建文档

## 从源码构建

### 运行测试与静态检查

```bash
# Rust 内核测试
cargo test --workspace

# Flutter 检查与测试（推荐使用 FVM 管理 Flutter 3.50.4）
cd app
fvm flutter analyze
fvm flutter test
```

### 编译各平台 Rust 核心与客户端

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

## 参与与反馈

欢迎通过 [Issues](https://github.com/yuxisu28-ops/LuminaPlay/issues) 反馈问题或提出建议，也欢迎提交 [Pull Request](https://github.com/yuxisu28-ops/LuminaPlay/pulls) 共同改进。提交问题时，请尽量附上操作系统、运行模式（移动端/桌面/TV）以及复现步骤或错误日志。

## 许可证与声明

本项目源码公开，采用 [MIT License](LICENSE)。

- 项目为纯粹的通用播放器与插件运行时工具，**不运营内容托管服务，不内置或分发任何受版权保护的第三方内容及插件**，与外部内容提供者无官方隶属或背书关系。
- 使用者应自行遵守所在地法律法规，并确保所导入的插件与访问的内容来源合法合规。
