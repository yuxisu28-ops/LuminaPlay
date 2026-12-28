# OVP Player

Clean-Room 全平台插件化视频播放器（Flutter + 自研轻量 Rust 内核 + 单文件 JS 插件），采用 **MIT License**。

## 目录结构

- `crates/` — 自研零 UI 依赖的 Rust 内核 Workspace（`ovp-model`、`ovp-runtime`、`ovp-net`、`ovp-store`、`ovp-media`、`ovp-manager`、`ovp-cli`、`ovp-ffi`）
- `app/` — Flutter 跨平台客户端（Android / iOS / Windows / macOS / Linux / HarmonyOS 社区版 Flutter）
- `scripts/` — 跨端构建（含 OHOS NDK `.so` 编译）与回归检查脚本
- `docs/` — 自研 OVP v1 插件协议规范与虚构示例插件

## 当前阶段：Step 0（全平台工具链与 FFI 最小闭环）

详见上级目录的 [FLUTTER_IMPLEMENTATION_STEPS.md](../FLUTTER_IMPLEMENTATION_STEPS.md)。
