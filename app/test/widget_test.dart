import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dpad/dpad.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:ovp_app/bridge/ovp_ffi_bridge.dart';
import 'package:ovp_app/features/browse/browse_pages.dart';
import 'package:ovp_app/features/browse/search_page.dart';
import 'package:ovp_app/features/content/article_page.dart';
import 'package:ovp_app/features/content/feed_page.dart';
import 'package:ovp_app/features/content/live_page.dart';
import 'package:ovp_app/features/detail/media_detail_page.dart';
import 'package:ovp_app/features/home/immersive_home_page.dart';
import 'package:ovp_app/features/library/library_page.dart';
import 'package:ovp_app/features/plugins/plugins_page.dart';
import 'package:ovp_app/features/settings/settings_page.dart';
import 'package:ovp_app/main.dart';
import 'package:ovp_app/platform/ovp_platform_adapter.dart';
import 'package:ovp_app/player/ovp_player_surface.dart';
import 'package:ovp_app/player/platform_player_adapters.dart';
import 'package:ovp_app/player/video_player_adapter.dart';
import 'package:ovp_app/services/tv_lan_push_server.dart';
import 'package:ovp_app/state/app_state.dart';
import 'package:ovp_app/theme/ovp_theme.dart';
import 'package:ovp_app/widgets/media_poster.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeBridge implements OvpBridge {
  final List<(String, Map<String, Object?>)> hostCalls = [];

  @override
  String get platformLabel => 'ohos';

  @override
  Future<String> ping() async => 'ovp-ffi/0.1.0 (protocol v1)';

  @override
  Future<Map<String, Object?>> openHost(String dataDir) async => {
    'ready': true,
    'dataDir': dataDir,
  };

  @override
  Future<Object?> hostDispatch(
    String action, [
    Map<String, Object?> params = const {},
  ]) async {
    hostCalls.add((action, params));
    if (action == 'plugins.list') return <Object?>[];
    if (action == 'library.snapshot') return <String, Object?>{};
    if (action == 'assets.prepare') {
      final assets = (params['assets'] as List?) ?? const [];
      return <String, Object?>{
        'sessionId': 'sess-${hostCalls.length}',
        'urls': List<String>.filled(assets.length, ''),
      };
    }
    if (action == 'media.release') return null;
    if (action == 'plugins.call') {
      final method = params['method'];
      if (method == 'catalog.getCategories') {
        return <Map<String, Object?>>[
          {'id': 'all', 'label': '全部'},
          {'id': 'ai', 'label': 'AI短剧'},
        ];
      }
      if (method == 'catalog.list') {
        final args = (params['args'] as Map?) ?? const {};
        final catId = args['categoryId'];
        if (catId == 'ai') {
          return <String, Object?>{
            'items': [
              {'id': 'ai-1', 'title': 'AI短剧测试片', 'cover': 'https://example.com/ai.jpg'},
            ],
            'next': null,
          };
        }
        return <String, Object?>{
          'items': [
            {'id': 'all-1', 'title': '全部测试片', 'cover': 'https://example.com/all.jpg'},
          ],
          'next': null,
        };
      }
    }
    return <String, Object?>{'strictSecurity': true};
  }
}

void main() {
  test('resolves platform library filenames including OHOS', () {
    expect(OvpFfiBridge.resolveLibraryName('android'), 'libovp_ffi.so');
    expect(OvpFfiBridge.resolveLibraryName('ohos'), 'libovp_ffi.so');
    expect(OvpFfiBridge.resolveLibraryName('linux'), 'libovp_ffi.so');
    expect(OvpFfiBridge.resolveLibraryName('macos'), 'libovp_ffi.dylib');
    expect(OvpFfiBridge.resolveLibraryName('windows'), 'ovp_ffi.dll');
  });

  test('parses ok and error JSON envelopes from Rust C ABI', () {
    expect(OvpFfiBridge.parseEnvelope('{"ok":true,"data":"42"}'), '42');
    expect(
      () => OvpFfiBridge.parseEnvelope('{"ok":false,"error":"timeout"}'),
      throwsStateError,
    );
  });

  test('serializes media capability report cleanly', () {
    const report = MediaCapabilitiesReport(
      codecs: ['h264', 'hevc'],
      formats: ['hls', 'progressive'],
    );
    expect(report.toJson(), {
      'codecs': ['h264', 'hevc'],
      'formats': ['hls', 'progressive'],
    });
  });

  test('matches cross-source episode strictly by explicit season and number', () {
    final eps = [
      {'id': 'ep-s1e1', 'season': 1, 'episodeNumber': 1},
      {'id': 'ep-s1e2', 'season': 1, 'episodeNumber': 2},
      {'id': 'ep-dup-a', 'season': 2, 'episodeNumber': 1},
      {'id': 'ep-dup-b', 'season': 2, 'episodeNumber': 1},
    ];
    expect(
      matchCrossSourceEpisodeId(candidates: eps, season: 1, episodeNumber: 2),
      'ep-s1e2',
    );
    // Ambiguous duplicate match must return null rather than guessing.
    expect(
      matchCrossSourceEpisodeId(candidates: eps, season: 2, episodeNumber: 1),
      isNull,
    );
  });

  test('strips unsafe HTML tags and validates external URL schemes', () {
    final clean = stripUnsafeHtmlToReadableText(
      '<p>Hello</p><script>alert(1)</script><iframe src="x"></iframe><p>World</p>',
    );
    expect(clean, 'Hello\n\nWorld');
    expect(OvpPlatformAdapter.isAllowedExternalUrl('magnet:?xt=urn:btih:123'), isTrue);
    expect(OvpPlatformAdapter.isAllowedExternalUrl('javascript:alert(1)'), isFalse);
  });

  testWidgets('Full app shell switches tabs and opens settings/plugins', (
    tester,
  ) async {
    final state = OvpAppState(bridge: _FakeBridge(), skipHostBootstrap: true);
    await tester.pumpWidget(OvpApp(state: state));
    await tester.pumpAndSettle();

    expect(find.text('未选择首页播放片源'), findsOneWidget);
    await tester.tap(find.text('分类'));
    await tester.pumpAndSettle();
    final catLabel = tester.widget<Text>(find.text('分类').last);
    expect(catLabel.style?.color, isNot(Colors.white));

    // System back on non-home tab should return to Home instead of exiting.
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(state.currentTab, AppTab.home);

    await tester.tap(find.text('我的'));
    await tester.pumpAndSettle();
    expect(find.text('插件中心（0）'), findsOneWidget);

    await tester.tap(find.text('插件中心（0）'));
    await tester.pumpAndSettle();
    expect(find.text('导入与订阅'), findsOneWidget);
  });

  testWidgets(
    'Mobile pages bleed backgrounds into top safe area while keeping content below it',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final state = OvpAppState(bridge: _FakeBridge(), skipHostBootstrap: true);
      state.tvModePref = TvModePref.off;

      await tester.pumpWidget(
        MaterialApp(
          theme: OvpTheme.dark(UiStyle.obsidian),
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(390, 844),
              padding: EdgeInsets.only(top: 48, bottom: 34),
            ),
            child: OvpApp(state: state),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Home: background ColoredBox bleeds to y=0, content stays >= 48.
      final homeBg = find.descendant(
        of: find.byType(ImmersiveHomePage),
        matching: find.byType(ColoredBox),
      ).first;
      expect(tester.getTopLeft(homeBg).dy, 0.0);
      expect(tester.getTopLeft(find.text('未选择首页播放片源')).dy, greaterThanOrEqualTo(48.0));

      // Search: LuminousAuraBackdrop bleeds to y=0, title stays >= 48.
      await tester.tap(find.text('搜索'));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.byType(LuminousAuraBackdrop)).dy, 0.0);
      expect(tester.getTopLeft(find.text('搜索').first).dy, greaterThanOrEqualTo(48.0));

      // Category: LuminousAuraBackdrop bleeds to y=0, empty-state text stays >= 48.
      await tester.tap(find.text('分类'));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.byType(LuminousAuraBackdrop)).dy, 0.0);
      expect(tester.getTopLeft(find.text('暂无已启用的内容源插件')).dy, greaterThanOrEqualTo(48.0));

      // Profile: LuminousAuraBackdrop bleeds to y=0, card stays >= 48.
      await tester.tap(find.text('我的'));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.byType(LuminousAuraBackdrop)).dy, 0.0);
      expect(tester.getTopLeft(find.text('插件中心（0）')).dy, greaterThanOrEqualTo(48.0));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('PluginsPage cleans failed plugins, KV cache, and clears all plugins', (
    tester,
  ) async {
    final fake = _FakeBridge();
    final state = OvpAppState(bridge: fake, skipHostBootstrap: true);
    state.plugins = [
      const InstalledPluginVm(
        id: 'p.ok',
        name: 'OK Source',
        version: '1.0.0',
        kind: 'source',
        enabled: true,
        status: 'ready',
        methods: ['home.getSections'],
        canRestore: false,
        mature: false,
      ),
      const InstalledPluginVm(
        id: 'p.fail',
        name: 'Broken Source',
        version: '1.0.0',
        kind: 'source',
        enabled: true,
        status: 'failed',
        methods: [],
        canRestore: false,
        mature: false,
        errorMessage: 'load failed',
      ),
      const InstalledPluginVm(
        id: 'p.off',
        name: 'Disabled Source',
        version: '1.0.0',
        kind: 'source',
        enabled: false,
        status: 'unloaded',
        methods: [],
        canRestore: false,
        mature: false,
      ),
    ];
    state.homeSourceIds = ['p.ok', 'p.fail'];

    await tester.pumpWidget(
      MaterialApp(
        home: ListenableBuilder(
          listenable: state,
          builder: (_, _) => PluginsPage(state: state),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 1. Clean failed plugin
    await tester.tap(find.text('清理异常（1）'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认清理'));
    await tester.pumpAndSettle();
    expect(
      fake.hostCalls.any((c) => c.$1 == 'plugins.remove' && c.$2['id'] == 'p.fail'),
      isTrue,
    );
    expect(state.plugins.length, 2);
    expect(state.homeSourceIds, ['p.ok']);

    // 2. Clear all KV caches
    fake.hostCalls.clear();
    await tester.tap(find.text('清全部缓存'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认清理'));
    await tester.pumpAndSettle();
    final kvIds = fake.hostCalls
        .where((c) => c.$1 == 'plugins.kvClear')
        .map((c) => c.$2['id'])
        .toSet();
    expect(kvIds, {'p.ok', 'p.off'});

    // 3. Clear all remaining plugins
    await tester.tap(find.text('清空全部（2）'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认清空'));
    await tester.pumpAndSettle();
    expect(state.plugins, isEmpty);
    expect(state.homeSourceIds, isEmpty);
  });

  testWidgets('TV PluginsPage exposes batch cleanup actions for failed, cache, and clear-all', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final fake = _FakeBridge();
    final state = OvpAppState(bridge: fake, skipHostBootstrap: true);
    state.tvModePref = TvModePref.on;
    state.plugins = [
      const InstalledPluginVm(
        id: 'p.ok',
        name: 'OK Source',
        version: '1.0.0',
        kind: 'source',
        enabled: true,
        status: 'ready',
        methods: ['home.getSections'],
        canRestore: false,
        mature: false,
      ),
      const InstalledPluginVm(
        id: 'p.fail',
        name: 'Broken Source',
        version: '1.0.0',
        kind: 'source',
        enabled: true,
        status: 'failed',
        methods: [],
        canRestore: false,
        mature: false,
        errorMessage: 'load failed',
      ),
      const InstalledPluginVm(
        id: 'p.off',
        name: 'Disabled Source',
        version: '1.0.0',
        kind: 'source',
        enabled: false,
        status: 'unloaded',
        methods: [],
        canRestore: false,
        mature: false,
      ),
    ];

    await tester.pumpWidget(
      MaterialApp(
        theme: OvpTheme.dark(UiStyle.obsidian),
        builder: Dpad.wrap(),
        home: ListenableBuilder(
          listenable: state,
          builder: (_, _) => PluginsPage(state: state),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('清理异常（1）'), findsOneWidget);
    expect(find.text('清理已禁用（1）'), findsOneWidget);
    expect(find.text('清全部缓存'), findsOneWidget);
    expect(find.text('清空全部（3）'), findsOneWidget);

    // 1. Clean failed plugin
    await tester.tap(find.text('清理异常（1）'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认清理'));
    await tester.pumpAndSettle();
    expect(
      fake.hostCalls.any((c) => c.$1 == 'plugins.remove' && c.$2['id'] == 'p.fail'),
      isTrue,
    );
    expect(state.plugins.length, 2);

    // 2. Clear all KV caches
    fake.hostCalls.clear();
    await tester.tap(find.text('清全部缓存'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认清理'));
    await tester.pumpAndSettle();
    final kvIds = fake.hostCalls
        .where((c) => c.$1 == 'plugins.kvClear')
        .map((c) => c.$2['id'])
        .toSet();
    expect(kvIds, {'p.ok', 'p.off'});

    // 3. Clear all remaining plugins
    await tester.tap(find.text('清空全部（2）'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认清空'));
    await tester.pumpAndSettle();
    expect(state.plugins, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('BrowsePage switches second-row category tabs and renders updated items', (
    tester,
  ) async {
    final fake = _FakeBridge();
    final state = OvpAppState(bridge: fake, skipHostBootstrap: true);
    state.plugins = [
      const InstalledPluginVm(
        id: 'chengguo.source',
        name: '橙果短剧',
        version: '1.0.3',
        kind: 'source',
        enabled: true,
        status: 'ready',
        methods: ['catalog.getCategories', 'catalog.list'],
        canRestore: false,
        mature: false,
      ),
    ];

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: BrowsePage(
            state: state,
            onOpenMedia: (_, _) {},
            onOpenFeed: (_) {},
            onOpenLive: (_) {},
            onOpenArticles: (_) {},
            onOpenPlugins: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    FilterChip chipFor(String label) => tester.widget<FilterChip>(
      find.ancestor(of: find.text(label), matching: find.byType(FilterChip)),
    );

    expect(chipFor('全部').selected, isTrue);
    expect(chipFor('AI短剧').selected, isFalse);
    expect(find.text('全部测试片'), findsOneWidget);

    await tester.tap(find.text('AI短剧'));
    await tester.pumpAndSettle();

    expect(chipFor('全部').selected, isFalse);
    expect(chipFor('AI短剧').selected, isTrue);
    expect(find.text('AI短剧测试片'), findsOneWidget);
    expect(find.text('全部测试片'), findsNothing);
    expect(
      fake.hostCalls.any((c) {
        if (c.$1 != 'plugins.call' || c.$2['method'] != 'catalog.list') {
          return false;
        }
        final args = (c.$2['args'] as Map?) ?? const {};
        return args['categoryId'] == 'ai';
      }),
      isTrue,
    );
    expect(
      fake.hostCalls.any((c) => c.$1 == 'assets.prepare'),
      isTrue,
    );
    // Unmounting releases the asset proxy session.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(
      fake.hostCalls.any((c) => c.$1 == 'media.release'),
      isTrue,
    );
  });

  testWidgets('LibraryPage sorts favorites and history newest-first', (
    tester,
  ) async {
    final fake = _FakeBridge();
    final state = OvpAppState(bridge: fake, skipHostBootstrap: true);
    state.librarySnapshot = {
      'favorites': {
        'p::old': {
          'pluginId': 'p',
          'mediaId': 'old',
          'title': '旧收藏',
          'addedAtMs': 1000,
          'trackUpdates': true,
        },
        'p::new': {
          'pluginId': 'p',
          'mediaId': 'new',
          'title': '新收藏',
          'addedAtMs': 2000,
          'trackUpdates': true,
        },
      },
      'history': {
        'p::h_old': {
          'pluginId': 'p',
          'mediaId': 'h_old',
          'title': '旧历史',
          'lastProgress': {
            'episodeId': '1',
            'positionSec': 10,
            'updatedAtMs': 100,
          },
        },
        'p::h_new': {
          'pluginId': 'p',
          'mediaId': 'h_new',
          'title': '新历史',
          'lastProgress': {
            'episodeId': '2',
            'positionSec': 20,
            'updatedAtMs': 500,
          },
        },
      },
    };

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LibraryPage(
            state: state,
            onOpenMedia: (_, _) {},
            onOpenPlugins: () {},
            onOpenSettings: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final newFavPos = tester.getTopLeft(find.text('新收藏'));
    final oldFavPos = tester.getTopLeft(find.text('旧收藏'));
    expect(
      newFavPos.dy < oldFavPos.dy ||
          (newFavPos.dy == oldFavPos.dy && newFavPos.dx < oldFavPos.dx),
      isTrue,
    );

    await tester.tap(find.text('观看历史'));
    await tester.pumpAndSettle();

    final newHistY = tester.getTopLeft(find.text('新历史')).dy;
    final oldHistY = tester.getTopLeft(find.text('旧历史')).dy;
    expect(newHistY, lessThan(oldHistY));
  });

  testWidgets('OvpPlayerSurface toggles mute and skips intro window', (
    tester,
  ) async {
    final adapter = _FakeVideoAdapter();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 480,
            height: 270,
            child: OvpPlayerSurface(
              adapter: adapter,
              title: '测试影片',
              episodeKey: 'main::1',
              skip: const {
                'intro': {'startSec': 0, 'endSec': 30},
              },
            ),
          ),
        ),
      ),
    );
    adapter.emit(
      const PlayerStateSnapshot(
        playing: false,
        position: Duration(seconds: 5),
        duration: Duration(seconds: 120),
      ),
    );
    await tester.pump();

    expect(find.text('跳过片头'), findsOneWidget);
    await tester.tap(find.text('跳过片头'));
    await tester.pump();
    expect(adapter.lastSeek, const Duration(seconds: 30));

    await tester.tap(find.byTooltip('静音'));
    await tester.pump();
    expect(adapter.mutedCalls, [true]);
  });

  testWidgets('OvpPlayerSurface skips intro via PlaybackSkip introEndSec', (
    tester,
  ) async {
    final adapter = _FakeVideoAdapter();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 480,
            height: 270,
            child: OvpPlayerSurface(
              adapter: adapter,
              title: '扁平字段测试',
              episodeKey: 'main::2',
              skip: const {'introEndSec': 45},
            ),
          ),
        ),
      ),
    );
    adapter.emit(
      const PlayerStateSnapshot(
        playing: true,
        position: Duration(seconds: 10),
        duration: Duration(seconds: 300),
      ),
    );
    await tester.pump();

    expect(find.text('跳过片头'), findsOneWidget);
    await tester.tap(find.text('跳过片头'));
    await tester.pump();
    expect(adapter.lastSeek, const Duration(seconds: 45));
  });

  testWidgets('BrowsePage supports sub-categories, sorts, and filter sheet', (
    tester,
  ) async {
    final fake = _Batch2Bridge();
    final state = OvpAppState(bridge: fake, skipHostBootstrap: true);
    state.plugins = [
      const InstalledPluginVm(
        id: 'filter.src',
        name: '筛选源',
        version: '1.0.0',
        kind: 'source',
        enabled: true,
        status: 'ready',
        methods: ['catalog.getCategories', 'catalog.list'],
        canRestore: false,
        mature: false,
      ),
    ];

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: BrowsePage(
            state: state,
            onOpenMedia: (_, _) {},
            onOpenFeed: (_) {},
            onOpenLive: (_) {},
            onOpenArticles: (_) {},
            onOpenPlugins: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Tap sub-category
    await tester.tap(find.text('动作'));
    await tester.pumpAndSettle();

    // Tap sort chip
    await tester.tap(find.text('最热'));
    await tester.pumpAndSettle();

    // Open filter sheet, select 2025, apply
    await tester.tap(find.widgetWithText(ActionChip, '筛选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('2025'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('应用'));
    await tester.pumpAndSettle();

    final lastListCall = fake.hostCalls
        .where((c) => c.$1 == 'plugins.call' && c.$2['method'] == 'catalog.list')
        .last;
    final args = (lastListCall.$2['args'] as Map?) ?? const {};
    expect(args['categoryId'], 'movie-action');
    expect(args['sort'], 'hot');
    expect(args['filters'], {'year': ['2025']});
  });

  testWidgets('BrowsePage renders sectioned layout for home.getSections plugins', (
    tester,
  ) async {
    final fake = _Batch2Bridge();
    final state = OvpAppState(bridge: fake, skipHostBootstrap: true);
    state.plugins = [
      const InstalledPluginVm(
        id: 'sec.src',
        name: '分区源',
        version: '1.0.0',
        kind: 'source',
        enabled: true,
        status: 'ready',
        methods: ['home.getSections'],
        canRestore: false,
        mature: false,
      ),
    ];

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: BrowsePage(
            state: state,
            onOpenMedia: (_, _) {},
            onOpenFeed: (_) {},
            onOpenLive: (_) {},
            onOpenArticles: (_) {},
            onOpenPlugins: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('热门精选'), findsOneWidget);
    expect(find.text('分区影片A'), findsOneWidget);
  });

  testWidgets('ImmersiveHomePage auto-plays via catalog.list fallback and toggles mute', (
    tester,
  ) async {
    final fake = _Batch2Bridge();
    final state = OvpAppState(bridge: fake, skipHostBootstrap: true);
    final adapter = _FakeVideoAdapter();
    state.plugins = [
      const InstalledPluginVm(
        id: 'cat.play',
        name: '分类播源',
        version: '1.0.0',
        kind: 'source',
        enabled: true,
        status: 'ready',
        methods: [
          'catalog.getCategories',
          'catalog.list',
          'media.getDetail',
          'media.resolvePlayback',
        ],
        canRestore: false,
        mature: false,
      ),
    ];

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ImmersiveHomePage(
            state: state,
            onOpenMedia: (_, _) {},
            onOpenPlugins: () {},
            onOpenSettings: () {},
            adapterBuilder: () => adapter,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(adapter.openedUrls, ['http://127.0.0.1:18080/home.m3u8']);
    expect(adapter.mutedCalls, [true]); // startMuted default is true
    expect(find.text('分类首页片'), findsOneWidget);

    await tester.tap(find.byTooltip('静音'));
    await tester.pump();
    expect(adapter.mutedCalls.length, 2);
  });

  testWidgets('ImmersiveHomePage progress bar supports drag-to-seek', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final fake = _Batch2Bridge();
    final state = OvpAppState(bridge: fake, skipHostBootstrap: true);
    final adapter = _FakeVideoAdapter();
    state.plugins = [
      const InstalledPluginVm(
        id: 'cat.play',
        name: '分类播源',
        version: '1.0.0',
        kind: 'source',
        enabled: true,
        status: 'ready',
        methods: [
          'catalog.getCategories',
          'catalog.list',
          'media.getDetail',
          'media.resolvePlayback',
        ],
        canRestore: false,
        mature: false,
      ),
    ];

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ImmersiveHomePage(
            state: state,
            onOpenMedia: (_, _) {},
            onOpenPlugins: () {},
            onOpenSettings: () {},
            adapterBuilder: () => adapter,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(adapter.openedUrls, ['http://127.0.0.1:18080/home.m3u8']);
    expect(find.text('分类首页片'), findsOneWidget);

    adapter.emit(
      const PlayerStateSnapshot(
        playing: true,
        position: Duration(seconds: 20),
        duration: Duration(seconds: 100),
        bufferedAhead: Duration(seconds: 30),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.byType(Slider), findsOneWidget);
    expect(find.text('00:20'), findsOneWidget);
    expect(find.text('01:40'), findsOneWidget);

    await tester.drag(find.byType(Slider), const Offset(100, 0));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(adapter.lastSeek, isNotNull);
    expect(adapter.lastSeek!, greaterThan(const Duration(seconds: 20)));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'ImmersiveHomePage supports clean mode, double-tap pause, horizontal scrub, and long-press 2x speed',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final fake = _Batch2Bridge();
      final state = OvpAppState(bridge: fake, skipHostBootstrap: true);
      final adapter = _FakeVideoAdapter();
      state.plugins = [
        const InstalledPluginVm(
          id: 'cat.play',
          name: '分类播源',
          version: '1.0.0',
          kind: 'source',
          enabled: true,
          status: 'ready',
          methods: [
            'catalog.getCategories',
            'catalog.list',
            'media.getDetail',
            'media.resolvePlayback',
          ],
          canRestore: false,
          mature: false,
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          theme: OvpTheme.dark(UiStyle.obsidian),
          home: Scaffold(
            body: ImmersiveHomePage(
              state: state,
              onOpenMedia: (_, _) {},
              onOpenPlugins: () {},
              onOpenSettings: () {},
              onOpenSearch: () {},
              adapterBuilder: () => adapter,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      adapter.emit(
        const PlayerStateSnapshot(
          playing: true,
          position: Duration(seconds: 30),
          duration: Duration(seconds: 120),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('为你推荐'), findsOneWidget);
      expect(find.textContaining('观看完整作品'), findsOneWidget);

      // Single tap toggles clean mode (wait past double-tap timeout).
      await tester.tapAt(const Offset(195, 360));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('为你推荐'), findsNothing);

      await tester.tapAt(const Offset(195, 360));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('为你推荐'), findsOneWidget);

      // Double tap pauses active playback.
      await tester.tapAt(const Offset(195, 360));
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tapAt(const Offset(195, 360));
      await tester.pump(const Duration(milliseconds: 350));
      expect(adapter.pauseCalls, greaterThanOrEqualTo(1));

      // Horizontal drag scrubs forward relative to current position (30s).
      await tester.dragFrom(const Offset(100, 360), const Offset(120, 0));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(adapter.lastSeek, isNotNull);
      expect(adapter.lastSeek!, greaterThan(const Duration(seconds: 30)));

      // Long press triggers temporary 2.0x speed and restores 1.0x on release.
      final gesture = await tester.startGesture(const Offset(195, 360));
      await tester.pump(const Duration(milliseconds: 600));
      expect(adapter.rateCalls, contains(2.0));
      await gesture.up();
      await tester.pump();
      expect(adapter.rateCalls.last, 1.0);
      expect(tester.takeException(), isNull);
    },
  );

  test('OvpPlatformAdapter.openExternalUrl rejects unsafe schemes and handles missing plugin', () async {
    expect(
      () => OvpPlatformAdapter.openExternalUrl('javascript:alert(1)'),
      throwsArgumentError,
    );
    final result = await OvpPlatformAdapter.openExternalUrl('https://example.com');
    expect(result, isFalse);
  });

  testWidgets('PluginsPage log viewer filters by level and exposes login button', (
    tester,
  ) async {
    final fake = _Batch4Bridge();
    final state = OvpAppState(bridge: fake, skipHostBootstrap: true);
    state.plugins = [
      const InstalledPluginVm(
        id: 'auth.src',
        name: '需登录源',
        version: '1.0.0',
        kind: 'source',
        enabled: true,
        status: 'ready',
        methods: ['auth.getLoginForm', 'auth.getWebLogin', 'home.getSections'],
        canRestore: false,
        mature: false,
      ),
    ];

    await tester.pumpWidget(
      MaterialApp(
        home: PluginsPage(state: state),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('需登录源 v1.0.0'));
    await tester.pumpAndSettle();
    expect(find.text('账号登录'), findsOneWidget);

    await tester.tap(find.text('日志/导出'));
    await tester.pumpAndSettle();
    expect(find.textContaining('普通信息日志'), findsOneWidget);
    expect(find.textContaining('HTTP 400'), findsOneWidget);

    await tester.tap(find.widgetWithText(ChoiceChip, 'ERROR'));
    await tester.pumpAndSettle();
    expect(find.textContaining('严重错误日志'), findsOneWidget);
    expect(find.textContaining('普通信息日志'), findsNothing);
  });

  testWidgets('LibraryPage cloud tab loads favorites from account-capable plugin', (
    tester,
  ) async {
    final fake = _Batch4Bridge();
    final state = OvpAppState(bridge: fake, skipHostBootstrap: true);
    state.plugins = [
      const InstalledPluginVm(
        id: 'cloud.src',
        name: '云端源',
        version: '1.0.0',
        kind: 'source',
        enabled: true,
        status: 'ready',
        methods: ['account.listFavorites'],
        canRestore: false,
        mature: false,
      ),
    ];

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LibraryPage(
            state: state,
            onOpenMedia: (_, _) {},
            onOpenPlugins: () {},
            onOpenSettings: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('云端库'));
    await tester.pumpAndSettle();
    expect(find.text('云端收藏片X'), findsOneWidget);
  });

  testWidgets('switching UI style updates OvpColors accent and cardRadius live', (
    WidgetTester tester,
  ) async {
    final state = OvpAppState(bridge: _FakeBridge(), skipHostBootstrap: true);
    state.themePref = ThemePref.dark;
    state.uiStyle = UiStyle.obsidian;

    late BuildContext capturedCtx;
    await tester.pumpWidget(
      ListenableBuilder(
        listenable: state,
        builder: (_, _) => MaterialApp(
          themeMode: state.themePref == ThemePref.light
              ? ThemeMode.light
              : ThemeMode.dark,
          theme: OvpTheme.light(state.uiStyle),
          darkTheme: OvpTheme.dark(state.uiStyle),
          home: Builder(
            builder: (ctx) {
              capturedCtx = ctx;
              return SettingsPage(state: state);
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(OvpColors.of(capturedCtx).accent, OvpColors.obsidianDark.accent);
    expect(OvpColors.of(capturedCtx).cardRadius, 16);

    await tester.tap(find.text('绯红剧场'));
    await tester.pumpAndSettle();
    expect(state.uiStyle, UiStyle.crimson);
    expect(OvpColors.of(capturedCtx).accent, OvpColors.crimsonDark.accent);
    expect(OvpColors.of(capturedCtx).cardRadius, 14);

    await tester.tap(find.text('紫晶霓虹'));
    await tester.pumpAndSettle();
    expect(state.uiStyle, UiStyle.amethyst);
    expect(OvpColors.of(capturedCtx).accent, OvpColors.amethystDark.accent);
    expect(OvpColors.of(capturedCtx).cardRadius, 18);

    state.updatePrefs(themePref: ThemePref.light);
    await tester.pumpAndSettle();
    expect(OvpColors.of(capturedCtx).accent, OvpColors.amethystLight.accent);
  });

  testWidgets('narrow 360px layout with 1.3x text scale has zero overflows', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(360, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final state = OvpAppState(bridge: _Batch4Bridge(), skipHostBootstrap: true);
    state.plugins = [
      const InstalledPluginVm(
        id: 'src.demo',
        name: '演示超长视频数据源名称',
        version: '1.0.0',
        kind: 'source',
        enabled: true,
        status: 'ready',
        methods: ['account.listFavorites', 'media.resolvePlayback'],
        canRestore: false,
        mature: false,
      ),
    ];

    Widget wrap(Widget child) => MaterialApp(
          theme: OvpTheme.dark(UiStyle.obsidian),
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(360, 720),
              textScaler: TextScaler.linear(1.3),
            ),
            child: Scaffold(body: child),
          ),
        );

    // 1. Tight 3-column MediaPosterCard grid
    await tester.pumpWidget(
      wrap(
        GridView.builder(
          padding: const EdgeInsets.all(14),
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 3,
            mainAxisSpacing: 14,
            crossAxisSpacing: 10,
            childAspectRatio: 0.52,
          ),
          itemCount: 3,
          itemBuilder: (_, i) => MediaPosterCard(
            url: null,
            title: '这是一部标题很长的测试电影第 $i 部',
            subtitle: '2026 · 24集',
            badge: '更新',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // 2. OvpPlayerSurface with all controls enabled on 360px portrait width
    final adapter = _FakeVideoAdapter();
    await tester.pumpWidget(
      wrap(
        SizedBox(
          width: 360,
          height: 210,
          child: OvpPlayerSurface(
            adapter: adapter,
            title: '超长影片标题测试用于验证顶部栏不溢出',
            subtitles: const [
              SubtitleTrackRef(
                url: 'https://example.com/zh.vtt',
                format: 'vtt',
                label: '中文字幕',
              ),
            ],
            onNextEpisode: () {},
            onToggleFullscreen: () {},
            onOpenSourceSwitch: () {},
            onRefreshRequested: () {},
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    await adapter.dispose();

    // 3. LibraryPage with 4 tabs
    await tester.pumpWidget(
      wrap(
        LibraryPage(
          state: state,
          onOpenMedia: (_, _) {},
          onOpenPlugins: () {},
          onOpenSettings: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // 4. SettingsPage with SegmentedButtons & style picker
    await tester.pumpWidget(wrap(SettingsPage(state: state)));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('BrowsePage renders Hero spotlight, resume strip, and density toggle without overflow', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(360, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final state = OvpAppState(bridge: _HeroBrowseBridge(), skipHostBootstrap: true);
    state.plugins = const [
      InstalledPluginVm(
        id: 'src.luminous',
        name: '流光测试片源',
        version: '1.0.0',
        kind: 'source',
        enabled: true,
        status: 'ready',
        methods: ['catalog.getCategories', 'catalog.list'],
        canRestore: false,
        mature: false,
      ),
    ];
    state.librarySnapshot = {
      'history': {
        'src.luminous::h1': {
          'pluginId': 'src.luminous',
          'mediaId': 'h1',
          'title': '上次看到一半的剧集',
          'lastProgress': {
            'episodeLabel': '第3集',
            'positionSec': 420,
            'durationSec': 1200,
            'completed': false,
            'updatedAtMs': 1700000000000,
          },
        },
      },
    };

    await tester.pumpWidget(
      MaterialApp(
        theme: OvpTheme.dark(UiStyle.obsidian),
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(360, 720),
            textScaler: TextScaler.linear(1.3),
          ),
          child: Scaffold(
            body: BrowsePage(
              state: state,
              onOpenMedia: (_, _) {},
              onOpenFeed: (_) {},
              onOpenLive: (_) {},
              onOpenArticles: (_) {},
              onOpenPlugins: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(FeaturedHeroCard), findsOneWidget);
    expect(find.text('播放'), findsOneWidget);
    expect(find.text('继续观看'), findsNothing);
    expect(tester.takeException(), isNull);

    // Toggle 2-col -> 3-col density
    await tester.tap(find.byTooltip('切换紧凑3列'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('切换大图2列'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('TV mode renders side rail and switches tabs on remote Enter', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final state = OvpAppState(bridge: _FakeBridge(), skipHostBootstrap: true);
    state.tvModePref = TvModePref.on;
    await tester.pumpWidget(OvpApp(state: state));
    await tester.pumpAndSettle();

    expect(find.text('LuminaPlay TV'), findsOneWidget);
    expect(find.text('插件中心'), findsOneWidget);
    expect(find.text('设置'), findsOneWidget);
    expect(state.currentTab, AppTab.home);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(state.currentTab, AppTab.search);
    expect(tester.takeException(), isNull);
  });

  testWidgets('MediaPosterCard activates once on D-pad Select key', (
    WidgetTester tester,
  ) async {
    var taps = 0;
    final focusNode = FocusNode();
    addTearDown(focusNode.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: OvpTheme.dark(UiStyle.obsidian),
        builder: Dpad.wrap(),
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 160,
              height: 260,
              child: MediaPosterCard(
                url: null,
                title: '遥控确认测试片',
                onTap: () => taps++,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Focus the card and press Select.
    final focusable = tester.widget<DpadFocusable>(find.byType(DpadFocusable));
    expect(focusable.onSelect, isNotNull);
    await tester.tap(find.text('遥控确认测试片'));
    await tester.pumpAndSettle();
    expect(taps, 1);

    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(taps, 2);
  });

  testWidgets('OvpPlayerSurface responds to TV remote seek and play/pause keys', (
    WidgetTester tester,
  ) async {
    final adapter = _FakeVideoAdapter();
    addTearDown(adapter.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: OvpTheme.dark(UiStyle.obsidian),
        home: Scaffold(
          body: SizedBox(
            width: 640,
            height: 360,
            child: OvpPlayerSurface(adapter: adapter, title: 'TV 遥控播放测试'),
          ),
        ),
      ),
    );
    adapter.emit(
      const PlayerStateSnapshot(
        playing: true,
        position: Duration(seconds: 30),
        duration: Duration(seconds: 120),
      ),
    );
    // Wait for auto-hide timer (3.5s) so controls are hidden for direct D-pad seek.
    await tester.pump(const Duration(seconds: 4));

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(adapter.lastSeek, const Duration(seconds: 40));

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(adapter.lastSeek, const Duration(seconds: 20));

    await tester.sendKeyEvent(LogicalKeyboardKey.mediaPlayPause);
    await tester.pump();
    expect(find.text('已暂停'), findsOneWidget);
  });

  testWidgets('TV mode defaults contentScope to standard and allows switching in Settings', (
    WidgetTester tester,
  ) async {
    final state = OvpAppState(bridge: _FakeBridge(), skipHostBootstrap: true);
    state.tvModePref = TvModePref.on;
    state.plugins = const [
      InstalledPluginVm(
        id: 'src.normal',
        name: '普通数据源',
        version: '1.0.0',
        kind: 'source',
        enabled: true,
        status: 'ready',
        methods: ['catalog.list'],
        canRestore: false,
        mature: false,
      ),
      InstalledPluginVm(
        id: 'src.mature',
        name: '限制级数据源',
        version: '1.0.0',
        kind: 'source',
        enabled: true,
        status: 'ready',
        methods: ['catalog.list'],
        canRestore: false,
        mature: true,
      ),
    ];

    // Defaults to standard and hides mature plugins.
    expect(state.effectiveContentScope, ContentScope.standard);
    expect(state.visiblePlugins.map((p) => p.id).toList(), ['src.normal']);

    await tester.pumpWidget(
      MaterialApp(
        theme: OvpTheme.dark(UiStyle.obsidian),
        home: ListenableBuilder(
          listenable: state,
          builder: (_, _) => SettingsPage(state: state),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('内容范围'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();

    expect(find.text('标准'), findsOneWidget);
    expect(find.byIcon(Icons.lock_outline), findsNothing);

    await tester.tap(find.text('内容范围'));
    await tester.pumpAndSettle();
    expect(state.effectiveContentScope, ContentScope.full);
    expect(state.visiblePlugins.length, 2);
    expect(find.text('完整'), findsOneWidget);

    await tester.tap(find.text('内容范围'));
    await tester.pumpAndSettle();
    expect(state.effectiveContentScope, ContentScope.standard);
    expect(find.text('标准'), findsOneWidget);
  });

  test('TvLanPushServer serves HTML, validates token, and triggers search callback', () async {
    final server = TvLanPushServer(preferredPort: 0, bindLoopbackOnly: true);
    String? pushedQuery;
    server.onPushSearchQuery = (q) async {
      pushedQuery = q;
      return '已在电视端搜索：$q';
    };
    await server.start();
    addTearDown(server.stop);

    expect(server.isRunning, isTrue);
    expect(server.pushUrl, isNotNull);

    Future<({int status, String body})> sendHttp(
      String method,
      String path, {
      Map<String, Object?>? jsonBody,
    }) async {
      final sock = await Socket.connect(server.host!, server.port!);
      final bodyBytes = jsonBody == null
          ? const <int>[]
          : utf8.encode(jsonEncode(jsonBody));
      final buf = StringBuffer()
        ..write('$method $path HTTP/1.0\r\n')
        ..write('Host: ${server.host}:${server.port}\r\n')
        ..write('Connection: close\r\n');
      if (jsonBody != null) {
        buf
          ..write('Content-Type: application/json\r\n')
          ..write('Content-Length: ${bodyBytes.length}\r\n');
      }
      buf.write('\r\n');
      sock.add(utf8.encode(buf.toString()));
      if (bodyBytes.isNotEmpty) sock.add(bodyBytes);
      await sock.flush();
      final raw = await utf8.decoder.bind(sock).join();
      await sock.close();
      final split = raw.indexOf('\r\n\r\n');
      final header = split >= 0 ? raw.substring(0, split) : raw;
      final body = split >= 0 ? raw.substring(split + 4) : '';
      final firstLine = header.split('\r\n').first;
      final status = int.parse(firstLine.split(' ')[1]);
      return (status: status, body: body);
    }

    // 1. GET / returns HTML control page.
    final getRes = await sendHttp('GET', '/?token=${server.token}');
    expect(getRes.status, HttpStatus.ok);
    expect(getRes.body, contains('LuminaPlay TV 手机助手'));

    // 2. POST /api/push-search with wrong token returns 403.
    final badRes = await sendHttp(
      'POST',
      '/api/push-search',
      jsonBody: {'token': '0000', 'query': '测试片'},
    );
    expect(badRes.status, HttpStatus.forbidden);
    expect(pushedQuery, isNull);

    // 3. POST /api/push-search with valid token returns 200 and fires callback.
    final okRes = await sendHttp(
      'POST',
      '/api/push-search',
      jsonBody: {'token': server.token, 'query': '测试片'},
    );
    final okBody = jsonDecode(okRes.body) as Map;
    expect(okRes.status, HttpStatus.ok);
    expect(okBody['ok'], isTrue);
    expect(pushedQuery, '测试片');

    await server.stop();
    expect(server.isRunning, isFalse);
  });

  testWidgets('TV SearchPage quick keypad appends letters and runs search', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final bridge = _SearchBridge();
    final state = OvpAppState(bridge: bridge, skipHostBootstrap: true);
    state.tvModePref = TvModePref.on;
    state.plugins = const [
      InstalledPluginVm(
        id: 'search.src',
        name: '搜索测试源',
        version: '1.0.0',
        kind: 'source',
        enabled: true,
        status: 'ready',
        methods: ['search.search'],
        canRestore: false,
        mature: false,
      ),
    ];

    await tester.pumpWidget(
      MaterialApp(
        theme: OvpTheme.dark(UiStyle.obsidian),
        builder: Dpad.wrap(),
        home: Scaffold(
          body: SearchPage(
            state: state,
            onOpenMedia: (_, _) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('A'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('I'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('搜索').last);
    await tester.pumpAndSettle();

    expect(
      bridge.hostCalls.any((c) {
        if (c.$1 != 'plugins.call' || c.$2['method'] != 'search.search') {
          return false;
        }
        final args = (c.$2['args'] as Map?) ?? const {};
        return args['query'] == 'AI';
      }),
      isTrue,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('TV OvpPlayerSurface opens quick drawer on arrowDown', (
    WidgetTester tester,
  ) async {
    final adapter = _FakeVideoAdapter();
    addTearDown(adapter.dispose);
    String? selectedEp;

    await tester.pumpWidget(
      MaterialApp(
        theme: OvpTheme.dark(UiStyle.obsidian),
        builder: Dpad.wrap(),
        home: Scaffold(
          body: SizedBox(
            width: 960,
            height: 540,
            child: OvpPlayerSurface(
              adapter: adapter,
              title: 'TV 抽屉测试影片',
              tvMode: true,
              episodes: const [
                {'id': 'e1', 'label': '第1集'},
                {'id': 'e2', 'label': '第2集'},
              ],
              activeEpisodeId: 'e1',
              onSelectEpisode: (id) => selectedEp = id,
            ),
          ),
        ),
      ),
    );
    adapter.emit(
      const PlayerStateSnapshot(
        playing: true,
        position: Duration(seconds: 20),
        duration: Duration(seconds: 120),
      ),
    );
    // Let auto-hide timer hide controls so arrowDown opens the TV quick drawer.
    await tester.pump(const Duration(seconds: 4));

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();

    expect(find.text('选集'), findsOneWidget);
    expect(find.text('倍速'), findsOneWidget);
    expect(find.text('线路与画面'), findsOneWidget);
    expect(find.text('第2集'), findsOneWidget);

    await tester.tap(find.text('第2集'));
    await tester.pumpAndSettle();
    expect(selectedEp, 'e2');
  });

  testWidgets('TV mode defaults startMuted to false while mobile defaults to true', (
    WidgetTester tester,
  ) async {
    final state = OvpAppState(bridge: _FakeBridge(), skipHostBootstrap: true);

    // Mobile/desktop mode defaults to muted.
    state.updatePrefs(tvModePref: TvModePref.off);
    expect(state.effectiveStartMuted, isTrue);

    // TV mode defaults to unmuted without disturbing mobile preference.
    state.updatePrefs(tvModePref: TvModePref.on);
    expect(state.effectiveStartMuted, isFalse);
    expect(state.startMuted, isTrue);

    await tester.pumpWidget(
      MaterialApp(
        theme: OvpTheme.dark(UiStyle.obsidian),
        home: ListenableBuilder(
          listenable: state,
          builder: (_, _) => SettingsPage(state: state),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('启动默认静音'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();

    final muteRow = find.ancestor(
      of: find.text('启动默认静音'),
      matching: find.byType(DpadFocusable),
    );
    expect(
      find.descendant(of: muteRow, matching: find.text('关')),
      findsOneWidget,
    );

    await tester.tap(find.text('启动默认静音'));
    await tester.pumpAndSettle();
    expect(state.effectiveStartMuted, isTrue);
    expect(state.tvStartMuted, isTrue);
  });

  testWidgets('TV MediaDetailPage auto-plays immediately on entry and stays unmuted', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final state = OvpAppState(bridge: _Batch2Bridge(), skipHostBootstrap: true);
    state.tvModePref = TvModePref.on;
    final adapter = _FakeVideoAdapter();

    await tester.pumpWidget(
      MaterialApp(
        theme: OvpTheme.dark(UiStyle.obsidian),
        builder: Dpad.wrap(),
        home: MediaDetailPage(
          state: state,
          pluginId: 'cat.play',
          mediaId: 'c1',
          adapterBuilder: () => adapter,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();

    expect(adapter.openedUrls, ['http://127.0.0.1:18080/home.m3u8']);
    expect(adapter.mutedCalls, isEmpty);
    expect(find.text('全屏播放'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('OvpPlayerSurface auto-hides controls after delayed playback start', (
    WidgetTester tester,
  ) async {
    final adapter = _FakeVideoAdapter();
    addTearDown(adapter.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: OvpTheme.dark(UiStyle.obsidian),
        builder: Dpad.wrap(),
        home: Scaffold(
          body: SizedBox(
            width: 960,
            height: 540,
            child: OvpPlayerSurface(
              adapter: adapter,
              title: '延迟起播测试',
              tvMode: true,
              episodes: const [
                {'id': 'e1', 'label': '第1集'},
              ],
              activeEpisodeId: 'e1',
            ),
          ),
        ),
      ),
    );

    // Still buffering (>3.5s): controls remain visible.
    adapter.emit(const PlayerStateSnapshot(playing: false, buffering: true));
    await tester.pump(const Duration(seconds: 5));
    expect(find.byTooltip('静音'), findsOneWidget);

    // Playback finally starts: controls auto-hide after 3.5s.
    adapter.emit(
      const PlayerStateSnapshot(
        playing: true,
        position: Duration(seconds: 1),
        duration: Duration(seconds: 120),
      ),
    );
    await tester.pump(const Duration(seconds: 4));
    expect(find.byTooltip('静音'), findsNothing);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(find.text('选集'), findsOneWidget);
  });

  testWidgets(
    'ImmersiveHomePage opens episode sheet and switches episode directly in Home',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final bridge = _MultiEpBridge();
      final state = OvpAppState(bridge: bridge, skipHostBootstrap: true);
      final adapter = _FakeVideoAdapter();
      state.plugins = const [
        InstalledPluginVm(
          id: 'multi.src',
          name: '多集源',
          version: '1.0.0',
          kind: 'source',
          enabled: true,
          status: 'ready',
          methods: [
            'catalog.getCategories',
            'catalog.list',
            'media.getDetail',
            'media.resolvePlayback',
          ],
          canRestore: false,
          mature: false,
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          theme: OvpTheme.dark(UiStyle.obsidian),
          home: Scaffold(
            body: ImmersiveHomePage(
              state: state,
              onOpenMedia: (_, _) {},
              onOpenPlugins: () {},
              onOpenSettings: () {},
              adapterBuilder: () => adapter,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(adapter.openedUrls, ['http://127.0.0.1:18080/ep1.m3u8']);

      await tester.tap(find.byTooltip('选集'));
      await tester.pumpAndSettle();
      expect(find.text('选集（共 2 集）'), findsOneWidget);

      await tester.tap(find.text('第2集'));
      await tester.pumpAndSettle();

      expect(adapter.openedUrls.last, 'http://127.0.0.1:18080/ep2.m3u8');
      expect(find.text('观看完整作品 · 第2集'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Mobile MediaDetailPage supports portrait fullscreen mode and in-player episode picker',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final bridge = _MultiEpBridge();
      final state = OvpAppState(bridge: bridge, skipHostBootstrap: true);
      state.tvModePref = TvModePref.off;
      final adapter = _FakeVideoAdapter();

      await tester.pumpWidget(
        MaterialApp(
          theme: OvpTheme.dark(UiStyle.obsidian),
          builder: Dpad.wrap(),
          home: MediaDetailPage(
            state: state,
            pluginId: 'multi.src',
            mediaId: 'm1',
            adapterBuilder: () => adapter,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump();

      expect(find.text('竖屏播放'), findsOneWidget);
      expect(find.text('横屏全屏'), findsOneWidget);

      await tester.tap(find.text('竖屏播放'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // In portrait fullscreen, top back button and in-player episode picker appear.
      expect(find.byTooltip('退出全屏'), findsOneWidget);
      expect(find.byTooltip('选集'), findsOneWidget);

      await tester.tap(find.byTooltip('选集'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('第2集'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));

      expect(adapter.openedUrls.last, 'http://127.0.0.1:18080/ep2.m3u8');

      // Exit portrait fullscreen back to inline detail.
      await tester.tap(find.byTooltip('退出全屏'));
      await tester.pump();
      expect(find.text('竖屏播放'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'LibraryPage renders favorite covers via ImageRef cache, plain fallback, and detail backfill',
    (tester) async {
      final bridge = _MultiEpBridge();
      final state = OvpAppState(bridge: bridge, skipHostBootstrap: true);
      state.plugins = const [
        InstalledPluginVm(
          id: 'multi.src',
          name: '多集源',
          version: '1.0.0',
          kind: 'source',
          enabled: true,
          status: 'ready',
          methods: ['media.getDetail'],
          canRestore: false,
          mature: false,
        ),
      ];
      state.rememberCoverRef('multi.src', 'cached', {
        'url': 'https://example.com/cached.jpg',
        'headers': {'Referer': 'https://example.com'},
      });
      state.librarySnapshot = {
        'favorites': {
          'multi.src::cached': {
            'pluginId': 'multi.src',
            'mediaId': 'cached',
            'title': '缓存封面片',
            'addedAtMs': 3000,
            'trackUpdates': true,
          },
          'multi.src::missing': {
            'pluginId': 'multi.src',
            'mediaId': 'missing',
            'title': '补全封面片',
            'addedAtMs': 2000,
            'trackUpdates': true,
          },
        },
      };

      await tester.pumpWidget(
        MaterialApp(
          theme: OvpTheme.dark(UiStyle.obsidian),
          home: Scaffold(
            body: LibraryPage(
              state: state,
              onOpenMedia: (_, _) {},
              onOpenPlugins: () {},
              onOpenSettings: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // cached entry passed ImageRef (with headers) to assets.prepare
      final prepareCalls = bridge.hostCalls
          .where((c) => c.$1 == 'assets.prepare')
          .toList();
      expect(prepareCalls, isNotEmpty);
      expect(
        prepareCalls.any((c) {
          final assets = (c.$2['assets'] as List?) ?? const [];
          return assets.any((a) => a is Map && a['headers'] is Map);
        }),
        isTrue,
      );

      // missing entry triggered media.getDetail backfill + favorite upsert
      expect(
        bridge.hostCalls.any(
          (c) =>
              c.$1 == 'plugins.call' &&
              c.$2['method'] == 'media.getDetail' &&
              (c.$2['args'] as Map?)?['id'] == 'missing',
        ),
        isTrue,
      );
      expect(
        bridge.hostCalls.any(
          (c) =>
              c.$1 == 'library.favorite.upsert' &&
              c.$2['mediaId'] == 'missing' &&
              c.$2['cover'] == 'https://example.com/backfilled.jpg',
        ),
        isTrue,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'OvpAppShell preserves tab state and ImmersiveHomePage pauses/resumes with active flag',
    (tester) async {
      final state = OvpAppState(bridge: _FakeBridge(), skipHostBootstrap: true);
      await tester.pumpWidget(OvpApp(state: state));
      await tester.pumpAndSettle();

      // Switch to Search tab, enter a checkable state, then switch away & back.
      await tester.tap(find.text('搜索'));
      await tester.pumpAndSettle();
      expect(find.byType(IndexedStack), findsOneWidget);
      await tester.tap(find.text('分类'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('搜索'));
      await tester.pumpAndSettle();
      // SearchPage remains mounted inside IndexedStack (not disposed/rebuilt).
      expect(find.byType(SearchPage, skipOffstage: false), findsOneWidget);

      // Verify ImmersiveHomePage pauses when active=false and resumes when active=true.
      final homeBridge = _MultiEpBridge();
      final homeState = OvpAppState(bridge: homeBridge, skipHostBootstrap: true);
      final adapter = _FakeVideoAdapter();
      homeState.plugins = const [
        InstalledPluginVm(
          id: 'multi.src',
          name: '多集源',
          version: '1.0.0',
          kind: 'source',
          enabled: true,
          status: 'ready',
          methods: [
            'catalog.getCategories',
            'catalog.list',
            'media.getDetail',
            'media.resolvePlayback',
          ],
          canRestore: false,
          mature: false,
        ),
      ];

      Widget buildHome(bool active) => MaterialApp(
        theme: OvpTheme.dark(UiStyle.obsidian),
        home: Scaffold(
          body: ImmersiveHomePage(
            state: homeState,
            active: active,
            onOpenMedia: (_, _) {},
            onOpenPlugins: () {},
            onOpenSettings: () {},
            adapterBuilder: () => adapter,
          ),
        ),
      );

      await tester.pumpWidget(buildHome(true));
      await tester.pumpAndSettle();
      adapter.emit(
        const PlayerStateSnapshot(
          playing: true,
          position: Duration(seconds: 10),
          duration: Duration(seconds: 100),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final pausesBefore = adapter.pauseCalls;
      await tester.pumpWidget(buildHome(false));
      await tester.pump();
      expect(adapter.pauseCalls, greaterThan(pausesBefore));

      final playsBefore = adapter.playCalls;
      await tester.pumpWidget(buildHome(true));
      await tester.pump();
      expect(adapter.playCalls, greaterThan(playsBefore));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'OvpPlayerController back press closes TV drawer first and blocks exit while locked',
    (tester) async {
      final adapter = _FakeVideoAdapter();
      final controller = OvpPlayerController();

      await tester.pumpWidget(
        MaterialApp(
          theme: OvpTheme.dark(UiStyle.obsidian),
          builder: Dpad.wrap(),
          home: Scaffold(
            body: SizedBox(
              width: 960,
              height: 540,
              child: OvpPlayerSurface(
                adapter: adapter,
                controller: controller,
                title: '返回拦截测试',
                tvMode: true,
                episodes: const [
                  {'id': 'e1', 'label': '第1集'},
                ],
                activeEpisodeId: 'e1',
              ),
            ),
          ),
        ),
      );

      adapter.emit(
        const PlayerStateSnapshot(
          playing: true,
          position: Duration(seconds: 10),
          duration: Duration(seconds: 120),
        ),
      );
      await tester.pump(const Duration(seconds: 4));

      // Open TV drawer -> handleBackPress closes it and returns true.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(find.text('选集'), findsOneWidget);
      expect(controller.handleBackPress(), isTrue);
      await tester.pumpAndSettle();
      expect(find.text('选集'), findsNothing);

      // Show controls, lock screen -> handleBackPress blocks exit and shows hint.
      await tester.tapAt(const Offset(480, 270));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.byTooltip('锁定误触'));
      await tester.pump();
      expect(controller.handleBackPress(), isTrue);
      await tester.pump();
      expect(find.text('屏幕已锁定，请先点击左侧解锁'), findsOneWidget);

      // Unlock -> handleBackPress returns false so caller can exit fullscreen.
      await tester.tap(find.byTooltip('解锁屏幕'));
      await tester.pump();
      expect(controller.handleBackPress(), isFalse);
    },
  );

  testWidgets(
    'ImmersiveHomePage persists watch history via library.progress.save',
    (tester) async {
      final bridge = _MultiEpBridge();
      final state = OvpAppState(bridge: bridge, skipHostBootstrap: true);
      final adapter = _FakeVideoAdapter();
      state.plugins = const [
        InstalledPluginVm(
          id: 'multi.src',
          name: '多集源',
          version: '1.0.0',
          kind: 'source',
          enabled: true,
          status: 'ready',
          methods: [
            'catalog.getCategories',
            'catalog.list',
            'media.getDetail',
            'media.resolvePlayback',
          ],
          canRestore: false,
          mature: false,
        ),
      ];

      Widget buildHome(bool active) => MaterialApp(
        theme: OvpTheme.dark(UiStyle.obsidian),
        home: Scaffold(
          body: ImmersiveHomePage(
            state: state,
            active: active,
            onOpenMedia: (_, _) {},
            onOpenPlugins: () {},
            onOpenSettings: () {},
            adapterBuilder: () => adapter,
          ),
        ),
      );

      await tester.pumpWidget(buildHome(true));
      await tester.pumpAndSettle();

      adapter.emit(
        const PlayerStateSnapshot(
          playing: true,
          position: Duration(seconds: 15),
          duration: Duration(seconds: 120),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Deactivating triggers immediate progress save.
      await tester.pumpWidget(buildHome(false));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(
        bridge.hostCalls.any(
          (c) =>
              c.$1 == 'library.progress.save' &&
              c.$2['mediaId'] == 'm1' &&
              ((c.$2['progress'] as Map?)?['episodeId'] == 'ep1'),
        ),
        isTrue,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'FeedPage supports clean mode, double-tap pause, and draggable progress bar',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final bridge = _FeedAndLiveBridge();
      final state = OvpAppState(bridge: bridge, skipHostBootstrap: true);
      final adapter = _FakeVideoAdapter();

      await tester.pumpWidget(
        MaterialApp(
          theme: OvpTheme.dark(UiStyle.obsidian),
          home: FeedPage(
            state: state,
            pluginId: 'fl.src',
            onOpenMedia: (_, _) {},
            adapterBuilder: () => adapter,
          ),
        ),
      );
      await tester.pumpAndSettle();

      adapter.emit(
        const PlayerStateSnapshot(
          playing: true,
          position: Duration(seconds: 20),
          duration: Duration(seconds: 100),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('竖屏信息流'), findsOneWidget);
      expect(find.byType(Slider), findsOneWidget);

      // Single tap toggles clean mode.
      await tester.tapAt(const Offset(195, 360));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('竖屏信息流'), findsNothing);

      await tester.tapAt(const Offset(195, 360));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('竖屏信息流'), findsOneWidget);

      // Double tap pauses.
      await tester.tapAt(const Offset(195, 360));
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tapAt(const Offset(195, 360));
      await tester.pump(const Duration(milliseconds: 350));
      expect(adapter.pauseCalls, greaterThanOrEqualTo(1));

      // Drag progress bar seeks forward.
      await tester.drag(find.byType(Slider), const Offset(100, 0));
      await tester.pump();
      expect(adapter.lastSeek, isNotNull);
      expect(adapter.lastSeek!, greaterThan(const Duration(seconds: 20)));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('LivePage toggles fullscreen and restores inline on back', (
    tester,
  ) async {
    final bridge = _FeedAndLiveBridge();
    final state = OvpAppState(bridge: bridge, skipHostBootstrap: true);
    final adapter = _FakeVideoAdapter();

    await tester.pumpWidget(
      MaterialApp(
        theme: OvpTheme.dark(UiStyle.obsidian),
        builder: Dpad.wrap(),
        home: LivePage(
          state: state,
          pluginId: 'fl.src',
          adapterBuilder: () => adapter,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('测试频道1'));
    await tester.pumpAndSettle();
    expect(adapter.openedUrls, ['http://127.0.0.1:18080/live1.m3u8']);

    await tester.tap(find.byTooltip('横屏全屏'));
    await tester.pump();
    expect(find.byTooltip('退出全屏').first, findsOneWidget);
    expect(find.text('测试频道1').hitTestable(), findsOneWidget);

    await tester.tap(find.byTooltip('退出全屏').first);
    await tester.pump();
    expect(find.byTooltip('横屏全屏'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('D-pad arrows move across TV side rail after async TV detection', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final state = OvpAppState(bridge: _FakeBridge(), skipHostBootstrap: true);
    state.tvModePref = TvModePref.auto;
    state.detectedTvDevice = false;

    // Frame 1: before async isTvDevice() completes.
    await tester.pumpWidget(OvpApp(state: state));
    await tester.pump();

    // Async bootstrap resolves TV mode = true.
    state.detectedTvDevice = true;
    state.updatePrefs(tvModePref: TvModePref.auto);
    await tester.pumpAndSettle();

    expect(find.text('LuminaPlay TV'), findsOneWidget);
    expect(state.currentTab, AppTab.home);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(state.currentTab, AppTab.search);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(state.currentTab, AppTab.category);
  });

  test('OvpAppState granular notifiers isolate library/tab/search updates and dedupe coverRefs', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    final state = OvpAppState(bridge: _FakeBridge(), skipHostBootstrap: true);
    var themeHits = 0;
    var shellHits = 0;
    var libraryHits = 0;
    var searchHits = 0;
    state.themeNotifier.addListener(() => themeHits++);
    state.shellNotifier.addListener(() => shellHits++);
    state.libraryNotifier.addListener(() => libraryHits++);
    state.searchHistoryNotifier.addListener(() => searchHits++);

    await state.refreshLibrarySnapshot();
    expect(libraryHits, 1);
    expect(themeHits, 0);
    expect(shellHits, 0);
    expect(searchHits, 0);

    state.setTab(AppTab.search);
    expect(shellHits, 1);
    expect(themeHits, 0);
    expect(libraryHits, 1);
    // Re-selecting same tab is a no-op.
    state.setTab(AppTab.search);
    expect(shellHits, 1);

    state.addSearchHistory('matrix');
    expect(searchHits, 1);
    expect(themeHits, 0);
    expect(shellHits, 1);

    state.rememberCoverRef('src.a', 'm1', {'url': 'https://example.com/1.jpg'});
    state.rememberCoverRef('src.a', 'm1', {'url': 'https://example.com/1.jpg'});
    expect(
      state.coverRefFor('src.a', 'm1'),
      {'url': 'https://example.com/1.jpg'},
    );
    await state.flushCoverRefsNow();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('ovp.coverRefs'), contains('https://example.com/1.jpg'));
    state.dispose();
  });

  testWidgets('OvpPlayerSurface updates position via notifier and shows skip intro on boundary', (tester) async {
    final adapter = _FakeVideoAdapter();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: OvpPlayerSurface(
            adapter: adapter,
            title: '性能优化测试片',
            skip: const {'introEndSec': 90},
          ),
        ),
      ),
    );
    adapter.emit(
      const PlayerStateSnapshot(
        playing: true,
        position: Duration(seconds: 12),
        duration: Duration(seconds: 300),
      ),
    );
    await tester.pump(Duration.zero);
    expect(find.text('00:12'), findsOneWidget);
    expect(find.text('跳过片头'), findsOneWidget);

    adapter.emit(
      const PlayerStateSnapshot(
        playing: true,
        position: Duration(seconds: 45),
        duration: Duration(seconds: 300),
      ),
    );
    await tester.pump(Duration.zero);
    expect(find.text('00:45'), findsOneWidget);
    expect(find.text('跳过片头'), findsOneWidget);

    // Crossing out of intro window hides the skip pill cleanly.
    adapter.emit(
      const PlayerStateSnapshot(
        playing: true,
        position: Duration(seconds: 95),
        duration: Duration(seconds: 300),
      ),
    );
    await tester.pump(Duration.zero);
    expect(find.text('01:35'), findsOneWidget);
    expect(find.text('跳过片头'), findsNothing);
    // Clean up auto-hide/heartbeat timers before test ends.
    await tester.pumpWidget(const SizedBox.shrink());
    await adapter.dispose();
  });

  test('MediaKitVideoPlayerAdapter filters non-fatal audio-device errors on iOS Simulator', () {
    expect(
      MediaKitVideoPlayerAdapter.isNonFatalMediaKitError(
        'Could not open/initialize audio device -> no sound.',
      ),
      isTrue,
    );
    expect(
      MediaKitVideoPlayerAdapter.isNonFatalMediaKitError(
        'Failed to open http://127.0.0.1/bad.m3u8',
      ),
      isFalse,
    );
    expect(
      MediaKitVideoPlayerAdapter.isNonFatalMediaKitError(
        'Failed to allocate AVHWDeviceContext.',
      ),
      isTrue,
    );
    expect(
      MediaKitVideoPlayerAdapter.isNonFatalMediaKitError(
        'Cannot load libcuda.so.1',
      ),
      isTrue,
    );
    expect(
      MediaKitVideoPlayerAdapter.isNonFatalMediaKitError(
        'd3d11va hardware decoding failed, falling back to software',
      ),
      isTrue,
    );
    expect(
      MediaKitVideoPlayerAdapter.isNonFatalMediaKitError(
        'Invalid data found when processing input',
      ),
      isFalse,
    );
    expect(
      MediaKitVideoPlayerAdapter.resolveDesktopHwdec(
        os: 'windows',
        mode: 'auto',
      ),
      'auto-copy',
    );
    expect(
      MediaKitVideoPlayerAdapter.resolveDesktopHwdec(
        os: 'windows',
        mode: 'software',
      ),
      'no',
    );
    expect(
      MediaKitVideoPlayerAdapter.resolveDesktopHwdec(
        os: 'windows',
        mode: 'hardware',
      ),
      'auto',
    );
    expect(
      MediaKitVideoPlayerAdapter.resolveDesktopHwdec(
        os: 'macos',
        mode: 'auto',
      ),
      'auto-safe',
    );
    expect(
      MediaKitVideoPlayerAdapter.resolveDesktopHwdec(
        os: 'android',
        mode: 'auto',
      ),
      isNull,
    );
  });

  test('OvpAppState persists desktopDecodeMode and syncs adapter preference', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    addTearDown(() => MediaKitVideoPlayerAdapter.preferredHwdecMode = 'auto');

    final state = OvpAppState(bridge: _FakeBridge(), skipHostBootstrap: true);
    state.updatePrefs(desktopDecodeMode: DesktopDecodeMode.software);
    expect(MediaKitVideoPlayerAdapter.preferredHwdecMode, 'software');
    await Future<void>.delayed(const Duration(milliseconds: 20));

    MediaKitVideoPlayerAdapter.preferredHwdecMode = 'auto';
    final reloaded = OvpAppState(bridge: _FakeBridge(), skipHostBootstrap: true);
    await reloaded.bootstrap();
    expect(reloaded.desktopDecodeMode, DesktopDecodeMode.software);
    expect(MediaKitVideoPlayerAdapter.preferredHwdecMode, 'software');
    state.dispose();
    reloaded.dispose();
  });

  testWidgets('ImmersiveHomePage reloads queue and switches playback when homeSourceIds changes', (tester) async {
    final bridge = _DualHomeSourceBridge();
    final state = OvpAppState(bridge: bridge, skipHostBootstrap: true);
    state.plugins = const [
      InstalledPluginVm(
        id: 'src.a',
        name: '源A',
        version: '1.0.0',
        kind: 'source',
        enabled: true,
        status: 'ready',
        methods: ['feed.list', 'media.getDetail', 'media.resolvePlayback'],
        canRestore: false,
        mature: false,
      ),
      InstalledPluginVm(
        id: 'src.b',
        name: '源B',
        version: '1.0.0',
        kind: 'source',
        enabled: true,
        status: 'ready',
        methods: ['feed.list', 'media.getDetail', 'media.resolvePlayback'],
        canRestore: false,
        mature: false,
      ),
    ];
    state.homeMode = HomeMode.single;
    state.homeSourceIds = ['src.a'];
    final adapter = _FakeVideoAdapter();

    Widget buildHome(bool active) => MaterialApp(
      home: Scaffold(
        body: ImmersiveHomePage(
          state: state,
          active: active,
          adapterBuilder: () => adapter,
          onOpenMedia: (_, _) {},
          onOpenPlugins: () {},
          onOpenSettings: () {},
        ),
      ),
    );

    await tester.pumpWidget(buildHome(true));
    await tester.pumpAndSettle();
    expect(find.text('来自源A的视频'), findsOneWidget);
    expect(adapter.openedUrls, ['http://127.0.0.1:9999/src-a.m3u8']);

    // Simulate navigating away to Settings, switching source to src.b, and returning.
    await tester.pumpWidget(buildHome(false));
    await tester.pump();
    state.updatePrefs(homeMode: HomeMode.single, homeSourceIds: ['src.b']);
    await tester.pump();
    await tester.pumpWidget(buildHome(true));
    await tester.pumpAndSettle();

    expect(find.text('来自源B的视频'), findsOneWidget);
    expect(find.text('来自源A的视频'), findsNothing);
    expect(adapter.openedUrls.last, 'http://127.0.0.1:9999/src-b.m3u8');
    state.dispose();
  });

  test('OvpAppState history settings link with ContentScope and persist', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});

    final state = OvpAppState(bridge: _FakeBridge(), skipHostBootstrap: true);
    state.plugins = const [
      InstalledPluginVm(
        id: 'src.std',
        name: '标准源',
        version: '1.0.0',
        kind: 'source',
        enabled: true,
        status: 'ready',
        methods: ['catalog.list'],
        canRestore: false,
        mature: false,
      ),
      InstalledPluginVm(
        id: 'src.mat',
        name: 'Mature源',
        version: '1.0.0',
        kind: 'source',
        enabled: true,
        status: 'ready',
        methods: ['catalog.list'],
        canRestore: false,
        mature: true,
      ),
    ];

    // Defaults
    expect(state.recordWatchHistory, isTrue);
    expect(state.showContinueWatching, isTrue);
    expect(state.effectiveShowContinueWatching, isTrue);
    expect(state.historyScopeMode, HistoryScopeMode.followScope);
    expect(state.contentScope, ContentScope.standard);

    // followScope + standard hides mature, allows standard & unknown IDs
    expect(state.isHistoryPluginAllowed('src.std'), isTrue);
    expect(state.isHistoryPluginAllowed('src.unknown'), isTrue);
    expect(state.isHistoryPluginAllowed('src.mat'), isFalse);
    expect(state.shouldRecordHistoryForPlugin('src.mat'), isFalse);

    // followScope + full allows mature
    state.updatePrefs(contentScope: ContentScope.full);
    expect(state.isHistoryPluginAllowed('src.mat'), isTrue);
    expect(state.shouldRecordHistoryForPlugin('src.mat'), isTrue);

    // standardOnly blocks mature even in full scope
    state.updatePrefs(historyScopeMode: HistoryScopeMode.standardOnly);
    expect(state.isHistoryPluginAllowed('src.mat'), isFalse);
    expect(state.shouldRecordHistoryForPlugin('src.mat'), isFalse);

    // all allows mature even in standard scope
    state.updatePrefs(
      contentScope: ContentScope.standard,
      historyScopeMode: HistoryScopeMode.all,
    );
    expect(state.isHistoryPluginAllowed('src.mat'), isTrue);
    expect(state.shouldRecordHistoryForPlugin('src.mat'), isTrue);

    // Disabling recordWatchHistory disables effectiveShowContinueWatching & recording
    state.updatePrefs(recordWatchHistory: false);
    expect(state.effectiveShowContinueWatching, isFalse);
    expect(state.shouldRecordHistoryForPlugin('src.std'), isFalse);
    expect(state.shouldRecordHistoryForPlugin('src.mat'), isFalse);

    // Also persist showContinueWatching: false and verify reload
    state.updatePrefs(
      showContinueWatching: false,
      historyScopeMode: HistoryScopeMode.standardOnly,
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final reloaded = OvpAppState(bridge: _FakeBridge(), skipHostBootstrap: true);
    await reloaded.bootstrap();
    expect(reloaded.recordWatchHistory, isFalse);
    expect(reloaded.showContinueWatching, isFalse);
    expect(reloaded.effectiveShowContinueWatching, isFalse);
    expect(reloaded.historyScopeMode, HistoryScopeMode.standardOnly);
    state.dispose();
    reloaded.dispose();
  });

  testWidgets(
    'ImmersiveHomePage skips library.progress.save when disabled or blocked by scope',
    (tester) async {
      // Case 1: recordWatchHistory == false
      final bridge1 = _MultiEpBridge();
      final state1 = OvpAppState(bridge: bridge1, skipHostBootstrap: true);
      state1.recordWatchHistory = false;
      final adapter1 = _FakeVideoAdapter();
      state1.plugins = const [
        InstalledPluginVm(
          id: 'multi.src',
          name: '多集源',
          version: '1.0.0',
          kind: 'source',
          enabled: true,
          status: 'ready',
          methods: [
            'catalog.getCategories',
            'catalog.list',
            'media.getDetail',
            'media.resolvePlayback',
          ],
          canRestore: false,
          mature: false,
        ),
      ];

      Widget buildHome(OvpAppState s, _FakeVideoAdapter a, bool active) =>
          MaterialApp(
            theme: OvpTheme.dark(UiStyle.obsidian),
            home: Scaffold(
              body: ImmersiveHomePage(
                state: s,
                active: active,
                onOpenMedia: (_, _) {},
                onOpenPlugins: () {},
                onOpenSettings: () {},
                adapterBuilder: () => a,
              ),
            ),
          );

      await tester.pumpWidget(buildHome(state1, adapter1, true));
      await tester.pumpAndSettle();
      adapter1.emit(
        const PlayerStateSnapshot(
          playing: true,
          position: Duration(seconds: 20),
          duration: Duration(seconds: 120),
        ),
      );
      await tester.pump();
      await tester.pumpWidget(buildHome(state1, adapter1, false));
      await tester.pump(const Duration(milliseconds: 50));

      expect(
        bridge1.hostCalls.where((c) => c.$1 == 'library.progress.save'),
        isEmpty,
      );

      // Case 2: mature plugin under HistoryScopeMode.standardOnly even in full scope
      final bridge2 = _MultiEpBridge();
      final state2 = OvpAppState(bridge: bridge2, skipHostBootstrap: true);
      state2.contentScope = ContentScope.full;
      state2.historyScopeMode = HistoryScopeMode.standardOnly;
      final adapter2 = _FakeVideoAdapter();
      state2.plugins = const [
        InstalledPluginVm(
          id: 'multi.src',
          name: 'Mature多集源',
          version: '1.0.0',
          kind: 'source',
          enabled: true,
          status: 'ready',
          methods: [
            'catalog.getCategories',
            'catalog.list',
            'media.getDetail',
            'media.resolvePlayback',
          ],
          canRestore: false,
          mature: true,
        ),
      ];

      await tester.pumpWidget(buildHome(state2, adapter2, true));
      await tester.pumpAndSettle();
      adapter2.emit(
        const PlayerStateSnapshot(
          playing: true,
          position: Duration(seconds: 20),
          duration: Duration(seconds: 120),
        ),
      );
      await tester.pump();
      await tester.pumpWidget(buildHome(state2, adapter2, false));
      await tester.pump(const Duration(milliseconds: 50));

      expect(
        bridge2.hostCalls.where((c) => c.$1 == 'library.progress.save'),
        isEmpty,
      );
      state1.dispose();
      state2.dispose();
    },
  );

  testWidgets(
    'BrowsePage and LibraryPage filter history by toggles and content scope',
    (tester) async {
      final state = OvpAppState(bridge: _FakeBridge(), skipHostBootstrap: true);
      state.plugins = const [
        InstalledPluginVm(
          id: 'src.std',
          name: '标准片源',
          version: '1.0.0',
          kind: 'source',
          enabled: true,
          status: 'ready',
          methods: ['catalog.getCategories', 'catalog.list'],
          canRestore: false,
          mature: false,
        ),
        InstalledPluginVm(
          id: 'src.mat',
          name: 'Mature片源',
          version: '1.0.0',
          kind: 'source',
          enabled: true,
          status: 'ready',
          methods: ['catalog.getCategories', 'catalog.list'],
          canRestore: false,
          mature: true,
        ),
      ];
      state.librarySnapshot = {
        'favorites': <String, Object?>{},
        'history': <String, Object?>{
          'src.std::m1': {
            'pluginId': 'src.std',
            'mediaId': 'm1',
            'title': '标准剧集记录',
            'lastProgress': {
              'episodeId': 'ep1',
              'episodeLabel': '第1集',
              'positionSec': 40,
              'durationSec': 120,
              'updatedAtMs': 2000,
            },
          },
          'src.mat::m2': {
            'pluginId': 'src.mat',
            'mediaId': 'm2',
            'title': 'Mature剧集记录',
            'lastProgress': {
              'episodeId': 'ep1',
              'episodeLabel': '第1集',
              'positionSec': 60,
              'durationSec': 120,
              'updatedAtMs': 3000,
            },
          },
        },
        'sourceLinks': <Object?>[],
      };

      // 1. BrowsePage under standard + followScope hides mature history
      await tester.pumpWidget(
        MaterialApp(
          theme: OvpTheme.dark(UiStyle.obsidian),
          home: Scaffold(
            body: ListenableBuilder(
              listenable: state.libraryNotifier,
              builder: (_, _) => BrowsePage(
                state: state,
                onOpenMedia: (_, _) {},
                onOpenFeed: (_) {},
                onOpenLive: (_) {},
                onOpenArticles: (_) {},
                onOpenPlugins: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('继续观看'), findsNothing);
      expect(find.text('标准剧集记录'), findsNothing);
      expect(find.text('Mature剧集记录'), findsNothing);

      // 2. LibraryPage still filters watch history by content scope and toggles
      state.updatePrefs(
        contentScope: ContentScope.standard,
        historyScopeMode: HistoryScopeMode.followScope,
        showContinueWatching: false,
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: OvpTheme.dark(UiStyle.obsidian),
          home: Scaffold(
            body: ListenableBuilder(
              listenable: state.libraryNotifier,
              builder: (_, _) => LibraryPage(
                state: state,
                onOpenMedia: (_, _) {},
                onOpenPlugins: () {},
                onOpenSettings: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('观看历史'));
      await tester.pumpAndSettle();
      expect(find.text('标准剧集记录'), findsOneWidget);
      expect(find.text('Mature剧集记录'), findsNothing);

      // Switching to full reveals mature history in LibraryPage
      state.updatePrefs(contentScope: ContentScope.full);
      await tester.pumpAndSettle();
      expect(find.text('Mature剧集记录'), findsOneWidget);

      // Turning off recordWatchHistory hides list and shows disabled banner
      state.updatePrefs(recordWatchHistory: false);
      await tester.pumpAndSettle();
      expect(find.text('观看历史已关闭'), findsOneWidget);
      expect(find.text('标准剧集记录'), findsNothing);
      expect(find.text('Mature剧集记录'), findsNothing);
      state.dispose();
    },
  );

  testWidgets('SettingsPage toggles history and scope linkage in mobile and TV modes', (
    tester,
  ) async {
    final state = OvpAppState(bridge: _FakeBridge(), skipHostBootstrap: true);

    // Mobile / Desktop mode
    await tester.pumpWidget(
      MaterialApp(
        theme: OvpTheme.dark(UiStyle.obsidian),
        home: ListenableBuilder(
          listenable: state,
          builder: (_, _) => SettingsPage(state: state),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final scrollable = find.byType(Scrollable).first;
    await tester.scrollUntilVisible(
      find.text('历史与内容范围联动'),
      200,
      scrollable: scrollable,
    );
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('继续观看'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('继续观看'));
    await tester.pumpAndSettle();
    expect(state.showContinueWatching, isFalse);
    expect(state.recordWatchHistory, isTrue);

    await tester.ensureVisible(find.text('观看历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('观看历史'));
    await tester.pumpAndSettle();
    expect(state.recordWatchHistory, isFalse);
    expect(state.effectiveShowContinueWatching, isFalse);

    await tester.ensureVisible(
      find.byKey(const ValueKey('historyScopeMode-followScope')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('historyScopeMode-followScope')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('仅标准内容').last);
    await tester.pumpAndSettle();
    expect(state.historyScopeMode, HistoryScopeMode.standardOnly);

    // TV mode
    state.updatePrefs(
      tvModePref: TvModePref.on,
      recordWatchHistory: true,
      showContinueWatching: true,
      historyScopeMode: HistoryScopeMode.followScope,
    );
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.text('历史与内容范围联动'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('观看历史'));
    await tester.pumpAndSettle();
    expect(state.recordWatchHistory, isFalse);

    await tester.tap(find.text('继续观看'));
    await tester.pumpAndSettle();
    expect(state.recordWatchHistory, isTrue);
    expect(state.showContinueWatching, isTrue);

    await tester.tap(find.text('历史与内容范围联动'));
    await tester.pumpAndSettle();
    expect(state.historyScopeMode, HistoryScopeMode.standardOnly);
    await tester.tap(find.text('历史与内容范围联动'));
    await tester.pumpAndSettle();
    expect(state.historyScopeMode, HistoryScopeMode.all);
    state.dispose();
  });

  testWidgets(
    'Desktop OvpPlayerSurface shows wide controls, switches lines, and handles shortcuts',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final adapter = _FakeVideoAdapter();
      addTearDown(adapter.dispose);
      String? pickedPlaylist;
      int? pickedStream;
      var toggledFullscreen = 0;
      var exitedFullscreen = 0;
      var episodesOpened = 0;
      var prevPressed = 0;

      await tester.pumpWidget(
        MaterialApp(
          theme: OvpTheme.dark(UiStyle.obsidian),
          home: Scaffold(
            body: SizedBox(
              width: 900,
              height: 500,
              child: OvpPlayerSurface(
                adapter: adapter,
                title: '桌面播放器测试',
                fullscreen: true,
                playlists: const [
                  {'id': 'p1', 'label': '高速线路'},
                  {'id': 'p2', 'label': '备用线路'},
                ],
                activePlaylistId: 'p1',
                onSelectPlaylist: (id) => pickedPlaylist = id,
                episodes: const [
                  {'id': 'e1', 'label': '第1集'},
                  {'id': 'e2', 'label': '第2集'},
                ],
                activeEpisodeId: 'e1',
                onOpenEpisodesSheet: () => episodesOpened++,
                streams: const [
                  {'index': 0, 'label': '1080P'},
                  {'index': 1, 'label': '720P'},
                ],
                selectedStreamIndex: 0,
                onSelectStream: (idx) => pickedStream = idx,
                onPreviousEpisode: () => prevPressed++,
                onNextEpisode: () {},
                onToggleFullscreen: () => toggledFullscreen++,
                onBackFullscreen: () => exitedFullscreen++,
              ),
            ),
          ),
        ),
      );
      adapter.emit(
        const PlayerStateSnapshot(
          playing: true,
          muted: false,
          volume: 0.7,
          position: Duration(seconds: 25),
          duration: Duration(seconds: 120),
        ),
      );
      await tester.pump();

      // Wide bar exposes 选集, 换线, 上一集, and volume slider.
      expect(find.text('选集'), findsOneWidget);
      expect(find.text('换线'), findsOneWidget);
      expect(find.byTooltip('上一集'), findsOneWidget);
      expect(find.byType(Slider), findsNWidgets(2)); // seek + volume

      await tester.tap(find.byTooltip('上一集'));
      await tester.pump();
      expect(prevPressed, 1);

      await tester.tap(find.text('选集'));
      await tester.pump();
      expect(episodesOpened, 1);

      await tester.tap(find.text('换线'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('线路 · 备用线路'));
      await tester.pumpAndSettle();
      expect(pickedPlaylist, 'p2');

      await tester.tap(find.text('换线'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('720P'));
      await tester.pumpAndSettle();
      expect(pickedStream, 1);

      // Desktop shortcuts: M mute, F toggle fullscreen, Escape exit fullscreen.
      await tester.sendKeyEvent(LogicalKeyboardKey.keyM);
      await tester.pump();
      expect(adapter.mutedCalls.last, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
      await tester.pump();
      expect(toggledFullscreen, 1);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(exitedFullscreen, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Desktop MediaDetailPage shows split-pane line, stream, and episode panel',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final bridge = _DesktopPlaybackBridge();
      final state = OvpAppState(bridge: bridge, skipHostBootstrap: true);
      state.tvModePref = TvModePref.off;
      final adapter = _FakeVideoAdapter();

      await tester.pumpWidget(
        MaterialApp(
          theme: OvpTheme.dark(UiStyle.obsidian),
          builder: Dpad.wrap(),
          home: MediaDetailPage(
            state: state,
            pluginId: 'desk.src',
            mediaId: 'dm1',
            adapterBuilder: () => adapter,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump();

      // Side panel displays playlists, streams, and episodes simultaneously.
      expect(find.text('播放线路'), findsOneWidget);
      expect(find.text('清晰度 / 候选流'), findsOneWidget);
      expect(find.text('高速线路'), findsOneWidget);
      expect(find.text('备用线路'), findsOneWidget);
      expect(find.text('1080P'), findsOneWidget);
      expect(find.text('720P'), findsOneWidget);
      // In-player desktop bar also shows 选集 & 换线 inline.
      expect(find.byTooltip('选集'), findsOneWidget);
      expect(find.byTooltip('换线'), findsOneWidget);

      // Switching playlist preserves episode index & triggers media.prepare with new playlistId.
      await tester.tap(find.text('备用线路'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      expect(
        bridge.hostCalls.any(
          (c) =>
              c.$1 == 'media.prepare' &&
              ((c.$2['args'] as Map?)?['playlistId'] == 'pl2'),
        ),
        isTrue,
      );

      // Switching candidate stream sends streamIndex: 1.
      await tester.tap(find.text('720P'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      expect(
        bridge.hostCalls.any(
          (c) => c.$1 == 'media.prepare' && c.$2['streamIndex'] == 1,
        ),
        isTrue,
      );

      // Fullscreen keeps 选集 & 换线 accessible.
      await tester.tap(find.text('全屏播放'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byIcon(Icons.arrow_back_rounded), findsOneWidget);
      expect(find.byIcon(Icons.fullscreen_exit), findsOneWidget);
      expect(find.byTooltip('选集'), findsOneWidget);
      expect(find.byTooltip('换线'), findsOneWidget);
      expect(tester.takeException(), isNull);
      state.dispose();
    },
  );

  testWidgets(
    'Desktop ImmersiveHomePage opens line sheet and switches speed without overflow',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final bridge = _DesktopPlaybackBridge();
      final state = OvpAppState(bridge: bridge, skipHostBootstrap: true);
      state.plugins = const [
        InstalledPluginVm(
          id: 'desk.src',
          name: '桌面源',
          version: '1.0.0',
          kind: 'source',
          enabled: true,
          status: 'ready',
          methods: [
            'catalog.getCategories',
            'catalog.list',
            'media.getDetail',
            'media.resolvePlayback',
          ],
          canRestore: false,
          mature: false,
        ),
      ];
      final adapter = _FakeVideoAdapter();

      await tester.pumpWidget(
        MaterialApp(
          theme: OvpTheme.dark(UiStyle.obsidian),
          home: Scaffold(
            body: ImmersiveHomePage(
              state: state,
              active: true,
              onOpenMedia: (_, _) {},
              onOpenPlugins: () {},
              onOpenSettings: () {},
              adapterBuilder: () => adapter,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Switch speed to 1.5x via right-rail menu.
      await tester.tap(find.byTooltip('倍速'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('1.5x'));
      await tester.pumpAndSettle();
      expect(adapter.rateCalls.last, 1.5);

      // Open 换线 sheet and switch stream to 720P (streamIndex: 1).
      await tester.tap(find.byTooltip('换线'));
      await tester.pumpAndSettle();
      expect(find.text('换线与清晰度'), findsOneWidget);
      await tester.tap(find.text('720P'));
      await tester.pumpAndSettle();
      expect(
        bridge.hostCalls.any(
          (c) => c.$1 == 'media.prepare' && c.$2['streamIndex'] == 1,
        ),
        isTrue,
      );
      expect(tester.takeException(), isNull);
      state.dispose();
    },
  );

  test('OvpAppState.callPlugin strips null top-level arguments', () async {
    final bridge = _FakeBridge();
    final state = OvpAppState(bridge: bridge, skipHostBootstrap: true);
    await state.callPlugin('src.test', 'catalog.list', {
      'cursor': null,
      'limit': 20,
      'categoryId': 'all',
    });
    final call = bridge.hostCalls.last;
    expect(call.$1, 'plugins.call');
    final dispatchedArgs = call.$2['args'] as Map<String, Object?>;
    expect(dispatchedArgs.containsKey('cursor'), isFalse);
    expect(dispatchedArgs['limit'], 20);
    expect(dispatchedArgs['categoryId'], 'all');
    state.dispose();
  });

  testWidgets(
    'ImmersiveHomePage falls back from failing home.getSections and category to working catalog category',
    (tester) async {
      final bridge = _FallbackHomeBridge();
      final state = OvpAppState(bridge: bridge, skipHostBootstrap: true);
      state.plugins = const [
        InstalledPluginVm(
          id: 'fb.src',
          name: '回退测试源',
          version: '1.0.0',
          kind: 'source',
          enabled: true,
          status: 'ready',
          methods: [
            'home.getSections',
            'catalog.getCategories',
            'catalog.list',
            'media.getDetail',
            'media.resolvePlayback',
          ],
          canRestore: false,
          mature: false,
        ),
      ];
      final adapter = _FakeVideoAdapter();

      await tester.pumpWidget(
        MaterialApp(
          theme: OvpTheme.dark(UiStyle.obsidian),
          home: Scaffold(
            body: ImmersiveHomePage(
              state: state,
              active: true,
              onOpenMedia: (_, _) {},
              onOpenPlugins: () {},
              onOpenSettings: () {},
              adapterBuilder: () => adapter,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('回退成功影片'), findsOneWidget);
      expect(find.textContaining('422'), findsNothing);
      expect(adapter.openedUrls, ['http://127.0.0.1:18080/fallback-ep1.m3u8']);
      state.dispose();
    },
  );

  testWidgets(
    'OhosAvPlayerAdapter isolates multi-instance events and sizes Texture',
    (tester) async {
      const methodChannel = MethodChannel('dev.ovp/avplayer');
      const eventChannel = EventChannel('dev.ovp/avplayer/events');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

      final calls = <MethodCall>[];
      var nextTid = 101;
      messenger.setMockMethodCallHandler(methodChannel, (call) async {
        calls.add(call);
        if (call.method == 'open') return nextTid++;
        return null;
      });
      messenger.setMockStreamHandler(
        eventChannel,
        MockStreamHandler.inline(onListen: (_, _) {}),
      );
      addTearDown(() {
        messenger.setMockMethodCallHandler(methodChannel, null);
        messenger.setMockStreamHandler(eventChannel, null);
      });

      final a = OhosAvPlayerAdapter();
      final b = OhosAvPlayerAdapter();
      expect(a.playerId, isNot(equals(b.playerId)));

      await tester.runAsync(() async {
        await a.open(url: 'https://example.com/a.m3u8');
        await b.open(url: 'https://example.com/b.m3u8');
        expect(a.textureId, 101);
        expect(b.textureId, 102);

        const codec = StandardMethodCodec();
        Future<void> sendEvent(Map<String, Object?> payload) async {
          await messenger.handlePlatformMessage(
            eventChannel.name,
            codec.encodeSuccessEnvelope(payload),
            (_) {},
          );
        }

        await Future<void>.delayed(Duration.zero);
        await sendEvent({
          'playerId': a.playerId,
          'playing': true,
          'buffering': false,
          'positionMs': 1500,
          'bufferedAheadMs': 6000,
          'durationMs': 120000,
          'rate': 1.25,
          'volume': 0.8,
          'muted': false,
          'videoWidth': 1920,
          'videoHeight': 1080,
        });
        await sendEvent({
          'playerId': b.playerId,
          'playing': false,
          'buffering': true,
          'positionMs': 500,
          'bufferedAheadMs': 1000,
          'durationMs': 60000,
          'rate': 1.0,
          'volume': 0.5,
          'muted': true,
          'videoWidth': 1080,
          'videoHeight': 1920,
        });
      });

      expect(a.currentSnapshot.playing, isTrue);
      expect(a.currentSnapshot.bufferedAhead, const Duration(seconds: 6));
      expect(a.currentSnapshot.position, const Duration(milliseconds: 1500));
      expect(b.currentSnapshot.playing, isFalse);
      expect(b.currentSnapshot.bufferedAhead, const Duration(seconds: 1));
      expect(b.currentSnapshot.muted, isTrue);

      await tester.pumpWidget(
        MaterialApp(
          home: SizedBox(
            width: 390,
            height: 844,
            child: buildAdapterVideoWidget(a, fit: BoxFit.contain),
          ),
        ),
      );
      final texFinder = find.byType(Texture);
      expect(texFinder, findsOneWidget);
      expect(tester.widget<Texture>(texFinder).textureId, 101);
      final texSize = tester.getSize(find.ancestor(
        of: texFinder,
        matching: find.byType(SizedBox),
      ).first);
      expect(texSize.width, 1920);
      expect(texSize.height, 1080);

      // Unmount widget before disposing ValueNotifier inside adapter.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        await a.dispose();
        await b.dispose();
      });
      final openCalls = calls.where((c) => c.method == 'open').toList();
      expect(openCalls.length, 2);
      expect(
        (openCalls[0].arguments as Map)['playerId'],
        equals(a.playerId),
      );
      expect(
        (openCalls[1].arguments as Map)['playerId'],
        equals(b.playerId),
      );
    },
  );

  testWidgets(
    'Lumina Glass tokens cover all styles and LuminaGlassBox toggles BackdropFilter',
    (tester) async {
      for (final style in UiStyle.values) {
        for (final brightness in Brightness.values) {
          final palette = OvpColors.forStyle(style, brightness);
          expect(palette.auraPrimary.a, greaterThan(0));
          expect(palette.auraSecondary.a, greaterThan(0));
          expect(palette.glassFill.a, greaterThan(0));
          expect(palette.glassBorder.a, greaterThan(0));
          expect(palette.cardRadius, greaterThanOrEqualTo(14));
        }
      }

      await tester.pumpWidget(
        MaterialApp(
          theme: OvpTheme.dark(UiStyle.obsidian),
          home: const Scaffold(
            body: Column(
              children: [
                LuminaGlassBox(
                  useBlur: true,
                  child: Text('Blurred Glass'),
                ),
                LuminaGlassBox(
                  useBlur: false,
                  child: Text('Flat Glass'),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Blurred Glass'), findsOneWidget);
      expect(find.text('Flat Glass'), findsOneWidget);
      expect(find.byType(BackdropFilter), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}

class _FallbackHomeBridge extends _FakeBridge {
  @override
  Future<Object?> hostDispatch(
    String action, [
    Map<String, Object?> params = const {},
  ]) async {
    hostCalls.add((action, params));
    if (action == 'assets.prepare') {
      final assets = (params['assets'] as List?) ?? const [];
      return <String, Object?>{
        'sessionId': 'fb-sess-${hostCalls.length}',
        'urls': List<String>.filled(assets.length, ''),
      };
    }
    if (action == 'media.prepare') {
      return <String, Object?>{
        'kind': 'media',
        'sessionId': 'fb-play',
        'url': 'http://127.0.0.1:18080/fallback-ep1.m3u8',
      };
    }
    if (action == 'media.release') return null;
    if (action == 'plugins.call') {
      final method = params['method'];
      if (method == 'home.getSections') {
        throw StateError('[UpstreamError] 接口返回 422');
      }
      if (method == 'catalog.getCategories') {
        return <Map<String, Object?>>[
          {'id': 'all', 'label': '全部'},
          {'id': 'bad', 'label': '异常分类'},
        ];
      }
      if (method == 'catalog.list') {
        final args = (params['args'] as Map?) ?? const {};
        if (args['categoryId'] == 'bad') {
          throw StateError('[UpstreamError] 接口返回 422');
        }
        return <String, Object?>{
          'items': [
            {'id': 'fallback-1', 'title': '回退成功影片', 'episodeCount': 1},
          ],
          'next': null,
        };
      }
      if (method == 'media.getDetail') {
        return <String, Object?>{
          'id': 'fallback-1',
          'title': '回退成功影片',
          'playlists': [
            {
              'id': 'main',
              'label': '默认线路',
              'episodes': [
                {'id': 'ep1', 'label': '第1集'},
              ],
            },
          ],
        };
      }
    }
    return super.hostDispatch(action, params);
  }
}

class _DesktopPlaybackBridge extends _FakeBridge {
  @override
  Future<Object?> hostDispatch(
    String action, [
    Map<String, Object?> params = const {},
  ]) async {
    hostCalls.add((action, params));
    if (action == 'assets.prepare') {
      final assets = (params['assets'] as List?) ?? const [];
      return <String, Object?>{
        'sessionId': 'desk-sess-${hostCalls.length}',
        'urls': List<String>.filled(assets.length, ''),
      };
    }
    if (action == 'media.prepare') {
      final args = (params['args'] as Map?) ?? const {};
      final plId = args['playlistId']?.toString() ?? 'pl1';
      final eid = args['episodeId']?.toString() ?? 'ep1';
      final idx = (params['streamIndex'] as num?)?.toInt() ?? 0;
      return <String, Object?>{
        'kind': 'media',
        'sessionId': 'desk-play-$plId-$eid-$idx',
        'url': 'http://127.0.0.1:18080/$plId-$eid-$idx.m3u8',
        'streams': [
          {'index': 0, 'label': '1080P'},
          {'index': 1, 'label': '720P'},
        ],
      };
    }
    if (action == 'media.release') return null;
    if (action == 'plugins.call') {
      final method = params['method'];
      if (method == 'catalog.getCategories') {
        return <Map<String, Object?>>[
          {'id': 'all', 'label': '全部'},
        ];
      }
      if (method == 'catalog.list') {
        return <String, Object?>{
          'items': [
            {'id': 'dm1', 'title': '桌面测试剧集', 'episodeCount': 2},
          ],
          'next': null,
        };
      }
      if (method == 'media.getDetail') {
        return <String, Object?>{
          'id': 'dm1',
          'title': '桌面测试剧集',
          'cover': 'https://example.com/dm1.jpg',
          'playlists': [
            {
              'id': 'pl1',
              'label': '高速线路',
              'episodes': [
                {'id': 'ep1', 'index': 1, 'label': '第1集'},
                {'id': 'ep2', 'index': 2, 'label': '第2集'},
              ],
            },
            {
              'id': 'pl2',
              'label': '备用线路',
              'episodes': [
                {'id': 'b_ep1', 'index': 1, 'label': '第1集'},
                {'id': 'b_ep2', 'index': 2, 'label': '第2集'},
              ],
            },
          ],
        };
      }
    }
    return super.hostDispatch(action, params);
  }
}

class _DualHomeSourceBridge extends _FakeBridge {
  @override
  Future<Object?> hostDispatch(
    String action, [
    Map<String, Object?> params = const {},
  ]) async {
    if (action == 'plugins.call') {
      final pid = params['id']?.toString() ?? '';
      final method = params['method']?.toString() ?? '';
      if (method == 'feed.list') {
        return <String, Object?>{
          'items': [
            {
              'id': pid == 'src.a' ? 'a1' : 'b1',
              'title': pid == 'src.a' ? '来自源A的视频' : '来自源B的视频',
            },
          ],
          'next': null,
        };
      }
      if (method == 'media.getDetail') {
        return <String, Object?>{
          'id': pid == 'src.a' ? 'a1' : 'b1',
          'title': pid == 'src.a' ? '来自源A的视频' : '来自源B的视频',
          'playlists': [
            {
              'id': 'main',
              'episodes': [
                {'id': 'ep1', 'label': '第1集'},
              ],
            },
          ],
        };
      }
    }
    if (action == 'media.prepare') {
      final pid = params['id']?.toString() ?? '';
      return <String, Object?>{
        'kind': 'media',
        'sessionId': 'sess-$pid',
        'url': pid == 'src.a'
            ? 'http://127.0.0.1:9999/src-a.m3u8'
            : 'http://127.0.0.1:9999/src-b.m3u8',
      };
    }
    return super.hostDispatch(action, params);
  }
}

class _SearchBridge extends _FakeBridge {
  @override
  Future<Object?> hostDispatch(
    String action, [
    Map<String, Object?> params = const {},
  ]) async {
    hostCalls.add((action, params));
    if (action == 'plugins.call' && params['method'] == 'search.search') {
      final args = (params['args'] as Map?) ?? const {};
      return <String, Object?>{
        'items': [
          {'id': 'sr-1', 'title': '搜索结果:${args['query']}'},
        ],
        'next': null,
      };
    }
    return super.hostDispatch(action, params);
  }
}

class _FeedAndLiveBridge extends _FakeBridge {
  @override
  Future<Object?> hostDispatch(
    String action, [
    Map<String, Object?> params = const {},
  ]) async {
    hostCalls.add((action, params));
    if (action == 'assets.prepare') {
      final assets = (params['assets'] as List?) ?? const [];
      return <String, Object?>{
        'sessionId': 'fl-sess-${hostCalls.length}',
        'urls': List<String>.filled(assets.length, ''),
      };
    }
    if (action == 'media.prepare') {
      return <String, Object?>{
        'kind': 'media',
        'sessionId': 'fl-play',
        'url': 'http://127.0.0.1:18080/feed1.m3u8',
      };
    }
    if (action == 'live.prepare') {
      return <String, Object?>{
        'kind': 'media',
        'sessionId': 'fl-live',
        'url': 'http://127.0.0.1:18080/live1.m3u8',
      };
    }
    if (action == 'media.release') return null;
    if (action == 'plugins.call') {
      final method = params['method'];
      if (method == 'feed.list') {
        return <String, Object?>{
          'items': [
            {
              'id': 'f1',
              'title': '测试信息流1',
              'entryEpisodeId': 'ep1',
            },
          ],
          'next': null,
        };
      }
      if (method == 'live.getGroups') {
        return <Map<String, Object?>>[
          {'id': 'g1', 'label': '央视频道'},
        ];
      }
      if (method == 'live.listChannels') {
        return <String, Object?>{
          'items': [
            {'id': 'ch1', 'name': '测试频道1'},
          ],
        };
      }
    }
    return super.hostDispatch(action, params);
  }
}

class _MultiEpBridge extends _FakeBridge {
  @override
  Future<Object?> hostDispatch(
    String action, [
    Map<String, Object?> params = const {},
  ]) async {
    hostCalls.add((action, params));
    if (action == 'assets.prepare') {
      final assets = (params['assets'] as List?) ?? const [];
      return <String, Object?>{
        'sessionId': 'mep-sess-${hostCalls.length}',
        'urls': List<String>.filled(assets.length, ''),
      };
    }
    if (action == 'media.prepare') {
      final args = (params['args'] as Map?) ?? const {};
      final eid = args['episodeId']?.toString() ?? 'ep1';
      return <String, Object?>{
        'kind': 'media',
        'sessionId': 'mep-play-$eid',
        'url': 'http://127.0.0.1:18080/$eid.m3u8',
      };
    }
    if (action == 'media.release') return null;
    if (action == 'library.favorite.upsert') return params;
    if (action == 'plugins.call') {
      final method = params['method'];
      if (method == 'catalog.getCategories') {
        return <Map<String, Object?>>[
          {'id': 'all', 'label': '全部'},
        ];
      }
      if (method == 'catalog.list') {
        return <String, Object?>{
          'items': [
            {'id': 'm1', 'title': '多集测试剧', 'episodeCount': 2},
          ],
          'next': null,
        };
      }
      if (method == 'media.getDetail') {
        final args = (params['args'] as Map?) ?? const {};
        if (args['id'] == 'missing') {
          return <String, Object?>{
            'id': 'missing',
            'title': '补全封面片',
            'cover': 'https://example.com/backfilled.jpg',
          };
        }
        return <String, Object?>{
          'id': 'm1',
          'title': '多集测试剧',
          'cover': 'https://example.com/m1.jpg',
          'playlists': [
            {
              'id': 'main',
              'label': '默认线路',
              'episodes': [
                {'id': 'ep1', 'index': 1, 'label': '第1集'},
                {'id': 'ep2', 'index': 2, 'label': '第2集'},
              ],
            },
          ],
        };
      }
    }
    return super.hostDispatch(action, params);
  }
}

class _HeroBrowseBridge extends _FakeBridge {
  @override
  Future<Object?> hostDispatch(
    String action, [
    Map<String, Object?> params = const {},
  ]) async {
    hostCalls.add((action, params));
    if (action == 'plugins.call') {
      final method = params['method'];
      if (method == 'catalog.getCategories') {
        return <Map<String, Object?>>[
          {'id': 'featured', 'label': '精选'},
        ];
      }
      if (method == 'catalog.list') {
        return <String, Object?>{
          'items': [
            {
              'id': 'm1',
              'title': '流光焦点巨制',
              'year': 2026,
              'episodeCount': 12,
              'badge': '热播',
            },
            {'id': 'm2', 'title': '海报卡片二号', 'year': 2025, 'badge': '新'},
            {'id': 'm3', 'title': '海报卡片三号标题略长测试', 'year': 2026},
          ],
          'next': null,
        };
      }
    }
    return super.hostDispatch(action, params);
  }
}

class _Batch4Bridge extends _FakeBridge {
  @override
  Future<Object?> hostDispatch(
    String action, [
    Map<String, Object?> params = const {},
  ]) async {
    hostCalls.add((action, params));
    if (action == 'plugins.logs') {
      return <String, Object?>{
        'id': params['id'],
        'text': '[INFO] 普通信息日志\n[WARN] HTTP 400 脱敏警告\n[ERROR] 严重错误日志',
      };
    }
    if (action == 'plugins.call' && params['method'] == 'account.listFavorites') {
      return <String, Object?>{
        'items': [
          {'id': 'cf1', 'title': '云端收藏片X', 'year': 2025, 'type': 'movie'},
        ],
        'next': null,
      };
    }
    return super.hostDispatch(action, params);
  }
}

class _Batch2Bridge extends _FakeBridge {
  @override
  Future<Object?> hostDispatch(
    String action, [
    Map<String, Object?> params = const {},
  ]) async {
    hostCalls.add((action, params));
    if (action == 'assets.prepare') {
      final assets = (params['assets'] as List?) ?? const [];
      return <String, Object?>{
        'sessionId': 'b2-sess-${hostCalls.length}',
        'urls': List<String>.filled(assets.length, ''),
      };
    }
    if (action == 'media.prepare') {
      return <String, Object?>{
        'kind': 'media',
        'sessionId': 'play-sess-1',
        'url': 'http://127.0.0.1:18080/home.m3u8',
      };
    }
    if (action == 'media.release') return null;
    if (action == 'plugins.call') {
      final method = params['method'];
      if (method == 'catalog.getCategories') {
        return <Map<String, Object?>>[
          {
            'id': 'movie',
            'label': '电影',
            'children': [
              {'id': 'movie-action', 'label': '动作'},
            ],
            'sorts': [
              {'id': 'hot', 'label': '最热'},
            ],
            'filters': [
              {
                'id': 'year',
                'label': '年份',
                'multiple': false,
                'options': [
                  {'id': '2025', 'label': '2025'},
                ],
              },
            ],
          },
        ];
      }
      if (method == 'catalog.list') {
        return <String, Object?>{
          'items': [
            {'id': 'c1', 'title': '分类首页片', 'cover': 'https://example.com/c1.jpg'},
          ],
          'next': null,
        };
      }
      if (method == 'home.getSections') {
        return <String, Object?>{
          'items': [
            {
              'id': 's1',
              'title': '热门精选',
              'layout': 'row',
              'imageAspect': 'portrait',
              'items': [
                {'id': 'sa', 'title': '分区影片A', 'cover': 'https://example.com/sa.jpg'},
              ],
            },
          ],
          'next': null,
        };
      }
      if (method == 'media.getDetail') {
        return <String, Object?>{
          'id': 'c1',
          'title': '分类首页片',
          'playlists': [
            {
              'id': 'main',
              'episodes': [
                {'id': 'ep1', 'index': 1, 'label': '第1集'},
              ],
            },
          ],
        };
      }
    }
    return super.hostDispatch(action, params);
  }
}

class _FakeVideoAdapter implements VideoPlayerAdapter {
  final _ctrl = StreamController<PlayerStateSnapshot>.broadcast();
  PlayerStateSnapshot _last = const PlayerStateSnapshot();
  Duration? lastSeek;
  int playCalls = 0;
  int pauseCalls = 0;
  final List<double> rateCalls = [];
  final List<String> openedUrls = [];
  final List<bool> mutedCalls = [];

  void emit(PlayerStateSnapshot snap) {
    _last = snap;
    _ctrl.add(snap);
  }

  @override
  PlayerStateSnapshot get currentSnapshot => _last;

  @override
  Stream<PlayerStateSnapshot> get stateStream => _ctrl.stream;

  @override
  MediaCapabilitiesReport probeCapabilities() =>
      const MediaCapabilitiesReport(codecs: ['h264'], formats: ['hls']);

  @override
  Future<void> open({
    required String url,
    Duration startPosition = Duration.zero,
    List<SubtitleTrackRef> subtitles = const [],
  }) async {
    openedUrls.add(url);
  }

  @override
  Future<void> play() async {
    playCalls++;
  }

  @override
  Future<void> pause() async {
    pauseCalls++;
  }

  @override
  Future<void> seek(Duration position) async {
    lastSeek = position;
  }

  @override
  Future<void> setRate(double rate) async {
    rateCalls.add(rate);
  }

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> setMuted(bool muted) async {
    mutedCalls.add(muted);
  }

  @override
  Future<void> selectSubtitle(String? trackUrl) async {}

  @override
  Future<void> dispose() async {
    await _ctrl.close();
  }
}
