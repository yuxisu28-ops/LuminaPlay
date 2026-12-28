# OVP Player 优化路线图（对比原版 HGhub 差距分析）

> **更新日期**：2026-12-23
> **适用项目**：`ovp_player`（Flutter 3.50.4 + 自研 Rust 内核 `ovp-*` + `rquickjs`）
> **许可约束**：全仓库保持 **Clean-Room MIT** 自研实现，仅参考协议规范与架构设计思路，不复制 `HGhub` 源代码。

---

## 一、当前基线

`ovp_player` 目前已跑通核心链路：
- Rust 工作区 `ovp-model` / `ovp-runtime` / `ovp-net` / `ovp-store` / `ovp-media` / `ovp-manager` / `ovp-ffi` / `ovp-cli` 单元测试 **41/41 通过（0 警告）**。
- `ovp-runtime` 支持真正的异步并发事件循环（`Promise.all` 并发 `http.fetch`、`setTimeout`/`clearTimeout`、`AbortSignal`、按方法超时预算）。
- `ovp-net` 已支持 SSRF 拦截、FakeIP 放行、默认 `User-Agent` 兜底、每跳去除 fragment 与关闭自动 `Referer`。
- `ovp-media` 已支持回环代理（虚拟 `.m3u8`/`.ts`/`.key`/`.vtt` 后缀、透传 `ProxyManager`、流式分片转发、AES/Range 变换、SRT→VTT）。
- Flutter 端已完成全壳（首页/搜索/分类/我的/设置/插件中心/批量清理/Step 0–5 开发者测试台）、`Isolate.run` FFI 异步隔离、Android 模拟器 `mediacodec_embed` 视频渲染修复、第二栏分类 Tab 切换修复，`fvm flutter analyze` 0 问题，`fvm flutter test` **9/9 通过**。

---

## 二、总览与推荐分批计划

| 批次 | 优先级 | 编号 | 优化项 | 主要涉及端 | 预期收益 |
| :--- | :---: | :---: | :--- | :---: | :--- |
| **Batch 1** | P0 | P0-1 | 列表与详情封面海报渲染及图片代理会话释放 | Rust + Flutter | 界面从灰底占位升级为完整海报墙，且无会话泄漏 |
| **Batch 1** | P0 | P0-2 | 真横屏全屏、续播、自动连播、静音、片头跳过与真实时间戳 | Flutter | 补齐核心观影闭环，设置页开关全部真正生效 |
| **Batch 1** | P1 | P1-4 | Rust HTTP 客户端连接池复用（`PolicyDnsResolver`） | Rust | 并发请求与封面图加载速度显著提升 |
| **Batch 2** | P0 | P0-3 | 首页（`ImmersiveHomePage`）与竖屏信息流（`FeedPage`）滑屏即播 | Flutter | 实现真正的沉浸式上下滑屏直接起播 |
| **Batch 2** | P1 | P1-6 | 分类页二级分类、排序、筛选、下拉刷新、触底加载与分区视图 | Flutter | 完整覆盖各类插件的筛选与浏览交互 |
| **Batch 3** | P1 | P1-5 | 媒体代理预热（Preload）、HLS 分片预取（Prefetch）与短链过期单飞刷新（Refresh） | Rust + Flutter | 降低首帧延迟，提升短时效签名链播稳定性 |
| **Batch 3** | P1 | P1-7 | 跨来源换源精准集号匹配与外部链接系统拉起 | Flutter | 换源按季/集精确跳转，外链可用系统应用打开 |
| **Batch 4** | P2 | P2-8 | 插件运行日志查看器、全局鉴权弹窗、WebView 登录与云端库 | Rust + Flutter | 端内可排障 HTTP 400 等异常，打通登录态插件 |
| **Batch 4** | P2 | P2-9 | Android 真机 `arm64-v8a` / Release 瘦身与鸿蒙（OHOS）适配 | 构建脚本 + Flutter | 支持真机精简包与鸿蒙社区版落地 |

---

## 三、逐项详细优化清单

### P0-1｜列表与详情封面海报渲染及图片代理会话释放
- [x] **状态**：已完成（Batch 1）
- **现状问题**：
  - Rust 后端已实现 `assets.prepare`（`crates/ovp-manager/src/host.rs` 中的 `AppHost::prepare_assets`），但 Flutter UI 尚未接入真实封面：
    - `app/lib/features/browse/browse_pages.dart`：卡片仍为 `Colors.blueGrey.shade900` + `Icons.movie_outlined`。
    - `app/lib/features/browse/search_page.dart`：搜索结果为纯文字 `ListTile`。
    - `app/lib/features/library/library_page.dart`：收藏/历史列表缺少封面缩略图。
  - `app/lib/state/app_state.dart` 中的 `resolveCoverUrl` 为单张调用，且 `assets.prepare` 尚未向调用方返回 `sessionId`，无法在页面销毁时回收会话。
- **涉及文件**：
  - `crates/ovp-manager/src/host.rs`（`prepare_assets` 与 IPC `assets.prepare`）
  - `app/lib/state/app_state.dart`
  - 新增通用组件（建议 `app/lib/widgets/media_poster.dart`）
  - `app/lib/features/browse/browse_pages.dart`
  - `app/lib/features/browse/search_page.dart`
  - `app/lib/features/library/library_page.dart`
- **实现方案**：
  1. 调整 `assets.prepare` 返回 `{ sessionId, urls }`（保留向后兼容字段或同步更新调用方）。
  2. 在 Flutter 端实现可复用的批量图片会话加载器（每批最多 100–200 张，按 `(pluginId, encodedAssets)` 订阅）。
  3. 列表切换、组件 `dispose` 或插件卸载时调用 `media.release` 释放对应 `sessionId`。
  4. 抽取 `MediaPosterCard` 与 `MediaThumb`，统一处理真实封面渲染（含带自定义请求头或 AES 变换的图床）、加载占位、失败回退（标题首字/图标）及已看角标。
- **验收标准**：
  - 分类、搜索、收藏、历史页均显示真实封面（包括加密图床或需 Referer 的站点）。
  - 快速切换分类/页面后，`MediaProxy` 会话能正常释放，无持续内存增长。

---

### P0-2｜播放器全屏、续播、自动连播、静音、片头跳过与真实时间戳
- [x] **状态**：已完成（Batch 1）
- **现状问题**：
  - `app/lib/features/detail/media_detail_page.dart` 中 `_fullscreen` 仅将 `AspectRatio(16/9)` 放入黑底 `Scaffold`，未切换横屏、未隐藏系统栏、未处理返回键退出全屏。
  - 进入详情页默认从第 1 集 `0s` 起播，未读取 `librarySnapshot['history']` 恢复上次观看的分集与秒数。
  - `app/lib/features/settings/settings_page.dart` 中的 `startMuted`、`autoNext` 设置项未接入播放器。
  - 历史/收藏写入接口中 `addedAtMs` 与 `updatedAtMs` 写死为 `0`，导致无法按最近观看时间排序。
  - `host.rs` 已透传 `skip` 字段（片头/片尾），但播放器未处理自动跳过或提示按钮。
  - `app/lib/player/ovp_player_surface.dart` 左侧上下滑亮度手势仅更新内存变量 `_brightness` 和 HUD 文本，未实际调节屏幕亮度。
- **涉及文件**：
  - `app/lib/features/detail/media_detail_page.dart`
  - `app/lib/player/ovp_player_surface.dart`
  - `app/lib/features/settings/settings_page.dart`
- **实现方案**：
  1. 全屏切换联动 `SystemChrome.setPreferredOrientations`（横屏）与 `SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky)`，去除 `AspectRatio(16/9)` 限制，并用 `PopScope` 拦截系统返回键先退出全屏；退出页面时务必恢复竖屏与系统栏。
  2. 详情加载完毕后检查 `librarySnapshot['history']` 中 `pluginId::mediaId` 对应记录，优先定位上次 `playlistId` / `episodeId` 与 `positionSec`（若未完播则传入 `startPosition`）。
  3. 打开播放器时应用 `widget.state.startMuted`；监听播放结束事件 `end`，当 `widget.state.autoNext == true` 且存在下一集时自动切换并起播。
  4. 支持 `skip`（片头/片尾区间）提示跳过或按策略跳过。
  5. 所有 `library.favorite.upsert` 与 `library.progress.save` 调用改为传入 `DateTime.now().millisecondsSinceEpoch`，历史与收藏列表按时间戳倒序排列。
  6. 接入系统亮度调节（如平台支持则通过轻量通道/插件调用，否则提供不误导用户的画面遮罩降级或清晰提示）。
- **验收标准**：
  - 横屏全屏无系统栏且铺满屏幕，按返回键先退出全屏。
  - 观看中途退出再进入同一影片自动续播到上次分集与进度。
  - 播完一集在开启「自动连播」时自动切入下一集。
  - 历史记录按最近观看时间倒序显示。

---

### P0-3｜首页（`ImmersiveHomePage`）与竖屏信息流（`FeedPage`）滑屏即播
- [x] **状态**：已完成（Batch 2）
- **现状问题**：
  - `app/lib/features/home/immersive_home_page.dart` 与 `app/lib/features/content/feed_page.dart` 当前每页仅展示占位图标、标题和「进入详情播放」按钮，尚未实现滑屏直接播放。
  - 首页目前仅支持 `feed.list` 与 `home.getSections`，缺少 `catalog.list` 兜底取片以及「全部 / 单源 / 自定义」模式切换。
- **涉及文件**：
  - `app/lib/features/home/immersive_home_page.dart`
  - `app/lib/features/content/feed_page.dart`
  - `app/lib/state/app_state.dart`（可选：增加 `homeMode` 偏好）
- **实现方案**：
  1. 在 `ImmersiveHomePage` 与 `FeedPage` 内维护单一可复用的 `VideoPlayerAdapter`（严禁每页各建播放器），仅对当前活跃页调用 `media.prepare` 并起播，切页时立刻 `media.release` 释放旧会话。
  2. 为未起播或缓冲中的页面展示真实封面海报作为背景过渡。
  3. 监听 `AppTab` 可见性（及应用生命周期），切离首页或退后台时自动暂停播放。
  4. 首页取片队列支持 `feed.list` → `home.getSections` → `catalog.list`（随机分类）三路兜底，接近队尾时自动分页追加，并按来源版本/revision 去重失效。
- **验收标准**：
  - 在首页和信息流页上下滑动即可直接播放当前条目，无多音轨叠加或代理会话泄漏。
  - 切到其他 Tab 或进入详情页时首页播放器立即暂停。

---

### P1-4｜Rust HTTP 客户端连接池复用（`PolicyDnsResolver`）
- [x] **状态**：已完成（Batch 1）
- **现状问题**：
  - `crates/ovp-net/src/scheduler.rs` 的 `build_hop_client` 在每次 HTTP 请求的每一跳都会新建 `reqwest::Client::builder().build()`，无法复用 TCP / TLS / HTTP/2 连接，在高并发接口与封面图加载场景下延迟和开销明显偏高。
- **涉及文件**：
  - `crates/ovp-net/src/scheduler.rs`
  - `crates/ovp-net/src/policy.rs`
  - `crates/ovp-net/src/proxy.rs`（增加配置变更递增的 `generation`）
- **实现方案**：
  1. 在 `NetworkHub` 中按 `(proxy_generation, strict_security)` 缓存共享 `reqwest::Client` 实例。
  2. 实现自定义 `PolicyDnsResolver`（实现 `reqwest::dns::Resolve`）：解析前校验是否允许跳过严格检查（如代理主机自身或 `ProxyMode::Custom`），否则执行混合 DNS IPv4/IPv6 过滤与 SSRF 拦截（保留对 FakeIP `198.18.0.0/15` 的放行）。
  3. 启用 `pool_idle_timeout`、`pool_max_idle_per_host`、`tcp_nodelay` 与 HTTP/2 keep-alive；保留 `.redirect(Policy::none())` 与 `.referer(false)`。
  4. 注意清理过期 `proxy_generation` 的旧客户端缓存。
- **验收标准**：
  - `ovp-net` 单元测试覆盖：同策略复用连接池、代理变更切换 generation、SSRF 拦截私有 IP 与放行 FakeIP。
  - 真实多图/并发请求耗时显著下降，`cargo test --workspace` 全绿且 0 警告。

---

### P1-5｜媒体代理：会话预热（Preload）、HLS 分片预取（Prefetch）与短链过期自动单飞刷新（Refresh）
- [x] **状态**：已完成（Batch 3）
- **现状问题**：
  - `crates/ovp-media/src/proxy_server.rs` 目前对每次分片请求都直接透传上游，无会话级预热缓存、无 HLS 后续分片预取、也不支持在短时效签名链（如 `auth_key`）过期或上游返回 401/403/410 时自动刷新会话。
- **涉及文件**：
  - `crates/ovp-media/src/proxy_server.rs`
  - 新增 `crates/ovp-media/src/preload.rs`、`crates/ovp-media/src/prefetch.rs`、`crates/ovp-media/src/refresh.rs`（或等价模块化文件）
  - `crates/ovp-manager/src/host.rs`（暴露 `media.refresh` 与刷新上下文）
  - `app/lib/features/detail/media_detail_page.dart`（支持无缝刷新重试）
- **实现方案**：
  1. **Preload**：为单会话增加有界内存缓存（上限 16 MiB，支持完整或前缀 Range 命中与 `ETag`/`Last-Modified` 校验），避免切集与拖拽起播重复拉取头部数据。
  2. **Prefetch**：在服务某个 HLS media segment 时，异步预取清单中后续 1–2 个分片（受并发与总字节上限约束，切集/释放会话时立即取消）。
  3. **Refresh**：记录会话的原始解析参数（`plugin_id`, `method`, `args`, `selection`）与 `version`；当临近 `expiresAt` 或上游出现鉴权/过期状态码时，通过单飞锁（single-flight）调用插件重新解析播放地址并原子更新会话资源映射，避免多个并发分片同时触发风暴刷新。
- **验收标准**：
  - `ovp-media` 单元测试覆盖 Range 命中缓存、预取上限/取消、并发刷新单飞合并。
  - 短时效签名 HLS 源在播放与拖动过程中稳定性提升。

---

### P1-6｜分类页多级分类、排序、筛选、下拉刷新、触底加载与分区视图
- [x] **状态**：已完成（Batch 2）
- **现状问题**：
  - `app/lib/features/browse/browse_pages.dart` 已定义 `_selectedSort` 与 `_activeFilters`，但 UI 尚未渲染排序控件、多维筛选面板和二级子分类（`cat['children']`）。
  - 列表缺少下拉刷新（`RefreshIndicator`）和滚动到底部自动加载下一页（目前需要手动滑到网格末尾点击文字按钮「加载更多」）。
  - 对仅支持 `home.getSections` 的插件，当前将所有分区拍平成单一网格，丢失了分区标题与浏览层次。
- **涉及文件**：
  - `app/lib/features/browse/browse_pages.dart`
- **实现方案**：
  1. 若选中一级分类包含 `children`，在分类栏下方渲染二级子分类 Chip 行；支持渲染插件声明的 `sort` 与 `filters`（可折叠弹窗或横向 Chip 条）。
  2. 外层包裹 `RefreshIndicator` 支持下拉刷新当前分类/片源。
  3. 绑定 `ScrollController`，当距底部小于阈值（如 300px）且 `_nextCursor != null && !_loading` 时自动触发 `_loadPage(reset: false)`。
  4. 对 `home.getSections` 模式保留分区结构（分区标题 + 横向卡片行或分块网格）。
- **验收标准**：
  - 含子分类/排序/筛选的源能正常按条件过滤刷新。
  - 下拉刷新与触底翻页流畅，无重复条目或重复请求。

---

### P1-7｜跨来源换源精准集号匹配与外部链接系统拉起
- [x] **状态**：已完成（Batch 3）
- **现状问题**：
  - `app/lib/features/detail/media_detail_page.dart` 中 `_openSourceSwitcher` 搜索目标源后直接跳转搜索结果第 1 条，虽然保留了 `matchCrossSourceEpisodeId` 调用但传入了空列表，未真正执行季/集号匹配。
  - `_confirmExternalOpen` 弹窗点击「已确认地址」后仅关闭弹窗，未实际调起系统浏览器或外部播放器。
- **涉及文件**：
  - `app/lib/features/detail/media_detail_page.dart`
  - `app/lib/features/browse/browse_pages.dart`（复用 `matchCrossSourceEpisodeId`）
  - `app/lib/platform/ovp_platform_adapter.dart`
- **实现方案**：
  1. 换源时先展示目标源搜索候选列表，用户选定后拉取目标详情并传入当前分集的 `(season, episodeNumber)` 调用 `matchCrossSourceEpisodeId`；匹配唯一则直达对应集，未匹配/有歧义则明确提示用户手动选集。
  2. 外链确认前校验 `OvpPlatformAdapter.isAllowedExternalUrl(url)`，确认后通过安全平台接口（`url_launcher` 或原生 Intent 通道）交由系统处理，并处理无可用应用时的友好错误提示。
- **验收标准**：
  - 换源不再盲跳搜索第 1 条，能按显式 `(season, episodeNumber)` 准确跳转分集。
  - 合法外链确认后可打开系统外部应用，非法 scheme 被拒绝。

---

### P2-8｜插件运行日志查看器、全局鉴权弹窗、WebView 登录与云端库
- [x] **状态**：已完成（Batch 4）
- **现状问题**：
  - 后端 `PluginLogs` 已采集运行时日志（包含新增的 HTTP 400 脱敏诊断日志），但插件中心无查看/复制/导出入口，移动端必须连 `adb` 才能排查插件报错。
  - `OvpAppState.authPrompt` 已捕获 `AUTH_REQUIRED` / `AUTH_EXPIRED`，但主壳 `AppShell` 尚未弹出统一登录/鉴权引导。
  - 内置 WebView 登录（写入 `DualCookieJar::web_logins` 轨道）与支持账号同步插件的云端库页面（CloudLibrary）尚未接入。
- **涉及文件**：
  - `app/lib/features/plugins/plugins_page.dart`
  - `app/lib/shell/app_shell.dart`
  - `app/lib/state/app_state.dart`
  - `crates/ovp-manager/src/host.rs`（确认/补充日志查询与 `web_login` 提交命令）
  - `crates/ovp-net/src/cookies.rs`
- **实现方案**：
  1. 插件卡片增加「日志」按钮，打开日志弹窗/页面（支持按级别筛选、一键复制、清空/导出），方便真机直接查看 HTTP 400 等脱敏排障信息。
  2. 在 `AppShell` 监听 `state.authPrompt`，弹出鉴权提示弹窗并引导进入表单登录或内置 WebView 登录。
  3. 接入平台 WebView 登录完成后仅将同源 HTTPS Cookie 提交至 `DualCookieJar::replace_web_login`（与普通插件 Cookie 隔离并轮换 generation）。
  4. 为实现云端库能力的插件补充云端收藏/历史展示与同步入口。
- **验收标准**：
  - 无需连接 `adb` 即可在 App 内看到插件最新日志（含脱敏 HTTP 400 详情）。
  - 触发 `AUTH_REQUIRED` 的插件能看到登录引导并完成认证状态刷新。

---

### P2-9｜Android 真机多架构 / Release 瘦身与鸿蒙（OHOS）适配
- [x] **状态**：已完成（Batch 4）
- **现状问题**：
  - `scripts/build-android-rust.sh` 默认仅编译模拟器 `x86_64` debug 版 `libovp_ffi.so`（体积约 159 MB），尚未覆盖真机 `arm64-v8a` 与 release strip/瘦身流程。
  - 鸿蒙社区版 Flutter（`ohos`）尚缺少交叉编译脚本与原生播放器适配器实现。
- **涉及文件**：
  - `scripts/build-android-rust.sh`
  - 新增 `scripts/build-ohos-rust.sh`
  - `app/lib/player/platform_player_adapters.dart`
  - `app/lib/bridge/ovp_ffi_bridge.dart`
- **实现方案**：
  1. 扩展 `build-android-rust.sh` 支持参数选择 ABI（`x86_64`、`arm64-v8a`、`all`）与构建模式（`debug` / `release`），在 `release` 模式执行 `strip` 显著压缩 `.so` 体积。
  2. 补齐 `ohos` 交叉编译文档与脚本（产出 `libovp_ffi.so` 至 `ohos/entry/libs/arm64-v8a/`）。
  3. 在 `platform_player_adapters.dart` 为鸿蒙平台预留/对接原生播放器通道实现。
- **验收标准**：
  - 一条命令可打出面向 Android 真机的精简 `arm64-v8a` release APK。
  - 具备清晰的 OHOS 构建与播放器适配接入规范。

---

## 四、通用验证基准

每个批次修复完成后，按改动范围执行以下验证：
- **Rust 端改动**：
  - `cargo test --manifest-path ovp_player/Cargo.toml --workspace`（全部通过且 0 警告）
  - `ovp_player/scripts/build-android-rust.sh`（更新 `jniLibs/x86_64/libovp_ffi.so`）
- **Flutter 端改动**：
  - `cd ovp_player/app && fvm flutter analyze`（`No issues found!`）
  - `cd ovp_player/app && fvm flutter test`（全部通过，为修复项补充回归测试）
- **模拟器真机验证**：
  - 只要涉及 Rust `.so` 改动，必须重新构建并安装 APK（`fvm flutter build apk --debug --target-platform android-x64` + `adb install -r` + 强制重启进程），不可仅依赖 Flutter 热重载。
