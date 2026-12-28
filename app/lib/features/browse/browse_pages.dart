import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../state/app_state.dart';
import '../../theme/ovp_theme.dart';
import '../../widgets/media_poster.dart';
import '../../widgets/tv_focus.dart';

/// Pure utility for matching episodes across different sources strictly by
/// explicit `(season, episodeNumber)` identity (never guessing by array index).
String? matchCrossSourceEpisodeId({
  required List<Map<String, Object?>> candidates,
  required int? season,
  required int? episodeNumber,
}) {
  if (episodeNumber == null) return null;
  final matches = candidates.where((ep) {
    final epNum = (ep['episodeNumber'] as num?)?.toInt();
    final epSeason = (ep['season'] as num?)?.toInt() ?? 1;
    final targetSeason = season ?? 1;
    return epNum == episodeNumber && epSeason == targetSeason;
  }).toList();
  return matches.length == 1 ? matches.first['id']?.toString() : null;
}

class BrowsePage extends StatefulWidget {
  const BrowsePage({
    super.key,
    required this.state,
    required this.onOpenMedia,
    required this.onOpenFeed,
    required this.onOpenLive,
    required this.onOpenArticles,
    required this.onOpenPlugins,
    this.onOpenLanPush,
    this.tvHomeMode = false,
  });

  final OvpAppState state;
  final void Function(String pluginId, String mediaId) onOpenMedia;
  final void Function(String pluginId) onOpenFeed;
  final void Function(String pluginId) onOpenLive;
  final void Function(String pluginId) onOpenArticles;
  final VoidCallback onOpenPlugins;
  final VoidCallback? onOpenLanPush;
  final bool tvHomeMode;

  @override
  State<BrowsePage> createState() => _BrowsePageState();
}

class _BrowsePageState extends State<BrowsePage> {
  String? _selectedPluginId;
  String? _selectedTagId;
  String? _selectedCategoryId;
  String? _selectedSubCategoryId;
  String? _selectedSort;
  final Map<String, Set<String>> _activeFilters = {};
  List<Map<String, Object?>> _categories = [];
  List<Map<String, Object?>> _sections = [];
  List<Map<String, Object?>> _items = [];
  final Set<String> _seenIds = {};
  String? _nextCursor;
  bool _loading = false;
  int _requestSeq = 0;
  String? _error;
  final Map<String, List<Map<String, Object?>>> _catCache = {};
  final ScrollController _scrollCtrl = ScrollController();
  late final AssetSessionManager _assets = AssetSessionManager(widget.state);
  late final AssetSessionManager _historyAssets = AssetSessionManager(
    widget.state,
  );
  String _historySignature = '';
  bool _compactGrid = false;

  @override
  void initState() {
    super.initState();
    _scrollCtrl.addListener(_onScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _syncHistoryCovers();
      _loadPage(reset: true, reloadCategories: true);
    });
  }

  @override
  void didUpdateWidget(covariant BrowsePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncHistoryCovers();
  }

  @override
  void dispose() {
    _scrollCtrl.removeListener(_onScroll);
    _scrollCtrl.dispose();
    _assets.dispose();
    _historyAssets.dispose();
    super.dispose();
  }

  List<Map<String, Object?>> _recentHistoryItems() {
    if (!widget.state.effectiveShowContinueWatching) return const [];
    final histMap =
        (widget.state.librarySnapshot['history'] as Map?) ?? const {};
    final list = histMap.values
        .whereType<Map>()
        .where(
          (e) => widget.state.isHistoryPluginAllowed(
            e['pluginId']?.toString() ?? '',
          ),
        )
        .map((e) => e.cast<String, Object?>())
        .toList()
      ..sort((a, b) {
        final la = (a['lastProgress'] as Map?) ?? const {};
        final lb = (b['lastProgress'] as Map?) ?? const {};
        final ta = (la['updatedAtMs'] as num?)?.toInt() ?? 0;
        final tb = (lb['updatedAtMs'] as num?)?.toInt() ?? 0;
        return tb.compareTo(ta);
      });
    return list.take(6).toList();
  }

  void _syncHistoryCovers() {
    final recent = _recentHistoryItems();
    final byPlugin = <String, Map<String, Object?>>{};
    final sigParts = <String>[];
    for (final h in recent) {
      final pid = h['pluginId']?.toString() ?? '';
      final mid = h['mediaId']?.toString() ?? '';
      final cover = h['cover'];
      if (pid.isEmpty || mid.isEmpty || cover == null) continue;
      final coverStr = extractPlainCoverUrl(cover) ?? cover.toString();
      if (coverStr.isEmpty) continue;
      final key = '$pid::$mid';
      byPlugin.putIfAbsent(pid, () => {})[key] = cover;
      sigParts.add('$key=$coverStr');
    }
    sigParts.sort();
    final sig = sigParts.join('|');
    if (sig == _historySignature) return;
    _historySignature = sig;
    if (byPlugin.isEmpty) return;

    unawaited(() async {
      for (final entry in byPlugin.entries) {
        await _historyAssets.prepareForPlugin(entry.key, entry.value);
      }
      if (mounted) setState(() {});
    }());
  }

  void _onScroll() {
    if (!_scrollCtrl.hasClients || _loading || _nextCursor == null) return;
    final pos = _scrollCtrl.position;
    if (pos.pixels >= pos.maxScrollExtent - 300) {
      _loadPage(reset: false, reloadCategories: false);
    }
  }

  List<InstalledPluginVm> get _filteredSources {
    final all = widget.state.enabledSources;
    if (_selectedTagId == null) return all;
    final ptags = widget.state.pluginTags;
    return all
        .where((p) => (ptags[p.id] ?? const []).contains(_selectedTagId))
        .toList();
  }

  InstalledPluginVm? get _activePlugin {
    final list = _filteredSources;
    if (list.isEmpty) return null;
    return list.where((p) => p.id == _selectedPluginId).firstOrNull ??
        list.first;
  }

  Map<String, Object?>? get _selectedTopCategory {
    if (_selectedCategoryId == null) return null;
    return _categories
        .where((c) => c['id']?.toString() == _selectedCategoryId)
        .firstOrNull;
  }

  List<Map<String, Object?>> get _subCategories =>
      ((_selectedTopCategory?['children'] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => e.cast<String, Object?>())
          .toList();

  Map<String, Object?>? get _selectedSubCategory {
    if (_selectedSubCategoryId == null) return null;
    return _subCategories
        .where((c) => c['id']?.toString() == _selectedSubCategoryId)
        .firstOrNull;
  }

  String? get _effectiveCategoryId =>
      _selectedSubCategoryId ?? _selectedCategoryId;

  List<Map<String, Object?>> get _activeSorts {
    final subSorts = ((_selectedSubCategory?['sorts'] as List?) ?? const [])
        .whereType<Map>()
        .map((e) => e.cast<String, Object?>())
        .toList();
    if (subSorts.isNotEmpty) return subSorts;
    return ((_selectedTopCategory?['sorts'] as List?) ?? const [])
        .whereType<Map>()
        .map((e) => e.cast<String, Object?>())
        .toList();
  }

  List<Map<String, Object?>> get _activeFiltersSchema {
    final subFilters = ((_selectedSubCategory?['filters'] as List?) ?? const [])
        .whereType<Map>()
        .map((e) => e.cast<String, Object?>())
        .toList();
    if (subFilters.isNotEmpty) return subFilters;
    return ((_selectedTopCategory?['filters'] as List?) ?? const [])
        .whereType<Map>()
        .map((e) => e.cast<String, Object?>())
        .toList();
  }

  int get _activeFilterCount =>
      _activeFilters.values.fold(0, (sum, set) => sum + set.length);

  Future<void> _loadCategories(InstalledPluginVm plugin) async {
    final cacheKey = '${plugin.id}@${plugin.version}';
    if (_catCache.containsKey(cacheKey)) {
      _categories = _catCache[cacheKey]!;
    } else if (plugin.hasMethod('catalog.getCategories')) {
      final raw = await widget.state.callPlugin(
        plugin.id,
        'catalog.getCategories',
      );
      final parsed = ((raw as List?) ?? const [])
          .whereType<Map>()
          .map((e) => e.cast<String, Object?>())
          .toList();
      _catCache[cacheKey] = parsed;
      _categories = parsed;
    } else {
      _categories = [];
    }
    if (_categories.isEmpty) {
      _selectedCategoryId = null;
      _selectedSubCategoryId = null;
    } else if (_selectedCategoryId == null ||
        !_categories.any((c) => c['id']?.toString() == _selectedCategoryId)) {
      _selectedCategoryId = _categories.first['id']?.toString();
      _selectedSubCategoryId = null;
    }
  }

  Future<void> _loadPage({
    bool reset = true,
    bool reloadCategories = false,
  }) async {
    final plugin = _activePlugin;
    if (plugin == null) return;
    if (!reset && _loading) return;
    final seq = ++_requestSeq;
    setState(() {
      _loading = true;
      _error = null;
      if (reset) {
        _items = [];
        _sections = [];
        _seenIds.clear();
        _nextCursor = null;
      }
    });

    try {
      if (reloadCategories || _categories.isEmpty) {
        await _loadCategories(plugin);
        if (!mounted || seq != _requestSeq) return;
        setState(() {});
      }

      List<Map<String, Object?>> incoming = [];
      List<Map<String, Object?>> incomingSections = [];
      String? next;

      if (plugin.hasMethod('catalog.list') && _effectiveCategoryId != null) {
        final filterMap = <String, List<String>>{};
        _activeFilters.forEach((k, v) {
          if (v.isNotEmpty) filterMap[k] = v.toList();
        });
        final raw = (await widget.state.callPlugin(
          plugin.id,
          'catalog.list',
          {
            'categoryId': _effectiveCategoryId,
            'cursor': reset ? null : _nextCursor,
            'sort': _selectedSort,
            'filters': filterMap,
          },
        )) as Map?;
        incoming = ((raw?['items'] as List?) ?? const [])
            .whereType<Map>()
            .map((e) => e.cast<String, Object?>())
            .toList();
        next = raw?['next']?.toString();
      } else if (plugin.hasMethod('home.getSections')) {
        final raw = (await widget.state.callPlugin(
          plugin.id,
          'home.getSections',
          {'cursor': reset ? null : _nextCursor},
        )) as Map?;
        final rawSections =
            ((raw?['items'] as List?) ?? const []).whereType<Map>();
        for (final sec in rawSections) {
          final castSec = sec.cast<String, Object?>();
          final secItems = ((sec['items'] as List?) ?? const [])
              .whereType<Map>()
              .map((e) => e.cast<String, Object?>())
              .toList();
          if (secItems.isNotEmpty) {
            incomingSections.add({...castSec, 'items': secItems});
            incoming.addAll(secItems);
          }
        }
        next = raw?['next']?.toString();
      }

      if (!mounted || seq != _requestSeq) return;
      final deduped = <Map<String, Object?>>[];
      for (final item in incoming) {
        final id = item['id']?.toString() ?? '';
        if (id.isNotEmpty && _seenIds.add(id)) {
          deduped.add(item);
        }
      }
      if (!reset && next != null && next == _nextCursor) {
        next = null;
      }
      setState(() {
        _items = [..._items, ...deduped];
        if (incomingSections.isNotEmpty) {
          _sections = reset
              ? incomingSections
              : [..._sections, ...incomingSections];
        }
        _nextCursor = next;
        _loading = false;
      });
      final coverMap = <String, Object?>{};
      for (final item in deduped) {
        final id = item['id']?.toString() ?? '';
        final cover = item['cover'];
        if (id.isNotEmpty && cover != null) {
          coverMap[id] = cover;
        }
      }
      if (reset || coverMap.isNotEmpty) {
        unawaited(
          _assets
              .prepareForPlugin(plugin.id, coverMap, clearPrevious: reset)
              .then((_) {
            if (mounted && seq == _requestSeq) {
              setState(() {});
            }
          }),
        );
      }
    } catch (err) {
      if (!mounted || seq != _requestSeq) return;
      setState(() {
        _error = err.toString();
        _loading = false;
      });
    }
  }

  Future<void> _openFilterSheet() async {
    final schema = _activeFiltersSchema;
    final sorts = _activeSorts;
    if (schema.isEmpty && sorts.isEmpty) return;
    final draft = <String, Set<String>>{
      for (final e in _activeFilters.entries) e.key: Set<String>.from(e.value),
    };
    String? draftSort = _selectedSort;
    final applied = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(
                      widget.state.isTvMode ? '筛选与排序' : '筛选条件',
                      style: Theme.of(ctx).textTheme.titleMedium,
                    ),
                    const Spacer(),
                    TextButton(
                      onPressed: () => setLocal(() {
                        draft.clear();
                        draftSort = null;
                      }),
                      child: const Text('重置'),
                    ),
                    FilledButton(
                      onPressed: () => Navigator.pop(ctx, true),
                      child: const Text('应用'),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: MediaQuery.sizeOf(ctx).height * 0.55,
                  ),
                  child: SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (widget.state.isTvMode && sorts.isNotEmpty) ...[
                          Text(
                            '排序方式',
                            style: Theme.of(ctx).textTheme.titleSmall,
                          ),
                          const SizedBox(height: 6),
                          Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            children: [
                              for (final s in sorts)
                                Builder(
                                  builder: (_) {
                                    final sid = s['id']?.toString();
                                    return ChoiceChip(
                                      label: Text('${s['label'] ?? sid}'),
                                      selected: draftSort == sid,
                                      onSelected: (on) => setLocal(
                                        () => draftSort = on ? sid : null,
                                      ),
                                    );
                                  },
                                ),
                            ],
                          ),
                          const SizedBox(height: 12),
                        ],
                        for (final f in schema) ...[
                          Text(
                            '${f['label'] ?? f['id']}',
                            style: Theme.of(ctx).textTheme.titleSmall,
                          ),
                          const SizedBox(height: 6),
                          Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            children: [
                              for (final opt
                                  in ((f['options'] as List?) ?? const [])
                                      .whereType<Map>())
                                Builder(
                                  builder: (_) {
                                    final fid = f['id']?.toString() ?? '';
                                    final oid = opt['id']?.toString() ?? '';
                                    final multiple = f['multiple'] == true;
                                    final selected =
                                        draft[fid]?.contains(oid) ?? false;
                                    if (multiple) {
                                      return FilterChip(
                                        label: Text('${opt['label'] ?? oid}'),
                                        selected: selected,
                                        onSelected: (on) => setLocal(() {
                                          final set =
                                              draft.putIfAbsent(fid, () => {});
                                          if (on) {
                                            set.add(oid);
                                          } else {
                                            set.remove(oid);
                                          }
                                        }),
                                      );
                                    }
                                    return ChoiceChip(
                                      label: Text('${opt['label'] ?? oid}'),
                                      selected: selected,
                                      onSelected: (on) => setLocal(() {
                                        if (on) {
                                          draft[fid] = {oid};
                                        } else {
                                          draft.remove(fid);
                                        }
                                      }),
                                    );
                                  },
                                ),
                            ],
                          ),
                          const SizedBox(height: 12),
                        ],
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (applied == true) {
      setState(() {
        _activeFilters
          ..clear()
          ..addAll(draft);
        if (widget.state.isTvMode) {
          _selectedSort = draftSort;
        }
      });
      await _loadPage(reset: true, reloadCategories: false);
    }
  }

  String _formatItemSubtitle(Map<String, Object?> item) {
    final parts = <String>[];
    final year = item['year']?.toString().trim();
    if (year != null && year.isNotEmpty) parts.add(year);
    final epCount = item['episodeCount'];
    if (epCount is num && epCount > 0) {
      parts.add('${epCount.toInt()}集');
    } else if (item['type'] != null) {
      parts.add('${item['type']}');
    }
    return parts.join(' · ');
  }

  Widget _buildMediaCard({
    required InstalledPluginVm? active,
    required Map<String, Object?> item,
    required Map historyMap,
    double aspectRatio = 2 / 3,
  }) {
    final mid = item['id']?.toString() ?? '';
    final histKey = '${active?.id}::$mid';
    final hasWatched = widget.state.recordWatchHistory &&
        active != null &&
        widget.state.isHistoryPluginAllowed(active.id) &&
        historyMap.containsKey(histKey);
    return MediaPosterCard(
      url: _assets.urlFor(mid),
      title: item['title']?.toString() ?? '',
      subtitle: _formatItemSubtitle(item),
      badge: item['badge']?.toString(),
      watched: hasWatched,
      aspectRatio: aspectRatio,
      cacheWidth: 360,
      onTap: active == null
          ? null
          : () {
              widget.state.rememberCoverRef(active.id, mid, item['cover']);
              widget.onOpenMedia(active.id, mid);
            },
    );
  }

  @override
  Widget build(BuildContext context) {
    final sources = _filteredSources;
    final active = _activePlugin;
    final isWide = MediaQuery.sizeOf(context).width > 900;
    final isTv = widget.state.isTvMode;
    final cols = widget.state.cardColumns >= 2
        ? widget.state.cardColumns
        : (isTv ? 5 : (isWide ? 5 : (_compactGrid ? 3 : 2)));
    final historyMap =
        (widget.state.librarySnapshot['history'] as Map?) ?? const {};
    final recentHistory = _recentHistoryItems();
    final subCats = _subCategories;
    final sorts = _activeSorts;
    final filtersSchema = _activeFiltersSchema;
    final c = OvpColors.of(context);
    final activeCategoryLabel = _selectedTopCategory?['label']?.toString();

    if (sources.isEmpty) {
      return LuminousAuraBackdrop(
        safeTop: true,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 68,
                  height: 68,
                  decoration: BoxDecoration(
                    color: c.accentTint,
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(
                      color: c.accent.withAlpha(80),
                      width: 0.9,
                    ),
                  ),
                  child: Icon(
                    Icons.extension_outlined,
                    size: 32,
                    color: c.accent,
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  widget.tvHomeMode ? '开始你的大屏观影' : '暂无已启用的内容源插件',
                  style: TextStyle(
                    fontSize: isTv ? 20 : 16,
                    fontWeight: FontWeight.w700,
                    color: c.textPrimary,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  isTv && widget.onOpenLanPush != null
                      ? '用手机扫描二维码即可一键推送插件地址，免去遥控器打字烦恼'
                      : '前往插件中心导入后即可浏览海报墙与分类片库',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 13, color: c.textMuted),
                ),
                const SizedBox(height: 20),
                Wrap(
                  spacing: 12,
                  runSpacing: 10,
                  alignment: WrapAlignment.center,
                  children: [
                    if (isTv && widget.onOpenLanPush != null)
                      OvpFocusable(
                        borderRadius: 10,
                        focusScale: 1.05,
                        tapToSelect: false,
                        onSelect: widget.onOpenLanPush,
                        child: FilledButton.icon(
                          onPressed: widget.onOpenLanPush,
                          icon: const Icon(Icons.qr_code_2_rounded, size: 19),
                          label: const Text('手机扫码传源'),
                        ),
                      ),
                    OvpFocusable(
                      borderRadius: 10,
                      focusScale: 1.05,
                      tapToSelect: false,
                      onSelect: widget.onOpenPlugins,
                      child: (isTv && widget.onOpenLanPush != null)
                          ? OutlinedButton(
                              onPressed: widget.onOpenPlugins,
                              child: const Text('前往插件中心导入'),
                            )
                          : FilledButton(
                              onPressed: widget.onOpenPlugins,
                              child: const Text('前往插件中心导入'),
                            ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    }

    final showHero = _sections.isEmpty && _items.length >= 2;
    final heroItem = showHero ? _items.first : null;
    final gridItems = showHero ? _items.sublist(1) : _items;

    return LuminousAuraBackdrop(
      safeTop: true,
      child: Column(
        children: [
          // Source tag filter row
          if (widget.state.sourceTags.isNotEmpty)
            OvpFocusRegion(
              memoryKey: 'ovp/browse/tags',
              debugLabel: 'browse-tags',
              child: Align(
                alignment: Alignment.centerLeft,
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.fromLTRB(14, 6, 14, 2),
                  child: Row(
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: ChoiceChip(
                          label: const Text('全部标签'),
                          selected: _selectedTagId == null,
                          onSelected: (_) {
                            setState(() {
                              _selectedTagId = null;
                              _categories = [];
                              _selectedCategoryId = null;
                              _selectedSubCategoryId = null;
                              _selectedSort = null;
                              _activeFilters.clear();
                              _sections = [];
                            });
                            _loadPage(reset: true, reloadCategories: true);
                          },
                        ),
                      ),
                      for (final tag in widget.state.sourceTags)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: ChoiceChip(
                            label: Text('${tag['name']}'),
                            selected: _selectedTagId == tag['id']?.toString(),
                            onSelected: (_) {
                              setState(() {
                                _selectedTagId = tag['id']?.toString();
                                _categories = [];
                                _selectedCategoryId = null;
                                _selectedSubCategoryId = null;
                                _selectedSort = null;
                                _activeFilters.clear();
                                _sections = [];
                              });
                              _loadPage(reset: true, reloadCategories: true);
                            },
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          // Row 1: Capsule source switcher + grid density toggle
          OvpFocusRegion(
            memoryKey: 'ovp/browse/sources',
            debugLabel: 'browse-sources',
            child: Row(
              children: [
                Expanded(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.fromLTRB(14, 10, 6, 6),
                    child: Row(
                      children: [
                        for (final src in sources)
                          Builder(
                            builder: (_) {
                              final selected = active?.id == src.id;
                              return Padding(
                                padding: const EdgeInsets.only(right: 6),
                                child: OvpFocusable(
                                  borderRadius: 14,
                                  focusScale: 1.03,
                                  entry: selected,
                                  semanticLabel: src.name,
                                  onSelect: () {
                                    setState(() {
                                      _selectedPluginId = src.id;
                                      _categories = [];
                                      _selectedCategoryId = null;
                                      _selectedSubCategoryId = null;
                                      _activeFilters.clear();
                                      _selectedSort = null;
                                      _sections = [];
                                    });
                                    _loadPage(
                                      reset: true,
                                      reloadCategories: true,
                                    );
                                  },
                                  child: AnimatedContainer(
                                    duration:
                                        const Duration(milliseconds: 180),
                                    padding: EdgeInsets.symmetric(
                                      horizontal: selected ? 13 : 11,
                                      vertical: 7,
                                    ),
                                    decoration: selected
                                        ? BoxDecoration(
                                            color: c.surface1,
                                            borderRadius:
                                                BorderRadius.circular(14),
                                            border: Border.all(
                                              color: c.accent.withAlpha(130),
                                              width: 1,
                                            ),
                                            boxShadow: ovpSoftShadow(context),
                                          )
                                        : const BoxDecoration(),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        if (selected) ...[
                                          Container(
                                            width: 6,
                                            height: 6,
                                            decoration: BoxDecoration(
                                              color: c.accent,
                                              shape: BoxShape.circle,
                                              boxShadow: [
                                                BoxShadow(
                                                  color:
                                                      c.accent.withAlpha(160),
                                                  blurRadius: 5,
                                                ),
                                              ],
                                            ),
                                          ),
                                          const SizedBox(width: 6),
                                        ],
                                        Text(
                                          src.name,
                                          maxLines: 1,
                                          softWrap: false,
                                          style: TextStyle(
                                            fontSize: selected ? 14 : 13.5,
                                            fontWeight: selected
                                                ? FontWeight.w700
                                                : FontWeight.w500,
                                            color: selected
                                                ? c.textPrimary
                                                : c.textMuted,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                      ],
                    ),
                  ),
                ),
                if (isTv && (sorts.isNotEmpty || filtersSchema.isNotEmpty))
                  Padding(
                    padding: const EdgeInsets.fromLTRB(4, 10, 14, 6),
                    child: OvpFocusable(
                      borderRadius: 12,
                      focusScale: 1.04,
                      onSelect: _openFilterSheet,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 7,
                        ),
                        decoration: BoxDecoration(
                          color: _activeFilterCount > 0 || _selectedSort != null
                              ? c.accentTint
                              : c.surface1,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color:
                                _activeFilterCount > 0 || _selectedSort != null
                                    ? c.accent
                                    : c.border,
                            width: 0.9,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.tune_rounded,
                              size: 16,
                              color: c.accent,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              _activeFilterCount > 0
                                  ? '筛选（$_activeFilterCount）'
                                  : '筛选/排序',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: c.textPrimary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                if (!isWide && !isTv && widget.state.cardColumns == 0)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(2, 10, 14, 6),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: c.surface1,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: c.border, width: 0.8),
                        boxShadow: ovpSoftShadow(context),
                      ),
                      child: IconButton(
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints.tightFor(
                          width: 36,
                          height: 34,
                        ),
                        padding: EdgeInsets.zero,
                        tooltip: _compactGrid ? '切换大图2列' : '切换紧凑3列',
                        icon: Icon(
                          _compactGrid
                              ? Icons.view_agenda_outlined
                              : Icons.grid_view_rounded,
                          size: 19,
                          color: c.textPrimary,
                        ),
                        onPressed: () =>
                            setState(() => _compactGrid = !_compactGrid),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          // Quick content entries (mobile/desktop only; TV uses simplified 2-row header)
          if (!isTv &&
              active != null &&
              (active.hasMethod('feed.list') ||
                  active.hasMethod('live.resolve') ||
                  active.hasMethod('articles.list')))
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 4, 14, 2),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    if (active.hasMethod('feed.list'))
                      ActionChip(
                        avatar: Icon(
                          Icons.play_lesson,
                          size: 15,
                          color: c.accent,
                        ),
                        label: const Text('竖屏信息流'),
                        onPressed: () => widget.onOpenFeed(active.id),
                      ),
                    if (active.hasMethod('live.resolve'))
                      ActionChip(
                        avatar: Icon(Icons.live_tv, size: 15, color: c.accent),
                        label: const Text('直播频道'),
                        onPressed: () => widget.onOpenLive(active.id),
                      ),
                    if (active.hasMethod('articles.list'))
                      ActionChip(
                        avatar: Icon(Icons.article, size: 15, color: c.accent),
                        label: const Text('图文资讯'),
                        onPressed: () => widget.onOpenArticles(active.id),
                      ),
                  ],
                ),
              ),
            ),
          // Row 2: Pill category chips
          if (_categories.isNotEmpty)
            OvpFocusRegion(
              memoryKey: 'ovp/browse/cats/${active?.id ?? ""}',
              debugLabel: 'browse-cats',
              child: Align(
                alignment: Alignment.centerLeft,
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.fromLTRB(14, 4, 14, 4),
                  child: Row(
                    children: [
                      for (final cat in _categories)
                        Builder(
                          builder: (_) {
                            final catId = cat['id']?.toString();
                            final selected = _selectedCategoryId == catId;
                            void pick() {
                              setState(() {
                                _selectedCategoryId = catId;
                                _selectedSubCategoryId = null;
                                _selectedSort = null;
                                _activeFilters.clear();
                              });
                              _loadPage(
                                reset: true,
                                reloadCategories: false,
                              );
                            }

                            final chip = FilterChip(
                              label: Text('${cat['label']}'),
                              selected: selected,
                              onSelected: (_) => pick(),
                            );
                            return Padding(
                              padding: const EdgeInsets.only(right: 8),
                              child: isTv
                                  ? OvpFocusable(
                                      borderRadius: 20,
                                      focusScale: 1.04,
                                      tapToSelect: false,
                                      entry: selected,
                                      semanticLabel: '${cat['label']}',
                                      onSelect: pick,
                                      child: chip,
                                    )
                                  : chip,
                            );
                          },
                        ),
                    ],
                  ),
                ),
              ),
            ),
          // Sub-category row
          if (subCats.isNotEmpty)
            OvpFocusRegion(
              memoryKey: 'ovp/browse/subcats',
              debugLabel: 'browse-subcats',
              child: Align(
                alignment: Alignment.centerLeft,
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.fromLTRB(14, 2, 14, 4),
                  child: Row(
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: ChoiceChip(
                          label: const Text('全部'),
                          selected: _selectedSubCategoryId == null,
                          onSelected: (_) {
                            setState(() {
                              _selectedSubCategoryId = null;
                              _selectedSort = null;
                              _activeFilters.clear();
                            });
                            _loadPage(reset: true, reloadCategories: false);
                          },
                        ),
                      ),
                      for (final sub in subCats)
                        Builder(
                          builder: (_) {
                            final subId = sub['id']?.toString();
                            return Padding(
                              padding: const EdgeInsets.only(right: 8),
                              child: ChoiceChip(
                                label: Text('${sub['label']}'),
                                selected: _selectedSubCategoryId == subId,
                                onSelected: (_) {
                                  setState(() {
                                    _selectedSubCategoryId = subId;
                                    _selectedSort = null;
                                    _activeFilters.clear();
                                  });
                                  _loadPage(
                                    reset: true,
                                    reloadCategories: false,
                                  );
                                },
                              ),
                            );
                          },
                        ),
                    ],
                  ),
                ),
              ),
            ),
          // Sort & filter controls row (TV folds this into Row 1 button to halve clicks)
          if (!isTv && (sorts.isNotEmpty || filtersSchema.isNotEmpty))
            OvpFocusRegion(
              memoryKey: 'ovp/browse/sorts',
              debugLabel: 'browse-sorts',
              child: Align(
                alignment: Alignment.centerLeft,
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.fromLTRB(14, 2, 14, 6),
                  child: Row(
                    children: [
                      if (filtersSchema.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: ActionChip(
                            avatar: const Icon(Icons.filter_list, size: 16),
                            label: Text(
                              _activeFilterCount > 0
                                  ? '筛选（$_activeFilterCount）'
                                  : '筛选',
                            ),
                            onPressed: _openFilterSheet,
                          ),
                        ),
                      for (final s in sorts)
                        Builder(
                          builder: (_) {
                            final sid = s['id']?.toString();
                            return Padding(
                              padding: const EdgeInsets.only(right: 8),
                              child: ChoiceChip(
                                label: Text('${s['label'] ?? sid}'),
                                selected: _selectedSort == sid,
                                onSelected: (on) {
                                  setState(
                                    () => _selectedSort = on ? sid : null,
                                  );
                                  _loadPage(
                                    reset: true,
                                    reloadCategories: false,
                                  );
                                },
                              ),
                            );
                          },
                        ),
                    ],
                  ),
                ),
              ),
            ),
          if (_error != null)
            Container(
              margin: const EdgeInsets.fromLTRB(14, 6, 14, 4),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: c.danger.withAlpha(24),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: c.danger.withAlpha(70)),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.error_outline, size: 18, color: c.danger),
                  const SizedBox(width: 8),
                  Expanded(
                    child: SelectableText(
                      '加载失败：$_error',
                      style: TextStyle(fontSize: 12, color: c.textPrimary),
                    ),
                  ),
                  TextButton(
                    onPressed: () => _loadPage(
                      reset: _items.isEmpty,
                      reloadCategories: _categories.isEmpty,
                    ),
                    child: const Text('重试'),
                  ),
                ],
              ),
            ),
          Expanded(
            child: _items.isEmpty && _loading
                ? const Center(child: CircularProgressIndicator())
                : RefreshIndicator(
                    onRefresh: () =>
                        _loadPage(reset: true, reloadCategories: false),
                    child: CustomScrollView(
                      controller: _scrollCtrl,
                      physics: const AlwaysScrollableScrollPhysics(),
                      slivers: [
                        if (recentHistory.isNotEmpty && _sections.isEmpty)
                          SliverToBoxAdapter(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Padding(
                                  padding: const EdgeInsets.fromLTRB(
                                    14,
                                    10,
                                    14,
                                    8,
                                  ),
                                  child: LuminousSectionHeader(
                                    title: '继续观看',
                                    badge: '${recentHistory.length}',
                                  ),
                                ),
                                SizedBox(
                                  height: 112,
                                  child: OvpFocusRegion(
                                    memoryKey: 'ovp/browse/resume',
                                    debugLabel: 'browse-resume',
                                    child: ListView.separated(
                                      scrollDirection: Axis.horizontal,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 16,
                                        vertical: 4,
                                      ),
                                    itemCount: recentHistory.length,
                                    separatorBuilder: (_, _) =>
                                        const SizedBox(width: 10),
                                    itemBuilder: (context, idx) {
                                      final h = recentHistory[idx];
                                      final pid = '${h['pluginId']}';
                                      final mid = '${h['mediaId']}';
                                      final lp = (h['lastProgress'] as Map?) ??
                                          const {};
                                      final posSec =
                                          (lp['positionSec'] as num?)
                                                  ?.toDouble() ??
                                              0.0;
                                      final durSec =
                                          (lp['durationSec'] as num?)
                                                  ?.toDouble() ??
                                              0.0;
                                      final completed = lp['completed'] == true;
                                      final ratio = durSec > 0
                                          ? (posSec / durSec).clamp(0.0, 1.0)
                                          : (completed ? 1.0 : 0.0);
                                      final ep =
                                          lp['episodeLabel'] ??
                                          lp['episodeId'] ??
                                          '';
                                      return ResumeWatchCard(
                                        url: _historyAssets.urlFor(
                                          '$pid::$mid',
                                        ),
                                        title: '${h['title'] ?? ''}',
                                        subtitle:
                                            '$ep${completed ? " · 已看完" : " · ${posSec.round()}s"}',
                                        progress: ratio,
                                        onTap: () =>
                                            widget.onOpenMedia(pid, mid),
                                      );
                                    },
                                  ),
                                ),
                                ),
                                const SizedBox(height: 6),
                              ],
                            ),
                          ),
                        if (_sections.isNotEmpty)
                          SliverPadding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            sliver: SliverList.builder(
                              itemCount: _sections.length,
                              itemBuilder: (context, idx) {
                                final sec = _sections[idx];
                                final secTitle =
                                    sec['title']?.toString().trim() ?? '';
                                final isLandscape =
                                    sec['imageAspect'] == 'landscape';
                                final secItems =
                                    ((sec['items'] as List?) ?? const [])
                                        .whereType<Map>()
                                        .map((e) => e.cast<String, Object?>())
                                        .toList();
                                return Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    if (secTitle.isNotEmpty)
                                      Padding(
                                        padding: const EdgeInsets.fromLTRB(
                                          14,
                                          12,
                                          14,
                                          10,
                                        ),
                                        child: LuminousSectionHeader(
                                          title: secTitle,
                                          badge: '${secItems.length}',
                                        ),
                                      ),
                                    SizedBox(
                                      height: isLandscape ? 204 : 272,
                                      child: OvpFocusRegion(
                                        memoryKey:
                                            'ovp/browse/sec/${active?.id ?? ""}/$idx',
                                        debugLabel: 'browse-sec-$idx',
                                        child: ListView.separated(
                                          scrollDirection: Axis.horizontal,
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 16,
                                            vertical: 6,
                                          ),
                                          itemCount: secItems.length,
                                          separatorBuilder: (_, _) =>
                                              const SizedBox(width: 12),
                                          itemBuilder: (context, i) => SizedBox(
                                            width: isLandscape ? 216 : 138,
                                            child: _buildMediaCard(
                                              active: active,
                                              item: secItems[i],
                                              historyMap: historyMap,
                                              aspectRatio: isLandscape
                                                  ? 16 / 10
                                                  : 2 / 3,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                );
                              },
                            ),
                          )
                        else ...[
                          if (heroItem != null)
                            SliverToBoxAdapter(
                              child: Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  14,
                                  10,
                                  14,
                                  14,
                                ),
                                child: FeaturedHeroCard(
                                  height: isTv ? 232 : 204,
                                  url: _assets.urlFor(
                                    heroItem['id']?.toString() ?? '',
                                  ),
                                  title: heroItem['title']?.toString() ?? '',
                                  subtitle: _formatItemSubtitle(heroItem),
                                  badge: heroItem['badge']?.toString(),
                                  sourceLabel: active?.name,
                                  onTap: active == null
                                      ? null
                                      : () {
                                          final heroId =
                                              heroItem['id']?.toString() ?? '';
                                          widget.state.rememberCoverRef(
                                            active.id,
                                            heroId,
                                            heroItem['cover'],
                                          );
                                          widget.onOpenMedia(active.id, heroId);
                                        },
                                ),
                              ),
                            ),
                          if (_items.isNotEmpty)
                            SliverToBoxAdapter(
                              child: Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  14,
                                  4,
                                  14,
                                  10,
                                ),
                                child: LuminousSectionHeader(
                                  title:
                                      activeCategoryLabel ??
                                      active?.name ??
                                      '精选片库',
                                  badge: '${_items.length} 部',
                                ),
                              ),
                            ),
                          SliverPadding(
                            padding: EdgeInsets.fromLTRB(
                              isTv ? 16 : 14,
                              4,
                              isTv ? 16 : 14,
                              18,
                            ),
                            sliver: SliverGrid.builder(
                              gridDelegate:
                                  SliverGridDelegateWithFixedCrossAxisCount(
                                crossAxisCount: cols,
                                mainAxisSpacing: isTv ? 16 : 14,
                                crossAxisSpacing: cols == 2 ? 12 : 12,
                                childAspectRatio: cols == 2 ? 0.57 : 0.52,
                              ),
                              itemCount: gridItems.length,
                              itemBuilder: (context, index) => _buildMediaCard(
                                active: active,
                                item: gridItems[index],
                                historyMap: historyMap,
                              ),
                            ),
                          ),
                          if (_nextCursor != null)
                            SliverToBoxAdapter(
                              child: Padding(
                                padding: const EdgeInsets.only(bottom: 24),
                                child: Center(
                                  child: _loading
                                      ? const SizedBox(
                                          width: 24,
                                          height: 24,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                          ),
                                        )
                                      : TextButton(
                                          onPressed: () => _loadPage(
                                            reset: false,
                                            reloadCategories: false,
                                          ),
                                          child: const Text('加载更多'),
                                        ),
                                ),
                              ),
                            ),
                        ],
                      ],
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}
