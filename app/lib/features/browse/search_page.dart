import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../state/app_state.dart';
import '../../theme/ovp_theme.dart';
import '../../widgets/media_poster.dart';
import '../../widgets/tv_focus.dart';

class SearchPage extends StatefulWidget {
  const SearchPage({
    super.key,
    required this.state,
    required this.onOpenMedia,
    this.initialQuery,
    this.initialQuerySeq = 0,
    this.onOpenLanPush,
  });

  final OvpAppState state;
  final void Function(String pluginId, String mediaId) onOpenMedia;
  final String? initialQuery;
  final int initialQuerySeq;
  final VoidCallback? onOpenLanPush;

  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  final _queryController = TextEditingController();
  final Set<String> _selectedSourceIds = {};
  final Map<String, List<Map<String, Object?>>> _resultsBySource = {};
  final Map<String, String> _errorsBySource = {};
  List<String> _suggestions = [];
  Timer? _suggestDebounce;
  bool _searching = false;
  bool _gridView = true;
  late final AssetSessionManager _assets = AssetSessionManager(widget.state);

  @override
  void initState() {
    super.initState();
    final q = widget.initialQuery?.trim() ?? '';
    if (q.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _submit(q));
    }
  }

  @override
  void didUpdateWidget(covariant SearchPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final q = widget.initialQuery?.trim() ?? '';
    if (q.isNotEmpty &&
        (widget.initialQuerySeq != oldWidget.initialQuerySeq ||
            widget.initialQuery != oldWidget.initialQuery)) {
      _submit(q);
    }
  }

  @override
  void dispose() {
    _assets.dispose();
    _queryController.dispose();
    _suggestDebounce?.cancel();
    super.dispose();
  }

  List<InstalledPluginVm> get _searchableSources => widget.state.enabledSources
      .where((p) => p.hasMethod('search.search'))
      .toList();

  void _onQueryChanged(String value) {
    _suggestDebounce?.cancel();
    if (value.trim().isEmpty) {
      setState(() => _suggestions = []);
      return;
    }
    // Protocol rule: live autocomplete suggestions only query ONE selected source, never fan out.
    final singleSource = _selectedSourceIds.length == 1
        ? _searchableSources
              .where((p) => p.id == _selectedSourceIds.first)
              .firstOrNull
        : null;
    if (singleSource == null || !singleSource.hasMethod('search.suggest')) {
      return;
    }
    _suggestDebounce = Timer(const Duration(milliseconds: 350), () async {
      try {
        final raw = await widget.state.callPlugin(
          singleSource.id,
          'search.suggest',
          {'query': value.trim()},
        );
        if (!mounted) return;
        setState(() {
          _suggestions = ((raw as List?) ?? const []).map((e) => '$e').toList();
        });
      } catch (_) {}
    });
  }

  Future<void> _submit([String? overrideQuery]) async {
    final q = (overrideQuery ?? _queryController.text).trim();
    if (q.isEmpty) return;
    _queryController.text = q;
    widget.state.addSearchHistory(q);
    final targets = _selectedSourceIds.isEmpty
        ? _searchableSources
        : _searchableSources
              .where((p) => _selectedSourceIds.contains(p.id))
              .toList();
    setState(() {
      _searching = true;
      _suggestions = [];
      _resultsBySource.clear();
      _errorsBySource.clear();
    });
    await _assets.releaseAll();

    await Future.wait(targets.map((src) => _searchSingle(src, q)));
    if (mounted) {
      setState(() => _searching = false);
    }
  }

  Future<void> _searchSingle(InstalledPluginVm src, String query) async {
    try {
      final raw = (await widget.state.callPlugin(src.id, 'search.search', {
        'query': query,
      })) as Map?;
      final items = ((raw?['items'] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => e.cast<String, Object?>())
          .toList();
      if (!mounted) return;
      setState(() {
        _resultsBySource[src.id] = items;
        _errorsBySource.remove(src.id);
      });
      final coverMap = <String, Object?>{};
      for (final item in items) {
        final id = item['id']?.toString() ?? '';
        final cover = item['cover'];
        if (id.isNotEmpty && cover != null) {
          coverMap['${src.id}::$id'] = cover;
        }
      }
      if (coverMap.isNotEmpty) {
        unawaited(
          _assets.prepareForPlugin(src.id, coverMap).then((_) {
            if (mounted) setState(() {});
          }),
        );
      }
    } catch (err) {
      if (!mounted) return;
      setState(() => _errorsBySource[src.id] = err.toString());
    }
  }

  Widget _buildTvSearch(
    BuildContext context,
    OvpColors c,
    List<InstalledPluginVm> searchable,
  ) {
    const keys = [
      'A', 'B', 'C', 'D', 'E', 'F',
      'G', 'H', 'I', 'J', 'K', 'L',
      'M', 'N', 'O', 'P', 'Q', 'R',
      'S', 'T', 'U', 'V', 'W', 'X',
      'Y', 'Z', '0', '1', '2', '3',
      '4', '5', '6', '7', '8', '9',
    ];
    final combined = <({InstalledPluginVm src, Map<String, Object?> item})>[];
    for (final src in searchable) {
      if (_selectedSourceIds.isNotEmpty &&
          !_selectedSourceIds.contains(src.id)) {
        continue;
      }
      for (final item in (_resultsBySource[src.id] ?? const [])) {
        combined.add((src: src, item: item));
      }
    }

    return LuminousAuraBackdrop(
      safeTop: true,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Left pane: query box + quick 26-key + digits keypad + history
          SizedBox(
            width: 320,
            child: OvpFocusRegion(
              memoryKey: 'ovp/tv/search/keypad',
              debugLabel: 'tv-search-keypad',
              child: ListView(
                padding: const EdgeInsets.fromLTRB(12, 12, 12, 16),
                children: [
                  Text(
                    '搜索',
                    style: TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w700,
                      color: c.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 11,
                    ),
                    decoration: BoxDecoration(
                      color: c.surface1,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: c.accent.withAlpha(110)),
                    ),
                    child: Text(
                      _queryController.text.isEmpty
                          ? '使用下方按键或手机扫码搜片…'
                          : _queryController.text,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: _queryController.text.isEmpty
                            ? FontWeight.w400
                            : FontWeight.w600,
                        color: _queryController.text.isEmpty
                            ? c.textDim
                            : c.textPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: OvpFocusable(
                          borderRadius: 10,
                          focusScale: 1.04,
                          onSelect: _searching ? null : () => _submit(),
                          child: Container(
                            alignment: Alignment.center,
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            decoration: BoxDecoration(
                              color: c.accent,
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Text(
                              '搜索',
                              style: TextStyle(
                                color: c.onAccent,
                                fontWeight: FontWeight.w700,
                                fontSize: 13.5,
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: OvpFocusable(
                          borderRadius: 10,
                          focusScale: 1.04,
                          onSelect: () {
                            final t = _queryController.text;
                            if (t.isNotEmpty) {
                              setState(() {
                                _queryController.text =
                                    t.substring(0, t.length - 1);
                              });
                            }
                          },
                          child: Container(
                            alignment: Alignment.center,
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            decoration: BoxDecoration(
                              color: c.surface2,
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(color: c.border),
                            ),
                            child: Text(
                              '退格',
                              style: TextStyle(
                                color: c.textPrimary,
                                fontSize: 13,
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: OvpFocusable(
                          borderRadius: 10,
                          focusScale: 1.04,
                          onSelect: () => setState(() {
                            _queryController.clear();
                            _suggestions = [];
                          }),
                          child: Container(
                            alignment: Alignment.center,
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            decoration: BoxDecoration(
                              color: c.surface2,
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(color: c.border),
                            ),
                            child: Text(
                              '清空',
                              style: TextStyle(
                                color: c.textPrimary,
                                fontSize: 13,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (widget.onOpenLanPush != null) ...[
                    const SizedBox(height: 8),
                    OvpFocusable(
                      borderRadius: 10,
                      focusScale: 1.03,
                      onSelect: widget.onOpenLanPush,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: c.accentTint,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: c.accent.withAlpha(90)),
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              Icons.qr_code_2_rounded,
                              size: 16,
                              color: c.accent,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              '手机扫码搜片',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: c.accent,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                  GridView.builder(
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: 6,
                      mainAxisSpacing: 6,
                      crossAxisSpacing: 6,
                      childAspectRatio: 1.15,
                    ),
                    itemCount: keys.length,
                    itemBuilder: (_, idx) {
                      final k = keys[idx];
                      return OvpFocusable(
                        borderRadius: 8,
                        focusScale: 1.08,
                        semanticLabel: k,
                        onSelect: () => setState(() {
                          _queryController.text = '${_queryController.text}$k';
                        }),
                        child: Container(
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: c.surface1,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: c.border, width: 0.8),
                          ),
                          child: Text(
                            k,
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: c.textPrimary,
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                  if (widget.state.searchHistory.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    Text(
                      '最近搜索',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: c.textMuted,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final h in widget.state.searchHistory.take(8))
                          OvpFocusable(
                            borderRadius: 14,
                            focusScale: 1.05,
                            onSelect: () => _submit(h),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 5,
                              ),
                              decoration: BoxDecoration(
                                color: c.surface2,
                                borderRadius: BorderRadius.circular(14),
                              ),
                              child: Text(
                                h,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: c.textPrimary,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
          VerticalDivider(color: c.border, width: 1),
          // Right pane: source pills + 4-column poster grid
          Expanded(
            child: OvpFocusRegion(
              memoryKey: 'ovp/tv/search/results',
              debugLabel: 'tv-search-results',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (searchable.isNotEmpty)
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
                      child: Row(
                        children: [
                          Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: OvpFocusable(
                              borderRadius: 16,
                              focusScale: 1.04,
                              onSelect: () =>
                                  setState(() => _selectedSourceIds.clear()),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 6,
                                ),
                                decoration: BoxDecoration(
                                  color: _selectedSourceIds.isEmpty
                                      ? c.accentTint
                                      : c.surface1,
                                  borderRadius: BorderRadius.circular(16),
                                  border: Border.all(
                                    color: _selectedSourceIds.isEmpty
                                        ? c.accent
                                        : c.border,
                                  ),
                                ),
                                child: Text(
                                  '全部片源',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    color: _selectedSourceIds.isEmpty
                                        ? c.accent
                                        : c.textMuted,
                                  ),
                                ),
                              ),
                            ),
                          ),
                          for (final src in searchable)
                            Padding(
                              padding: const EdgeInsets.only(right: 8),
                              child: OvpFocusable(
                                borderRadius: 16,
                                focusScale: 1.04,
                                onSelect: () => setState(() {
                                  if (_selectedSourceIds.contains(src.id)) {
                                    _selectedSourceIds.remove(src.id);
                                  } else {
                                    _selectedSourceIds.add(src.id);
                                  }
                                }),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 6,
                                  ),
                                  decoration: BoxDecoration(
                                    color: _selectedSourceIds.contains(src.id)
                                        ? c.accentTint
                                        : c.surface1,
                                    borderRadius: BorderRadius.circular(16),
                                    border: Border.all(
                                      color: _selectedSourceIds.contains(src.id)
                                          ? c.accent
                                          : c.border,
                                    ),
                                  ),
                                  child: Text(
                                    src.name,
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      color: _selectedSourceIds.contains(src.id)
                                          ? c.accent
                                          : c.textMuted,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  Expanded(
                    child: _searching
                        ? const Center(child: CircularProgressIndicator())
                        : combined.isEmpty
                            ? Center(
                                child: Text(
                                  searchable.isEmpty
                                      ? '暂无支持搜索的插件，可点击左侧「手机扫码搜片」或先导入插件'
                                      : '输入关键词后点击「搜索」查看结果',
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    color: c.textMuted,
                                  ),
                                ),
                              )
                            : GridView.builder(
                                padding: const EdgeInsets.fromLTRB(
                                  16,
                                  8,
                                  16,
                                  20,
                                ),
                                gridDelegate:
                                    const SliverGridDelegateWithFixedCrossAxisCount(
                                  crossAxisCount: 4,
                                  mainAxisSpacing: 14,
                                  crossAxisSpacing: 14,
                                  childAspectRatio: 0.56,
                                ),
                                itemCount: combined.length,
                                itemBuilder: (_, idx) {
                                  final entry = combined[idx];
                                  final mid = '${entry.item['id'] ?? ''}';
                                  return MediaPosterCard(
                                    url: _assets.urlFor(
                                      '${entry.src.id}::$mid',
                                    ),
                                    title: '${entry.item['title'] ?? ''}',
                                    subtitle: entry.src.name,
                                    badge: entry.item['badge']?.toString(),
                                    cacheWidth: 320,
                                    onTap: () {
                                      widget.state.rememberCoverRef(
                                        entry.src.id,
                                        mid,
                                        entry.item['cover'],
                                      );
                                      widget.onOpenMedia(entry.src.id, mid);
                                    },
                                  );
                                },
                              ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = OvpColors.of(context);
    final searchable = _searchableSources;
    if (widget.state.isTvMode) {
      return _buildTvSearch(context, c, searchable);
    }
    final hasResults =
        _resultsBySource.values.any((list) => list.isNotEmpty);
    final cols = MediaQuery.sizeOf(context).width > 900 ? 5 : 2;

    return LuminousAuraBackdrop(
      safeTop: true,
      child: CustomScrollView(
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 0),
            sliver: SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    '搜索',
                    style: TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.4,
                      color: c.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 12),
                  // Rounded search console card
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: c.surface1,
                      borderRadius: BorderRadius.circular(c.cardRadius),
                      border: Border.all(color: c.border, width: 0.8),
                      boxShadow: ovpSoftShadow(context),
                    ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _queryController,
                      onChanged: _onQueryChanged,
                      onSubmitted: (_) => _submit(),
                      decoration: InputDecoration(
                        hintText: '搜索影片、剧集、关键词...',
                        prefixIcon: Icon(
                          Icons.search_rounded,
                          color: c.textMuted,
                          size: 20,
                        ),
                        suffixIcon: _queryController.text.isNotEmpty
                            ? IconButton(
                                icon: const Icon(Icons.close, size: 18),
                                onPressed: () {
                                  _queryController.clear();
                                  setState(() => _suggestions = []);
                                },
                              )
                            : null,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _searching ? null : () => _submit(),
                    child: const Text('搜索'),
                  ),
                ],
              ),
              if (searchable.isNotEmpty) ...[
                const SizedBox(height: 10),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: ChoiceChip(
                          label: const Text('综合全部源'),
                          selected: _selectedSourceIds.isEmpty,
                          onSelected: (_) =>
                              setState(() => _selectedSourceIds.clear()),
                        ),
                      ),
                      for (final src in searchable)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: FilterChip(
                            label: Text(src.name),
                            selected: _selectedSourceIds.contains(src.id),
                            onSelected: (on) {
                              setState(() {
                                if (on) {
                                  _selectedSourceIds.add(src.id);
                                } else {
                                  _selectedSourceIds.remove(src.id);
                                }
                              });
                            },
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
        if (_suggestions.isNotEmpty) ...[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: c.surface1,
              borderRadius: BorderRadius.circular(c.cardRadius),
              border: Border.all(color: c.border, width: 0.8),
            ),
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                for (final s in _suggestions)
                  ActionChip(label: Text(s), onPressed: () => _submit(s)),
              ],
            ),
          ),
        ],
        if (_resultsBySource.isEmpty &&
            _errorsBySource.isEmpty &&
            widget.state.searchHistory.isNotEmpty) ...[
          const SizedBox(height: 16),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: c.surface1,
              borderRadius: BorderRadius.circular(c.cardRadius),
              border: Border.all(color: c.border, width: 0.8),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(
                      '搜索历史',
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: c.textMuted,
                      ),
                    ),
                    const Spacer(),
                    TextButton(
                      onPressed: widget.state.clearSearchHistory,
                      child: const Text('清空'),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final h in widget.state.searchHistory)
                      ActionChip(label: Text(h), onPressed: () => _submit(h)),
                  ],
                ),
              ],
            ),
          ),
        ],
        if (hasResults) ...[
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: Text(
                  '搜索结果',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: c.textMuted,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: SegmentedButton<bool>(
                  showSelectedIcon: false,
                  segments: const [
                    ButtonSegment(
                      value: true,
                      icon: Icon(Icons.grid_view_rounded, size: 15),
                      label: Text(
                        '海报',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    ButtonSegment(
                      value: false,
                      icon: Icon(Icons.view_list_rounded, size: 15),
                      label: Text(
                        '列表',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                  selected: {_gridView},
                  onSelectionChanged: (sel) =>
                      setState(() => _gridView = sel.first),
                ),
              ),
            ],
          ),
        ],
        if (_searching)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Center(child: CircularProgressIndicator()),
          ),
                ],
              ),
            ),
          ),
          for (final src in searchable) ...[
            if (_errorsBySource.containsKey(src.id))
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 0),
                sliver: SliverToBoxAdapter(
                  child: Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: c.danger.withAlpha(24),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: c.danger.withAlpha(70)),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '${src.name} 搜索失败',
                                style: TextStyle(
                                  fontWeight: FontWeight.w600,
                                  color: c.danger,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                _errorsBySource[src.id]!,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: c.textMuted,
                                ),
                              ),
                            ],
                          ),
                        ),
                        TextButton(
                          onPressed: () =>
                              _searchSingle(src, _queryController.text),
                          child: const Text('重试'),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            if ((_resultsBySource[src.id] ?? const []).isNotEmpty) ...[
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(14, 16, 14, 10),
                sliver: SliverToBoxAdapter(
                  child: LuminousSectionHeader(
                    title: src.name,
                    badge: '${_resultsBySource[src.id]!.length}',
                  ),
                ),
              ),
              if (_gridView)
                SliverPadding(
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  sliver: SliverGrid(
                    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: cols,
                      mainAxisSpacing: 14,
                      crossAxisSpacing: cols == 2 ? 12 : 10,
                      childAspectRatio: cols == 2 ? 0.57 : 0.50,
                    ),
                    delegate: SliverChildBuilderDelegate(
                      (context, idx) {
                        final item = _resultsBySource[src.id]![idx];
                        final mid = '${item['id'] ?? ''}';
                        return MediaPosterCard(
                          url: _assets.urlFor('${src.id}::$mid'),
                          title: '${item['title'] ?? ''}',
                          subtitle:
                              '${item['year'] ?? ''} ${item['type'] ?? ''}'
                                  .trim(),
                          badge: item['badge']?.toString(),
                          cacheWidth: 320,
                          onTap: () {
                            widget.state.rememberCoverRef(
                              src.id,
                              mid,
                              item['cover'],
                            );
                            widget.onOpenMedia(src.id, mid);
                          },
                        );
                      },
                      childCount: _resultsBySource[src.id]!.length,
                    ),
                  ),
                )
              else
                SliverPadding(
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  sliver: SliverList(
                    delegate: SliverChildBuilderDelegate(
                      (context, idx) {
                        final item = _resultsBySource[src.id]![idx];
                        return Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: OvpFocusable(
                            borderRadius: c.cardRadius,
                            focusScale: 1.02,
                            onSelect: () {
                              final mid = '${item['id'] ?? ''}';
                              widget.state.rememberCoverRef(
                                src.id,
                                mid,
                                item['cover'],
                              );
                              widget.onOpenMedia(src.id, mid);
                            },
                            child: Material(
                              color: c.surface1,
                              clipBehavior: Clip.antiAlias,
                              shape: RoundedRectangleBorder(
                                borderRadius:
                                    BorderRadius.circular(c.cardRadius),
                                side: BorderSide(color: c.border, width: 0.7),
                              ),
                              child: ListTile(
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 4,
                                ),
                                leading: ClipRRect(
                                  borderRadius: BorderRadius.circular(7),
                                  child: SizedBox(
                                    width: 48,
                                    height: 68,
                                    child: MediaPosterImage(
                                      url: _assets.urlFor(
                                        '${src.id}::${item['id'] ?? ''}',
                                      ),
                                      title: '${item['title'] ?? ''}',
                                      cacheWidth: 160,
                                    ),
                                  ),
                                ),
                                title: Text(
                                  '${item['title'] ?? ''}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                subtitle: Text(
                                  '${item['year'] ?? ''} ${item['type'] ?? ''}'
                                      .trim(),
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: c.textDim,
                                  ),
                                ),
                                trailing: Icon(
                                  Icons.chevron_right,
                                  color: c.textDim,
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                      childCount: _resultsBySource[src.id]!.length,
                    ),
                  ),
                ),
            ],
          ],
          const SliverToBoxAdapter(child: SizedBox(height: 24)),
        ],
      ),
    );
  }
}
