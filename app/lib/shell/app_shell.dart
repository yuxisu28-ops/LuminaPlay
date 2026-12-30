import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/material.dart';

import '../features/browse/browse_pages.dart';
import '../features/browse/search_page.dart';
import '../features/content/article_page.dart';
import '../features/content/feed_page.dart';
import '../features/content/live_page.dart';
import '../features/detail/media_detail_page.dart';
import '../features/home/immersive_home_page.dart';
import '../features/library/library_page.dart';
import '../features/plugins/plugins_page.dart';
import '../features/settings/settings_page.dart';
import '../services/tv_lan_push_server.dart';
import '../state/app_state.dart';
import '../theme/ovp_theme.dart';
import '../widgets/tv_focus.dart';

class OvpAppShell extends StatefulWidget {
  const OvpAppShell({super.key, required this.state});

  final OvpAppState state;

  @override
  State<OvpAppShell> createState() => _OvpAppShellState();
}

class _OvpAppShellState extends State<OvpAppShell>
    with WidgetsBindingObserver {
  late final TvLanPushServer _lanServer = TvLanPushServer();
  final Set<AppTab> _visitedTabs = {AppTab.home};
  int _overlayDepth = 0;
  String? _pendingSearchQuery;
  int _pendingSearchSeq = 0;
  bool? _lastTvCacheMode;

  OvpAppState get state => widget.state;

  void _applyImageCacheBudget() {
    final isTv = state.isTvMode;
    if (_lastTvCacheMode == isTv) return;
    _lastTvCacheMode = isTv;
    final cache = PaintingBinding.instance.imageCache;
    if (isTv) {
      cache.maximumSize = 240;
      cache.maximumSizeBytes = 48 << 20;
    } else {
      cache.maximumSize = 400;
      cache.maximumSizeBytes = 80 << 20;
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _applyImageCacheBudget();
    _lanServer.onPushPluginUrl = _handleLanPluginPush;
    _lanServer.onPushSearchQuery = _handleLanSearchPush;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState lifecycle) {
    if (lifecycle == AppLifecycleState.paused) {
      unawaited(state.flushCoverRefsNow());
      PaintingBinding.instance.imageCache.clearLiveImages();
    }
  }

  @override
  void didHaveMemoryPressure() {
    PaintingBinding.instance.imageCache.clear();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(state.flushCoverRefsNow());
    unawaited(_lanServer.stop());
    super.dispose();
  }

  Future<String> _handleLanPluginPush(String url) async {
    final res = (await state.bridge.hostDispatch('plugins.previewUrl', {
      'url': url,
    })) as Map?;
    if (res == null) return '未获取到有效内容';
    String msg;
    if (res['kind'] == 'manifest') {
      final preview = (res['preview'] as Map?)?.cast<String, Object?>() ?? {};
      final urls = ((preview['items'] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => e['location']?.toString() ?? '')
          .where((u) => u.isNotEmpty)
          .toList();
      if (urls.isEmpty) {
        throw StateError('清单中未找到可导入的插件条目');
      }
      final importRes = (await state.bridge.hostDispatch('plugins.importUrls', {
        'urls': urls,
        'manifestName': preview['name']?.toString(),
        'allowDowngrade': false,
        'installOnly': false,
      })) as Map?;
      final okCount = (importRes?['succeeded'] as num?)?.toInt() ?? 0;
      await state.refreshHostState();
      msg = '已从清单成功导入 $okCount/${urls.length} 个插件';
    } else {
      final code = res['code']?.toString() ?? '';
      final finalUrl = res['finalUrl']?.toString() ?? url;
      await state.bridge.hostDispatch('plugins.import', {
        'code': code,
        'originKind': 'url',
        'source': finalUrl,
        'allowDowngrade': false,
        'installOnly': false,
      });
      await state.refreshHostState();
      msg = '已成功导入单文件插件';
    }
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
    }
    return msg;
  }

  Future<String> _handleLanSearchPush(String query) async {
    if (mounted) {
      setState(() {
        _pendingSearchQuery = query;
        _pendingSearchSeq++;
      });
      state.setTab(AppTab.search);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('已收到手机搜片：$query')));
    }
    return '已在电视端发起搜索：$query';
  }

  void _openLanPush(BuildContext context) {
    unawaited(showTvLanPushDialog(context, server: _lanServer));
  }

  Future<void> _pushOverlay(BuildContext context, Widget page) async {
    if (mounted) setState(() => _overlayDepth++);
    try {
      await Navigator.of(context).push(MaterialPageRoute(builder: (_) => page));
    } finally {
      if (mounted && _overlayDepth > 0) {
        setState(() => _overlayDepth--);
      }
    }
  }

  void _openMedia(
    BuildContext context,
    String pluginId,
    String mediaId, {
    String? playlistId,
    String? episodeId,
    Duration? position,
  }) {
    unawaited(
      _pushOverlay(
        context,
        MediaDetailPage(
          state: state,
          pluginId: pluginId,
          mediaId: mediaId,
          initialPlaylistId: playlistId,
          initialEpisodeId: episodeId,
          initialPosition: position,
        ),
      ),
    );
  }

  void _openPlugins(BuildContext context, [String? focusId]) {
    state.clearAuthPrompt();
    unawaited(
      _pushOverlay(
        context,
        ListenableBuilder(
          listenable: state,
          builder: (_, _) => PluginsPage(
            state: state,
            focusId: focusId,
            lanServer: _lanServer,
          ),
        ),
      ),
    );
  }

  void _openSettings(BuildContext context) {
    unawaited(
      _pushOverlay(
        context,
        ListenableBuilder(
          listenable: state,
          builder: (_, _) => SettingsPage(state: state),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: state.shellNotifier,
      builder: (context, _) {
        _applyImageCacheBudget();
        final isDesktop = MediaQuery.sizeOf(context).width >= 840;
        final isTv = state.isTvMode;
        final useSideRail = isDesktop || isTv;
        _visitedTabs.add(state.currentTab);
        final body = IndexedStack(
          index: state.currentTab.index,
          children: [
            for (final tab in AppTab.values)
              ExcludeFocus(
                excluding: tab != state.currentTab,
                child: _visitedTabs.contains(tab)
                    ? RepaintBoundary(child: _buildTabPage(context, tab))
                    : const SizedBox.shrink(),
              ),
          ],
        );
        final wrappedBody = OvpFocusRegion(
          memoryKey: 'ovp/shell/body/${state.currentTab.name}',
          debugLabel: 'shell-body',
          child: isTv
              ? Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  child: body,
                )
              : body,
        );

        return CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.digit1): () =>
                state.setTab(AppTab.home),
            const SingleActivator(LogicalKeyboardKey.digit2): () =>
                state.setTab(AppTab.search),
            const SingleActivator(LogicalKeyboardKey.digit3): () =>
                state.setTab(AppTab.category),
            const SingleActivator(LogicalKeyboardKey.digit4): () =>
                state.setTab(AppTab.profile),
            const SingleActivator(LogicalKeyboardKey.slash): () =>
                state.setTab(AppTab.search),
          },
          child: PopScope(
            canPop: state.currentTab == AppTab.home,
            onPopInvokedWithResult: (didPop, _) {
              if (!didPop && state.currentTab != AppTab.home) {
                state.setTab(AppTab.home);
              }
            },
            child: AnnotatedRegion<SystemUiOverlayStyle>(
              value: (!isTv && state.currentTab == AppTab.home)
                  ? OvpTheme.overlayStyleFor(Brightness.dark)
                  : OvpTheme.overlayStyleFor(Theme.of(context).brightness),
              child: Scaffold(
              extendBody: !useSideRail,
              body: Column(
                children: [
                  if (state.authPrompt != null || state.pendingUpdateCount > 0)
                    SafeArea(
                      bottom: false,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (state.authPrompt != null)
                            MaterialBanner(
                              content: Text(state.authPrompt!.message),
                              actions: [
                                TextButton(
                                  onPressed: () => _openPlugins(
                                    context,
                                    state.authPrompt?.pluginId,
                                  ),
                                  child: const Text('前往插件登录'),
                                ),
                                TextButton(
                                  onPressed: state.clearAuthPrompt,
                                  child: const Text('关闭'),
                                ),
                              ],
                            ),
                          if (state.pendingUpdateCount > 0)
                            MaterialBanner(
                              content: Text(
                                '${state.pendingUpdateCount} 个插件有可用更新',
                              ),
                              actions: [
                                TextButton(
                                  onPressed: () => _openPlugins(context),
                                  child: const Text('查看更新'),
                                ),
                              ],
                            ),
                        ],
                      ),
                    ),
                  Expanded(
                    child: useSideRail
                        ? LuminousAuraBackdrop(
                            child: Row(
                              children: [
                                if (isTv)
                                  _TvSideRail(
                                    tab: state.currentTab,
                                    collapsed: state.sidebarCollapsed,
                                    onToggleCollapse: state.toggleSidebar,
                                    onSelect: state.setTab,
                                    onOpenLanPush: () => _openLanPush(context),
                                    onOpenPlugins: () => _openPlugins(context),
                                    onOpenSettings: () => _openSettings(context),
                                  )
                                else
                                  _DesktopGlassRail(
                                    tab: state.currentTab,
                                    collapsed: state.sidebarCollapsed,
                                    onToggleCollapse: state.toggleSidebar,
                                    onSelect: state.setTab,
                                    onOpenPlugins: () => _openPlugins(context),
                                    onOpenSettings: () => _openSettings(context),
                                  ),
                                Expanded(child: wrappedBody),
                              ],
                            ),
                          )
                        : wrappedBody,
                  ),
                ],
              ),
              bottomNavigationBar: useSideRail
                  ? null
                  : _MobileTabBar(
                      tab: state.currentTab,
                      showIcons: state.tabIcons,
                      onSelect: state.setTab,
                    ),
            ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildTabPage(BuildContext context, AppTab tab) {
    Widget buildBrowse({bool tvHomeMode = false}) => ListenableBuilder(
      listenable: state.libraryNotifier,
      builder: (_, _) => BrowsePage(
        state: state,
        tvHomeMode: tvHomeMode,
        onOpenLanPush: state.isTvMode ? () => _openLanPush(context) : null,
        onOpenMedia: (pid, mid) => _openMedia(context, pid, mid),
        onOpenFeed: (pid) => unawaited(
          _pushOverlay(
            context,
            FeedPage(
              state: state,
              pluginId: pid,
              onOpenMedia: (p, m) => _openMedia(context, p, m),
            ),
          ),
        ),
        onOpenLive: (pid) => unawaited(
          _pushOverlay(context, LivePage(state: state, pluginId: pid)),
        ),
        onOpenArticles: (pid) => unawaited(
          _pushOverlay(context, ArticleListPage(state: state, pluginId: pid)),
        ),
        onOpenPlugins: () => _openPlugins(context),
      ),
    );

    final isTv = state.isTvMode;
    final useSideRail = MediaQuery.sizeOf(context).width >= 900 || isTv;
    return switch (tab) {
      AppTab.home => isTv
          ? buildBrowse(tvHomeMode: true)
          : ImmersiveHomePage(
              state: state,
              bottomOverlayPadding: useSideRail ? 0.0 : 82.0,
              active: !isTv &&
                  state.currentTab == AppTab.home &&
                  _overlayDepth == 0,
              onOpenMedia: (pid, mid) => _openMedia(context, pid, mid),
              onOpenMediaAt: (
                pid,
                mid, {
                String? playlistId,
                String? episodeId,
                Duration? position,
              }) => _openMedia(
                context,
                pid,
                mid,
                playlistId: playlistId,
                episodeId: episodeId,
                position: position,
              ),
              onOpenSearch: () => state.setTab(AppTab.search),
              onOpenPlugins: () => _openPlugins(context),
              onOpenSettings: () => _openSettings(context),
            ),
      AppTab.search => ListenableBuilder(
        listenable: state.searchHistoryNotifier,
        builder: (_, _) => SearchPage(
          state: state,
          initialQuery: _pendingSearchQuery,
          initialQuerySeq: _pendingSearchSeq,
          onOpenLanPush: state.isTvMode ? () => _openLanPush(context) : null,
          onOpenMedia: (pid, mid) => _openMedia(context, pid, mid),
        ),
      ),
      AppTab.category => buildBrowse(),
      AppTab.profile => ListenableBuilder(
        listenable: state.libraryNotifier,
        builder: (_, _) => LibraryPage(
          state: state,
          onOpenMedia: (pid, mid) => _openMedia(context, pid, mid),
          onOpenPlugins: () => _openPlugins(context),
          onOpenSettings: () => _openSettings(context),
        ),
      ),
    };
  }
}

class _TvSideRail extends StatelessWidget {
  const _TvSideRail({
    required this.tab,
    required this.collapsed,
    required this.onToggleCollapse,
    required this.onSelect,
    required this.onOpenLanPush,
    required this.onOpenPlugins,
    required this.onOpenSettings,
  });

  final AppTab tab;
  final bool collapsed;
  final VoidCallback onToggleCollapse;
  final ValueChanged<AppTab> onSelect;
  final VoidCallback onOpenLanPush;
  final VoidCallback onOpenPlugins;
  final VoidCallback onOpenSettings;

  Widget _railButton({
    required BuildContext context,
    required IconData icon,
    required String label,
    required bool selected,
    required VoidCallback onSelect,
    bool autofocus = false,
  }) {
    final c = OvpColors.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: OvpFocusable(
        autofocus: autofocus,
        entry: selected,
        borderRadius: 14,
        focusScale: 1.03,
        onSelect: onSelect,
        child: Container(
          padding: EdgeInsets.symmetric(
            horizontal: collapsed ? 0 : 14,
            vertical: 12,
          ),
          decoration: BoxDecoration(
            color: selected ? c.accentTint : Colors.transparent,
            borderRadius: BorderRadius.circular(14),
            border: selected
                ? Border.all(color: c.accent.withAlpha(110), width: 0.9)
                : null,
          ),
          child: Row(
            mainAxisAlignment:
                collapsed ? MainAxisAlignment.center : MainAxisAlignment.start,
            children: [
              Icon(
                icon,
                size: 22,
                color: selected ? c.accent : c.textMuted,
              ),
              if (!collapsed) ...[
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                      color: selected ? c.accent : c.textPrimary,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = OvpColors.of(context);
    final items = const [
      (AppTab.home, '首页', Icons.home_outlined, Icons.home_rounded),
      (AppTab.search, '搜索', Icons.search_rounded, Icons.search_rounded),
      (AppTab.category, '分类', Icons.grid_view_outlined, Icons.grid_view_rounded),
      (AppTab.profile, '我的', Icons.person_outline_rounded, Icons.person_rounded),
    ];

    return OvpFocusRegion(
      memoryKey: 'ovp/tv/rail',
      debugLabel: 'tv-rail',
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 12, 4, 12),
        child: LuminaGlassBox(
          useBlur: false,
          borderRadius: 22,
          width: collapsed ? 76 : 200,
          shadows: ovpSoftShadow(context, strong: true),
          padding: const EdgeInsets.fromLTRB(12, 18, 12, 16),
          child: Column(
            children: [
              OvpFocusable(
                borderRadius: 12,
                focusScale: 1.03,
                onSelect: onToggleCollapse,
                semanticLabel: collapsed ? '展开侧栏' : '折叠侧栏',
                child: Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal: collapsed ? 0 : 8,
                    vertical: 8,
                  ),
                  child: Row(
                    mainAxisAlignment: collapsed
                        ? MainAxisAlignment.center
                        : MainAxisAlignment.start,
                    children: [
                      Container(
                        width: 32,
                        height: 32,
                        decoration: BoxDecoration(
                          color: c.accent,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Icon(
                          Icons.play_arrow_rounded,
                          size: 20,
                          color: c.onAccent,
                        ),
                      ),
                      if (!collapsed) ...[
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            'LuminaPlay TV',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 15.5,
                              fontWeight: FontWeight.w800,
                              letterSpacing: -0.2,
                              color: c.textPrimary,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 14),
              for (final (target, label, icon, activeIcon) in items)
                _railButton(
                  context: context,
                  icon: tab == target ? activeIcon : icon,
                  label: label,
                  selected: tab == target,
                  autofocus: tab == target,
                  onSelect: () => onSelect(target),
                ),
              const Spacer(),
              Divider(color: c.glassBorder, height: 18),
              _railButton(
                context: context,
                icon: Icons.qr_code_2_rounded,
                label: '手机传源',
                selected: false,
                onSelect: onOpenLanPush,
              ),
              _railButton(
                context: context,
                icon: Icons.extension_outlined,
                label: '插件中心',
                selected: false,
                onSelect: onOpenPlugins,
              ),
              _railButton(
                context: context,
                icon: Icons.settings_outlined,
                label: '设置',
                selected: false,
                onSelect: onOpenSettings,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DesktopGlassRail extends StatelessWidget {
  const _DesktopGlassRail({
    required this.tab,
    required this.collapsed,
    required this.onToggleCollapse,
    required this.onSelect,
    required this.onOpenPlugins,
    required this.onOpenSettings,
  });

  final AppTab tab;
  final bool collapsed;
  final VoidCallback onToggleCollapse;
  final ValueChanged<AppTab> onSelect;
  final VoidCallback onOpenPlugins;
  final VoidCallback onOpenSettings;

  Widget _item({
    required BuildContext context,
    required IconData icon,
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final c = OvpColors.of(context);
    final button = Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        hoverColor: c.accent.withAlpha(20),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          padding: EdgeInsets.symmetric(
            horizontal: collapsed ? 0 : 12,
            vertical: 10,
          ),
          decoration: BoxDecoration(
            color: selected ? c.accentTint : Colors.transparent,
            borderRadius: BorderRadius.circular(14),
            border: selected
                ? Border.all(color: c.accent.withAlpha(110), width: 0.9)
                : Border.all(color: Colors.transparent, width: 0.9),
          ),
          child: Row(
            mainAxisAlignment:
                collapsed ? MainAxisAlignment.center : MainAxisAlignment.start,
            children: [
              Icon(
                icon,
                size: 20,
                color: selected ? c.accent : c.textMuted,
              ),
              if (!collapsed) ...[
                const SizedBox(width: 11),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                      color: selected ? c.accent : c.textPrimary,
                    ),
                  ),
                ),
                if (selected)
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: c.accent,
                      shape: BoxShape.circle,
                    ),
                  ),
              ],
            ],
          ),
        ),
      ),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: collapsed ? Tooltip(message: label, child: button) : button,
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = OvpColors.of(context);
    final items = const [
      (AppTab.home, '首页', Icons.home_outlined, Icons.home_rounded),
      (AppTab.search, '搜索', Icons.search_rounded, Icons.search_rounded),
      (AppTab.category, '分类', Icons.grid_view_outlined, Icons.grid_view_rounded),
      (AppTab.profile, '我的', Icons.person_outline_rounded, Icons.person_rounded),
    ];

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 12, 4, 12),
      child: LuminaGlassBox(
        useBlur: true,
        blurSigma: 22,
        borderRadius: 22,
        width: collapsed ? 72 : 204,
        shadows: ovpSoftShadow(context, strong: true),
        padding: const EdgeInsets.fromLTRB(10, 14, 10, 12),
        child: Column(
          children: [
            if (collapsed) ...[
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: c.accent,
                  borderRadius: BorderRadius.circular(11),
                ),
                child: Icon(
                  Icons.play_arrow_rounded,
                  size: 20,
                  color: c.onAccent,
                ),
              ),
              const SizedBox(height: 6),
              IconButton(
                tooltip: '展开侧栏',
                iconSize: 19,
                icon: Icon(Icons.menu_rounded, color: c.textMuted),
                onPressed: onToggleCollapse,
              ),
            ] else
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                child: Row(
                  children: [
                    Container(
                      width: 32,
                      height: 32,
                      decoration: BoxDecoration(
                        color: c.accent,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Icon(
                        Icons.play_arrow_rounded,
                        size: 20,
                        color: c.onAccent,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        'LuminaPlay',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 15.5,
                          fontWeight: FontWeight.w800,
                          letterSpacing: -0.3,
                          color: c.textPrimary,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: '折叠侧栏',
                      visualDensity: VisualDensity.compact,
                      iconSize: 19,
                      icon: Icon(Icons.menu_open_rounded, color: c.textMuted),
                      onPressed: onToggleCollapse,
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 16),
            for (final (target, label, icon, activeIcon) in items)
              _item(
                context: context,
                icon: tab == target ? activeIcon : icon,
                label: label,
                selected: tab == target,
                onTap: () => onSelect(target),
              ),
            const Spacer(),
            Divider(color: c.glassBorder, height: 18),
            _item(
              context: context,
              icon: Icons.extension_outlined,
              label: '插件中心',
              selected: false,
              onTap: onOpenPlugins,
            ),
            _item(
              context: context,
              icon: Icons.settings_outlined,
              label: '设置',
              selected: false,
              onTap: onOpenSettings,
            ),
          ],
        ),
      ),
    );
  }
}

class _MobileTabBar extends StatelessWidget {
  const _MobileTabBar({
    required this.tab,
    required this.showIcons,
    required this.onSelect,
  });

  final AppTab tab;
  final bool showIcons;
  final ValueChanged<AppTab> onSelect;

  @override
  Widget build(BuildContext context) {
    final overVideo = tab == AppTab.home;
    final c = OvpColors.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final activeColor = overVideo ? Colors.white : c.accent;
    final inactiveColor = overVideo ? Colors.white70 : c.textMuted;
    final items = const [
      (AppTab.home, '首页', Icons.home_outlined, Icons.home_rounded),
      (AppTab.search, '搜索', Icons.search_rounded, Icons.search_rounded),
      (AppTab.category, '分类', Icons.grid_view_outlined, Icons.grid_view_rounded),
      (AppTab.profile, '我的', Icons.person_outline_rounded, Icons.person_rounded),
    ];

    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 10),
        child: LuminaGlassBox(
          useBlur: true,
          blurSigma: 28,
          borderRadius: 32,
          tintColor: (isDark || overVideo)
              ? const Color(0xBA0D0F14)
              : const Color(0xE0FFFFFF),
          borderColor: (isDark || overVideo)
              ? Colors.white.withAlpha(24)
              : Colors.black.withAlpha(16),
          borderWidth: 0.65,
          shadows: ovpSoftShadow(context, strong: true),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              for (final (target, label, icon, activeIcon) in items)
                Expanded(
                  child: Material(
                    color: Colors.transparent,
                    child: InkWell(
                      onTap: () => onSelect(target),
                      borderRadius: BorderRadius.circular(26),
                      splashColor: Colors.transparent,
                      highlightColor: Colors.transparent,
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 220),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 6,
                        ),
                        decoration: tab == target
                            ? BoxDecoration(
                                color: overVideo
                                    ? Colors.white.withAlpha(26)
                                    : (isDark
                                        ? Colors.white.withAlpha(16)
                                        : c.accentTint),
                                borderRadius: BorderRadius.circular(26),
                              )
                            : null,
                        child: showIcons
                            ? Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    tab == target ? activeIcon : icon,
                                    size: 20,
                                    color: tab == target
                                        ? activeColor
                                        : inactiveColor,
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    label,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 10.5,
                                      color: tab == target
                                          ? activeColor
                                          : inactiveColor,
                                      fontWeight: tab == target
                                          ? FontWeight.w600
                                          : FontWeight.w500,
                                    ),
                                  ),
                                ],
                              )
                            : Text(
                                label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: 13,
                                  color: tab == target
                                      ? activeColor
                                      : inactiveColor,
                                  fontWeight: tab == target
                                      ? FontWeight.w700
                                      : FontWeight.w500,
                                ),
                              ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
