# 多端构建与鸿蒙（OHOS）适配指南

## 1. Android 模拟器（x86_64 Debug）
```bash
./scripts/build-android-rust.sh --abi x86_64 --debug
cd app && fvm flutter build apk --debug --target-platform android-x64
adb -s emulator-5554 install -r build/app/outputs/flutter-apk/app-debug.apk
```

## 2. Android 真机与电视（Android 7.0+ / API 24）
`build-android-rust.sh` 默认以 `ANDROID_API=24` 编译（与 Flutter 默认 `minSdk = 24` 对齐），`--release` 默认会调用 NDK `llvm-strip --strip-unneeded` 压缩 `libovp_ffi.so` 体积（可用 `--no-strip` 关闭）。

- **64 位新电视 / 现代手机（`arm64-v8a`）**
```bash
rustup target add aarch64-linux-android
./scripts/build-android-rust.sh --abi arm64-v8a --release
cd app && fvm flutter build apk --release --target-platform android-arm64
```

- **32 位旧电视 / 老款电视盒子（`armeabi-v7a`）**
```bash
rustup target add armv7-linux-androideabi
./scripts/build-android-rust.sh --abi armeabi-v7a --release
cd app && fvm flutter build apk --release --target-platform android-arm
```

- **一次打出新旧电视双架构分包（推荐）**
```bash
./scripts/build-android-rust.sh --abi devices --release
cd app && fvm flutter build apk --release --split-per-abi --target-platform android-arm,android-arm64
```
产出：
- `app/build/app/outputs/flutter-apk/app-armeabi-v7a-release.apk`（旧电视 / 32 位盒子）
- `app/build/app/outputs/flutter-apk/app-arm64-v8a-release.apk`（新电视 / 现代手机）

同时构建模拟器与真机全部三架构 `.so`：
```bash
./scripts/build-android-rust.sh --abi all --release
```

## 3. 鸿蒙 HarmonyOS NEXT（CPF-Flutter 自签安装路线）

> 本项目保留完整 QuickJS 动态插件体系，定位为 **DevEco Studio 自签安装 / 个人与开源测试**，不面向华为应用市场正式上架。

### 3.1 环境准备
- 安装 **DevEco Studio**（内置 OpenHarmony SDK、`ohpm`、`hvigor`、`node`、`hdc`）。
- 克隆 [CPF-Flutter/flutter_flutter](https://gitcode.com/CPF-Flutter/flutter_flutter) 到 FVM 缓存目录 `~/.fvm/versions/custom_ohos`（或 `~/fvm/versions/custom_ohos`，默认分支 `oh-3.41.9-release` / Dart `3.11.5`）。
- `shared_preferences` 与 `path_provider`（含 transitive `*_ohos` 子包）的鸿蒙 Git 覆盖已隔离在 `app/pubspec_overrides.ohos.yaml`（统一固定至 `https://gitcode.com/CPF-Flutter/flutter_packages.git`），避免影响 Windows / macOS / iOS / Android CI 拉取 `pub.dev` 依赖。

### 3.2 编译 Rust FFI 动态库
```bash
rustup target add aarch64-unknown-linux-ohos
# 脚本会自动探测 DevEco Studio 内置 NDK，也可显式指定 OHOS_NDK_HOME
./scripts/build-ohos-rust.sh --release
```
产出路径：`app/ohos/entry/libs/arm64-v8a/libovp_ffi.so`（与 `OvpFfiBridge.resolveLibraryName('ohos')` 对齐）。

### 3.3 配置签名与打包 `.hap`
1. 在 DevEco Studio 中打开 `app/ohos`，进入 **文件 → 项目结构 → Project → Signing Configs**，勾选 **自动生成签名**（本地 `app/ohos/.sign/` 已加入 `.gitignore`，切勿提交）。
2. 执行构建：
```bash
cd app
cp pubspec_overrides.ohos.yaml pubspec_overrides.yaml
fvm spawn custom_ohos pub get
fvm spawn custom_ohos analyze
fvm spawn custom_ohos build hap --release
```
产物：`app/build/ohos/hap/entry-default-signed.hap`（内含 `libflutter.so`、`libapp.so` 与 `libovp_ffi.so`）。

> **多 SDK 切换提示**：每次用上游 FVM `3.50.4` 执行 `flutter pub get` / `flutter test` 后，回到 DevEco Studio 或构建鸿蒙包前请先执行一次 `fvm spawn custom_ohos pub get`，以恢复 `.flutter-plugins-dependencies` 中的 `"ohos"` 节点。

### 3.4 已实现的 ArkTS 原生插件
已注册在 `app/ohos/entry/src/main/ets/entryability/EntryAbility.ets`：

1. **原生播放器（`OhosAvPlayerPlugin.ets` ↔ `OhosAvPlayerAdapter`）**
   - `MethodChannel('dev.ovp/avplayer')`：`open`、`play`、`pause`、`seek`、`setRate`、`setVolume`、`setMuted`、`selectSubtitle`、`dispose`（均带 `playerId` 支持多实例隔离）
   - `EventChannel('dev.ovp/avplayer/events')`：推送 `{ playerId, playing, buffering, positionMs, bufferedAheadMs, durationMs, rate, volume, muted, videoWidth, videoHeight, error }`
   - 使用 `TextureRegistry` 返回 `textureId` 给 Flutter `Texture` 组件按真实宽高比渲染。

2. **平台能力与隔离登录（`OvpPlatformAdapterPlugin.ets` / `WebLoginPage.ets` ↔ `OvpPlatformAdapter`）**
   - `MethodChannel('dev.ovp/platform_adapter')`：`isTvDevice`、`setImmersive`、`setOrientation`、`setSystemBarColor`、`pickPluginFiles`、`pickPluginDirectory`、`openExternalUrl`（白名单 scheme）、`openIsolatedWebLogin`（无痕 `ArkWeb` 隔离 Cookie 登录页）。
