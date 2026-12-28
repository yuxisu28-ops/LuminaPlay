# OVP Step 11 · 六端原生平台适配器规范

本目录记录 `dev.ovp/platform_adapter` 与 `dev.ovp/avplayer` 两个 MethodChannel 在 6 个原生平台上的隔离与安全实现规范：

| 平台 | 隔离网页登录 (`openIsolatedWebLogin`) | 文档/目录授权 (`pickPluginDirectory`) | 屏幕方向 & 沉浸式 | 播放器后端 |
| --- | --- | --- | --- | --- |
| **Android (API 28+)** | 独立进程 `:ovp_login` + `WebView.setDataDirectorySuffix(randomUuid)` + `CookieManagerCompat.getCookieInfo` | `ACTION_OPEN_DOCUMENT_TREE` SAF 逐层节点解析 | `WindowInsetsControllerCompat` + `requestedOrientation` | `media_kit` (libmpv) |
| **iOS** | 模态 `WKWebView` + `WKWebsiteDataStore.nonPersistent()` | `UIDocumentPickerViewController` | `UIWindowScene.requestGeometryUpdate` | `media_kit` (libmpv) |
| **macOS** | 独立窗口 `WKWebView` + `nonPersistent()` | `NSOpenPanel` | `NSWindow` 全屏 + 红绿灯居中 | `media_kit` (libmpv) |
| **Windows** | 独立 STA 线程 WebView2 InPrivate + 临时 `UserDataFolder` | Win32 File/Folder Dialog | 窗口尺寸与最大化持久化 | `media_kit` (libmpv) |
| **Linux** | 独立 GTK `webkit2gtk` + 临时 `WebsiteDataManager` | GTK FileChooserNative | X11/Wayland 窗口管理 | `media_kit` (libmpv) |
| **HarmonyOS (OHOS)** | 独立 Ability + `ArkWeb` `incognitoMode: true` + `WebCookieManager` | `@ohos.file.picker` (`DocumentViewPicker`) | `@ohos.window` 全屏/旋转/状态栏色 | 原生 `AVPlayer` + `TextureRegistry` (`dev.ovp/avplayer`) |

**安全铁律**：
1. 任何平台的登录 WebView **禁止**注入 Flutter/Rust 桥接对象；
2. 仅允许 `https:` 且与起始页严格同源（same-origin）的完成地址；
3. 关闭/取消/超时后立即销毁临时浏览数据目录或无痕会话。
