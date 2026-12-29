import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../bridge/ovp_ffi_bridge.dart';
import '../platform/ovp_platform_adapter.dart';
import '../player/platform_player_adapters.dart';

enum AppTab { home, search, category, profile }

enum ThemePref { system, dark, light }

enum UiStyle { obsidian, crimson, emerald, amber, amethyst }

enum TvModePref { auto, on, off }

enum ContentScope { standard, full }

enum HistoryScopeMode { followScope, standardOnly, all }

enum DesktopDecodeMode { auto, software, hardware }

enum HomeMode { all, single, custom }

class InstalledPluginVm {
  const InstalledPluginVm({
    required this.id,
    required this.name,
    required this.version,
    required this.kind,
    required this.enabled,
    required this.status,
    required this.methods,
    required this.canRestore,
    required this.mature,
    this.description,
    this.author,
    this.homepage,
    this.errorMessage,
    this.settingsSchema = const [],
  });

  final String id;
  final String name;
  final String version;
  final String kind; // "source" | "resolver"
  final bool enabled;
  final String status;
  final List<String> methods;
  final bool canRestore;
  final bool mature;
  final String? description;
  final String? author;
  final String? homepage;
  final String? errorMessage;
  final List<Map<String, Object?>> settingsSchema;

  bool hasMethod(String name) => methods.contains(name);
  bool hasPrefix(String prefix) => methods.any((m) => m.startsWith(prefix));
  bool get isPlayableSource =>
      kind == 'source' &&
      enabled &&
      (hasMethod('media.resolvePlayback') || hasMethod('live.resolve'));

  factory InstalledPluginVm.fromJson(Map<String, Object?> j) {
    final meta = (j['meta'] as Map<String, Object?>?) ?? const {};
    final err = j['error'] as Map<String, Object?>?;
    return InstalledPluginVm(
      id: (j['id'] ?? meta['id'] ?? '').toString(),
      name: (meta['name'] ?? j['id'] ?? '').toString(),
      version: (meta['version'] ?? '0.0.0').toString(),
      kind: (meta['kind'] ?? 'source').toString(),
      enabled: j['enabled'] == true,
      status: (j['status'] ?? 'unloaded').toString(),
      methods: ((j['methods'] as List?) ?? const []).map((e) => '$e').toList(),
      canRestore: j['canRestore'] == true,
      mature: meta['mature'] == true,
      description: meta['description'] as String?,
      author: meta['author'] as String?,
      homepage: meta['homepage'] as String?,
      errorMessage: err?['message']?.toString(),
      settingsSchema: ((meta['settings'] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => e.cast<String, Object?>())
          .toList(),
    );
  }
}

class AuthPromptState {
  const AuthPromptState({required this.pluginId, required this.message});
  final String pluginId;
  final String message;
}

/// Central application store synced with SharedPreferences (UI prefs) and
/// Rust `AppHost` (plugins, local library, proxy, security, resolver prefs).
class OvpAppState extends ChangeNotifier {
  OvpAppState({required this.bridge, this.skipHostBootstrap = false});

  final OvpBridge bridge;
  final bool skipHostBootstrap;

  bool ready = false;
  String? hostError;

  // Preferences
  ThemePref themePref = ThemePref.dark;
  UiStyle uiStyle = UiStyle.obsidian;
  TvModePref tvModePref = TvModePref.auto;
  bool detectedTvDevice = false;
  AppTab startPage = AppTab.home;
  AppTab currentTab = AppTab.home;
  int cardColumns = 0; // 0 = auto, 4..8 = fixed
  bool tabIcons = true;
  bool homeAutoPlay = true;
  HomeMode homeMode = HomeMode.all;
  bool startMuted = true;
  bool tvStartMuted = false;
  bool autoNext = true;
  ContentScope contentScope = ContentScope.standard;
  bool recordWatchHistory = true;
  bool showContinueWatching = true;
  HistoryScopeMode historyScopeMode = HistoryScopeMode.followScope;
  DesktopDecodeMode desktopDecodeMode = DesktopDecodeMode.auto;
  Set<String> _knownMaturePluginIds = {};
  List<String> homeSourceIds = [];
  List<String> searchHistory = [];
  bool strictSecurity = true;
  String proxyMode = 'system';
  String proxyUrl = '';

  // Live host state
  List<InstalledPluginVm> plugins = [];
  Map<String, Object?> librarySnapshot = const {};
  Map<String, String> resolverPrefs = const {};
  AuthPromptState? authPrompt;
  int pendingUpdateCount = 0;
  bool sidebarCollapsed = false;
  // Granular sub-notifiers so high-frequency library/tab/search updates do not
  // rebuild MaterialApp or unrelated alive tabs in IndexedStack.
  final ValueNotifier<({ThemePref theme, UiStyle style})> themeNotifier =
      ValueNotifier((theme: ThemePref.dark, style: UiStyle.obsidian));
  final ValueNotifier<int> shellNotifier = ValueNotifier(0);
  final ValueNotifier<int> libraryNotifier = ValueNotifier(0);
  final ValueNotifier<int> searchHistoryNotifier = ValueNotifier(0);

  Timer? _coverRefSaveTimer;
  bool _coverRefMicrotaskScheduled = false;
  bool _coverRefDirty = false;
  Map<String, Object?> _coverRefCache = {};

  void _syncThemeNotifier() {
    final next = (theme: themePref, style: uiStyle);
    if (themeNotifier.value != next) {
      themeNotifier.value = next;
    }
  }

  void _bumpShell() {
    shellNotifier.value++;
  }

  void _bumpLibrary() {
    libraryNotifier.value++;
  }

  void _bumpSearchHistory() {
    searchHistoryNotifier.value++;
  }

  bool _jsonValuesEqual(Object? a, Object? b) {
    if (identical(a, b)) return true;
    if (a is String && b is String) return a == b;
    if (a is Map || b is Map || a is List || b is List) {
      try {
        return jsonEncode(a) == jsonEncode(b);
      } catch (_) {
        return false;
      }
    }
    return a == b;
  }

  Object? coverRefFor(String pluginId, String mediaId) =>
      _coverRefCache['$pluginId::$mediaId'];

  void rememberCoverRef(String pluginId, String mediaId, Object? coverRef) {
    if (pluginId.isEmpty || mediaId.isEmpty || coverRef == null) return;
    if (coverRef is String && coverRef.trim().isEmpty) return;
    final key = '$pluginId::$mediaId';
    if (_coverRefCache.containsKey(key) &&
        _jsonValuesEqual(_coverRefCache[key], coverRef)) {
      return;
    }
    _coverRefCache.remove(key);
    _coverRefCache[key] = coverRef;
    while (_coverRefCache.length > 500) {
      _coverRefCache.remove(_coverRefCache.keys.first);
    }
    _coverRefDirty = true;
    if (skipHostBootstrap) {
      // Avoid leaving pending Timers inside widget tests.
      if (!_coverRefMicrotaskScheduled) {
        _coverRefMicrotaskScheduled = true;
        scheduleMicrotask(() {
          _coverRefMicrotaskScheduled = false;
          unawaited(flushCoverRefsNow());
        });
      }
    } else {
      _coverRefSaveTimer?.cancel();
      _coverRefSaveTimer = Timer(
        const Duration(milliseconds: 1500),
        () => unawaited(flushCoverRefsNow()),
      );
    }
  }

  Future<void> flushCoverRefsNow() async {
    _coverRefSaveTimer?.cancel();
    _coverRefSaveTimer = null;
    if (!_coverRefDirty) return;
    _coverRefDirty = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('ovp.coverRefs', jsonEncode(_coverRefCache));
    } catch (_) {}
  }

  @override
  void dispose() {
    _coverRefSaveTimer?.cancel();
    _coverRefSaveTimer = null;
    themeNotifier.dispose();
    shellNotifier.dispose();
    libraryNotifier.dispose();
    searchHistoryNotifier.dispose();
    super.dispose();
  }

  bool get isTvMode => switch (tvModePref) {
    TvModePref.on => true,
    TvModePref.off => false,
    TvModePref.auto => detectedTvDevice,
  };

  ContentScope get effectiveContentScope => contentScope;

  bool get effectiveShowContinueWatching =>
      recordWatchHistory && showContinueWatching;

  bool isPluginMature(String pluginId) {
    for (final p in plugins) {
      if (p.id == pluginId) return p.mature;
    }
    return _knownMaturePluginIds.contains(pluginId);
  }

  bool isHistoryPluginAllowed(String pluginId) => switch (historyScopeMode) {
    HistoryScopeMode.all => true,
    HistoryScopeMode.standardOnly => !isPluginMature(pluginId),
    HistoryScopeMode.followScope =>
      effectiveContentScope == ContentScope.full || !isPluginMature(pluginId),
  };

  bool shouldRecordHistoryForPlugin(String pluginId) =>
      recordWatchHistory && isHistoryPluginAllowed(pluginId);

  bool get effectiveStartMuted => isTvMode ? tvStartMuted : startMuted;

  List<InstalledPluginVm> get visiblePlugins => plugins.where((p) {
    if (effectiveContentScope == ContentScope.standard && p.mature) return false;
    return true;
  }).toList();

  List<InstalledPluginVm> get enabledSources => visiblePlugins
      .where((p) => p.kind == 'source' && p.enabled && p.status != 'failed')
      .toList();

  List<InstalledPluginVm> get enabledResolvers => visiblePlugins
      .where((p) => p.kind == 'resolver' && p.enabled && p.status != 'failed')
      .toList();

  List<Map<String, Object?>> get sourceTags =>
      ((librarySnapshot['sourceTags'] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => e.cast<String, Object?>())
          .toList();

  Map<String, List<String>> get pluginTags {
    final raw = (librarySnapshot['pluginTags'] as Map?) ?? const {};
    return raw.map(
      (k, v) => MapEntry('$k', ((v as List?) ?? const []).map((e) => '$e').toList()),
    );
  }

  Future<void> bootstrap() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      themePref = ThemePref.values.firstWhere(
        (e) => e.name == prefs.getString('ovp.theme'),
        orElse: () => ThemePref.dark,
      );
      uiStyle = UiStyle.values.firstWhere(
        (e) => e.name == prefs.getString('ovp.uiStyle'),
        orElse: () => UiStyle.obsidian,
      );
      tvModePref = TvModePref.values.firstWhere(
        (e) => e.name == prefs.getString('ovp.tvMode'),
        orElse: () => TvModePref.auto,
      );
      startPage = AppTab.values.firstWhere(
        (e) => e.name == prefs.getString('ovp.startPage'),
        orElse: () => AppTab.home,
      );
      currentTab = startPage;
      cardColumns = prefs.getInt('ovp.cardColumns') ?? 0;
      tabIcons = prefs.getBool('ovp.tabIcons') ?? true;
      homeAutoPlay = prefs.getBool('ovp.homeAutoPlay') ?? true;
      homeMode = HomeMode.values.firstWhere(
        (e) => e.name == prefs.getString('ovp.homeMode'),
        orElse: () => HomeMode.all,
      );
      startMuted = prefs.getBool('ovp.startMuted') ?? true;
      tvStartMuted = prefs.getBool('ovp.tvStartMuted') ?? false;
      autoNext = prefs.getBool('ovp.autoNext') ?? true;
      contentScope = ContentScope.values.firstWhere(
        (e) => e.name == prefs.getString('ovp.contentScope'),
        orElse: () => ContentScope.standard,
      );
      recordWatchHistory = prefs.getBool('ovp.recordWatchHistory') ?? true;
      showContinueWatching = prefs.getBool('ovp.showContinueWatching') ?? true;
      historyScopeMode = HistoryScopeMode.values.firstWhere(
        (e) => e.name == prefs.getString('ovp.historyScopeMode'),
        orElse: () => HistoryScopeMode.followScope,
      );
      desktopDecodeMode = DesktopDecodeMode.values.firstWhere(
        (e) => e.name == prefs.getString('ovp.desktopDecodeMode'),
        orElse: () => DesktopDecodeMode.auto,
      );
      MediaKitVideoPlayerAdapter.preferredHwdecMode = desktopDecodeMode.name;
      _knownMaturePluginIds =
          (prefs.getStringList('ovp.knownMaturePluginIds') ?? const [])
              .toSet();
      homeSourceIds = prefs.getStringList('ovp.homeSourceIds') ?? [];
      searchHistory = prefs.getStringList('ovp.searchHistory') ?? [];
      final rawCovers = prefs.getString('ovp.coverRefs');
      if (rawCovers != null && rawCovers.isNotEmpty) {
        final decoded = jsonDecode(rawCovers);
        if (decoded is Map) {
          _coverRefCache = decoded.map((k, v) => MapEntry('$k', v));
        }
      }
    } catch (_) {}

    if (!skipHostBootstrap) {
      try {
        detectedTvDevice = await OvpPlatformAdapter.isTvDevice();
      } catch (_) {}
      try {
        final dir = await getApplicationSupportDirectory();
        await bridge.openHost('${dir.path}/ovp_host');
        await refreshHostState();
      } catch (err) {
        hostError = err.toString();
      }
    }

    ready = true;
    _syncThemeNotifier();
    _bumpShell();
    _bumpLibrary();
    _bumpSearchHistory();
    notifyListeners();
  }

  Future<void> refreshHostState() async {
    if (skipHostBootstrap) return;
    final status = (await bridge.hostDispatch('app.status')) as Map<String, Object?>?;
    if (status != null) {
      strictSecurity = status['strictSecurity'] != false;
      final proxy = status['proxy'] as Map<String, Object?>?;
      if (proxy != null) {
        proxyMode = (proxy['mode'] ?? 'system').toString();
        proxyUrl = (proxy['url'] ?? '').toString();
      }
      final rp = status['resolverPrefs'] as Map?;
      if (rp != null) {
        resolverPrefs = rp.map((k, v) => MapEntry('$k', '$v'));
      }
    }
    final rawPlugins = (await bridge.hostDispatch('plugins.list')) as List?;
    plugins = (rawPlugins ?? const [])
        .whereType<Map>()
        .map((e) => InstalledPluginVm.fromJson(e.cast<String, Object?>()))
        .toList();
    var matureIdsChanged = false;
    for (final p in plugins) {
      if (p.mature) {
        if (_knownMaturePluginIds.add(p.id)) matureIdsChanged = true;
      } else {
        if (_knownMaturePluginIds.remove(p.id)) matureIdsChanged = true;
      }
    }
    if (matureIdsChanged) {
      unawaited(_savePrefs());
    }
    final snap = (await bridge.hostDispatch('library.snapshot')) as Map?;
    librarySnapshot = snap?.cast<String, Object?>() ?? const {};
    _bumpShell();
    _bumpLibrary();
    notifyListeners();
  }

  /// Lightweight refresh that fetches only `library.snapshot` without
  /// re-querying plugins/status or rebuilding MaterialApp / AppShell.
  Future<void> refreshLibrarySnapshot() async {
    if (skipHostBootstrap) {
      _bumpLibrary();
      notifyListeners();
      return;
    }
    final snap = (await bridge.hostDispatch('library.snapshot')) as Map?;
    librarySnapshot = snap?.cast<String, Object?>() ?? const {};
    _bumpLibrary();
    notifyListeners();
  }

  Future<void> _savePrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('ovp.theme', themePref.name);
      await prefs.setString('ovp.uiStyle', uiStyle.name);
      await prefs.setString('ovp.tvMode', tvModePref.name);
      await prefs.setString('ovp.startPage', startPage.name);
      await prefs.setInt('ovp.cardColumns', cardColumns);
      await prefs.setBool('ovp.tabIcons', tabIcons);
      await prefs.setBool('ovp.homeAutoPlay', homeAutoPlay);
      await prefs.setString('ovp.homeMode', homeMode.name);
      await prefs.setBool('ovp.startMuted', startMuted);
      await prefs.setBool('ovp.tvStartMuted', tvStartMuted);
      await prefs.setBool('ovp.autoNext', autoNext);
      await prefs.setString('ovp.contentScope', contentScope.name);
      await prefs.setBool('ovp.recordWatchHistory', recordWatchHistory);
      await prefs.setBool('ovp.showContinueWatching', showContinueWatching);
      await prefs.setString('ovp.historyScopeMode', historyScopeMode.name);
      await prefs.setString('ovp.desktopDecodeMode', desktopDecodeMode.name);
      await prefs.setStringList(
        'ovp.knownMaturePluginIds',
        _knownMaturePluginIds.toList(),
      );
      await prefs.setStringList('ovp.homeSourceIds', homeSourceIds);
      await prefs.setStringList('ovp.searchHistory', searchHistory);
    } catch (_) {}
  }

  void setTab(AppTab tab) {
    if (currentTab == tab) return;
    currentTab = tab;
    _bumpShell();
    notifyListeners();
  }

  void toggleSidebar() {
    sidebarCollapsed = !sidebarCollapsed;
    _bumpShell();
    notifyListeners();
  }

  void updatePrefs({
    ThemePref? themePref,
    UiStyle? uiStyle,
    TvModePref? tvModePref,
    AppTab? startPage,
    int? cardColumns,
    bool? tabIcons,
    bool? homeAutoPlay,
    HomeMode? homeMode,
    bool? startMuted,
    bool? autoNext,
    ContentScope? contentScope,
    bool? recordWatchHistory,
    bool? showContinueWatching,
    HistoryScopeMode? historyScopeMode,
    DesktopDecodeMode? desktopDecodeMode,
    List<String>? homeSourceIds,
  }) {
    final libraryAffected =
        (contentScope != null && contentScope != this.contentScope) ||
        (recordWatchHistory != null &&
            recordWatchHistory != this.recordWatchHistory) ||
        (showContinueWatching != null &&
            showContinueWatching != this.showContinueWatching) ||
        (historyScopeMode != null && historyScopeMode != this.historyScopeMode);
    if (themePref != null) this.themePref = themePref;
    if (uiStyle != null) this.uiStyle = uiStyle;
    if (tvModePref != null) this.tvModePref = tvModePref;
    if (startPage != null) this.startPage = startPage;
    if (cardColumns != null) this.cardColumns = cardColumns;
    if (tabIcons != null) this.tabIcons = tabIcons;
    if (homeAutoPlay != null) this.homeAutoPlay = homeAutoPlay;
    if (homeMode != null) this.homeMode = homeMode;
    if (startMuted != null) {
      if (isTvMode) {
        tvStartMuted = startMuted;
      } else {
        this.startMuted = startMuted;
      }
    }
    if (autoNext != null) this.autoNext = autoNext;
    if (contentScope != null) this.contentScope = contentScope;
    if (recordWatchHistory != null) {
      this.recordWatchHistory = recordWatchHistory;
    }
    if (showContinueWatching != null) {
      this.showContinueWatching = showContinueWatching;
    }
    if (historyScopeMode != null) this.historyScopeMode = historyScopeMode;
    if (desktopDecodeMode != null) {
      this.desktopDecodeMode = desktopDecodeMode;
      MediaKitVideoPlayerAdapter.preferredHwdecMode = desktopDecodeMode.name;
    }
    if (homeSourceIds != null) this.homeSourceIds = homeSourceIds;
    _syncThemeNotifier();
    _bumpShell();
    if (libraryAffected) _bumpLibrary();
    notifyListeners();
    _savePrefs();
  }

  void addSearchHistory(String query) {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return;
    searchHistory.remove(trimmed);
    searchHistory.insert(0, trimmed);
    if (searchHistory.length > 20) {
      searchHistory = searchHistory.sublist(0, 20);
    }
    _bumpSearchHistory();
    notifyListeners();
    _savePrefs();
  }

  void clearSearchHistory() {
    searchHistory = [];
    _bumpSearchHistory();
    notifyListeners();
    _savePrefs();
  }

  void showAuthPrompt(String pluginId, String message) {
    authPrompt = AuthPromptState(pluginId: pluginId, message: message);
    _bumpShell();
    notifyListeners();
  }

  void clearAuthPrompt() {
    authPrompt = null;
    _bumpShell();
    notifyListeners();
  }

  Future<Object?> callPlugin(
    String pluginId,
    String method, [
    Map<String, Object?> args = const {},
  ]) async {
    final cleanArgs = <String, Object?>{
      for (final e in args.entries)
        if (e.value != null) e.key: e.value,
    };
    try {
      return await bridge.hostDispatch('plugins.call', {
        'id': pluginId,
        'method': method,
        'args': cleanArgs,
      });
    } catch (err) {
      final msg = err.toString();
      if (msg.contains('AUTH_REQUIRED') || msg.contains('AUTH_EXPIRED')) {
        showAuthPrompt(pluginId, msg);
      }
      rethrow;
    }
  }

  Future<({String? sessionId, List<String> urls})> prepareAssets(
    String pluginId,
    List<Object?> assets,
  ) async {
    if (assets.isEmpty) {
      return (sessionId: null, urls: const <String>[]);
    }
    try {
      final res = (await bridge.hostDispatch('assets.prepare', {
        'id': pluginId,
        'assets': assets,
      })) as Map?;
      final sid = res?['sessionId']?.toString();
      final urls = ((res?['urls'] as List?) ?? const [])
          .map((e) => e.toString())
          .toList();
      return (sessionId: sid, urls: urls);
    } catch (_) {
      return (sessionId: null, urls: const <String>[]);
    }
  }

  Future<void> releaseMediaSession(String? sessionId) async {
    if (sessionId == null || sessionId.isEmpty) return;
    try {
      await bridge.hostDispatch('media.release', {'sessionId': sessionId});
    } catch (_) {}
  }

  Future<String?> resolveCoverUrl(String pluginId, Object? coverRef) async {
    if (coverRef == null) return null;
    final res = await prepareAssets(pluginId, [coverRef]);
    return res.urls.isNotEmpty ? res.urls.first : null;
  }

  Future<({int removed, int failed})> removePlugins(
    Iterable<String> ids, {
    void Function(int done, int total, String id)? onProgress,
  }) async {
    final targetIds = ids.toSet().toList();
    if (targetIds.isEmpty) return (removed: 0, failed: 0);

    final removedIds = <String>{};
    var failed = 0;
    for (var i = 0; i < targetIds.length; i++) {
      final id = targetIds[i];
      try {
        await bridge.hostDispatch('plugins.remove', {'id': id});
        removedIds.add(id);
      } catch (_) {
        failed++;
      }
      onProgress?.call(i + 1, targetIds.length, id);
    }

    if (removedIds.isNotEmpty) {
      final nextHome = homeSourceIds
          .where((id) => !removedIds.contains(id))
          .toList();
      if (nextHome.length != homeSourceIds.length) {
        homeSourceIds = nextHome;
        _savePrefs();
      }
      if (skipHostBootstrap) {
        plugins = plugins.where((p) => !removedIds.contains(p.id)).toList();
        _bumpShell();
        notifyListeners();
      } else {
        await refreshHostState();
      }
    }

    return (removed: removedIds.length, failed: failed);
  }

  Future<({int cleared, int failed})> clearPluginsKv(
    Iterable<String> ids, {
    void Function(int done, int total, String id)? onProgress,
  }) async {
    final targetIds = ids.toSet().toList();
    if (targetIds.isEmpty) return (cleared: 0, failed: 0);

    var cleared = 0;
    var failed = 0;
    for (var i = 0; i < targetIds.length; i++) {
      final id = targetIds[i];
      try {
        await bridge.hostDispatch('plugins.kvClear', {'id': id});
        cleared++;
      } catch (_) {
        failed++;
      }
      onProgress?.call(i + 1, targetIds.length, id);
    }

    return (cleared: cleared, failed: failed);
  }

  static String prettyJson(Object? data) =>
      const JsonEncoder.withIndent('  ').convert(data);
}
