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

## 3. 鸿蒙社区版 Flutter（OpenHarmony / HarmonyOS）

### 3.1 编译 Rust FFI 动态库
```bash
rustup target add aarch64-unknown-linux-ohos
OHOS_NDK_HOME=/path/to/ohos-sdk/native ./scripts/build-ohos-rust.sh --release
```
产出路径：`app/ohos/entry/libs/arm64-v8a/libovp_ffi.so`（与 `OvpFfiBridge.resolveLibraryName('ohos')` 对齐）。

### 3.2 原生通道契约
Flutter 侧已预留以下两个通道，鸿蒙 ArkTS Entry 实现对应方法即可接入：

1. **播放器通道（`OhosAvPlayerAdapter`）**
   - `MethodChannel('dev.ovp/avplayer')`：`open`、`play`、`pause`、`seek`、`setRate`、`setVolume`、`setMuted`、`selectSubtitle`、`dispose`
   - `EventChannel('dev.ovp/avplayer/events')`：推送 `{ playing, buffering, positionMs, durationMs, rate, volume, muted, error }`
   - 返回 `textureId` 给 Flutter `Texture` 组件渲染。

2. **平台能力通道（`OvpPlatformAdapter`）**
   - `MethodChannel('dev.ovp/platform_adapter')`：`openExternalUrl`（白名单 scheme）、`openIsolatedWebLogin`（HTTPS 隔离 Cookie 登录）、`pickPluginFiles`、`pickPluginDirectory`。
