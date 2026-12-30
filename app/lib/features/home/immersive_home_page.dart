import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/material.dart';

import '../../player/platform_player_adapters.dart';
import '../../player/video_player_adapter.dart';
import '../../state/app_state.dart';
import '../../theme/ovp_theme.dart';
import '../../widgets/media_poster.dart';
import '../../widgets/tv_focus.dart';

class _SourceCursor {
  _SourceCursor({
    required this.method,
    this.categoryId,
  });

  final String method; // feed.list | home.getSections | catalog.list
  final String? categoryId;
  String? cursor;
  bool done = false;
  final Set<String> seenCursors = {};
}

class ImmersiveHomePage extends StatefulWidget {
  const ImmersiveHomePage({
    super.key,
    required this.state,
    required this.onOpenMedia,
    this.onOpenMediaAt,
    required this.onOpenPlugins,
    required this.onOpenSettings,
    this.onOpenSearch,
    this.adapterBuilder,
    this.active = true,
    this.bottomOverlayPadding = 0.0,
  });

  final OvpAppState state;
  final void Function(String pluginId, String mediaId) onOpenMedia;
  final void Function(
    String pluginId,
    String mediaId, {
    String? playlistId,
    String? episodeId,
    Duration? position,
  })? onOpenMediaAt;
  final VoidCallback onOpenPlugins;
  final VoidCallback onOpenSettings;
  final VoidCallback? onOpenSearch;
  final VideoPlayerAdapter Function()? adapterBuilder;
  final bool active;
  final double bottomOverlayPadding;

  @override
  State<ImmersiveHomePage> createState() => _ImmersiveHomePageState();
}

class _ImmersiveHomePageState extends State<ImmersiveHomePage>
    with WidgetsBindingObserver {
  final PageController _pageCtrl = PageController();
  late final AssetSessionManager _assets = AssetSessionManager(widget.state);

  final Map<String, _SourceCursor> _cursors = {};
  final Set<String> _seenItems = {};
  final List<({String pluginId, String pluginName, Map<String, Object?> item})>
  _queue = [];

  VideoPlayerAdapter? _adapter;
  StreamSubscription<PlayerStateSnapshot>? _adapterSub;
  final ValueNotifier<PlayerStateSnapshot> _progressNotifier =
      ValueNotifier(const PlayerStateSnapshot());
  PlayerStateSnapshot _playerSnap = const PlayerStateSnapshot();
  String? _activeSessionId;
  int _activeIndex = 0;
  Map<String, Object?>? _activeDetail;
  String? _activePlaylistId;
  String? _activeEpisodeId;
  String? _activeEpisodeLabel;
  List<Map<String, Object?>> _activeStreams = const [];
  int _activeStreamIndex = 0;
  double _manualRate = 1.0;
  int _playSeq = 0;
  int _queueSeq = 0;
  String _lastSourcesSignature = '';
  bool _pendingSourceReload = false;
  bool _initialMuteApplied = false;
  bool _loadingQueue = false;
  bool _loadingStream = false;
  bool _manualStarted = false;
  String? _queueError;
  String? _playError;
  bool _wasPlaying = false;
  bool _advancedForCurrent = false;
  bool _scrubbing = false;
  double _scrubValueMs = 0.0;
  bool _cleanMode = false;
  bool _holdSpeed = false;
  bool _speedLocked = false;
  bool _lockArmed = false;
  bool _gestureScrubbing = false;
  double _gestureStartX = 0;
  Duration _gestureBasePos = Duration.zero;
  Duration _gestureTargetPos = Duration.zero;
  BoxFit _videoFit = BoxFit.cover;
  bool _resumeOnReactivate = false;
  int _lastProgressSaveMs = 0;

  Future<void> _saveHomeProgress({
    bool completed = false,
    bool refresh = false,
  }) async {
    if (_activeIndex < 0 || _activeIndex >= _queue.length) return;
    final epId = _activeEpisodeId;
    if (epId == null || epId.isEmpty) return;
    if (!completed && _playerSnap.position.inSeconds < 3) return;
    final entry = _queue[_activeIndex];
    if (!widget.state.shouldRecordHistoryForPlugin(entry.pluginId)) return;
    final mid = entry.item['id']?.toString() ?? '';
    if (mid.isEmpty) return;
    final coverRef = entry.item['cover'] ??
        _activeDetail?['cover'] ??
        widget.state.coverRefFor(entry.pluginId, mid);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    _lastProgressSaveMs = nowMs;
    try {
      await widget.state.bridge.hostDispatch('library.progress.save', {
        'pluginId': entry.pluginId,
        'mediaId': mid,
        'title': entry.item['title']?.toString() ?? mid,
        'cover': extractPlainCoverUrl(coverRef),
        'progress': {
          'playlistId': _activePlaylistId ?? 'main',
          'episodeId': epId,
          'episodeLabel': _activeEpisodeLabel,
          'positionSec': _playerSnap.position.inMilliseconds / 1000.0,
          'durationSec': _playerSnap.duration.inMilliseconds > 0
              ? _playerSnap.duration.inMilliseconds / 1000.0
              : null,
          'completed': completed,
          'updatedAtMs': nowMs,
        },
      });
      if (refresh) {
        await widget.state.refreshLibrarySnapshot();
      }
    } catch (_) {}
  }

  double get _effectiveRate => (_holdSpeed || _speedLocked) ? 2.0 : _manualRate;

  void _applyRate() {
    unawaited(_adapter?.setRate(_effectiveRate));
  }

  String _fmtDuration(Duration d) {
    final totalSec = d.inSeconds.clamp(0, 359999);
    final h = totalSec ~/ 3600;
    final m = (totalSec % 3600) ~/ 60;
    final s = totalSec % 60;
    if (h > 0) {
      return '$h:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
    }
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  List<InstalledPluginVm> get _selectedHomeSources {
    final playable = widget.state.enabledSources
        .where((p) => p.isPlayableSource)
        .toList();
    if (playable.isEmpty) return [];
    return switch (widget.state.homeMode) {
      HomeMode.all => playable,
      HomeMode.single => () {
          for (final id in widget.state.homeSourceIds) {
            final found = playable.where((p) => p.id == id).firstOrNull;
            if (found != null) return [found];
          }
          return [playable.first];
        }(),
      HomeMode.custom =>
        playable
            .where((p) => widget.state.homeSourceIds.contains(p.id))
            .toList(),
    };
  }

  String get _homeSourcesSignature {
    final ids = _selectedHomeSources.map((s) => s.id).toList()..sort();
    return '${widget.state.homeMode.name}:${ids.join(',')}';
  }

  void _onAppStateChanged() {
    if (!mounted) return;
    _syncSourcesIfChanged();
  }

  void _syncSourcesIfChanged() {
    final sig = _homeSourcesSignature;
    if (sig == _lastSourcesSignature) return;
    _lastSourcesSignature = sig;
    _resumeOnReactivate = false;

    if (widget.active && (widget.state.homeAutoPlay || _manualStarted)) {
      _pendingSourceReload = false;
      unawaited(_loadMoreQueue(reset: true));
      return;
    }

    _queueSeq++;
    _playSeq++;
    final prevSid = _activeSessionId;
    _activeSessionId = null;
    if (prevSid != null) {
      unawaited(widget.state.releaseMediaSession(prevSid));
    }
    unawaited(_adapter?.pause());
    _cursors.clear();
    _seenItems.clear();
    _queue.clear();
    unawaited(_assets.releaseAll());
    _activeIndex = 0;
    _activeDetail = null;
    _activePlaylistId = null;
    _activeEpisodeId = null;
    _activeEpisodeLabel = null;
    _playError = null;
    _loadingStream = false;
    _loadingQueue = false;
    _queueError = null;
    _wasPlaying = false;
    _advancedForCurrent = false;
    _pendingSourceReload = true;
    if (_pageCtrl.hasClients) {
      _pageCtrl.jumpToPage(0);
    }
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _lastSourcesSignature = _homeSourcesSignature;
    widget.state.addListener(_onAppStateChanged);
    if (widget.active &&
        widget.state.homeAutoPlay &&
        _selectedHomeSources.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _loadMoreQueue());
    }
  }

  @override
  void didUpdateWidget(covariant ImmersiveHomePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.state != widget.state) {
      oldWidget.state.removeListener(_onAppStateChanged);
      widget.state.addListener(_onAppStateChanged);
      _lastSourcesSignature = _homeSourcesSignature;
    }
    if (oldWidget.active && !widget.active) {
      _resumeOnReactivate = _playerSnap.playing;
      unawaited(_saveHomeProgress(refresh: true));
      unawaited(_adapter?.pause());
    } else if (!oldWidget.active && widget.active) {
      _syncSourcesIfChanged();
      if (_pendingSourceReload) {
        _pendingSourceReload = false;
        _resumeOnReactivate = false;
        if ((widget.state.homeAutoPlay || _manualStarted) &&
            _selectedHomeSources.isNotEmpty) {
          unawaited(_loadMoreQueue(reset: true));
        }
      } else if (_queue.isEmpty &&
          !_loadingQueue &&
          (widget.state.homeAutoPlay || _manualStarted) &&
          _selectedHomeSources.isNotEmpty) {
        unawaited(_loadMoreQueue());
      } else if (_resumeOnReactivate) {
        _resumeOnReactivate = false;
        unawaited(_adapter?.play());
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      unawaited(_saveHomeProgress(refresh: true));
      _adapter?.pause();
    }
  }

  @override
  void dispose() {
    widget.state.removeListener(_onAppStateChanged);
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_saveHomeProgress());
    _queueSeq++;
    _playSeq++;
    unawaited(widget.state.releaseMediaSession(_activeSessionId));
    _adapterSub?.cancel();
    _adapter?.dispose();
    _progressNotifier.dispose();
    _pageCtrl.dispose();
    _assets.dispose();
    super.dispose();
  }

  Future<void> _loadMoreQueue({bool reset = false}) async {
    final sources = _selectedHomeSources;
    if (reset) {
      _queueSeq++;
      _playSeq++;
      final prevSid = _activeSessionId;
      _activeSessionId = null;
      if (prevSid != null) {
        unawaited(widget.state.releaseMediaSession(prevSid));
      }
      unawaited(_adapter?.pause());
      _cursors.clear();
      _seenItems.clear();
      _queue.clear();
      unawaited(_assets.releaseAll());
      _activeIndex = 0;
      _activeDetail = null;
      _activePlaylistId = null;
      _activeEpisodeId = null;
      _activeEpisodeLabel = null;
      _playError = null;
      _loadingStream = false;
      _wasPlaying = false;
      _advancedForCurrent = false;
      _resumeOnReactivate = false;
      _pendingSourceReload = false;
      if (_pageCtrl.hasClients) {
        _pageCtrl.jumpToPage(0);
      }
      if (sources.isEmpty) {
        if (mounted) {
          setState(() {
            _loadingQueue = false;
            _queueError = null;
          });
        }
        return;
      }
    } else if (sources.isEmpty || _loadingQueue) {
      return;
    }

    final qSeq = _queueSeq;
    setState(() {
      _loadingQueue = true;
      _queueError = null;
    });

    final batch =
        <({String pluginId, String pluginName, Map<String, Object?> item})>[];
    String? lastError;

    List<Map<String, Object?>> extractItems(String method, Map? raw) {
      final out = <Map<String, Object?>>[];
      if (method == 'home.getSections') {
        for (final sec in ((raw?['items'] as List?) ?? const [])
            .whereType<Map>()) {
          for (final it in ((sec['items'] as List?) ?? const [])
              .whereType<Map>()) {
            out.add(it.cast<String, Object?>());
          }
        }
      } else {
        for (final it in ((raw?['items'] as List?) ?? const [])
            .whereType<Map>()) {
          out.add(it.cast<String, Object?>());
        }
      }
      return out;
    }

    void appendBatch(
      InstalledPluginVm src,
      List<Map<String, Object?>> incoming,
    ) {
      for (final item in incoming) {
        final mid = item['id']?.toString() ?? '';
        if (mid.isEmpty) continue;
        if (_seenItems.add('${src.id}::$mid')) {
          batch.add((pluginId: src.id, pluginName: src.name, item: item));
        }
      }
    }

    await Future.wait(
      sources.map((src) async {
        var cur = _cursors[src.id];
        if (cur != null && cur.done) return;

        if (cur == null) {
          String? srcError;
          // 1. Try feed.list if declared; fall through if it fails or is empty.
          if (src.hasMethod('feed.list')) {
            try {
              final raw = (await widget.state.callPlugin(
                src.id,
                'feed.list',
                {'limit': 20},
              )) as Map?;
              final incoming = extractItems('feed.list', raw);
              if (incoming.isNotEmpty) {
                final next = raw?['next']?.toString();
                _cursors[src.id] = _SourceCursor(method: 'feed.list')
                  ..cursor = next
                  ..done = next == null || next.isEmpty;
                appendBatch(src, incoming);
                return;
              }
            } catch (err) {
              srcError = '${src.name}：$err';
            }
          }

          // 2. Try home.getSections; if a hardcoded section returns 422/error
          // or is empty, fall through to catalog.list.
          if (src.hasMethod('home.getSections')) {
            try {
              final raw = (await widget.state.callPlugin(
                src.id,
                'home.getSections',
                {'limit': 20},
              )) as Map?;
              final incoming = extractItems('home.getSections', raw);
              if (incoming.isNotEmpty) {
                final next = raw?['next']?.toString();
                _cursors[src.id] = _SourceCursor(method: 'home.getSections')
                  ..cursor = next
                  ..done = next == null || next.isEmpty;
                appendBatch(src, incoming);
                return;
              }
            } catch (err) {
              srcError = '${src.name}：$err';
            }
          }

          // 3. Fallback to catalog.list, probing up to 4 candidate categories
          // and ensuring the first/default category (often "all") is tried.
          if (src.hasMethod('catalog.list') &&
              src.hasMethod('catalog.getCategories')) {
            try {
              final rawCats = await widget.state.callPlugin(
                src.id,
                'catalog.getCategories',
              );
              final cats = ((rawCats as List?) ?? const [])
                  .whereType<Map>()
                  .toList();
              final allIds = <String>[];
              final seenIds = <String>{};
              for (final cat in cats) {
                final children = ((cat['children'] as List?) ?? const [])
                    .whereType<Map>()
                    .toList();
                final cid = (children.isNotEmpty
                        ? children.first['id']
                        : cat['id'])
                    ?.toString();
                if (cid != null && cid.isNotEmpty && seenIds.add(cid)) {
                  allIds.add(cid);
                }
              }
              if (allIds.isNotEmpty) {
                final defaultId = allIds.first;
                final shuffled = List<String>.from(allIds)..shuffle();
                final candidates = shuffled.take(4).toList();
                if (!candidates.contains(defaultId)) {
                  candidates[candidates.length - 1] = defaultId;
                }
                for (final catId in candidates) {
                  try {
                    final raw = (await widget.state.callPlugin(
                      src.id,
                      'catalog.list',
                      {'limit': 20, 'categoryId': catId},
                    )) as Map?;
                    final incoming = extractItems('catalog.list', raw);
                    if (incoming.isNotEmpty) {
                      final next = raw?['next']?.toString();
                      _cursors[src.id] = _SourceCursor(
                        method: 'catalog.list',
                        categoryId: catId,
                      )
                        ..cursor = next
                        ..done = next == null || next.isEmpty;
                      appendBatch(src, incoming);
                      return;
                    }
                  } catch (err) {
                    srcError = '${src.name}：$err';
                  }
                }
              }
            } catch (err) {
              srcError = '${src.name}：$err';
            }
          }

          _cursors[src.id] = _SourceCursor(method: 'catalog.list')..done = true;
          if (srcError != null) lastError = srcError;
          return;
        }

        try {
          final args = <String, Object?>{
            if (cur.cursor != null) 'cursor': cur.cursor,
            'limit': 20,
            if (cur.categoryId != null) 'categoryId': cur.categoryId,
          };
          final raw =
              (await widget.state.callPlugin(src.id, cur.method, args)) as Map?;
          final next = raw?['next']?.toString();
          if (cur.cursor != null) cur.seenCursors.add(cur.cursor!);
          cur.done =
              next == null || next.isEmpty || cur.seenCursors.contains(next);
          cur.cursor = next;
          appendBatch(src, extractItems(cur.method, raw));
        } catch (err) {
          lastError = '${src.name}：$err';
        }
      }),
    );

    batch.shuffle();
    if (!mounted || qSeq != _queueSeq) return;
    final hadItems = _queue.isNotEmpty;
    setState(() {
      _queue.addAll(batch);
      _loadingQueue = false;
      _queueError = _queue.isEmpty ? lastError : null;
    });

    // Prepare covers for newly added entries grouped by pluginId.
    final byPlugin = <String, Map<String, Object?>>{};
    for (final entry in batch) {
      final mid = entry.item['id']?.toString() ?? '';
      final cover = entry.item['cover'];
      if (mid.isNotEmpty && cover != null) {
        byPlugin.putIfAbsent(entry.pluginId, () => {})['${entry.pluginId}::$mid'] =
            cover;
      }
    }
    if (byPlugin.isNotEmpty) {
      unawaited(() async {
        for (final kv in byPlugin.entries) {
          await _assets.prepareForPlugin(kv.key, kv.value);
        }
        if (mounted && qSeq == _queueSeq) setState(() {});
      }());
    }

    if ((!hadItems || reset) && _queue.isNotEmpty && widget.active) {
      unawaited(_playIndex(0));
    }
  }

  void _ensureAdapter() {
    if (_adapter != null) return;
    final adapter =
        (widget.adapterBuilder ?? createPlatformVideoPlayerAdapter)();
    _adapter = adapter;
    _adapterSub = adapter.stateStream.listen((snap) {
      if (!mounted) return;
      final prev = _playerSnap;
      final completed = _wasPlaying &&
          !_advancedForCurrent &&
          snap.duration > Duration.zero &&
          snap.position >= snap.duration - const Duration(milliseconds: 350);
      final wasPlaying = _wasPlaying;
      final hadDuration = prev.duration > Duration.zero;
      final hasDuration = snap.duration > Duration.zero;
      final needsRebuild = snap.playing != prev.playing ||
          snap.buffering != prev.buffering ||
          snap.error != prev.error ||
          snap.muted != prev.muted ||
          snap.rate != prev.rate ||
          hadDuration != hasDuration;
      _wasPlaying = snap.playing;
      _playerSnap = snap;
      _progressNotifier.value = snap;
      if (needsRebuild) {
        setState(() {});
      }
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (completed) {
        unawaited(_saveHomeProgress(completed: true, refresh: true));
      } else if (wasPlaying && !snap.playing) {
        unawaited(_saveHomeProgress(refresh: true));
      } else if (snap.playing && nowMs - _lastProgressSaveMs >= 15000) {
        unawaited(_saveHomeProgress());
      }
      if (completed && widget.state.autoNext) {
        _advancedForCurrent = true;
        if (_activeIndex + 1 < _queue.length && _pageCtrl.hasClients) {
          _pageCtrl.nextPage(
            duration: const Duration(milliseconds: 280),
            curve: Curves.easeOut,
          );
        }
      }
    });
  }

  Future<void> _playIndex(int index) async {
    if (index < 0 || index >= _queue.length) return;
    await _saveHomeProgress(refresh: true);
    final seq = ++_playSeq;
    _activeIndex = index;
    _activeDetail = null;
    _activePlaylistId = null;
    _activeEpisodeId = null;
    _activeEpisodeLabel = null;
    _activeStreams = const [];
    _activeStreamIndex = 0;
    _advancedForCurrent = false;
    _wasPlaying = false;
    _scrubbing = false;
    _scrubValueMs = 0.0;
    _holdSpeed = false;
    _lockArmed = false;
    _gestureScrubbing = false;

    final prevSid = _activeSessionId;
    _activeSessionId = null;
    if (prevSid != null) {
      unawaited(widget.state.releaseMediaSession(prevSid));
    }
    await _adapter?.pause();

    if (!mounted || seq != _playSeq) return;
    setState(() {
      _loadingStream = true;
      _playError = null;
    });

    final entry = _queue[index];
    final mid = entry.item['id']?.toString() ?? '';
    String? epId = entry.item['entryEpisodeId']?.toString();
    String? playlistId;
    String? epLabel;
    Map<String, Object?>? detailMap;

    try {
      if (epId == null || epId.isEmpty) {
        final detail = (await widget.state.callPlugin(
          entry.pluginId,
          'media.getDetail',
          {'id': mid},
        )) as Map?;
        if (!mounted || seq != _playSeq) return;
        detailMap = detail?.cast<String, Object?>();
        if (detailMap?['cover'] != null) {
          widget.state.rememberCoverRef(
            entry.pluginId,
            mid,
            detailMap!['cover'],
          );
        }
        final playlists = ((detail?['playlists'] as List?) ?? const [])
            .whereType<Map>()
            .toList();
        if (playlists.isNotEmpty) {
          playlistId = playlists.first['id']?.toString();
          final eps = ((playlists.first['episodes'] as List?) ?? const [])
              .whereType<Map>()
              .toList();
          if (eps.isNotEmpty) {
            epId = eps.first['id']?.toString();
            epLabel = (eps.first['label'] ?? eps.first['title'])?.toString();
          }
        }
      }
      if (epId == null || epId.isEmpty) {
        throw StateError('该条目暂无可播放分集');
      }

      _activeDetail = detailMap;
      _activePlaylistId = playlistId;
      _activeEpisodeId = epId;
      _activeEpisodeLabel = epLabel;

      final res = (await widget.state.bridge.hostDispatch('media.prepare', {
        'id': entry.pluginId,
        'args': {
          'mediaId': mid,
          'episodeId': epId,
          'playlistId': playlistId,
          'reason': 'play',
          'codecs': ['h264', 'hevc'],
        },
        'streamIndex': 0,
        'reason': 'play',
      })) as Map?;
      if (!mounted || seq != _playSeq) {
        final sid = res?['sessionId']?.toString();
        if (sid != null) unawaited(widget.state.releaseMediaSession(sid));
        return;
      }
      if (res == null || res['kind'] != 'media') {
        throw StateError('此条目需打开详情页选源或外部播放');
      }

      _activeSessionId = res['sessionId']?.toString();
      _activeStreams = ((res['streams'] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => e.cast<String, Object?>())
          .toList();
      _activeStreamIndex = 0;
      _ensureAdapter();
      await _adapter!.open(url: '${res['url']}');
      if (!_initialMuteApplied && widget.state.effectiveStartMuted) {
        _initialMuteApplied = true;
        await _adapter!.setMuted(true);
      }
      if (_effectiveRate != 1.0) {
        await _adapter!.setRate(_effectiveRate);
      }
      if (!mounted || seq != _playSeq) return;
      setState(() {
        _loadingStream = false;
        _playError = null;
      });
    } catch (err) {
      if (!mounted || seq != _playSeq) return;
      setState(() {
        _loadingStream = false;
        _playError = err.toString();
      });
    }
  }

  Future<void> _toggleFavorite(
    ({String pluginId, String pluginName, Map<String, Object?> item}) entry,
  ) async {
    final mid = entry.item['id']?.toString() ?? '';
    if (mid.isEmpty) return;
    final key = '${entry.pluginId}::$mid';
    final favs = (widget.state.librarySnapshot['favorites'] as Map?) ?? const {};
    if (favs.containsKey(key)) {
      await widget.state.bridge.hostDispatch('library.favorite.remove', {
        'pluginId': entry.pluginId,
        'mediaId': mid,
      });
    } else {
      final coverRef = entry.item['cover'] ??
          _activeDetail?['cover'] ??
          widget.state.coverRefFor(entry.pluginId, mid);
      if (coverRef != null) {
        widget.state.rememberCoverRef(entry.pluginId, mid, coverRef);
      }
      await widget.state.bridge.hostDispatch('library.favorite.upsert', {
        'pluginId': entry.pluginId,
        'mediaId': mid,
        'title': entry.item['title']?.toString() ?? mid,
        'cover': extractPlainCoverUrl(coverRef),
        'addedAtMs': DateTime.now().millisecondsSinceEpoch,
        'trackUpdates': true,
      });
    }
    await widget.state.refreshLibrarySnapshot();
    if (mounted) setState(() {});
  }

  Future<void> _playEpisodeInHome(
    String pluginId,
    String mediaId, {
    String? playlistId,
    required String episodeId,
    String? episodeLabel,
    int streamIndex = 0,
    Duration startPosition = Duration.zero,
  }) async {
    await _saveHomeProgress(refresh: true);
    final seq = ++_playSeq;
    _advancedForCurrent = false;
    _wasPlaying = false;
    _scrubbing = false;
    _scrubValueMs = 0.0;
    _activePlaylistId = playlistId;
    _activeEpisodeId = episodeId;
    _activeEpisodeLabel = episodeLabel;
    _activeStreamIndex = streamIndex;

    final prevSid = _activeSessionId;
    _activeSessionId = null;
    if (prevSid != null) {
      unawaited(widget.state.releaseMediaSession(prevSid));
    }
    await _adapter?.pause();
    if (!mounted || seq != _playSeq) return;
    setState(() {
      _loadingStream = true;
      _playError = null;
    });

    try {
      final res = (await widget.state.bridge.hostDispatch('media.prepare', {
        'id': pluginId,
        'args': {
          'mediaId': mediaId,
          'episodeId': episodeId,
          'playlistId': playlistId,
          'reason': 'play',
          'codecs': ['h264', 'hevc'],
        },
        'streamIndex': streamIndex,
        'reason': 'play',
      })) as Map?;
      if (!mounted || seq != _playSeq) {
        final sid = res?['sessionId']?.toString();
        if (sid != null) unawaited(widget.state.releaseMediaSession(sid));
        return;
      }
      if (res == null || res['kind'] != 'media') {
        throw StateError('此分集需打开详情页选源或外部播放');
      }
      _activeSessionId = res['sessionId']?.toString();
      _activeStreams = ((res['streams'] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => e.cast<String, Object?>())
          .toList();
      _ensureAdapter();
      await _adapter!.open(
        url: '${res['url']}',
        startPosition: startPosition,
      );
      if (_effectiveRate != 1.0) {
        await _adapter!.setRate(_effectiveRate);
      }
      if (!mounted || seq != _playSeq) return;
      setState(() {
        _loadingStream = false;
        _playError = null;
      });
    } catch (err) {
      if (!mounted || seq != _playSeq) return;
      setState(() {
        _loadingStream = false;
        _playError = err.toString();
      });
    }
  }

  Future<void> _openLineSheet(
    BuildContext context,
    ({String pluginId, String pluginName, Map<String, Object?> item}) entry,
    VoidCallback onOpenDetail,
  ) async {
    final mid = entry.item['id']?.toString() ?? '';
    if (mid.isEmpty) return;
    var detail = _activeDetail;
    if (detail == null) {
      try {
        final raw = (await widget.state.callPlugin(
          entry.pluginId,
          'media.getDetail',
          {'id': mid},
        )) as Map?;
        detail = raw?.cast<String, Object?>();
        if (mounted) _activeDetail = detail;
      } catch (err) {
        if (!context.mounted) return;
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('获取线路失败：$err')));
        return;
      }
    }
    if (!context.mounted) return;
    final playlists = ((detail?['playlists'] as List?) ?? const [])
        .whereType<Map>()
        .toList();
    final streams = _activeStreams;
    final currentPos = _playerSnap.position;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF151821),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: 640,
            maxHeight: MediaQuery.sizeOf(ctx).height * 0.65,
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Text(
                      '换线与清晰度',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const Spacer(),
                    IconButton(
                      onPressed: () => Navigator.pop(ctx),
                      icon: const Icon(Icons.close, color: Colors.white70),
                    ),
                  ],
                ),
                if (playlists.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  const Text(
                    '播放线路',
                    style: TextStyle(color: Colors.white70, fontSize: 12.5),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final pl in playlists)
                        ChoiceChip(
                          label: Text('${pl['label'] ?? pl['id'] ?? '线路'}'),
                          selected: pl['id']?.toString() == _activePlaylistId,
                          onSelected: (_) {
                            final plId = pl['id']?.toString();
                            final eps = ((pl['episodes'] as List?) ?? const [])
                                .whereType<Map>()
                                .toList();
                            if (plId == null || eps.isEmpty) return;
                            final curPl = playlists
                                    .where(
                                      (p) =>
                                          p['id']?.toString() ==
                                          _activePlaylistId,
                                    )
                                    .firstOrNull ??
                                playlists.first;
                            final curEps =
                                ((curPl['episodes'] as List?) ?? const [])
                                    .whereType<Map>()
                                    .toList();
                            final curIdx = curEps.indexWhere(
                              (e) => e['id']?.toString() == _activeEpisodeId,
                            );
                            final pickedIdx = curIdx >= 0
                                ? curIdx.clamp(0, eps.length - 1)
                                : 0;
                            final targetEp = eps[pickedIdx];
                            final targetEpId = targetEp['id']?.toString();
                            if (targetEpId == null || targetEpId.isEmpty) {
                              return;
                            }
                            final targetLbl =
                                (targetEp['label'] ??
                                        targetEp['title'] ??
                                        '第${(targetEp['index'] as num? ?? pickedIdx) + 1}集')
                                    .toString();
                            Navigator.pop(ctx);
                            unawaited(
                              _playEpisodeInHome(
                                entry.pluginId,
                                mid,
                                playlistId: plId,
                                episodeId: targetEpId,
                                episodeLabel: targetLbl,
                                streamIndex: 0,
                                startPosition: currentPos,
                              ),
                            );
                          },
                        ),
                    ],
                  ),
                ],
                if (streams.isNotEmpty) ...[
                  const SizedBox(height: 14),
                  const Text(
                    '清晰度 / 候选流',
                    style: TextStyle(color: Colors.white70, fontSize: 12.5),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final st in streams)
                        ChoiceChip(
                          label: Text(
                            '${st['label'] ?? "流 ${(st['index'] as num? ?? 0).toInt() + 1}"}',
                          ),
                          selected:
                              _activeStreamIndex ==
                              ((st['index'] as num?)?.toInt() ?? 0),
                          onSelected: (_) {
                            final idx = (st['index'] as num?)?.toInt() ?? 0;
                            final eid = _activeEpisodeId;
                            if (eid == null || eid.isEmpty) return;
                            Navigator.pop(ctx);
                            unawaited(
                              _playEpisodeInHome(
                                entry.pluginId,
                                mid,
                                playlistId: _activePlaylistId,
                                episodeId: eid,
                                episodeLabel: _activeEpisodeLabel,
                                streamIndex: idx,
                                startPosition: currentPos,
                              ),
                            );
                          },
                        ),
                    ],
                  ),
                ],
                const SizedBox(height: 16),
                Align(
                  alignment: Alignment.centerRight,
                  child: FilledButton.tonalIcon(
                    onPressed: () {
                      Navigator.pop(ctx);
                      onOpenDetail();
                    },
                    icon: const Icon(Icons.swap_horiz, size: 17),
                    label: const Text('去详情页跨源换源'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _openEpisodesSheet(
    BuildContext context,
    ({String pluginId, String pluginName, Map<String, Object?> item}) entry,
  ) async {
    final mid = entry.item['id']?.toString() ?? '';
    if (mid.isEmpty) return;
    var detail = _activeDetail;
    if (detail == null) {
      try {
        final raw = (await widget.state.callPlugin(
          entry.pluginId,
          'media.getDetail',
          {'id': mid},
        )) as Map?;
        detail = raw?.cast<String, Object?>();
        if (mounted) _activeDetail = detail;
      } catch (err) {
        if (!context.mounted) return;
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('获取选集失败：$err')));
        return;
      }
    }
    if (!context.mounted) return;
    final playlists = ((detail?['playlists'] as List?) ?? const [])
        .whereType<Map>()
        .toList();
    if (playlists.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('暂无可选分集')));
      return;
    }
    var sheetPlId = _activePlaylistId ?? playlists.first['id']?.toString();
    var page = 0;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: false,
      backgroundColor: Colors.transparent,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) {
          final activePl = playlists
                  .where((p) => p['id']?.toString() == sheetPlId)
                  .firstOrNull ??
              playlists.first;
          final eps = ((activePl['episodes'] as List?) ?? const [])
              .whereType<Map>()
              .toList();
          final totalPages = (eps.length / 50).ceil();
          final safePage = totalPages == 0 ? 0 : page.clamp(0, totalPages - 1);
          final paged = eps.skip(safePage * 50).take(50).toList();
          return LuminaGlassBox(
            useBlur: true,
            blurSigma: 24,
            customBorderRadius: const BorderRadius.vertical(
              top: Radius.circular(28),
            ),
            tintColor: const Color(0x88101626),
            borderColor: Colors.white.withAlpha(58),
            child: SafeArea(
              top: false,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(ctx).height * 0.65,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const SizedBox(height: 10),
                    Center(
                      child: Container(
                        width: 36,
                        height: 4,
                        decoration: BoxDecoration(
                          color: Colors.white30,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 10, 8, 6),
                      child: Row(
                        children: [
                          Text(
                            '选集（共 ${eps.length} 集）',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const Spacer(),
                          IconButton(
                            onPressed: () => Navigator.pop(ctx),
                            icon: const Icon(
                              Icons.close,
                              color: Colors.white70,
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (playlists.length > 1)
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 4,
                      ),
                      child: Row(
                        children: [
                          for (final pl in playlists)
                            Padding(
                              padding: const EdgeInsets.only(right: 8),
                              child: ChoiceChip(
                                label: Text(
                                  '${pl['label'] ?? pl['id'] ?? '线路'}',
                                ),
                                selected: pl['id']?.toString() == sheetPlId,
                                onSelected: (_) => setLocal(() {
                                  sheetPlId = pl['id']?.toString();
                                  page = 0;
                                }),
                              ),
                            ),
                        ],
                      ),
                    ),
                  if (totalPages > 1)
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 4,
                      ),
                      child: Row(
                        children: [
                          for (var i = 0; i < totalPages; i++)
                            Padding(
                              padding: const EdgeInsets.only(right: 8),
                              child: ChoiceChip(
                                label: Text(
                                  '${i * 50 + 1}–${((i + 1) * 50).clamp(0, eps.length)}',
                                ),
                                selected: safePage == i,
                                onSelected: (_) => setLocal(() => page = i),
                              ),
                            ),
                        ],
                      ),
                    ),
                  Flexible(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (var i = 0; i < paged.length; i++)
                            ChoiceChip(
                              label: Text(
                                '${paged[i]['label'] ?? paged[i]['title'] ?? "第${(paged[i]['index'] as num? ?? (safePage * 50 + i)) + 1}集"}',
                              ),
                              selected:
                                  paged[i]['id']?.toString() ==
                                  _activeEpisodeId,
                              onSelected: (_) {
                                final eid = paged[i]['id']?.toString();
                                if (eid == null) return;
                                final lbl =
                                    (paged[i]['label'] ??
                                            paged[i]['title'] ??
                                            '第${(paged[i]['index'] as num? ?? (safePage * 50 + i)) + 1}集')
                                        .toString();
                                Navigator.pop(ctx);
                                unawaited(
                                  _playEpisodeInHome(
                                    entry.pluginId,
                                    mid,
                                    playlistId: activePl['id']?.toString(),
                                    episodeId: eid,
                                    episodeLabel: lbl,
                                  ),
                                );
                              },
                            ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = OvpColors.of(context);
    final sources = _selectedHomeSources;
    if (sources.isEmpty) {
      final isDark = Theme.of(context).brightness == Brightness.dark;
      return LuminousAuraBackdrop(
        safeTop: true,
        child: Center(
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              32,
              24,
              32,
              24 + widget.bottomOverlayPadding,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.local_movies_outlined,
                  size: 56,
                  color: c.accent,
                ),
                const SizedBox(height: 20),
                Text(
                  '未选择首页播放片源',
                  style: TextStyle(
                    color: c.textPrimary,
                    fontSize: 21,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -0.4,
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  '在插件中心导入插件后，前往「设置 → 首页播放片源」勾选想要随机播放的来源。',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: c.textMuted,
                    fontSize: 13.5,
                    height: 1.55,
                  ),
                ),
                const SizedBox(height: 26),
                Wrap(
                  spacing: 12,
                  runSpacing: 10,
                  alignment: WrapAlignment.center,
                  children: [
                    OvpFocusable(
                      borderRadius: 24,
                      focusScale: 1.05,
                      tapToSelect: false,
                      onSelect: widget.onOpenPlugins,
                      child: FilledButton(
                        style: FilledButton.styleFrom(
                          backgroundColor: isDark
                              ? Colors.white
                              : c.textPrimary,
                          foregroundColor: isDark
                              ? Colors.black87
                              : Colors.white,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 24,
                            vertical: 12,
                          ),
                        ),
                        onPressed: widget.onOpenPlugins,
                        child: const Text('管理插件'),
                      ),
                    ),
                    OvpFocusable(
                      borderRadius: 24,
                      focusScale: 1.05,
                      tapToSelect: false,
                      onSelect: widget.onOpenSettings,
                      child: OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 20,
                            vertical: 12,
                          ),
                        ),
                        onPressed: widget.onOpenSettings,
                        child: const Text('选择首页片源'),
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

    if (!widget.state.homeAutoPlay && !_manualStarted) {
      return ColoredBox(
        color: Colors.black,
        child: SafeArea(
          bottom: false,
          child: Center(
          child: OvpFocusable(
            borderRadius: 10,
            focusScale: 1.05,
            tapToSelect: false,
            onSelect: () {
              setState(() => _manualStarted = true);
              _loadMoreQueue();
            },
            child: FilledButton.icon(
              onPressed: () {
                setState(() => _manualStarted = true);
                _loadMoreQueue();
              },
              icon: const Icon(Icons.play_arrow),
              label: const Text('开始首页播放'),
            ),
          ),
        ),
        ),
      );
    }

    if (_queue.isEmpty && _loadingQueue) {
      return const ColoredBox(
        color: Colors.black,
        child: SafeArea(
          bottom: false,
          child: Center(child: CircularProgressIndicator()),
        ),
      );
    }

    if (_queue.isEmpty) {
      return ColoredBox(
        color: Colors.black,
        child: SafeArea(
          bottom: false,
          child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  _queueError ?? '所选片源暂无可播条目',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white70),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  alignment: WrapAlignment.center,
                  children: [
                    OvpFocusable(
                      borderRadius: 10,
                      focusScale: 1.05,
                      tapToSelect: false,
                      onSelect: () => _loadMoreQueue(reset: true),
                      child: FilledButton(
                        onPressed: () => _loadMoreQueue(reset: true),
                        child: const Text('重新加载'),
                      ),
                    ),
                    OvpFocusable(
                      borderRadius: 10,
                      focusScale: 1.05,
                      tapToSelect: false,
                      onSelect: widget.onOpenSettings,
                      child: OutlinedButton(
                        onPressed: widget.onOpenSettings,
                        child: const Text('切换片源'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        ),
      );
    }

    final favMap =
        (widget.state.librarySnapshot['favorites'] as Map?) ?? const {};

    final pageView = PageView.builder(
      controller: _pageCtrl,
      scrollDirection: Axis.vertical,
      itemCount: _queue.length,
      onPageChanged: (idx) {
        if (idx >= _queue.length - 3) {
          unawaited(_loadMoreQueue());
        }
        unawaited(_playIndex(idx));
      },
      itemBuilder: (context, idx) {
        final entry = _queue[idx];
        final mid = entry.item['id']?.toString() ?? '';
        final title = entry.item['title']?.toString() ?? '';
        final desc = entry.item['description']?.toString();
        final epCount = (entry.item['episodeCount'] as num?)?.toInt() ?? 0;
        final score = (entry.item['score'] as num?)?.toDouble();
        final year = entry.item['year'];
        final isActive = idx == _activeIndex;
        final isFav = favMap.containsKey('${entry.pluginId}::$mid');
        final posterUrl = _assets.urlFor('${entry.pluginId}::$mid');
        final showVideo = isActive &&
            _adapter != null &&
            !_loadingStream &&
            _playError == null;
        final c = OvpColors.of(context);
        final topInset = MediaQuery.paddingOf(context).top;
        final isDesktop = MediaQuery.sizeOf(context).width >= 840;
        final compactRail = MediaQuery.sizeOf(context).height < 720;
        final railCircle = compactRail ? 36.0 : 40.0;
        final railGap = compactRail ? 4.0 : 6.0;

        Widget labeledAction({
          required String tooltip,
          required IconData icon,
          required String label,
          required VoidCallback onPressed,
          Color? iconColor,
        }) {
          return Tooltip(
            message: tooltip,
            child: InkWell(
              onTap: onPressed,
              borderRadius: BorderRadius.circular(24),
              child: Padding(
                padding: EdgeInsets.symmetric(
                  vertical: compactRail ? 2 : 4,
                  horizontal: 6,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: railCircle,
                      height: railCircle,
                      decoration: BoxDecoration(
                        color: const Color(0x66101218),
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: Colors.white.withAlpha(36),
                          width: 0.8,
                        ),
                      ),
                      child: Icon(
                        icon,
                        size: compactRail ? 19 : 21,
                        color: iconColor ?? Colors.white,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      label,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                        shadows: [Shadow(color: Colors.black87, blurRadius: 4)],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        }

        void openDetail() {
          widget.state.rememberCoverRef(
            entry.pluginId,
            mid,
            entry.item['cover'] ?? _activeDetail?['cover'],
          );
          _adapter?.pause();
          if (widget.onOpenMediaAt != null) {
            widget.onOpenMediaAt!(
              entry.pluginId,
              mid,
              playlistId: isActive ? _activePlaylistId : null,
              episodeId: isActive ? _activeEpisodeId : null,
              position: isActive ? _playerSnap.position : null,
            );
          } else {
            widget.onOpenMedia(entry.pluginId, mid);
          }
        }

        return ColoredBox(
          color: Colors.black,
          child: Stack(
            fit: StackFit.expand,
            children: [
              // 1. Background poster or live video surface (avoid Opacity saveLayer)
              if (!showVideo || _videoFit == BoxFit.contain)
                MediaPosterImage(
                  url: posterUrl,
                  title: title,
                  cacheWidth: 720,
                ),
              if (showVideo && _videoFit == BoxFit.contain)
                const IgnorePointer(
                  child: ColoredBox(color: Color(0xB8000000)),
                ),
              if (showVideo)
                RepaintBoundary(
                  child: buildAdapterVideoWidget(_adapter!, fit: _videoFit),
                ),
              // 2. Silky deep theater dissolve for crisp editorial text
              if (!_cleanMode)
                const IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          Colors.black45,
                          Colors.transparent,
                          Colors.transparent,
                          Color(0xB808090C),
                          Color(0xFA08090C),
                        ],
                        stops: [0.0, 0.20, 0.52, 0.80, 1.0],
                      ),
                    ),
                  ),
                ),
              // 3. Full-screen gesture layer: tap clean screen, double-tap
              // play/pause, long-press 2x speed (+ drag up to lock), horizontal
              // 20s precision scrub.
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => setState(() => _cleanMode = !_cleanMode),
                onDoubleTap: () {
                  if (!isActive || _adapter == null) return;
                  if (_playerSnap.playing) {
                    _adapter!.pause();
                  } else {
                    _adapter!.play();
                  }
                },
                onLongPressStart: (_) {
                  if (!isActive || _adapter == null) return;
                  setState(() {
                    _holdSpeed = true;
                    _lockArmed = false;
                  });
                  _applyRate();
                  unawaited(HapticFeedback.lightImpact());
                },
                onLongPressMoveUpdate: (details) {
                  if (!_holdSpeed) return;
                  final armed = details.offsetFromOrigin.dy < -64;
                  if (armed != _lockArmed) {
                    setState(() => _lockArmed = armed);
                  }
                },
                onLongPressEnd: (_) {
                  if (!_holdSpeed) return;
                  setState(() {
                    _holdSpeed = false;
                    if (_lockArmed) _speedLocked = true;
                    _lockArmed = false;
                  });
                  _applyRate();
                },
                onHorizontalDragStart: (details) {
                  if (!isActive ||
                      _adapter == null ||
                      _playerSnap.duration <= Duration.zero) {
                    return;
                  }
                  setState(() {
                    _gestureScrubbing = true;
                    _gestureStartX = details.localPosition.dx;
                    _gestureBasePos = _playerSnap.position;
                    _gestureTargetPos = _playerSnap.position;
                  });
                },
                onHorizontalDragUpdate: (details) {
                  if (!_gestureScrubbing ||
                      _playerSnap.duration <= Duration.zero) {
                    return;
                  }
                  final width =
                      MediaQuery.sizeOf(context).width.clamp(120, 4000);
                  final durMs = _playerSnap.duration.inMilliseconds;
                  final spanSec = math.min(durMs / 1000.0, 20.0);
                  final dx = details.localPosition.dx - _gestureStartX;
                  final targetMs = (_gestureBasePos.inMilliseconds +
                          (dx / width) * spanSec * 1000)
                      .round()
                      .clamp(0, durMs);
                  setState(
                    () => _gestureTargetPos = Duration(milliseconds: targetMs),
                  );
                },
                onHorizontalDragEnd: (_) {
                  if (!_gestureScrubbing) return;
                  final target = _gestureTargetPos;
                  setState(() => _gestureScrubbing = false);
                  unawaited(_adapter?.seek(target));
                },
                onHorizontalDragCancel: () {
                  if (_gestureScrubbing) {
                    setState(() => _gestureScrubbing = false);
                  }
                },
                child: SafeArea(
                  bottom: false,
                  child: Center(
                    child: isActive && (_loadingStream || _playerSnap.buffering)
                        ? const CircularProgressIndicator(color: Colors.white70)
                        : isActive &&
                                !_playerSnap.playing &&
                                _playError == null &&
                                _adapter != null
                            ? GestureDetector(
                                onTap: () => unawaited(_adapter!.play()),
                                child: Container(
                                  width: 64,
                                  height: 64,
                                  decoration: BoxDecoration(
                                    color: Colors.black.withAlpha(140),
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                      color: Colors.white.withAlpha(45),
                                    ),
                                  ),
                                  child: const Icon(
                                    Icons.play_arrow_rounded,
                                    size: 38,
                                    color: Colors.white,
                                  ),
                                ),
                              )
                            : const SizedBox.shrink(),
                  ),
                ),
              ),
              // 4. Centered large scrub readout while horizontally dragging
              if (isActive && _gestureScrubbing)
                IgnorePointer(
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _fmtDuration(_gestureTargetPos),
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 34,
                            fontWeight: FontWeight.w700,
                            fontFeatures: [FontFeature.tabularFigures()],
                            shadows: [
                              Shadow(color: Colors.black87, blurRadius: 10),
                            ],
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '/ ${_fmtDuration(_playerSnap.duration)}',
                          style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 13,
                            fontFeatures: [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              // 5. Top speed status / unlock pill
              if (isActive &&
                  (!_cleanMode || _holdSpeed) &&
                  (_holdSpeed || _speedLocked))
                Positioned(
                  top: topInset + 52,
                  left: 0,
                  right: 0,
                  child: Center(
                    child: GestureDetector(
                      onTap: () {
                        if (_speedLocked) {
                          setState(() => _speedLocked = false);
                          _applyRate();
                        }
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: _speedLocked
                              ? c.accent
                              : Colors.black.withAlpha(170),
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.bolt_rounded,
                              size: 15,
                              color: _speedLocked ? c.onAccent : Colors.amber,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              _speedLocked
                                  ? '2.0x 已锁定 · 点按解除'
                                  : '2.0x 倍速中 · 松开恢复',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: _speedLocked ? c.onAccent : Colors.white,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              // 6. Drag-up-to-lock speed hint pill during long press
              if (isActive && _holdSpeed)
                Positioned(
                  top: MediaQuery.sizeOf(context).height * 0.36,
                  left: 0,
                  right: 0,
                  child: IgnorePointer(
                    child: Center(
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 140),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 9,
                        ),
                        decoration: BoxDecoration(
                          color: _lockArmed
                              ? c.accent
                              : Colors.black.withAlpha(185),
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.lock_outline_rounded,
                              size: 16,
                              color: _lockArmed ? c.onAccent : Colors.white,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              _lockArmed ? '松开锁定 2.0x' : '上滑到此锁定倍速',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w700,
                                color: _lockArmed ? c.onAccent : Colors.white,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              // 7. Chrome overlays (hidden in clean mode)
              if (!_cleanMode) ...[
                // Top "为你推荐" floating frosted glass capsule + glass search orb
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: SafeArea(
                    bottom: false,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(14, 8, 12, 4),
                      child: Row(
                        children: [
                          LuminaGlassBox(
                            useBlur: true,
                            blurSigma: 20,
                            borderRadius: 24,
                            tintColor: const Color(0x73101218),
                            borderColor: Colors.white.withAlpha(34),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 7,
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Container(
                                  width: 6,
                                  height: 6,
                                  decoration: BoxDecoration(
                                    color: c.accent,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                                const SizedBox(width: 7),
                                const Text(
                                  '为你推荐',
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 14.5,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: Colors.white.withAlpha(32),
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Text(
                                    entry.pluginName,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const Spacer(),
                          if (widget.onOpenSearch != null)
                            LuminaGlassBox(
                              useBlur: true,
                              blurSigma: 20,
                              borderRadius: 20,
                              width: 40,
                              height: 40,
                              tintColor: const Color(0x73101218),
                              borderColor: Colors.white.withAlpha(34),
                              child: IconButton(
                                tooltip: '搜索',
                                padding: EdgeInsets.zero,
                                onPressed: widget.onOpenSearch,
                                icon: const Icon(
                                  Icons.search_rounded,
                                  color: Colors.white,
                                  size: 20,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
                // Right-side vertical labeled actions
                Positioned(
                  right: 8,
                  bottom: (compactRail ? 84 : 100) + widget.bottomOverlayPadding,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      labeledAction(
                        tooltip: _playerSnap.muted ? '取消静音' : '静音',
                        icon: _playerSnap.muted
                            ? Icons.volume_off_rounded
                            : Icons.volume_up_rounded,
                        label: _playerSnap.muted ? '静音' : '声音',
                        onPressed: () {
                          _ensureAdapter();
                          _adapter!.setMuted(!_playerSnap.muted);
                        },
                      ),
                      SizedBox(height: railGap),
                      labeledAction(
                        tooltip: isFav ? '取消收藏' : '收藏',
                        icon: isFav
                            ? Icons.favorite_rounded
                            : Icons.favorite_border_rounded,
                        iconColor: isFav ? Colors.pinkAccent : Colors.white,
                        label: isFav ? '已收藏' : '收藏',
                        onPressed: () => _toggleFavorite(entry),
                      ),
                      SizedBox(height: railGap),
                      labeledAction(
                        tooltip: '选集',
                        icon: Icons.format_list_numbered_rounded,
                        label: '选集',
                        onPressed: () => _openEpisodesSheet(context, entry),
                      ),
                      SizedBox(height: railGap),
                      labeledAction(
                        tooltip: '换线',
                        icon: Icons.alt_route_rounded,
                        label: '换线',
                        onPressed: () =>
                            _openLineSheet(context, entry, openDetail),
                      ),
                      SizedBox(height: railGap),
                      PopupMenuButton<double>(
                        tooltip: '倍速',
                        initialValue: _effectiveRate,
                        onSelected: (r) {
                          setState(() {
                            _manualRate = r;
                            _speedLocked = false;
                          });
                          _applyRate();
                        },
                        itemBuilder: (_) => const [
                          PopupMenuItem(value: 0.75, child: Text('0.75x')),
                          PopupMenuItem(value: 1.0, child: Text('1.0x')),
                          PopupMenuItem(value: 1.25, child: Text('1.25x')),
                          PopupMenuItem(value: 1.5, child: Text('1.5x')),
                          PopupMenuItem(value: 2.0, child: Text('2.0x')),
                        ],
                        child: Padding(
                          padding: EdgeInsets.symmetric(
                            vertical: compactRail ? 2 : 4,
                            horizontal: 6,
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: railCircle,
                                height: railCircle,
                                decoration: BoxDecoration(
                                  color: const Color(0x66101218),
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: Colors.white.withAlpha(36),
                                    width: 0.8,
                                  ),
                                ),
                                alignment: Alignment.center,
                                child: Text(
                                  '${_effectiveRate == _effectiveRate.roundToDouble() ? _effectiveRate.toStringAsFixed(0) : _effectiveRate}x',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 11,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                              const SizedBox(height: 3),
                              const Text(
                                '倍速',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 11,
                                  fontWeight: FontWeight.w500,
                                  shadows: [
                                    Shadow(
                                      color: Colors.black87,
                                      blurRadius: 4,
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      SizedBox(height: railGap),
                      labeledAction(
                        tooltip: '详情与选集',
                        icon: Icons.info_outline_rounded,
                        label: '详情',
                        onPressed: openDetail,
                      ),
                      SizedBox(height: railGap),
                      labeledAction(
                        tooltip: '切换画面比例',
                        icon: _videoFit == BoxFit.cover
                            ? Icons.fit_screen_rounded
                            : Icons.aspect_ratio_rounded,
                        label: _videoFit == BoxFit.cover ? '完整' : '铺满',
                        onPressed: () => setState(() {
                          _videoFit = _videoFit == BoxFit.cover
                              ? BoxFit.contain
                              : BoxFit.cover;
                        }),
                      ),
                      SizedBox(height: railGap),
                      labeledAction(
                        tooltip: '刷新播放',
                        icon: Icons.refresh_rounded,
                        label: '刷新',
                        onPressed: () => _playIndex(idx),
                      ),
                    ],
                  ),
                ),
                // Desktop quick up/down pager (shifted left of right action rail)
                if (isDesktop)
                  Positioned(
                    right: 78,
                    top: 0,
                    bottom: 0,
                    child: Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton.filledTonal(
                            tooltip: '上一条',
                            onPressed: idx > 0
                                ? () => _pageCtrl.previousPage(
                                      duration:
                                          const Duration(milliseconds: 240),
                                      curve: Curves.easeOut,
                                    )
                                : null,
                            icon: const Icon(Icons.keyboard_arrow_up_rounded),
                          ),
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 4),
                            child: Text(
                              '${idx + 1} / ${_queue.length}',
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 11,
                              ),
                            ),
                          ),
                          IconButton.filledTonal(
                            tooltip: '下一条',
                            onPressed: idx + 1 < _queue.length
                                ? () => _pageCtrl.nextPage(
                                      duration:
                                          const Duration(milliseconds: 240),
                                      curve: Curves.easeOut,
                                    )
                                : null,
                            icon: const Icon(Icons.keyboard_arrow_down_rounded),
                          ),
                        ],
                      ),
                    ),
                  ),
                // Theatrical metadata + crisp white pill floating directly on dissolve
                Positioned(
                  left: 18,
                  right: isDesktop ? 144 : 78,
                  bottom: 46 + widget.bottomOverlayPadding,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (isActive && _playError != null)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  _playError!,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Colors.redAccent,
                                    fontSize: 12,
                                  ),
                                ),
                              ),
                              TextButton(
                                onPressed: () => _playIndex(idx),
                                child: const Text('重试'),
                              ),
                            ],
                          ),
                        ),
                      Text(
                        title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 22,
                          fontWeight: FontWeight.w800,
                          height: 1.15,
                          letterSpacing: -0.4,
                          shadows: [
                            Shadow(
                              color: Colors.black54,
                              blurRadius: 12,
                              offset: Offset(0, 2),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 4),
                      Wrap(
                        spacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            entry.pluginName,
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 12,
                            ),
                          ),
                          if (year != null)
                            Text(
                              '$year',
                              style: const TextStyle(
                                color: Colors.white60,
                                fontSize: 12,
                              ),
                            ),
                          if (score != null && score > 0)
                            Text(
                              '评分 ${score.toStringAsFixed(1)}',
                              style: const TextStyle(
                                color: Colors.amberAccent,
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      GestureDetector(
                        onTap: openDetail,
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            Expanded(
                              child: Text(
                                (desc != null && desc.isNotEmpty)
                                    ? desc
                                    : '发现下一部值得看的故事',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white70,
                                  fontSize: 12.5,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            const Text(
                              '展开',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 10),
                      DecoratedBox(
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(18),
                        ),
                        child: Material(
                          color: Colors.transparent,
                          child: InkWell(
                            onTap: openDetail,
                            borderRadius: BorderRadius.circular(18),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 9,
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(
                                    Icons.play_arrow_rounded,
                                    color: Colors.black87,
                                    size: 18,
                                  ),
                                  const SizedBox(width: 6),
                                  Flexible(
                                    child: Text(
                                      (isActive &&
                                              _activeEpisodeLabel != null &&
                                              _activeEpisodeLabel!.isNotEmpty)
                                          ? '观看完整作品 · $_activeEpisodeLabel'
                                          : (epCount > 0
                                              ? '观看完整作品 · 共 $epCount 集'
                                              : '观看完整作品'),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        color: Colors.black87,
                                        fontSize: 13,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 4),
                                  const Icon(
                                    Icons.chevron_right_rounded,
                                    color: Colors.black54,
                                    size: 18,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                // Bottom draggable progress bar (synced with horizontal screen scrub)
                if (isActive &&
                    _adapter != null &&
                    _playerSnap.duration > Duration.zero)
                  Positioned(
                    left: 12,
                    right: 12,
                    bottom: 8 + widget.bottomOverlayPadding,
                    child: ValueListenableBuilder<PlayerStateSnapshot>(
                      valueListenable: _progressNotifier,
                      builder: (context, snap, _) {
                        if (snap.duration <= Duration.zero) {
                          return const SizedBox.shrink();
                        }
                        final durMs = snap.duration.inMilliseconds
                            .clamp(1, 1 << 31)
                            .toDouble();
                        final posMs = (_gestureScrubbing
                                ? _gestureTargetPos.inMilliseconds.toDouble()
                                : (_scrubbing
                                    ? _scrubValueMs
                                    : snap.position.inMilliseconds.toDouble()))
                            .clamp(0.0, durMs);
                        final bufMs = (snap.position + snap.bufferedAhead)
                            .inMilliseconds
                            .toDouble()
                            .clamp(0.0, durMs);
                        final curText = _fmtDuration(
                          Duration(milliseconds: posMs.round()),
                        );
                        final durText = _fmtDuration(snap.duration);
                        return Row(
                          children: [
                            Text(
                              curText,
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 11,
                                fontFeatures: [FontFeature.tabularFigures()],
                              ),
                            ),
                            Expanded(
                              child: SliderTheme(
                                data: SliderTheme.of(context).copyWith(
                                  trackHeight:
                                      (_scrubbing || _gestureScrubbing)
                                          ? 4.5
                                          : 2.5,
                                  activeTrackColor: Colors.white,
                                  secondaryActiveTrackColor: Colors.white38,
                                  inactiveTrackColor: Colors.white24,
                                  thumbColor: Colors.white,
                                  thumbShape: RoundSliderThumbShape(
                                    enabledThumbRadius:
                                        (_scrubbing || _gestureScrubbing)
                                            ? 7.5
                                            : 5.0,
                                  ),
                                  overlayShape: const RoundSliderOverlayShape(
                                    overlayRadius: 14,
                                  ),
                                ),
                                child: Slider(
                                  value: posMs,
                                  min: 0,
                                  max: durMs,
                                  secondaryTrackValue: bufMs,
                                  onChangeStart: (v) => setState(() {
                                    _scrubbing = true;
                                    _scrubValueMs = v;
                                  }),
                                  onChanged: (v) {
                                    _scrubValueMs = v;
                                    _progressNotifier.value =
                                        _progressNotifier.value;
                                    setState(() {});
                                  },
                                  onChangeEnd: (v) {
                                    setState(() => _scrubbing = false);
                                    _adapter?.seek(
                                      Duration(milliseconds: v.round()),
                                    );
                                  },
                                ),
                              ),
                            ),
                            Text(
                              durText,
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 11,
                                fontFeatures: [FontFeature.tabularFigures()],
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                if (isActive && _adapter != null && _scrubbing)
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 120,
                    child: IgnorePointer(
                      child: Center(
                        child: LuminaGlassBox(
                          useBlur: true,
                          blurSigma: 14,
                          borderRadius: 20,
                          tintColor: const Color(0xA60E1118),
                          borderColor: Colors.white.withAlpha(40),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 8,
                          ),
                          child: Text(
                            '${_fmtDuration(Duration(milliseconds: _scrubValueMs.round()))} / ${_fmtDuration(_playerSnap.duration)}',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ],
          ),
        );
      },
    );

    if (!widget.active) return pageView;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.space): () {
          if (_adapter == null) return;
          if (_playerSnap.playing) {
            unawaited(_adapter!.pause());
          } else {
            unawaited(_adapter!.play());
          }
        },
        const SingleActivator(LogicalKeyboardKey.arrowUp): () {
          if (_activeIndex > 0 && _pageCtrl.hasClients) {
            unawaited(
              _pageCtrl.previousPage(
                duration: const Duration(milliseconds: 240),
                curve: Curves.easeOut,
              ),
            );
          }
        },
        const SingleActivator(LogicalKeyboardKey.arrowDown): () {
          if (_activeIndex + 1 < _queue.length && _pageCtrl.hasClients) {
            unawaited(
              _pageCtrl.nextPage(
                duration: const Duration(milliseconds: 240),
                curve: Curves.easeOut,
              ),
            );
          }
        },
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () {
          if (_adapter == null || _playerSnap.duration <= Duration.zero) return;
          final targetMs = (_playerSnap.position.inMilliseconds - 10000).clamp(
            0,
            _playerSnap.duration.inMilliseconds,
          );
          unawaited(_adapter!.seek(Duration(milliseconds: targetMs)));
        },
        const SingleActivator(LogicalKeyboardKey.arrowRight): () {
          if (_adapter == null || _playerSnap.duration <= Duration.zero) return;
          final targetMs = (_playerSnap.position.inMilliseconds + 10000).clamp(
            0,
            _playerSnap.duration.inMilliseconds,
          );
          unawaited(_adapter!.seek(Duration(milliseconds: targetMs)));
        },
        const SingleActivator(LogicalKeyboardKey.keyM): () {
          _ensureAdapter();
          unawaited(_adapter!.setMuted(!_playerSnap.muted));
        },
      },
      child: Focus(autofocus: false, child: pageView),
    );
  }
}
