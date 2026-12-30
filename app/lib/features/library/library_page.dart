import 'dart:async';

import 'package:flutter/material.dart';

import '../../state/app_state.dart';
import '../../theme/ovp_theme.dart';
import '../../widgets/media_poster.dart';
import '../../widgets/tv_focus.dart';

class LibraryPage extends StatefulWidget {
  const LibraryPage({
    super.key,
    required this.state,
    required this.onOpenMedia,
    required this.onOpenPlugins,
    required this.onOpenSettings,
  });

  final OvpAppState state;
  final void Function(String pluginId, String mediaId) onOpenMedia;
  final VoidCallback onOpenPlugins;
  final VoidCallback onOpenSettings;

  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage> {
  final Set<String> _selectedHistoryKeys = {};
  bool _managingHistory = false;
  bool _onlyTracking = false;
  bool _checkingUpdates = false;
  String? _updateStatus;
  String? _cloudPluginId;
  String _cloudKind = 'favorites'; // favorites | history
  List<Map<String, Object?>> _cloudItems = [];
  bool _cloudLoading = false;
  String? _cloudError;
  late final AssetSessionManager _assets = AssetSessionManager(widget.state);
  String _coverSignature = '';
  final Set<String> _backfilledFavKeys = {};

  List<InstalledPluginVm> get _cloudSources => widget.state.enabledSources
      .where(
        (p) =>
            p.hasMethod('account.listFavorites') ||
            p.hasMethod('account.listHistory'),
      )
      .toList();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncCovers());
  }

  @override
  void didUpdateWidget(covariant LibraryPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncCovers();
  }

  @override
  void dispose() {
    _assets.dispose();
    super.dispose();
  }

  Object? _resolveCoverRef(
    String pid,
    String mid,
    Map rec,
    Map histMap,
  ) {
    final cached = widget.state.coverRefFor(pid, mid);
    if (cached != null) return cached;
    final direct = rec['cover'];
    if (direct != null &&
        !(direct is String && direct.trim().isEmpty)) {
      return direct;
    }
    final histEntry = histMap['$pid::$mid'];
    if (histEntry is Map) {
      final hc = histEntry['cover'];
      if (hc != null && !(hc is String && hc.trim().isEmpty)) {
        return hc;
      }
    }
    return null;
  }

  void _syncCovers() {
    final favMap =
        (widget.state.librarySnapshot['favorites'] as Map?) ?? const {};
    final histMap =
        (widget.state.librarySnapshot['history'] as Map?) ?? const {};
    final byPlugin = <String, Map<String, Object?>>{};
    final sigParts = <String>[];
    final missingFavs = <Map>[];

    void collect(Map rec, {bool isFav = false}) {
      final pid = rec['pluginId']?.toString() ?? '';
      final mid = rec['mediaId']?.toString() ?? '';
      if (pid.isEmpty || mid.isEmpty) return;
      final cover = _resolveCoverRef(pid, mid, rec, histMap);
      if (cover == null) {
        if (isFav) missingFavs.add(rec);
        return;
      }
      final coverStr = extractPlainCoverUrl(cover) ?? cover.toString();
      if (coverStr.isEmpty) {
        if (isFav) missingFavs.add(rec);
        return;
      }
      final key = '$pid::$mid';
      byPlugin.putIfAbsent(pid, () => {})[key] = cover;
      sigParts.add('$key=$coverStr');
    }

    for (final v in favMap.values.whereType<Map>()) {
      collect(v, isFav: true);
    }
    if (widget.state.recordWatchHistory) {
      for (final v in histMap.values.whereType<Map>()) {
        final pid = v['pluginId']?.toString() ?? '';
        if (widget.state.isHistoryPluginAllowed(pid)) {
          collect(v);
        }
      }
    }
    sigParts.sort();
    final sig = sigParts.join('|');
    if (sig != _coverSignature) {
      _coverSignature = sig;
      if (byPlugin.isNotEmpty) {
        unawaited(() async {
          for (final entry in byPlugin.entries) {
            await _assets.prepareForPlugin(entry.key, entry.value);
          }
          if (mounted) setState(() {});
        }());
      }
    }

    // Backfill covers for existing coverless favorites via media.getDetail.
    for (final f in missingFavs) {
      final pid = f['pluginId']?.toString() ?? '';
      final mid = f['mediaId']?.toString() ?? '';
      final key = '$pid::$mid';
      if (_backfilledFavKeys.contains(key)) continue;
      final src = widget.state.enabledSources
          .where((p) => p.id == pid && p.hasMethod('media.getDetail'))
          .firstOrNull;
      if (src == null) continue;
      _backfilledFavKeys.add(key);
      unawaited(() async {
        try {
          final raw = (await widget.state.callPlugin(
            pid,
            'media.getDetail',
            {'id': mid},
          )) as Map?;
          final cover = raw?['cover'];
          if (cover == null ||
              (cover is String && cover.trim().isEmpty)) {
            return;
          }
          widget.state.rememberCoverRef(pid, mid, cover);
          await _assets.prepareForPlugin(pid, {key: cover});
          await widget.state.bridge.hostDispatch('library.favorite.upsert', {
            'pluginId': pid,
            'mediaId': mid,
            'title': f['title']?.toString() ?? mid,
            'cover': extractPlainCoverUrl(cover),
            'addedAtMs':
                (f['addedAtMs'] as num?)?.toInt() ??
                DateTime.now().millisecondsSinceEpoch,
            'trackUpdates': f['trackUpdates'] == true,
          });
          if (mounted) setState(() {});
        } catch (_) {}
      }());
    }
  }

  Future<void> _loadCloudItems() async {
    final sources = _cloudSources;
    if (sources.isEmpty) return;
    final active =
        sources.where((p) => p.id == _cloudPluginId).firstOrNull ??
        sources.first;
    _cloudPluginId = active.id;
    final method =
        _cloudKind == 'history' && active.hasMethod('account.listHistory')
            ? 'account.listHistory'
            : (active.hasMethod('account.listFavorites')
                ? 'account.listFavorites'
                : 'account.listHistory');
    setState(() {
      _cloudLoading = true;
      _cloudError = null;
      _cloudItems = [];
    });
    try {
      final raw = (await widget.state.callPlugin(active.id, method)) as Map?;
      final items = ((raw?['items'] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => e.cast<String, Object?>())
          .toList();
      if (!mounted) return;
      setState(() {
        _cloudItems = items;
        _cloudLoading = false;
      });
      final coverMap = <String, Object?>{};
      for (final it in items) {
        final mid = it['id']?.toString() ?? '';
        final cover = it['cover'];
        if (mid.isNotEmpty && cover != null) {
          coverMap['cloud::${active.id}::$mid'] = cover;
        }
      }
      if (coverMap.isNotEmpty) {
        unawaited(
          _assets.prepareForPlugin(active.id, coverMap).then((_) {
            if (mounted) setState(() {});
          }),
        );
      }
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _cloudError = err.toString();
        _cloudLoading = false;
      });
    }
  }

  Future<void> _batchCheckUpdates() async {
    final favs =
        ((widget.state.librarySnapshot['favorites'] as Map?) ?? const {})
            .values
            .whereType<Map>()
            .where((f) => f['trackUpdates'] == true)
            .toList();
    if (favs.isEmpty) {
      setState(() => _updateStatus = '暂无开启追更的收藏条目');
      return;
    }
    setState(() {
      _checkingUpdates = true;
      _updateStatus = null;
    });

    final grouped = <String, List<Map>>{};
    for (final f in favs) {
      final pid = f['pluginId']?.toString() ?? '';
      grouped.putIfAbsent(pid, () => []).add(f);
    }

    int updated = 0;
    for (final entry in grouped.entries) {
      final plugin = widget.state.plugins
          .where((p) => p.id == entry.key)
          .firstOrNull;
      if (plugin == null || !plugin.hasMethod('updates.check')) continue;
      final items = entry.value;
      for (var i = 0; i < items.length; i += 50) {
        final chunk = items.sublist(i, (i + 50).clamp(0, items.length));
        try {
          final res = await widget.state.callPlugin(
            plugin.id,
            'updates.check',
            {
              'items': chunk
                  .map(
                    (f) => {
                      'mediaId': f['mediaId'],
                      'episodeCount': f['episodeCount'],
                      'updatedAt': f['updatedAtMs'],
                    },
                  )
                  .toList(),
            },
          );
          final list = (res as List?) ?? const [];
          updated += list.length;
        } catch (_) {}
      }
    }

    if (!mounted) return;
    setState(() {
      _checkingUpdates = false;
      _updateStatus = '追更检查完成，收到 $updated 条上游反馈';
    });
  }

  Future<void> _deleteSelectedHistory() async {
    if (_selectedHistoryKeys.isEmpty) return;
    final items = _selectedHistoryKeys.map((k) {
      final parts = k.split('::');
      return {'pluginId': parts[0], 'mediaId': parts.sublist(1).join('::')};
    }).toList();
    await widget.state.bridge.hostDispatch('library.history.remove', {
      'items': items,
    });
    _selectedHistoryKeys.clear();
    _managingHistory = false;
    await widget.state.refreshHostState();
  }

  @override
  Widget build(BuildContext context) {
    final c = OvpColors.of(context);
    final cols = MediaQuery.sizeOf(context).width > 900 ? 5 : 2;
    final favMap =
        (widget.state.librarySnapshot['favorites'] as Map?) ?? const {};
    final histMap =
        (widget.state.librarySnapshot['history'] as Map?) ?? const {};
    final links =
        ((widget.state.librarySnapshot['sourceLinks'] as List?) ?? const [])
            .whereType<Map>()
            .toList();

    final favList = favMap.values
        .whereType<Map>()
        .where((f) => !_onlyTracking || f['trackUpdates'] == true)
        .toList()
      ..sort((a, b) {
        final ta = (a['addedAtMs'] as num?)?.toInt() ?? 0;
        final tb = (b['addedAtMs'] as num?)?.toInt() ?? 0;
        return tb.compareTo(ta);
      });
    final histEntries = !widget.state.recordWatchHistory
        ? <MapEntry<dynamic, dynamic>>[]
        : (histMap.entries
              .where((e) {
                final v = e.value;
                if (v is! Map) return false;
                return widget.state.isHistoryPluginAllowed(
                  (v['pluginId'] ?? '').toString(),
                );
              })
              .toList()
            ..sort((a, b) {
              final la =
                  ((a.value as Map)['lastProgress'] as Map?) ?? const {};
              final lb =
                  ((b.value as Map)['lastProgress'] as Map?) ?? const {};
              final ta = (la['updatedAtMs'] as num?)?.toInt() ?? 0;
              final tb = (lb['updatedAtMs'] as num?)?.toInt() ?? 0;
              return tb.compareTo(ta);
            }));
    final enabledCount = widget.state.enabledSources.length;

    return LuminousAuraBackdrop(
      safeTop: true,
      child: DefaultTabController(
        length: 4,
        child: Column(
          children: [
            // Top Plugin Hub Card + Settings shortcut
            // Editorial Header: "我的片库" + Settings circle + minimal Plugin Hub tile
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
              child: OvpFocusRegion(
                memoryKey: 'ovp/library/header',
                debugLabel: 'library-header',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '我的片库',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 26,
                              fontWeight: FontWeight.w800,
                              letterSpacing: -0.6,
                              color: c.textPrimary,
                            ),
                          ),
                        ),
                        OvpFocusable(
                          borderRadius: 21,
                          focusScale: 1.05,
                          semanticLabel: '设置',
                          onSelect: widget.onOpenSettings,
                          child: Material(
                            color: c.surface2,
                            shape: const CircleBorder(),
                            child: InkWell(
                              onTap: widget.onOpenSettings,
                              customBorder: const CircleBorder(),
                              child: SizedBox(
                                width: 42,
                                height: 42,
                                child: Icon(
                                  Icons.settings_outlined,
                                  color: c.textPrimary,
                                  size: 20,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    OvpFocusable(
                      borderRadius: 16,
                      focusScale: 1.02,
                      onSelect: widget.onOpenPlugins,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 12,
                        ),
                        decoration: BoxDecoration(
                          color: c.surface1,
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(color: c.border, width: 0.6),
                        ),
                        child: Row(
                          children: [
                            Container(
                              width: 38,
                              height: 38,
                              decoration: BoxDecoration(
                                color: c.accentTint,
                                borderRadius: BorderRadius.circular(11),
                              ),
                              child: Icon(
                                Icons.extension_rounded,
                                color: c.accent,
                                size: 20,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Text(
                                    '插件中心（${widget.state.plugins.length}）',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 15,
                                      fontWeight: FontWeight.w700,
                                      color: c.textPrimary,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    widget.state.recordWatchHistory
                                        ? '收藏 ${favList.length} · 历史 ${histEntries.length} · $enabledCount 个源已启用'
                                        : '收藏 ${favList.length} · 历史已关闭 · $enabledCount 个源已启用',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: c.textMuted,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Icon(Icons.chevron_right, color: c.textDim),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            // Clean borderless editorial underline TabBar
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: TabBar(
                dividerColor: c.border,
                dividerHeight: 0.6,
                indicatorSize: TabBarIndicatorSize.label,
                indicator: UnderlineTabIndicator(
                  borderRadius: BorderRadius.circular(2),
                  borderSide: BorderSide(color: c.accent, width: 2.5),
                ),
                labelColor: c.textPrimary,
                unselectedLabelColor: c.textMuted,
                labelPadding: const EdgeInsets.symmetric(horizontal: 4),
                labelStyle: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                ),
                unselectedLabelStyle: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                ),
                tabs: const [
                  Tab(
                    height: 36,
                    child: Text(
                      '收藏与追更',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  Tab(
                    height: 36,
                    child: Text(
                      '观看历史',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  Tab(
                    height: 36,
                    child: Text(
                      '云端库',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  Tab(
                    height: 36,
                    child: Text(
                      '关联来源',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: TabBarView(
              children: [
                // 1. Favorites poster grid
                CustomScrollView(
                  slivers: [
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
                      sliver: SliverToBoxAdapter(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              children: [
                                OvpFocusable(
                                  borderRadius: 20,
                                  focusScale: 1.04,
                                  tapToSelect: false,
                                  onSelect: () => setState(
                                    () => _onlyTracking = !_onlyTracking,
                                  ),
                                  child: FilterChip(
                                    label: const Text('仅看追更'),
                                    selected: _onlyTracking,
                                    onSelected: (v) =>
                                        setState(() => _onlyTracking = v),
                                  ),
                                ),
                                const Spacer(),
                                OvpFocusable(
                                  borderRadius: 12,
                                  focusScale: 1.04,
                                  tapToSelect: false,
                                  onSelect: _checkingUpdates
                                      ? null
                                      : _batchCheckUpdates,
                                  child: TextButton.icon(
                                    onPressed: _checkingUpdates
                                        ? null
                                        : _batchCheckUpdates,
                                    icon: const Icon(Icons.update, size: 17),
                                    label: const Text('检查追更'),
                                  ),
                                ),
                              ],
                            ),
                            if (_updateStatus != null)
                              Container(
                                margin: const EdgeInsets.only(top: 6),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 8,
                                ),
                                decoration: BoxDecoration(
                                  color: c.accentTint,
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Text(
                                  _updateStatus!,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: c.accent,
                                  ),
                                ),
                              ),
                            if (favList.isEmpty)
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 56,
                                ),
                                child: Center(
                                  child: Column(
                                    children: [
                                      Icon(
                                        Icons.favorite_border,
                                        size: 36,
                                        color: c.textDim,
                                      ),
                                      const SizedBox(height: 10),
                                      Text(
                                        '暂无本地收藏',
                                        style: TextStyle(color: c.textMuted),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                    if (favList.isNotEmpty)
                      SliverPadding(
                        padding: EdgeInsets.fromLTRB(
                          14,
                          0,
                          14,
                          ovpFloatingNavBottomPadding(
                            context,
                            isTv: widget.state.isTvMode,
                          ),
                        ),
                        sliver: SliverGrid(
                          gridDelegate:
                              SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: cols,
                            mainAxisSpacing: 14,
                            crossAxisSpacing: cols == 2 ? 12 : 10,
                            childAspectRatio: cols == 2 ? 0.57 : 0.50,
                          ),
                          delegate: SliverChildBuilderDelegate(
                            (context, idx) {
                              final f = favList[idx];
                              final pid = '${f['pluginId']}';
                              final mid = '${f['mediaId']}';
                              final fallbackUrl = extractPlainCoverUrl(
                                _resolveCoverRef(pid, mid, f, histMap),
                              );
                              return MediaPosterCard(
                                url: _assets.urlFor('$pid::$mid') ?? fallbackUrl,
                                title: '${f['title']}',
                                subtitle: f['latestLabel']?.toString() ?? pid,
                                badge:
                                    f['trackUpdates'] == true ? '追更' : null,
                                cacheWidth: 320,
                                onTap: () => widget.onOpenMedia(pid, mid),
                                onLongPress: () async {
                                  final remove = await showDialog<bool>(
                                    context: context,
                                    builder: (ctx) => AlertDialog(
                                      title: Text('取消收藏「${f['title']}」？'),
                                      actions: [
                                        OvpFocusable(
                                          autofocus: true,
                                          borderRadius: 10,
                                          tapToSelect: false,
                                          onSelect: () =>
                                              Navigator.pop(ctx, false),
                                          child: TextButton(
                                            onPressed: () =>
                                                Navigator.pop(ctx, false),
                                            child: const Text('取消'),
                                          ),
                                        ),
                                        OvpFocusable(
                                          borderRadius: 10,
                                          tapToSelect: false,
                                          onSelect: () =>
                                              Navigator.pop(ctx, true),
                                          child: FilledButton(
                                            onPressed: () =>
                                                Navigator.pop(ctx, true),
                                            child: const Text('取消收藏'),
                                          ),
                                        ),
                                      ],
                                    ),
                                  );
                                  if (remove == true) {
                                    await widget.state.bridge.hostDispatch(
                                      'library.favorite.remove',
                                      {'pluginId': pid, 'mediaId': mid},
                                    );
                                    await widget.state.refreshLibrarySnapshot();
                                  }
                                },
                                trailingAction: InkWell(
                                  onTap: () async {
                                    await widget.state.bridge.hostDispatch(
                                      'library.favorite.remove',
                                      {'pluginId': pid, 'mediaId': mid},
                                    );
                                    await widget.state.refreshLibrarySnapshot();
                                  },
                                  child: Container(
                                    padding: const EdgeInsets.all(4),
                                    decoration: BoxDecoration(
                                      color: Colors.black.withAlpha(160),
                                      borderRadius: BorderRadius.circular(6),
                                    ),
                                    child: const Icon(
                                      Icons.close,
                                      size: 13,
                                      color: Colors.white,
                                    ),
                                  ),
                                ),
                              );
                            },
                            childCount: favList.length,
                          ),
                        ),
                      ),
                  ],
                ),
                // 2. Watch History rich cards
                ListView(
                  padding: EdgeInsets.fromLTRB(
                    14,
                    12,
                    14,
                    ovpFloatingNavBottomPadding(
                      context,
                      isTv: widget.state.isTvMode,
                    ),
                  ),
                  children: [
                    if (!widget.state.recordWatchHistory)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 56),
                        child: Center(
                          child: Column(
                            children: [
                              Icon(
                                Icons.history_toggle_off,
                                size: 38,
                                color: c.textDim,
                              ),
                              const SizedBox(height: 10),
                              Text(
                                '观看历史已关闭',
                                style: TextStyle(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w600,
                                  color: c.textPrimary,
                                ),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                '播放时不会记录进度；可在设置中重新开启',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: c.textMuted,
                                ),
                              ),
                              const SizedBox(height: 14),
                              OvpFocusable(
                                borderRadius: 10,
                                focusScale: 1.04,
                                tapToSelect: false,
                                onSelect: widget.onOpenSettings,
                                child: FilledButton.tonal(
                                  onPressed: widget.onOpenSettings,
                                  child: const Text('前往设置'),
                                ),
                              ),
                            ],
                          ),
                        ),
                      )
                    else ...[
                      if (histEntries.isNotEmpty)
                        Row(
                          children: [
                            Text(
                              _managingHistory
                                  ? '已选 ${_selectedHistoryKeys.length} 条'
                                  : '共 ${histEntries.length} 条观看记录',
                              style:
                                  TextStyle(fontSize: 12.5, color: c.textMuted),
                            ),
                            const Spacer(),
                            if (_managingHistory &&
                                _selectedHistoryKeys.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.only(right: 8),
                                child: FilledButton.tonalIcon(
                                  onPressed: _deleteSelectedHistory,
                                  icon: const Icon(
                                    Icons.delete_outline,
                                    size: 17,
                                  ),
                                  label: const Text('删除所选'),
                                ),
                              ),
                            TextButton(
                              onPressed: () => setState(() {
                                _managingHistory = !_managingHistory;
                                if (!_managingHistory) {
                                  _selectedHistoryKeys.clear();
                                }
                              }),
                              child: Text(_managingHistory ? '完成' : '批量管理'),
                            ),
                          ],
                        ),
                      if (histEntries.isEmpty)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 56),
                          child: Center(
                            child: Column(
                              children: [
                                Icon(Icons.history, size: 36, color: c.textDim),
                                const SizedBox(height: 10),
                                Text(
                                  '暂无观看历史',
                                  style: TextStyle(color: c.textMuted),
                                ),
                                if (histMap.isNotEmpty) ...[
                                  const SizedBox(height: 6),
                                  Text(
                                    '当前内容范围下暂无可展示的观看历史',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: c.textDim,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                      const SizedBox(height: 6),
                      for (final entry in histEntries)
                        Builder(
                        builder: (_) {
                          final h = (entry.value as Map).cast<String, Object?>();
                          final lp = (h['lastProgress'] as Map?) ?? const {};
                          final completed = lp['completed'] == true;
                          final posSec =
                              (lp['positionSec'] as num?)?.toDouble() ?? 0.0;
                          final durSec =
                              (lp['durationSec'] as num?)?.toDouble() ?? 0.0;
                          final ratio = durSec > 0
                              ? (posSec / durSec).clamp(0.0, 1.0)
                              : (completed ? 1.0 : 0.0);
                          final pid = '${h['pluginId']}';
                          final mid = '${h['mediaId']}';
                          final selected = _selectedHistoryKeys.contains(
                            entry.key,
                          );

                          return Padding(
                            padding: const EdgeInsets.only(bottom: 14),
                            child: OvpFocusable(
                              borderRadius: 12,
                              focusScale: 1.02,
                              onSelect: _managingHistory
                                  ? () => setState(() {
                                        if (selected) {
                                          _selectedHistoryKeys.remove(
                                            entry.key,
                                          );
                                        } else {
                                          _selectedHistoryKeys.add(
                                            entry.key.toString(),
                                          );
                                        }
                                      })
                                  : () => widget.onOpenMedia(pid, mid),
                              child: Material(
                                color: Colors.transparent,
                                child: InkWell(
                                  borderRadius: BorderRadius.circular(12),
                                  onTap: _managingHistory
                                      ? () => setState(() {
                                            if (selected) {
                                              _selectedHistoryKeys.remove(
                                                entry.key,
                                              );
                                            } else {
                                              _selectedHistoryKeys.add(
                                                entry.key.toString(),
                                              );
                                            }
                                          })
                                      : () => widget.onOpenMedia(pid, mid),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 2,
                                    ),
                                    child: Row(
                                      children: [
                                        if (_managingHistory)
                                          Padding(
                                            padding: const EdgeInsets.only(
                                              right: 8,
                                            ),
                                            child: Icon(
                                              selected
                                                  ? Icons.check_circle
                                                  : Icons.circle_outlined,
                                              color: selected
                                                  ? c.accent
                                                  : c.textDim,
                                              size: 20,
                                            ),
                                          ),
                                        ClipRRect(
                                          borderRadius:
                                              BorderRadius.circular(10),
                                          child: SizedBox(
                                            width: 112,
                                            height: 63,
                                            child: Stack(
                                              fit: StackFit.expand,
                                              children: [
                                                MediaPosterImage(
                                                  url: _assets.urlFor(
                                                        '$pid::$mid',
                                                      ) ??
                                                      extractPlainCoverUrl(
                                                        _resolveCoverRef(
                                                          pid,
                                                          mid,
                                                          h,
                                                          histMap,
                                                        ),
                                                      ),
                                                  title: '${h['title']}',
                                                  fit: BoxFit.cover,
                                                  cacheWidth: 260,
                                                ),
                                                Positioned(
                                                  left: 0,
                                                  right: 0,
                                                  bottom: 0,
                                                  child:
                                                      LinearProgressIndicator(
                                                    value: ratio,
                                                    minHeight: 3,
                                                    backgroundColor:
                                                        Colors.white24,
                                                    valueColor:
                                                        AlwaysStoppedAnimation<
                                                          Color
                                                        >(c.accent),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 14),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                '${h['title']}',
                                                maxLines: 2,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 14.5,
                                                  fontWeight: FontWeight.w600,
                                                  height: 1.25,
                                                  color: c.textPrimary,
                                                ),
                                              ),
                                              const SizedBox(height: 4),
                                              Text(
                                                '${lp['episodeLabel'] ?? lp['episodeId'] ?? ''} · '
                                                '${posSec.round()}s'
                                                '${completed ? " · 已看完" : ""}',
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 12,
                                                  color: c.textMuted,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                        if (!_managingHistory)
                                          IconButton(
                                            icon: Icon(
                                              Icons.play_arrow_rounded,
                                              color: c.textMuted,
                                              size: 22,
                                            ),
                                            onPressed: () =>
                                                widget.onOpenMedia(pid, mid),
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ],
                  ],
                ),
                // 3. Cloud library poster grid
                Builder(
                  builder: (_) {
                    final cloudSources = _cloudSources;
                    if (cloudSources.isEmpty) {
                      return Center(
                        child: Text(
                          '暂无支持云端同步的已启用插件',
                          style: TextStyle(color: c.textMuted),
                        ),
                      );
                    }
                    final activeCloud = cloudSources
                            .where((p) => p.id == _cloudPluginId)
                            .firstOrNull ??
                        cloudSources.first;
                    if (_cloudItems.isEmpty &&
                        !_cloudLoading &&
                        _cloudError == null) {
                      WidgetsBinding.instance.addPostFrameCallback(
                        (_) => _loadCloudItems(),
                      );
                    }
                    return CustomScrollView(
                      slivers: [
                        SliverPadding(
                          padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                          sliver: SliverToBoxAdapter(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Wrap(
                                  spacing: 6,
                                  children: [
                                    for (final src in cloudSources)
                                      ChoiceChip(
                                        label: Text(src.name),
                                        selected: activeCloud.id == src.id,
                                        onSelected: (_) {
                                          setState(
                                            () => _cloudPluginId = src.id,
                                          );
                                          _loadCloudItems();
                                        },
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 10),
                                Row(
                                  children: [
                                    Flexible(
                                      child: SegmentedButton<String>(
                                        showSelectedIcon: false,
                                        segments: const [
                                          ButtonSegment(
                                            value: 'favorites',
                                            label: Text(
                                              '云端收藏',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                          ButtonSegment(
                                            value: 'history',
                                            label: Text(
                                              '云端历史',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                        ],
                                        selected: {_cloudKind},
                                        onSelectionChanged: (sel) {
                                          setState(
                                            () => _cloudKind = sel.first,
                                          );
                                          _loadCloudItems();
                                        },
                                      ),
                                    ),
                                    const Spacer(),
                                    IconButton(
                                      tooltip: '刷新云端库',
                                      onPressed: _cloudLoading
                                          ? null
                                          : _loadCloudItems,
                                      icon: const Icon(Icons.refresh),
                                    ),
                                  ],
                                ),
                                if (_cloudLoading)
                                  const Padding(
                                    padding: EdgeInsets.all(24),
                                    child: Center(
                                      child: CircularProgressIndicator(),
                                    ),
                                  ),
                                if (_cloudError != null)
                                  Padding(
                                    padding: const EdgeInsets.all(12),
                                    child: Text(
                                      '云端同步失败：$_cloudError',
                                      style: TextStyle(color: c.danger),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                        if (_cloudItems.isNotEmpty)
                          SliverPadding(
                            padding: EdgeInsets.fromLTRB(
                              14,
                              0,
                              14,
                              ovpFloatingNavBottomPadding(
                                context,
                                isTv: widget.state.isTvMode,
                              ),
                            ),
                            sliver: SliverGrid(
                              gridDelegate:
                                  SliverGridDelegateWithFixedCrossAxisCount(
                                crossAxisCount: cols,
                                mainAxisSpacing: 14,
                                crossAxisSpacing: cols == 2 ? 12 : 10,
                                childAspectRatio: cols == 2 ? 0.57 : 0.50,
                              ),
                              delegate: SliverChildBuilderDelegate(
                                (context, idx) {
                                  final it = _cloudItems[idx];
                                  final mid = '${it['id'] ?? ''}';
                                  return MediaPosterCard(
                                    url: _assets.urlFor(
                                      'cloud::${activeCloud.id}::$mid',
                                    ),
                                    title: '${it['title'] ?? ''}',
                                    subtitle:
                                        '${it['year'] ?? ''} ${it['type'] ?? ''}'
                                            .trim(),
                                    cacheWidth: 320,
                                    onTap: () => widget.onOpenMedia(
                                      activeCloud.id,
                                      mid,
                                    ),
                                  );
                                },
                                childCount: _cloudItems.length,
                              ),
                            ),
                          ),
                      ],
                    );
                  },
                ),
                // 4. Cross-source links
                ListView(
                  padding: EdgeInsets.fromLTRB(
                    14,
                    12,
                    14,
                    ovpFloatingNavBottomPadding(
                      context,
                      isTv: widget.state.isTvMode,
                    ),
                  ),
                  children: [
                    if (links.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 56),
                        child: Center(
                          child: Column(
                            children: [
                              Icon(Icons.link_off, size: 36, color: c.textDim),
                              const SizedBox(height: 10),
                              Text(
                                '暂无跨来源换源关联记录',
                                style: TextStyle(color: c.textMuted),
                              ),
                            ],
                          ),
                        ),
                      ),
                    for (final l in links)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: LuminaGlassBox(
                          useBlur: false,
                          borderRadius: 20,
                          borderColor: c.glassBorder,
                          child: Material(
                            color: Colors.transparent,
                            child: ListTile(
                            leading: Container(
                              width: 36,
                              height: 36,
                              decoration: BoxDecoration(
                                color: c.accentTint,
                                borderRadius: BorderRadius.circular(9),
                              ),
                              child: Icon(Icons.link, color: c.accent, size: 19),
                            ),
                            title: Text(
                              '${l['title']}',
                              style:
                                  const TextStyle(fontWeight: FontWeight.w600),
                            ),
                            subtitle: Text(
                              '${l['fromPluginId']} → ${l['toPluginId']}',
                              style:
                                  TextStyle(fontSize: 12, color: c.textMuted),
                            ),
                            trailing: Icon(Icons.chevron_right, color: c.textDim),
                            onTap: () => widget.onOpenMedia(
                              '${l['toPluginId']}',
                              '${l['toMediaId']}',
                            ),
                          ),
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    ),
    );
  }
}
