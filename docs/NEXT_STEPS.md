# OVP Player 后续工作清单

> **更新日期**：2026-12-23
> **相关文档**：[OPTIMIZATION_ROADMAP.md](./OPTIMIZATION_ROADMAP.md) · [MULTIPLATFORM_BUILD.md](./MULTIPLATFORM_BUILD.md)

---

## 当前已完成基线

- **优化路线图（Batch 1 ～ Batch 4）全部落地**：封面海报与代理会话回收、横屏全屏/续播/连播/静音/跳过片头、Rust HTTP 连接池复用、首页与信息流滑屏即播、分类二级菜单/排序/筛选/下拉刷新/触底翻页/分区视图、媒体预热/HLS 分片预取/单飞刷新、候选确认换源与 Android 外链拉起、日志级别筛选/复制/导出、隔离 WebView 登录、云端库、多架构 Android 与 OHOS 编译脚本。
- **开发者分步测试台（Step 0–5）已彻底移除**：UI、测试台源码、`ovp-ffi` 演示接口与 11 个冗余直接依赖均已清理完毕，`grep` 确认零残留。
- **自动化校验基线**：
  - `cargo test --workspace`：**44/44 通过（0 警告）**
  - `fvm flutter analyze`：**No issues found!**
  - `fvm flutter test`：**17/17 通过（0 警告）**
  - 模拟器 `emulator-5554`：`libovp_ffi.so`（`x86_64` debug，145M）与 APK 已重装验证。

---

## 阶段一｜模拟器端到端回归验收（立即执行）

- [ ] **首页滑屏即播**
  - 验证 `全部可播源` / `单源` / `自选多源` 三种模式取片与上下滑即播。
  - 验证点击暂停/继续、静音切换、收藏按钮，以及切到其他 Tab 或进入详情页后首页音频自动暂停。
- [ ] **分类页与封面墙**
  - 切换多个片源，验证第二栏分类 Tab 不回弹、二级子分类、排序与「筛选」底部弹窗生效。
  - 验证海报墙加载速度、加密/自定义请求头图床正常显示、下拉刷新与触底自动翻页无重复条目。
  - 对仅实现 `home.getSections` 的插件验证分区标题与横向海报行渲染。
- [ ] **详情页播放与记录**
  - 验证横屏沉浸式全屏无系统栏、系统返回键先退出全屏、退出详情恢复竖屏。
  - 验证观看中途退出再进自动续播到上次分集与进度、播完自动连播下一集、默认静音与「跳过片头」按钮。
  - 验证跨来源换源候选弹窗与按 `(season, episodeNumber)` 精确跳转。
- [ ] **「我的」与端内排障**
  - 验证本地收藏、观看历史按最新时间倒序展示，以及「云端库」Tab（针对支持账号同步的插件）。
  - 若遇到某插件报 `400` 或播放失败，前往「插件中心 → 展开插件 → 日志/导出 → `WARN+`/`ERROR`」复制脱敏日志进行定位。

---

## 阶段二｜Android 真机 `arm64-v8a` Release 打包与品牌收口

- [ ] **编译真机精简版 Rust 动态库**
  ```bash
  rustup target add aarch64-linux-android
  ./scripts/build-android-rust.sh --abi arm64-v8a --release
  ```
  - 检查 `app/android/app/src/main/jniLibs/arm64-v8a/libovp_ffi.so` 是否完成 `llvm-strip` 且体积显著下降（相比 145 MB debug 版）。
- [ ] **完善应用身份与 Release 签名**
  - 更新应用显示名称、包名（如需变更 `dev.ovp.ovp_app`）、启动图标与启动页（Splash）。
  - 在 `app/android/app/build.gradle.kts` 配置正式 keystore Release 签名与 ProGuard / R8 规则（注意保留 `media_kit` 与 FFI 调用相关类）。
- [ ] **真机打包与实测**
  ```bash
  cd app && fvm flutter build apk --release --target-platform android-arm64
  ```
  - 在 Android 真机实测硬解播放（确认非模拟器路径下 `media_kit` 画面/字幕/倍速/旋转正常）、内存占用、长时间 HLS 播放与短链自动刷新稳定性。

---

## 阶段三｜全平台扩展落地

### 路线 A｜桌面端（macOS / Windows / Linux）
- [ ] 编译对应平台原生库（`libovp_ffi.dylib` / `ovp_ffi.dll` / `libovp_ffi.so`）并编写打包脚本集成到 Flutter 桌面构建流程。
- [ ] 确认 `media_kit` 在桌面端播放、窗口全屏、键盘快捷键（`1`–`4`、`/`）与缩放体验。
- [ ] 补齐桌面端 `dev.ovp/platform_adapter` 实现（系统浏览器打开外链、桌面隔离 WebView 登录）。

### 路线 B｜鸿蒙社区版 Flutter（OpenHarmony / HarmonyOS）
- [ ] 配置 `OHOS_NDK_HOME`，安装目标并编译原生库：
  ```bash
  rustup target add aarch64-unknown-linux-ohos
  OHOS_NDK_HOME=/path/to/ohos-sdk/native ./scripts/build-ohos-rust.sh --release
  ```
- [ ] 按 [MULTIPLATFORM_BUILD.md](./MULTIPLATFORM_BUILD.md) 在鸿蒙 ArkTS `entry` 实现：
  - `dev.ovp/avplayer` + `dev.ovp/avplayer/events`（基于 `@ohos.multimedia.media.AVPlayer` + `TextureRegistry`）。
  - `dev.ovp/platform_adapter`（`openExternalUrl`、`openIsolatedWebLogin`、`pickPluginFiles`、`pickPluginDirectory`）。
- [ ] 在鸿蒙设备/模拟器验证 `libovp_ffi.so` 加载、JS 插件执行、回环代理 HLS 播放与前后台切换。

### 路线 C｜iOS
- [ ] 基于 `ovp-ffi` 的 `staticlib` 产出真机/模拟器 XCFramework。
- [ ] 集成 Xcode 链接配置、`OvpPlatformAdapter`（外链与隔离 `WKWebView` 登录）并完成真机签名实测。

---

## 阶段四｜工程化、CI 与开源发布准备

- [ ] **仓库隔离与合规复核**
  - 将 `ovp_player/` 独立初始化 Git 仓库并推送，确保与参考目录 `HGhub/` 物理隔离。
  - 复核全仓库 Clean-Room MIT 合规性、许可证声明与依赖清单。
- [ ] **文档完善**
  - 更新根目录 `README.md`（功能特性、多端构建入口、插件开发与安全模型说明）。
  - 整理面向插件作者的协议示例与调试指南（结合 `ovp-cli`）。
- [ ] **CI 自动化与插件回归**
  - 配置 GitHub Actions：自动执行 `cargo test --workspace`、`fvm flutter analyze`、`fvm flutter test` 与脚本语法检查（`bash -n`）。
  - 使用 `ovp-cli` 定期对常用合规插件跑冒烟回归，及时发现上游站点变化或协议兼容性问题。
