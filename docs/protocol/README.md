# OVP v1（Open Video Plugin Protocol）协议说明

`ovp_player` 是基于 MIT 许可从零净室实现（Clean-Room）的跨平台插件化视频播放器协议与宿主，适用于 Android、iOS、Windows、macOS、Linux 及 HarmonyOS（OpenHarmony 社区版 Flutter）。

## 核心设计

1. **宿主拥有界面，插件只输出结构化数据**：插件以单个 `.js` ES Module 文件交付，导出 `meta` 与 `create(host)` 工厂函数。
2. **完整类型声明**：见 [ovp-v1.d.ts](ovp-v1.d.ts)。
3. **本地回环代理隔离**：所有媒体流、HLS 子清单/密钥、SRT→UTF-8 VTT 字幕与防盗链图片经由 `127.0.0.1` 不透明令牌代理，播放器不直接接触私有请求头或密钥。
4. **数据源与解析器二阶段协作**：`page` 流交给独立 `resolver` 插件，绝不转交源站的 Cookie 罐、`Authorization` 或存储。

## 使用 `ovp-cli` 离线自检插件

```bash
cargo run --manifest-path Cargo.toml -p ovp-cli -- check docs/examples/demo-vod.js
```

## 示例插件

- [demo-vod.js](../examples/demo-vod.js)：合成点播源（覆盖 `home`/`catalog`/`search`/`media`/`comments`/`updates`）
- [manifest.json](../examples/manifest.json)：本地批量清单示例
