# HarmonyOS (OpenHarmony) 社区版 Flutter 接入说明

本仓库当前由上游标准 Flutter 3.50.4 生成 `android/ios/macos/windows/linux` 宿主。接入鸿蒙端时：

1. 使用鸿蒙社区版 Flutter SDK 在 `app/` 目录补齐 `ohos/` 宿主工程：
   ```bash
   cd app
   flutter create --platforms ohos .
   ```
2. 确认 `app/ohos/entry/src/main/module.json5` 已声明 `ohos.permission.INTERNET`（可参考同目录 `module.json5.permissions.snippet.json`）。
3. 使用 OHOS NDK 编译 Rust 核心动态库并自动拷贝到 `app/ohos/entry/libs/`：
   ```bash
   export OHOS_NDK_HOME="$HOME/Library/OpenHarmony/Sdk/12/native"
   ./scripts/build-ohos-rust.sh
   ```
4. 运行后在 Step 0 诊断页点击「运行内核自检」，验证 `libovp_ffi.so` 加载、QuickJS 求值与 `http://127.0.0.1:<port>/smoke` 本地回环访问。
