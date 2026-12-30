import 'dart:io';

import 'package:flutter/material.dart';

import '../../state/app_state.dart';
import '../../theme/ovp_theme.dart';
import '../../widgets/tv_focus.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({
    super.key,
    required this.state,
  });

  final OvpAppState state;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late final _proxyUrlController = TextEditingController(
    text: widget.state.proxyUrl,
  );
  final _probeTargetController = TextEditingController(
    text: 'https://example.com',
  );
  String? _probeOutput;

  @override
  void dispose() {
    _proxyUrlController.dispose();
    _probeTargetController.dispose();
    super.dispose();
  }

  Widget _sectionHeader(BuildContext context, String title) {
    final c = OvpColors.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 16, 4, 8),
      child: Text(
        title,
        style: TextStyle(
          fontSize: 12.5,
          fontWeight: FontWeight.w600,
          color: c.textDim,
          letterSpacing: 0.3,
        ),
      ),
    );
  }

  Widget _groupCard(BuildContext context, List<Widget> children) {
    final c = OvpColors.of(context);
    return Material(
      color: c.surface1,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: c.border, width: 0.6),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: children,
        ),
      ),
    );
  }

  Widget _buildStylePicker(BuildContext context, OvpAppState s, OvpColors c) {
    final brightness = Theme.of(context).brightness;
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final meta in OvpTheme.styles)
          Builder(
            builder: (_) {
              final palette = OvpColors.forStyle(meta.style, brightness);
              final selected = s.uiStyle == meta.style;
              return OvpFocusable(
                borderRadius: palette.chipRadius,
                focusScale: 1.03,
                onSelect: () => s.updatePrefs(uiStyle: meta.style),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 160),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: selected ? c.accentTint : c.surface2,
                    borderRadius: BorderRadius.circular(palette.chipRadius),
                    border: Border.all(
                      color: selected ? c.accent : c.border,
                      width: selected ? 1.4 : 0.8,
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 26,
                        height: 26,
                        decoration: BoxDecoration(
                          color: palette.canvas,
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: palette.glassBorder,
                            width: 1,
                          ),
                        ),
                        child: Center(
                          child: Container(
                            width: 12,
                            height: 12,
                            decoration: BoxDecoration(
                              color: palette.accent,
                              shape: BoxShape.circle,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            meta.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight:
                                  selected ? FontWeight.w700 : FontWeight.w600,
                              color: selected ? c.accent : c.textPrimary,
                            ),
                          ),
                          Text(
                            meta.tagline,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10.5,
                              color: c.textDim,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
      ],
    );
  }

  Widget _tvCycleRow({
    required BuildContext context,
    required String title,
    required String valueText,
    String? subtitle,
    bool locked = false,
    bool autofocus = false,
    VoidCallback? onSelect,
  }) {
    final c = OvpColors.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: OvpFocusable(
        autofocus: autofocus,
        enabled: !locked,
        borderRadius: 14,
        focusScale: 1.02,
        onSelect: locked ? null : onSelect,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
          decoration: BoxDecoration(
            color: c.surface1,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: c.border, width: 0.8),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: locked ? c.textMuted : c.textPrimary,
                      ),
                    ),
                    if (subtitle != null) ...[
                      const SizedBox(height: 3),
                      Text(
                        subtitle,
                        style: TextStyle(fontSize: 12, color: c.textDim),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 16),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: locked ? c.surface2 : c.accentTint,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      valueText,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: locked ? c.textDim : c.accent,
                      ),
                    ),
                    if (locked) ...[
                      const SizedBox(width: 6),
                      Icon(Icons.lock_outline, size: 15, color: c.textDim),
                    ] else ...[
                      const SizedBox(width: 4),
                      Icon(
                        Icons.chevron_right_rounded,
                        size: 16,
                        color: c.accent,
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTvSettings(BuildContext context, OvpAppState s, OvpColors c) {
    final themeLabel = switch (s.themePref) {
      ThemePref.system => '跟随系统',
      ThemePref.dark => '深色',
      ThemePref.light => '浅色',
    };
    final tvLabel = switch (s.tvModePref) {
      TvModePref.auto => '自动检测',
      TvModePref.on => '开启',
      TvModePref.off => '关闭',
    };
    final colChoices = const [0, 4, 5, 6];
    final colLabel = s.cardColumns == 0 ? '自动（5列）' : '${s.cardColumns}列';
    final proxyLabel = switch (s.proxyMode) {
      'custom' => '自定义代理',
      'off' => '直连',
      _ => '系统代理',
    };

    return Scaffold(
      appBar: AppBar(title: const Text('应用设置（按确认键切换选项）')),
      body: LuminousAuraBackdrop(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 820),
            child: OvpFocusRegion(
              memoryKey: 'ovp/tv/settings',
              debugLabel: 'tv-settings',
              child: ListView(
                padding: const EdgeInsets.fromLTRB(24, 12, 24, 28),
                children: [
                  _sectionHeader(context, '外观与遥控'),
                  _tvCycleRow(
                    context: context,
                    autofocus: true,
                    title: '主题明暗',
                    valueText: themeLabel,
                    onSelect: () {
                      final next = ThemePref
                          .values[(s.themePref.index + 1) % ThemePref.values.length];
                      s.updatePrefs(themePref: next);
                    },
                  ),
                  _tvCycleRow(
                    context: context,
                    title: '流光配色',
                    valueText: OvpTheme.meta(s.uiStyle).name,
                    subtitle: OvpTheme.meta(s.uiStyle).tagline,
                    onSelect: () {
                      final next = UiStyle
                          .values[(s.uiStyle.index + 1) % UiStyle.values.length];
                      s.updatePrefs(uiStyle: next);
                    },
                  ),
                  _tvCycleRow(
                    context: context,
                    title: 'TV 遥控模式',
                    valueText: tvLabel,
                    onSelect: () {
                      final next = TvModePref.values[
                          (s.tvModePref.index + 1) % TvModePref.values.length];
                      s.updatePrefs(tvModePref: next);
                    },
                  ),
                  _tvCycleRow(
                    context: context,
                    title: '分类页列数',
                    valueText: colLabel,
                    onSelect: () {
                      final idx = colChoices.indexOf(s.cardColumns);
                      final next = colChoices[(idx + 1) % colChoices.length];
                      s.updatePrefs(cardColumns: next);
                    },
                  ),
                  _sectionHeader(context, '播放与内容'),
                  _tvCycleRow(
                    context: context,
                    title: '启动默认静音',
                    valueText: s.effectiveStartMuted ? '开' : '关',
                    onSelect: () => s.updatePrefs(
                      startMuted: !s.effectiveStartMuted,
                    ),
                  ),
                  _tvCycleRow(
                    context: context,
                    title: '自动连播下一集',
                    valueText: s.autoNext ? '开' : '关',
                    onSelect: () => s.updatePrefs(autoNext: !s.autoNext),
                  ),
                  _tvCycleRow(
                    context: context,
                    title: '内容范围',
                    subtitle: '按确认键切换',
                    valueText: s.effectiveContentScope == ContentScope.full
                        ? '完整'
                        : '标准',
                    onSelect: () => s.updatePrefs(
                      contentScope: s.effectiveContentScope == ContentScope.full
                          ? ContentScope.standard
                          : ContentScope.full,
                    ),
                  ),
                  _tvCycleRow(
                    context: context,
                    title: '观看历史',
                    subtitle: '开启后自动记录播放进度与观看历史；关闭后不记录',
                    valueText: s.recordWatchHistory ? '开' : '关',
                    onSelect: () => s.updatePrefs(
                      recordWatchHistory: !s.recordWatchHistory,
                    ),
                  ),
                  _tvCycleRow(
                    context: context,
                    title: '继续观看',
                    subtitle: s.recordWatchHistory
                        ? '在首页/分类展示「继续观看」并自动续播'
                        : '需先开启「观看历史」',
                    valueText: s.effectiveShowContinueWatching ? '开' : '关',
                    onSelect: () {
                      if (!s.recordWatchHistory) {
                        s.updatePrefs(
                          recordWatchHistory: true,
                          showContinueWatching: true,
                        );
                      } else {
                        s.updatePrefs(
                          showContinueWatching: !s.showContinueWatching,
                        );
                      }
                    },
                  ),
                  _tvCycleRow(
                    context: context,
                    title: '历史与内容范围联动',
                    subtitle: '控制继续观看与观看历史如何跟随内容范围',
                    valueText: switch (s.historyScopeMode) {
                      HistoryScopeMode.followScope => '跟随内容范围',
                      HistoryScopeMode.standardOnly => '仅标准内容',
                      HistoryScopeMode.all => '全部来源',
                    },
                    onSelect: () {
                      final next = HistoryScopeMode.values[
                          (s.historyScopeMode.index + 1) %
                              HistoryScopeMode.values.length];
                      s.updatePrefs(historyScopeMode: next);
                    },
                  ),
                  _sectionHeader(context, '网络与安全'),
                  _tvCycleRow(
                    context: context,
                    title: '严格安全模式',
                    subtitle: '拦截私网/回环并放行 FakeIP',
                    valueText: s.strictSecurity ? '开' : '关',
                    onSelect: () async {
                      await s.bridge.hostDispatch('security.set', {
                        'strict': !s.strictSecurity,
                      });
                      await s.refreshHostState();
                    },
                  ),
                  _tvCycleRow(
                    context: context,
                    title: '代理模式',
                    valueText: proxyLabel,
                    onSelect: () async {
                      final modes = const ['system', 'custom', 'off'];
                      final idx = modes.indexOf(s.proxyMode);
                      final next = modes[(idx + 1) % modes.length];
                      await s.bridge.hostDispatch('proxy.set', {
                        'mode': next,
                        'url': _proxyUrlController.text,
                      });
                      await s.refreshHostState();
                    },
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    final c = OvpColors.of(context);
    if (s.isTvMode) {
      return _buildTvSettings(context, s, c);
    }
    final playable = s.enabledSources.where((p) => p.isPlayableSource).toList();

    return LuminousAuraBackdrop(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          title: const Text('应用设置'),
        ),
        body: ListView(
        padding: const EdgeInsets.fromLTRB(14, 4, 14, 28),
        children: [
          _sectionHeader(context, '外观与导航'),
          _groupCard(context, [
            SizedBox(
              width: double.infinity,
              child: SegmentedButton<ThemePref>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(
                    value: ThemePref.system,
                    label: Text(
                      '跟随系统',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  ButtonSegment(
                    value: ThemePref.dark,
                    label: Text(
                      '深色',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  ButtonSegment(
                    value: ThemePref.light,
                    label: Text(
                      '浅色',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
                selected: {s.themePref},
                onSelectionChanged: (v) => s.updatePrefs(themePref: v.first),
              ),
            ),
            const SizedBox(height: 12),
            Text(
              '流光配色',
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: c.textMuted,
              ),
            ),
            const SizedBox(height: 8),
            _buildStylePicker(context, s, c),
            const SizedBox(height: 12),
            Text(
              'TV 遥控模式',
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: c.textMuted,
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: SegmentedButton<TvModePref>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(
                    value: TvModePref.auto,
                    label: Text(
                      '自动检测',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  ButtonSegment(
                    value: TvModePref.on,
                    label: Text(
                      '开启',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  ButtonSegment(
                    value: TvModePref.off,
                    label: Text(
                      '关闭',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
                selected: {s.tvModePref},
                onSelectionChanged: (v) =>
                    s.updatePrefs(tvModePref: v.first),
              ),
            ),
            const SizedBox(height: 12),
            Text(
              '分类页列数',
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: c.textMuted,
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: SegmentedButton<int>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(
                    value: 0,
                    label: Text(
                      '自动',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  ButtonSegment(
                    value: 2,
                    label: Text(
                      '2列',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  ButtonSegment(
                    value: 3,
                    label: Text(
                      '3列',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  ButtonSegment(
                    value: 4,
                    label: Text(
                      '4列',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
                selected: {
                  const [0, 2, 3, 4].contains(s.cardColumns) ? s.cardColumns : 0,
                },
                onSelectionChanged: (v) =>
                    s.updatePrefs(cardColumns: v.first),
              ),
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<AppTab>(
              isExpanded: true,
              initialValue: s.startPage,
              decoration: const InputDecoration(labelText: '启动后打开页面'),
              items: const [
                DropdownMenuItem(
                  value: AppTab.home,
                  child: Text('首页', overflow: TextOverflow.ellipsis),
                ),
                DropdownMenuItem(
                  value: AppTab.search,
                  child: Text('搜索', overflow: TextOverflow.ellipsis),
                ),
                DropdownMenuItem(
                  value: AppTab.category,
                  child: Text('分类', overflow: TextOverflow.ellipsis),
                ),
                DropdownMenuItem(
                  value: AppTab.profile,
                  child: Text('我的', overflow: TextOverflow.ellipsis),
                ),
              ],
              onChanged: (v) {
                if (v != null) s.updatePrefs(startPage: v);
              },
            ),
            const SizedBox(height: 4),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('移动端底栏显示图标'),
              value: s.tabIcons,
              onChanged: (v) => s.updatePrefs(tabIcons: v),
            ),
          ]),
          _sectionHeader(context, '播放与首页片源'),
          _groupCard(context, [
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('首页自动播放'),
              value: s.homeAutoPlay,
              onChanged: (v) => s.updatePrefs(homeAutoPlay: v),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('启动默认静音'),
              value: s.effectiveStartMuted,
              onChanged: (v) => s.updatePrefs(startMuted: v),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('自动连播下一集/下一条'),
              value: s.autoNext,
              onChanged: (v) => s.updatePrefs(autoNext: v),
            ),
            const SizedBox(height: 8),
            DropdownButtonFormField<ContentScope>(
              key: ValueKey('contentScope-${s.effectiveContentScope.name}'),
              isExpanded: true,
              initialValue: s.effectiveContentScope,
              decoration: const InputDecoration(
                labelText: '内容范围',
              ),
              items: const [
                DropdownMenuItem(
                  value: ContentScope.standard,
                  child: Text(
                    '标准',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                DropdownMenuItem(
                  value: ContentScope.full,
                  child: Text(
                    '完整',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
              onChanged: (v) {
                if (v != null) s.updatePrefs(contentScope: v);
              },
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('观看历史'),
              subtitle: const Text('开启后自动记录播放进度与观看历史；关闭后不再记录并隐藏历史列表'),
              value: s.recordWatchHistory,
              onChanged: (v) => s.updatePrefs(recordWatchHistory: v),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('继续观看'),
              subtitle: Text(
                s.recordWatchHistory
                    ? '开启后在分类/首页展示「继续观看」并自动续播'
                    : '需先开启「观看历史」',
              ),
              value: s.effectiveShowContinueWatching,
              onChanged: s.recordWatchHistory
                  ? (v) => s.updatePrefs(showContinueWatching: v)
                  : null,
            ),
            const SizedBox(height: 8),
            DropdownButtonFormField<HistoryScopeMode>(
              key: ValueKey('historyScopeMode-${s.historyScopeMode.name}'),
              isExpanded: true,
              initialValue: s.historyScopeMode,
              decoration: const InputDecoration(
                labelText: '历史与内容范围联动',
              ),
              items: const [
                DropdownMenuItem(
                  value: HistoryScopeMode.followScope,
                  child: Text(
                    '跟随内容范围',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                DropdownMenuItem(
                  value: HistoryScopeMode.standardOnly,
                  child: Text(
                    '仅标准内容',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                DropdownMenuItem(
                  value: HistoryScopeMode.all,
                  child: Text(
                    '全部来源',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
              onChanged: (v) {
                if (v != null) s.updatePrefs(historyScopeMode: v);
              },
            ),
            if (Platform.isWindows ||
                Platform.isMacOS ||
                Platform.isLinux) ...[
              const SizedBox(height: 10),
              DropdownButtonFormField<DesktopDecodeMode>(
                key: ValueKey('desktopDecodeMode-${s.desktopDecodeMode.name}'),
                isExpanded: true,
                initialValue: s.desktopDecodeMode,
                decoration: const InputDecoration(
                  labelText: '桌面视频解码（重进播放生效）',
                ),
                items: const [
                  DropdownMenuItem(
                    value: DesktopDecodeMode.auto,
                    child: Text(
                      '自动硬解（推荐）',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  DropdownMenuItem(
                    value: DesktopDecodeMode.software,
                    child: Text(
                      '软件解码',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  DropdownMenuItem(
                    value: DesktopDecodeMode.hardware,
                    child: Text(
                      '硬件解码',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
                onChanged: (v) {
                  if (v != null) s.updatePrefs(desktopDecodeMode: v);
                },
              ),
            ],
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: SegmentedButton<HomeMode>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(
                    value: HomeMode.all,
                    label: Text(
                      '全部可播源',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  ButtonSegment(
                    value: HomeMode.single,
                    label: Text(
                      '单源',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  ButtonSegment(
                    value: HomeMode.custom,
                    label: Text(
                      '自选多源',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
                selected: {s.homeMode},
                onSelectionChanged: (sel) {
                  final nextMode = sel.first;
                  if (nextMode == HomeMode.single && playable.isNotEmpty) {
                    final playableIds = playable.map((p) => p.id).toSet();
                    final valid = s.homeSourceIds
                        .where(playableIds.contains)
                        .toList();
                    final nextIds = valid.isEmpty
                        ? [playable.first.id]
                        : [valid.first];
                    s.updatePrefs(homeMode: nextMode, homeSourceIds: nextIds);
                  } else {
                    s.updatePrefs(homeMode: nextMode);
                  }
                },
              ),
            ),
            const SizedBox(height: 8),
            if (s.homeMode == HomeMode.all)
              Text(
                '已开启自动混播：将从所有已启用的可播片源中随机取片。',
                style: TextStyle(fontSize: 12, color: c.textDim),
              )
            else
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final src in playable)
                    FilterChip(
                      label: Text(src.name),
                      selected: s.homeSourceIds.contains(src.id),
                      onSelected: (on) {
                        if (s.homeMode == HomeMode.single) {
                          s.updatePrefs(homeSourceIds: [src.id]);
                          return;
                        }
                        final next = List<String>.from(s.homeSourceIds);
                        if (on) {
                          if (!next.contains(src.id)) next.add(src.id);
                        } else {
                          next.remove(src.id);
                        }
                        s.updatePrefs(homeSourceIds: next);
                      },
                    ),
                  if (s.homeSourceIds.isNotEmpty)
                    ActionChip(
                      label: const Text('清空首页片源'),
                      onPressed: () => s.updatePrefs(homeSourceIds: []),
                    ),
                ],
              ),
          ]),
          _sectionHeader(context, '网络与安全'),
          _groupCard(context, [
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('严格安全模式'),
              subtitle: Text(
                '拦截私网/回环并放行 FakeIP，关闭后可访问局域网 NAS',
                style: TextStyle(fontSize: 12, color: c.textDim),
              ),
              value: s.strictSecurity,
              onChanged: (v) async {
                await s.bridge.hostDispatch('security.set', {'strict': v});
                await s.refreshHostState();
              },
            ),
            const SizedBox(height: 6),
            SizedBox(
              width: double.infinity,
              child: SegmentedButton<String>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(
                    value: 'system',
                    label: Text(
                      '系统代理',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  ButtonSegment(
                    value: 'custom',
                    label: Text(
                      '自定义',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  ButtonSegment(
                    value: 'off',
                    label: Text(
                      '直连',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
                selected: {s.proxyMode},
                onSelectionChanged: (sel) async {
                  await s.bridge.hostDispatch('proxy.set', {
                    'mode': sel.first,
                    'url': _proxyUrlController.text,
                  });
                  await s.refreshHostState();
                },
              ),
            ),
            if (s.proxyMode == 'custom') ...[
              const SizedBox(height: 10),
              TextField(
                controller: _proxyUrlController,
                decoration: const InputDecoration(
                  labelText: '代理地址 (http/socks5)',
                ),
              ),
            ],
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _probeTargetController,
                    decoration: const InputDecoration(labelText: '代理探测目标'),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  onPressed: () async {
                    final res = await s.bridge.hostDispatch('proxy.probe', {
                      'mode': s.proxyMode,
                      'url': _proxyUrlController.text,
                      'target': _probeTargetController.text,
                    });
                    if (mounted) {
                      setState(() => _probeOutput = OvpAppState.prettyJson(res));
                    }
                  },
                  child: const Text('测速'),
                ),
              ],
            ),
            if (_probeOutput != null) ...[
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: c.surface2,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: SelectableText(
                  _probeOutput!,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
                ),
              ),
            ],
          ]),
          if (s.resolverPrefs.isNotEmpty) ...[
            _sectionHeader(context, '已记住的解析器路由'),
            _groupCard(context, [
              Row(
                children: [
                  Text(
                    '${s.resolverPrefs.length} 条站点路由',
                    style: TextStyle(fontSize: 12.5, color: c.textMuted),
                  ),
                  const Spacer(),
                  TextButton(
                    onPressed: () async {
                      await s.bridge.hostDispatch('resolver.prefs.clear');
                      await s.refreshHostState();
                    },
                    child: const Text('全部清空'),
                  ),
                ],
              ),
              for (final entry in s.resolverPrefs.entries)
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(entry.key),
                  subtitle: Text('解析器：${entry.value}'),
                  trailing: IconButton(
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: () async {
                      await s.bridge.hostDispatch('resolver.prefs.set', {
                        'host': entry.key,
                        'pluginId': null,
                      });
                      await s.refreshHostState();
                    },
                  ),
                ),
            ]),
          ],
        ],
      ),
    ),
    );
  }
}
