import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../platform/ovp_platform_adapter.dart';
import '../../player/ovp_player_surface.dart';
import '../../player/platform_player_adapters.dart';
import '../../player/video_player_adapter.dart';
import '../../state/app_state.dart';
import '../../theme/ovp_theme.dart';
import '../../widgets/media_poster.dart';
import '../../widgets/tv_focus.dart';
import '../browse/browse_pages.dart';
import '../content/comments_panel.dart';

class MediaDetailPage extends StatefulWidget {
  const MediaDetailPage({
    super.key,
    required this.state,
    required this.pluginId,
    required this.mediaId,
    this.initialPlaylistId,
    this.initialEpisodeId,
    this.initialPosition,
    this.adapterBuilder,
  });

  final OvpAppState state;
  final String pluginId;
  final String mediaId;
  final String? initialPlaylistId;
  final String? initialEpisodeId;
  final Duration? initialPosition;
  final VideoPlayerAdapter Function()? adapterBuilder;

  @override
  State<MediaDetailPage> createState() => _MediaDetailPageState();
}

enum _PlayerDisplayMode { inline, portraitFull, landscapeFull }

class _MediaDetailPageState extends State<MediaDetailPage> {
  final GlobalKey _playerSurfaceKey = GlobalKey();
  final OvpPlayerController _playerController = OvpPlayerController();
  VideoPlayerAdapter? _adapter;
  StreamSubscription<PlayerStateSnapshot>? _adapterErrSub;
  Timer? _expiryRefreshTimer;
  Duration _lastPosition = Duration.zero;
  int _autoRefreshAttempts = 0;
  bool _refreshing = false;
  Map<String, Object?>? _detail;
  Map<String, Object?>? _prepared;
  String? _selectedPlaylistId;
  String? _selectedEpisodeId;
  String? _selectedResolverId;
  int _selectedStreamIndex = 0;
  int _episodePage = 0;
  bool _loading = true;
  String? _error;
  _PlayerDisplayMode _displayMode = _PlayerDisplayMode.inline;
  bool get _fullscreen => _displayMode != _PlayerDisplayMode.inline;
  bool _initialMuteApplied = false;
  bool _reportedProgress = false;
  Duration _resumePos = Duration.zero;
  late final AssetSessionManager _coverAssets = AssetSessionManager(
    widget.state,
  );

  @override
  void initState() {
    super.initState();
    _loadDetail();
  }

  @override
  void dispose() {
    _expiryRefreshTimer?.cancel();
    _adapterErrSub?.cancel();
    if (_fullscreen) {
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
      unawaited(SystemChrome.setPreferredOrientations(DeviceOrientation.values));
    }
    _coverAssets.dispose();
    _releaseSession();
    _adapter?.dispose();
    if (_reportedProgress) {
      unawaited(widget.state.refreshLibrarySnapshot());
    }
    super.dispose();
  }

  Future<void> _enterTvFullscreen() async {
    await _setFullscreen(true);
    if (_prepared == null && _selectedEpisodeId != null) {
      await _prepareAndPlay(reason: 'play', startPos: _resumePos);
    } else if (_adapter != null && !_adapter!.currentSnapshot.playing) {
      await _adapter!.play();
    }
  }

  Future<void> _setDisplayMode(_PlayerDisplayMode mode) async {
    if (_displayMode == mode) return;
    setState(() => _displayMode = mode);
    if (mode != _PlayerDisplayMode.inline) {
      if (_adapter != null && !_adapter!.currentSnapshot.playing) {
        unawaited(_adapter!.play());
      }
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      if (mode == _PlayerDisplayMode.portraitFull) {
        await SystemChrome.setPreferredOrientations([
          DeviceOrientation.portraitUp,
        ]);
      } else {
        await SystemChrome.setPreferredOrientations([
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]);
      }
    } else {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      await SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    }
  }

  Future<void> _setFullscreen(bool enabled) => _setDisplayMode(
    enabled ? _PlayerDisplayMode.landscapeFull : _PlayerDisplayMode.inline,
  );

  void _switchPlaylist(String playlistId, List<Map> playlists) {
    final currentPl = playlists
            .where((p) => p['id']?.toString() == _selectedPlaylistId)
            .firstOrNull ??
        (playlists.isNotEmpty ? playlists.first : null);
    final currentEps = ((currentPl?['episodes'] as List?) ?? const [])
        .whereType<Map>()
        .toList();
    final currentIdx = currentEps.indexWhere(
      (e) => e['id']?.toString() == _selectedEpisodeId,
    );

    final targetPl = playlists
        .where((p) => p['id']?.toString() == playlistId)
        .firstOrNull;
    final targetEps = ((targetPl?['episodes'] as List?) ?? const [])
        .whereType<Map>()
        .toList();
    String? targetEpId;
    var pickedIdx = 0;
    if (targetEps.isNotEmpty) {
      pickedIdx = currentIdx >= 0
          ? currentIdx.clamp(0, targetEps.length - 1)
          : 0;
      targetEpId = targetEps[pickedIdx]['id']?.toString();
    }
    setState(() {
      _selectedPlaylistId = playlistId;
      _selectedEpisodeId = targetEpId;
      _selectedStreamIndex = 0;
      _episodePage = pickedIdx ~/ 50;
    });
    if (targetEpId != null && targetEpId.isNotEmpty) {
      unawaited(_prepareAndPlay(reason: 'play', startPos: _lastPosition));
    }
  }

  Future<void> _openMobileEpisodesSheet(
    List<Map> playlists,
    List<Map> streams,
  ) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF151821),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        var sheetPlId = _selectedPlaylistId ??
            (playlists.isNotEmpty ? playlists.first['id']?.toString() : null);
        var page = _episodePage;
        return StatefulBuilder(
          builder: (ctx, setLocal) {
            final activePl = playlists
                    .where((p) => p['id']?.toString() == sheetPlId)
                    .firstOrNull ??
                (playlists.isNotEmpty ? playlists.first : null);
            final eps = ((activePl?['episodes'] as List?) ?? const [])
                .whereType<Map>()
                .toList();
            final totalPages = (eps.length / 50).ceil();
            final safePage =
                totalPages == 0 ? 0 : page.clamp(0, totalPages - 1);
            final paged = eps.skip(safePage * 50).take(50).toList();
            return SafeArea(
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: 680,
                  maxHeight: MediaQuery.sizeOf(ctx).height * 0.72,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 14, 8, 8),
                      child: Row(
                        children: [
                          Text(
                            '选集与换线（${eps.length}）',
                            style: const TextStyle(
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
                    ),
                    if (streams.length > 1) ...[
                      const Padding(
                        padding: EdgeInsets.fromLTRB(16, 0, 16, 4),
                        child: Text(
                          '清晰度 / 候选流',
                          style: TextStyle(
                            color: Colors.white70,
                            fontSize: 12,
                          ),
                        ),
                      ),
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 2,
                        ),
                        child: Row(
                          children: [
                            for (final st in streams)
                              Padding(
                                padding: const EdgeInsets.only(right: 8),
                                child: ChoiceChip(
                                  label: Text('${st['label']}'),
                                  selected: _selectedStreamIndex ==
                                      (st['index'] as num).toInt(),
                                  onSelected: (_) {
                                    final idx = (st['index'] as num).toInt();
                                    Navigator.pop(ctx);
                                    setState(() => _selectedStreamIndex = idx);
                                    unawaited(
                                      _prepareAndPlay(
                                        reason: 'play',
                                        startPos: _lastPosition,
                                      ),
                                    );
                                  },
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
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
                                    _selectedEpisodeId,
                                onSelected: (_) {
                                  final eid = paged[i]['id']?.toString();
                                  if (eid == null) return;
                                  Navigator.pop(ctx);
                                  setState(() {
                                    _selectedPlaylistId =
                                        activePl?['id']?.toString();
                                    _selectedEpisodeId = eid;
                                    _episodePage = safePage;
                                  });
                                  unawaited(_prepareAndPlay(reason: 'play'));
                                },
                              ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _releaseSession() async {
    final sid = _prepared?['sessionId']?.toString();
    if (sid != null) {
      try {
        await widget.state.bridge.hostDispatch('media.release', {
          'sessionId': sid,
        });
      } catch (_) {}
    }
  }

  Future<void> _loadDetail() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final raw = (await widget.state.callPlugin(
        widget.pluginId,
        'media.getDetail',
        {'id': widget.mediaId},
      )) as Map?;
      final detail = raw?.cast<String, Object?>() ?? {};
      final playlists = ((detail['playlists'] as List?) ?? const [])
          .whereType<Map>()
          .toList();
      final firstPl = playlists.isNotEmpty ? playlists.first : null;
      final firstEps = ((firstPl?['episodes'] as List?) ?? const [])
          .whereType<Map>()
          .toList();

      String? targetPlId = firstPl?['id']?.toString();
      String? targetEpId =
          firstEps.isNotEmpty ? firstEps.first['id']?.toString() : null;
      Duration resumePos = Duration.zero;
      bool usedExplicitInitial = false;

      if (widget.initialEpisodeId != null &&
          widget.initialEpisodeId!.isNotEmpty) {
        for (final pl in playlists) {
          final plId = pl['id']?.toString();
          if (widget.initialPlaylistId != null &&
              widget.initialPlaylistId!.isNotEmpty &&
              plId != widget.initialPlaylistId) {
            continue;
          }
          final eps = ((pl['episodes'] as List?) ?? const [])
              .whereType<Map>()
              .toList();
          if (eps.any((e) => e['id']?.toString() == widget.initialEpisodeId)) {
            targetPlId = plId;
            targetEpId = widget.initialEpisodeId;
            resumePos = widget.initialPosition ?? Duration.zero;
            usedExplicitInitial = true;
            break;
          }
        }
      }

      final histMap =
          (widget.state.librarySnapshot['history'] as Map?) ?? const {};
      final histEntry = histMap['${widget.pluginId}::${widget.mediaId}'];
      if (!usedExplicitInitial &&
          widget.state.effectiveShowContinueWatching &&
          widget.state.isHistoryPluginAllowed(widget.pluginId) &&
          histEntry is Map) {
        final lp = histEntry['lastProgress'];
        if (lp is Map) {
          final savedPlId = lp['playlistId']?.toString();
          final savedEpId = lp['episodeId']?.toString();
          if (savedEpId != null && savedEpId.isNotEmpty) {
            for (final pl in playlists) {
              final plId = pl['id']?.toString();
              if (savedPlId != null &&
                  savedPlId.isNotEmpty &&
                  plId != savedPlId) {
                continue;
              }
              final eps = ((pl['episodes'] as List?) ?? const [])
                  .whereType<Map>()
                  .toList();
              if (eps.any((e) => e['id']?.toString() == savedEpId)) {
                targetPlId = plId;
                targetEpId = savedEpId;
                final completed = lp['completed'] == true;
                final posSec = (lp['positionSec'] as num?)?.toDouble() ?? 0.0;
                if (!completed && posSec > 5.0) {
                  resumePos = Duration(milliseconds: (posSec * 1000).round());
                }
                break;
              }
            }
          }
        }
      }

      if (!mounted) return;
      setState(() {
        _detail = detail;
        _selectedPlaylistId = targetPlId;
        _selectedEpisodeId = targetEpId;
        _resumePos = resumePos;
        _loading = false;
      });
      final resolvedCover =
          detail['cover'] ??
          widget.state.coverRefFor(widget.pluginId, widget.mediaId);
      if (resolvedCover != null) {
        widget.state.rememberCoverRef(
          widget.pluginId,
          widget.mediaId,
          resolvedCover,
        );
        unawaited(
          _coverAssets.prepareForPlugin(widget.pluginId, {
            widget.mediaId: resolvedCover,
          }).then((_) {
            if (mounted) setState(() {});
          }),
        );
      }
      if (_selectedEpisodeId != null) {
        await _prepareAndPlay(reason: 'play', startPos: resumePos);
      }
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _error = err.toString();
        _loading = false;
      });
    }
  }

  void _bindAdapterListeners() {
    _adapterErrSub?.cancel();
    final adapter = _adapter;
    if (adapter == null) return;
    _adapterErrSub = adapter.stateStream.listen((snap) {
      if (snap.position > Duration.zero) {
        _lastPosition = snap.position;
      }
      if (snap.error != null &&
          _autoRefreshAttempts < 1 &&
          !_refreshing &&
          _prepared?['sessionId'] != null) {
        _autoRefreshAttempts++;
        unawaited(_refreshPlayback(preservePosition: true));
      }
    });
  }

  void _scheduleExpiryRefresh(Object? expiresAtRaw) {
    _expiryRefreshTimer?.cancel();
    if (expiresAtRaw is! num || expiresAtRaw <= 0) return;
    final expMs = expiresAtRaw > 1000000000000
        ? expiresAtRaw.toInt()
        : (expiresAtRaw * 1000).toInt();
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final leadMs = expMs - nowMs - 30000;
    if (leadMs <= 0) return;
    final delay = Duration(
      milliseconds: leadMs.clamp(10000, 6 * 3600 * 1000),
    );
    _expiryRefreshTimer = Timer(delay, () {
      if (mounted) unawaited(_refreshPlayback(preservePosition: true));
    });
  }

  Future<void> _refreshPlayback({bool preservePosition = true}) async {
    if (_refreshing) return;
    final sid = _prepared?['sessionId']?.toString();
    final targetPos = preservePosition ? _lastPosition : Duration.zero;
    if (sid == null || sid.isEmpty) {
      await _prepareAndPlay(reason: 'refresh', startPos: targetPos);
      return;
    }
    _refreshing = true;
    try {
      final res = (await widget.state.bridge.hostDispatch('media.refresh', {
        'sessionId': sid,
      })) as Map?;
      if (!mounted || res == null || res['kind'] != 'media') {
        _refreshing = false;
        await _prepareAndPlay(reason: 'refresh', startPos: targetPos);
        return;
      }
      final subs = ((res['subtitles'] as List?) ?? const [])
          .whereType<Map>()
          .map(
            (s) => SubtitleTrackRef(
              url: '${s['url']}',
              format: 'vtt',
              label: s['label']?.toString(),
              language: s['language']?.toString(),
              isDefault: s['default'] == true,
            ),
          )
          .toList();
      _adapter ??= widget.adapterBuilder?.call() ??
          createPlatformVideoPlayerAdapter();
      _bindAdapterListeners();
      await _adapter!.open(
        url: '${res['url']}',
        startPosition: targetPos,
        subtitles: subs,
      );
      _scheduleExpiryRefresh(res['expiresAt']);
      if (mounted) {
        setState(() {
          _prepared = res.cast<String, Object?>();
          _error = null;
        });
      }
    } catch (_) {
      _refreshing = false;
      if (mounted) {
        await _prepareAndPlay(reason: 'refresh', startPos: targetPos);
      }
      return;
    } finally {
      _refreshing = false;
    }
  }

  Future<void> _prepareAndPlay({
    required String reason,
    Duration startPos = Duration.zero,
  }) async {
    final epId = _selectedEpisodeId;
    if (epId == null) return;
    if (reason == 'play') {
      _autoRefreshAttempts = 0;
    }
    _expiryRefreshTimer?.cancel();
    await _releaseSession();
    try {
      final res = (await widget.state.bridge.hostDispatch('media.prepare', {
        'id': widget.pluginId,
        'args': {
          'mediaId': widget.mediaId,
          'episodeId': epId,
          'playlistId': _selectedPlaylistId,
          'reason': reason,
          'codecs': ['h264', 'hevc'],
        },
        'streamIndex': _selectedStreamIndex,
        'resolverId': _selectedResolverId,
        'reason': reason,
      })) as Map?;
      if (!mounted || res == null) return;

      final kind = res['kind']?.toString();
      if (kind == 'external') {
        final ext = (res['external'] as Map?)?.cast<String, Object?>();
        final url = ext?['url']?.toString() ?? '';
        await _confirmExternalOpen(url);
        return;
      }
      if (kind == 'needsResolver') {
        final list = ((res['availableResolvers'] as List?) ?? const [])
            .whereType<Map>()
            .map((e) => e.cast<String, Object?>())
            .toList();
        await _pickResolverDialog(res['pageHost']?.toString() ?? '', list);
        return;
      }

      _adapter ??= widget.adapterBuilder?.call() ??
          createPlatformVideoPlayerAdapter();
      _bindAdapterListeners();
      if (mounted) setState(() {});
      final subs = ((res['subtitles'] as List?) ?? const [])
          .whereType<Map>()
          .map(
            (s) => SubtitleTrackRef(
              url: '${s['url']}',
              format: 'vtt',
              label: s['label']?.toString(),
              language: s['language']?.toString(),
              isDefault: s['default'] == true,
            ),
          )
          .toList();
      final resumeSec = (res['resumeSec'] as num?)?.toDouble() ?? 0.0;
      final effectiveStart = startPos > Duration.zero
          ? startPos
          : (resumeSec > 0
                ? Duration(milliseconds: (resumeSec * 1000).round())
                : Duration.zero);
      await _adapter!.open(
        url: '${res['url']}',
        startPosition: effectiveStart,
        subtitles: subs,
      );
      if (!_initialMuteApplied && widget.state.effectiveStartMuted) {
        _initialMuteApplied = true;
        await _adapter!.setMuted(true);
      }
      _scheduleExpiryRefresh(res['expiresAt']);
      if (!mounted) return;
      setState(() {
        _prepared = res.cast<String, Object?>();
        _error = null;
      });
    } catch (err) {
      if (!mounted) return;
      setState(() => _error = err.toString());
    }
  }

  Future<void> _confirmExternalOpen(String url) async {
    final allowed = OvpPlatformAdapter.isAllowedExternalUrl(url);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('打开外部播放流'),
        content: SelectableText(
          allowed
              ? '此内容指向外部地址，是否交给系统应用打开？\n\n$url'
              : '此外部链接协议不受信任，已拦截：\n\n$url',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          if (allowed)
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('打开外部应用'),
            ),
        ],
      ),
    );
    if (confirmed == true && allowed) {
      final launched = await OvpPlatformAdapter.openExternalUrl(url);
      if (!launched && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('未找到可处理该链接的外部应用')),
        );
      }
    }
  }

  Future<void> _pickResolverDialog(
    String host,
    List<Map<String, Object?>> resolvers,
  ) async {
    bool remember = false;
    final picked = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: Text('为 $host 选择解析器'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final r in resolvers)
                ListTile(
                  title: Text('${r['name']}'),
                  onTap: () => Navigator.pop(ctx, r['id']?.toString()),
                ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('记住此站点的解析器选择'),
                value: remember,
                onChanged: (v) => setLocal(() => remember = v ?? false),
              ),
            ],
          ),
        ),
      ),
    );
    if (picked != null) {
      _selectedResolverId = picked;
      if (remember && host.isNotEmpty) {
        await widget.state.bridge.hostDispatch('resolver.prefs.set', {
          'host': host,
          'pluginId': picked,
        });
        await widget.state.refreshLibrarySnapshot();
      }
      await _prepareAndPlay(reason: 'play');
    }
  }

  Future<void> _toggleFavorite() async {
    final title = _detail?['title']?.toString() ?? widget.mediaId;
    final favKey = '${widget.pluginId}::${widget.mediaId}';
    final favs = (widget.state.librarySnapshot['favorites'] as Map?) ?? const {};
    if (favs.containsKey(favKey)) {
      await widget.state.bridge.hostDispatch('library.favorite.remove', {
        'pluginId': widget.pluginId,
        'mediaId': widget.mediaId,
      });
    } else {
      final coverRef =
          _detail?['cover'] ??
          widget.state.coverRefFor(widget.pluginId, widget.mediaId);
      if (coverRef != null) {
        widget.state.rememberCoverRef(
          widget.pluginId,
          widget.mediaId,
          coverRef,
        );
      }
      await widget.state.bridge.hostDispatch('library.favorite.upsert', {
        'pluginId': widget.pluginId,
        'mediaId': widget.mediaId,
        'title': title,
        'cover': extractPlainCoverUrl(coverRef),
        'addedAtMs': DateTime.now().millisecondsSinceEpoch,
        'trackUpdates': true,
      });
    }
    await widget.state.refreshLibrarySnapshot();
  }

  Future<void> _openSourceSwitcher() async {
    final title = _detail?['title']?.toString() ?? '';
    final others = widget.state.enabledSources
        .where((p) => p.id != widget.pluginId && p.hasMethod('search.search'))
        .toList();
    await showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => OvpFocusRegion(
        memoryKey: 'ovp/detail/source-switch',
        debugLabel: 'source-switch',
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text('跨来源换源：$title', style: Theme.of(ctx).textTheme.titleMedium),
            const SizedBox(height: 8),
            if (others.isEmpty)
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text('暂无其他支持搜索的数据源插件。'),
              ),
            for (var i = 0; i < others.length; i++)
              OvpFocusable(
                autofocus: i == 0,
                borderRadius: 12,
                focusScale: 1.02,
                tapToSelect: false,
                onSelect: () async {
                  final src = others[i];
                  Navigator.pop(ctx);
                  await _pickCandidateFromSource(src, title);
                },
                child: ListTile(
                  leading: const Icon(Icons.swap_horiz),
                  title: Text(others[i].name),
                  subtitle: const Text('按显式季/集编号匹配，不盲猜下标'),
                  onTap: () async {
                    final src = others[i];
                    Navigator.pop(ctx);
                    await _pickCandidateFromSource(src, title);
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }

  Map<String, Object?>? _activeEpisodeMap() {
    final playlists = ((_detail?['playlists'] as List?) ?? const [])
        .whereType<Map>()
        .toList();
    final activePl = playlists
            .where((p) => p['id']?.toString() == _selectedPlaylistId)
            .firstOrNull ??
        (playlists.isNotEmpty ? playlists.first : null);
    final episodes = ((activePl?['episodes'] as List?) ?? const [])
        .whereType<Map>()
        .toList();
    final found = episodes
        .where((e) => e['id']?.toString() == _selectedEpisodeId)
        .firstOrNull;
    return found?.cast<String, Object?>();
  }

  Future<void> _pickCandidateFromSource(
    InstalledPluginVm src,
    String title,
  ) async {
    try {
      final searchRes = (await widget.state.callPlugin(
        src.id,
        'search.search',
        {'query': title},
      )) as Map?;
      final items = ((searchRes?['items'] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => e.cast<String, Object?>())
          .toList();
      if (!mounted) return;
      if (items.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${src.name} 未搜到相关结果')),
        );
        return;
      }

      final chosen = await showModalBottomSheet<Map<String, Object?>>(
        context: context,
        builder: (ctx) => OvpFocusRegion(
          memoryKey: 'ovp/detail/source-candidates',
          debugLabel: 'source-candidates',
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Text(
                '选择 ${src.name} 候选作品（${items.length}）',
                style: Theme.of(ctx).textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              for (var i = 0; i < items.length; i++)
                OvpFocusable(
                  autofocus: i == 0,
                  borderRadius: 12,
                  focusScale: 1.02,
                  tapToSelect: false,
                  onSelect: () => Navigator.pop(ctx, items[i]),
                  child: ListTile(
                    title: Text('${items[i]['title'] ?? ''}'),
                    subtitle: Text(
                      '${items[i]['year'] ?? ''} ${items[i]['type'] ?? ''}'
                          .trim(),
                    ),
                    onTap: () => Navigator.pop(ctx, items[i]),
                  ),
                ),
            ],
          ),
        ),
      );
      if (!mounted || chosen == null) return;
      final targetId = chosen['id']?.toString() ?? '';
      if (targetId.isEmpty) return;

      // Exact (season, episodeNumber) matching against target source detail.
      String? matchedPlId;
      String? matchedEpId;
      final curEp = _activeEpisodeMap();
      final curSeason = (curEp?['season'] as num?)?.toInt();
      final curEpNum = (curEp?['episodeNumber'] as num?)?.toInt();
      if (curEpNum != null && src.hasMethod('media.getDetail')) {
        try {
          final targetDetail = (await widget.state.callPlugin(
            src.id,
            'media.getDetail',
            {'id': targetId},
          )) as Map?;
          final pls = ((targetDetail?['playlists'] as List?) ?? const [])
              .whereType<Map>()
              .toList();
          final allCandidates = <Map<String, Object?>>[];
          final epToPl = <String, String?>{};
          for (final pl in pls) {
            final plId = pl['id']?.toString();
            for (final ep in ((pl['episodes'] as List?) ?? const [])
                .whereType<Map>()) {
              final castEp = ep.cast<String, Object?>();
              allCandidates.add(castEp);
              final eid = castEp['id']?.toString();
              if (eid != null) epToPl[eid] = plId;
            }
          }
          matchedEpId = matchCrossSourceEpisodeId(
            candidates: allCandidates,
            season: curSeason,
            episodeNumber: curEpNum,
          );
          if (matchedEpId != null) {
            matchedPlId = epToPl[matchedEpId];
          }
        } catch (_) {}
      }

      await widget.state.bridge.hostDispatch('library.link.add', {
        'fromPluginId': widget.pluginId,
        'fromMediaId': widget.mediaId,
        'toPluginId': src.id,
        'toMediaId': targetId,
        'title': chosen['title']?.toString() ?? title,
      });
      await widget.state.refreshLibrarySnapshot();
      if (!mounted) return;
      if (curEpNum != null && matchedEpId == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('未找到唯一匹配的同集编号，已打开目标作品供手动选集')),
        );
      }
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(
          builder: (_) => MediaDetailPage(
            state: widget.state,
            pluginId: src.id,
            mediaId: targetId,
            initialPlaylistId: matchedPlId,
            initialEpisodeId: matchedEpId,
          ),
        ),
      );
    } catch (err) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('换源失败：$err')),
      );
    }
  }

  Map? _nextEpisodeInActivePlaylist() {
    final playlists = ((_detail?['playlists'] as List?) ?? const [])
        .whereType<Map>()
        .toList();
    final activePl = playlists
            .where((p) => p['id']?.toString() == _selectedPlaylistId)
            .firstOrNull ??
        (playlists.isNotEmpty ? playlists.first : null);
    final episodes = ((activePl?['episodes'] as List?) ?? const [])
        .whereType<Map>()
        .toList();
    final idx = episodes.indexWhere(
      (e) => e['id']?.toString() == _selectedEpisodeId,
    );
    if (idx < 0 || idx + 1 >= episodes.length) return null;
    return episodes[idx + 1];
  }

  Map? _previousEpisodeInActivePlaylist() {
    final playlists = ((_detail?['playlists'] as List?) ?? const [])
        .whereType<Map>()
        .toList();
    final activePl = playlists
            .where((p) => p['id']?.toString() == _selectedPlaylistId)
            .firstOrNull ??
        (playlists.isNotEmpty ? playlists.first : null);
    final episodes = ((activePl?['episodes'] as List?) ?? const [])
        .whereType<Map>()
        .toList();
    final idx = episodes.indexWhere(
      (e) => e['id']?.toString() == _selectedEpisodeId,
    );
    if (idx <= 0) return null;
    return episodes[idx - 1];
  }

  void _playPreviousEpisode() {
    final prevEp = _previousEpisodeInActivePlaylist();
    final prevId = prevEp?['id']?.toString();
    if (prevId == null || prevId.isEmpty) return;
    setState(() => _selectedEpisodeId = prevId);
    _prepareAndPlay(reason: 'play');
  }

  void _playNextEpisode() {
    final nextEp = _nextEpisodeInActivePlaylist();
    final nextId = nextEp?['id']?.toString();
    if (nextId == null || nextId.isEmpty) return;
    setState(() => _selectedEpisodeId = nextId);
    _prepareAndPlay(reason: 'play');
  }

  String? _activeEpisodeLabel(List<Map> episodes) {
    final cur = episodes
        .where((e) => e['id']?.toString() == _selectedEpisodeId)
        .firstOrNull;
    if (cur == null) return null;
    return (cur['label'] ?? cur['title'])?.toString();
  }

  @override
  Widget build(BuildContext context) {
    final title = _detail?['title']?.toString() ?? '详情加载中';
    final favKey = '${widget.pluginId}::${widget.mediaId}';
    final isFav =
        ((widget.state.librarySnapshot['favorites'] as Map?) ?? const {})
            .containsKey(favKey);
    final playlists = ((_detail?['playlists'] as List?) ?? const [])
        .whereType<Map>()
        .toList();
    final activePl = playlists
            .where((p) => p['id']?.toString() == _selectedPlaylistId)
            .firstOrNull ??
        (playlists.isNotEmpty ? playlists.first : null);
    final episodes = ((activePl?['episodes'] as List?) ?? const [])
        .whereType<Map>()
        .toList();
    final streams = ((_prepared?['streams'] as List?) ?? const [])
        .whereType<Map>()
        .toList();
    final subs = ((_prepared?['subtitles'] as List?) ?? const [])
        .whereType<Map>()
        .map(
          (s) => SubtitleTrackRef(
            url: '${s['url']}',
            format: 'vtt',
            label: s['label']?.toString(),
            language: s['language']?.toString(),
            isDefault: s['default'] == true,
          ),
        )
        .toList();

    final skipMap = (_prepared?['skip'] as Map?)?.cast<String, Object?>();
    final prevEp = _previousEpisodeInActivePlaylist();
    final nextEp = _nextEpisodeInActivePlaylist();
    final epLabel = _activeEpisodeLabel(episodes);
    final isDesktopLayout =
        !widget.state.isTvMode && MediaQuery.sizeOf(context).width >= 900;

    final playerCore = _adapter != null
        ? OvpPlayerSurface(
            key: _playerSurfaceKey,
            adapter: _adapter!,
            title: title,
            episodeKey: '${_selectedPlaylistId ?? 'main'}::$_selectedEpisodeId',
            skip: skipMap,
            subtitles: subs,
            fullscreen: _fullscreen,
            portraitFullscreen:
                _displayMode == _PlayerDisplayMode.portraitFull,
            tvMode: widget.state.isTvMode,
            compactPreview: widget.state.isTvMode && !_fullscreen,
            playlists: playlists.map((p) => p.cast<String, Object?>()).toList(),
            activePlaylistId: _selectedPlaylistId,
            onSelectPlaylist: (plId) => _switchPlaylist(plId, playlists),
            episodes: episodes
                .map((e) => e.cast<String, Object?>())
                .toList(),
            activeEpisodeId: _selectedEpisodeId,
            onSelectEpisode: (eid) {
              setState(() => _selectedEpisodeId = eid);
              unawaited(_prepareAndPlay(reason: 'play'));
            },
            streams: streams.map((s) => s.cast<String, Object?>()).toList(),
            selectedStreamIndex: _selectedStreamIndex,
            onSelectStream: (idx) {
              setState(() => _selectedStreamIndex = idx);
              unawaited(
                _prepareAndPlay(reason: 'play', startPos: _lastPosition),
              );
            },
            onToggleFullscreen: () => _setDisplayMode(
              _displayMode == _PlayerDisplayMode.landscapeFull
                  ? _PlayerDisplayMode.inline
                  : _PlayerDisplayMode.landscapeFull,
            ),
            onTogglePortraitFullscreen: (widget.state.isTvMode || isDesktopLayout)
                ? null
                : () => _setDisplayMode(
                    _displayMode == _PlayerDisplayMode.portraitFull
                        ? _PlayerDisplayMode.inline
                        : _PlayerDisplayMode.portraitFull,
                  ),
            onBackFullscreen: () =>
                _setDisplayMode(_PlayerDisplayMode.inline),
            onOpenEpisodesSheet: (!widget.state.isTvMode && episodes.isNotEmpty)
                ? () => _openMobileEpisodesSheet(playlists, streams)
                : null,
            onNextEpisode: nextEp != null ? _playNextEpisode : null,
            onPreviousEpisode: prevEp != null ? _playPreviousEpisode : null,
            controller: _playerController,
            onOpenSourceSwitch: _openSourceSwitcher,
            onRefreshRequested: () {
              _autoRefreshAttempts = 0;
              _refreshPlayback(preservePosition: true);
            },
            onProgressEvent: (event, pos, dur) {
              if (_selectedEpisodeId == null) return;
              if (widget.state.shouldRecordHistoryForPlugin(widget.pluginId)) {
                _reportedProgress = true;
                final progressCover =
                    _detail?['cover'] ??
                    widget.state.coverRefFor(widget.pluginId, widget.mediaId);
                if (progressCover != null) {
                  widget.state.rememberCoverRef(
                    widget.pluginId,
                    widget.mediaId,
                    progressCover,
                  );
                }
                final saveFut = widget.state.bridge.hostDispatch(
                  'library.progress.save',
                  {
                    'pluginId': widget.pluginId,
                    'mediaId': widget.mediaId,
                    'title': title,
                    'cover': extractPlainCoverUrl(progressCover),
                    'progress': {
                      'playlistId': _selectedPlaylistId ?? 'main',
                      'episodeId': _selectedEpisodeId,
                      'episodeLabel': epLabel,
                      'positionSec': pos.inMilliseconds / 1000.0,
                      'durationSec': dur.inMilliseconds > 0
                          ? dur.inMilliseconds / 1000.0
                          : null,
                      'completed': event == 'end',
                      'updatedAtMs': DateTime.now().millisecondsSinceEpoch,
                    },
                  },
                );
                if (event == 'pause' || event == 'end') {
                  unawaited(
                    saveFut.then((_) => widget.state.refreshLibrarySnapshot()),
                  );
                }
              }
              if (event == 'end' && widget.state.autoNext && nextEp != null) {
                _playNextEpisode();
              }
            },
          )
        : const ColoredBox(
            color: Colors.black,
            child: Center(child: CircularProgressIndicator()),
          );

    if (_fullscreen) {
      return PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) {
            if (_playerController.handleBackPress()) return;
            _setDisplayMode(_PlayerDisplayMode.inline);
          }
        },
        child: Scaffold(
          backgroundColor: Colors.black,
          body: SizedBox.expand(child: playerCore),
        ),
      );
    }

    if (widget.state.isTvMode) {
      final c = OvpColors.of(context);
      final coverUrl = _coverAssets.urlFor(widget.mediaId);
      final tags = ((_detail?['tags'] as List?) ?? const [])
          .map((e) => '$e')
          .where((s) => s.trim().isNotEmpty)
          .toList();
      final metaParts = <String>[
        if (_detail?['year'] != null) '${_detail!['year']}',
        if (_detail?['type'] != null) '${_detail!['type']}',
        if (_detail?['status'] != null) '${_detail!['status']}',
        if (_detail?['episodeCount'] != null) '${_detail!['episodeCount']}集',
      ];
      final topInset = MediaQuery.paddingOf(context).top;
      return Scaffold(
        backgroundColor: c.canvas,
        body: _loading
            ? const Center(child: CircularProgressIndicator())
            : ListView(
                padding: EdgeInsets.zero,
                children: [
                  SizedBox(
                    height: 360 + topInset,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        MediaPosterImage(
                          url: coverUrl,
                          title: title,
                          fit: BoxFit.cover,
                          cacheWidth: 960,
                        ),
                        DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: [
                                Colors.black.withAlpha(140),
                                c.canvas.withAlpha(200),
                                c.canvas,
                              ],
                              stops: const [0.0, 0.72, 1.0],
                            ),
                          ),
                        ),
                        Padding(
                          padding: EdgeInsets.fromLTRB(32, 22 + topInset, 32, 20),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              OvpFocusable(
                                borderRadius: 16,
                                focusScale: 1.02,
                                onSelect: _enterTvFullscreen,
                                child: Container(
                                  width: 560,
                                  height: 315,
                                  decoration: BoxDecoration(
                                    color: Colors.black,
                                    borderRadius: BorderRadius.circular(16),
                                    border: Border.all(
                                      color: c.border,
                                      width: 1,
                                    ),
                                  ),
                                  clipBehavior: Clip.antiAlias,
                                  child: Stack(
                                    fit: StackFit.expand,
                                    children: [
                                      playerCore,
                                      Positioned(
                                        right: 12,
                                        bottom: 12,
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 10,
                                            vertical: 5,
                                          ),
                                          decoration: BoxDecoration(
                                            color: Colors.black.withAlpha(170),
                                            borderRadius:
                                                BorderRadius.circular(10),
                                          ),
                                          child: const Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Icon(
                                                Icons.fullscreen_rounded,
                                                color: Colors.white,
                                                size: 16,
                                              ),
                                              SizedBox(width: 4),
                                              Text(
                                                '按确认全屏',
                                                style: TextStyle(
                                                  color: Colors.white,
                                                  fontSize: 11.5,
                                                  fontWeight: FontWeight.w600,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              const SizedBox(width: 26),
                              Expanded(
                                child: Column(
                                  mainAxisAlignment: MainAxisAlignment.end,
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      title,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 28,
                                        fontWeight: FontWeight.w800,
                                        color: Colors.white,
                                        letterSpacing: -0.3,
                                      ),
                                    ),
                                    if (metaParts.isNotEmpty) ...[
                                      const SizedBox(height: 8),
                                      Text(
                                        metaParts.join(' · '),
                                        style: const TextStyle(
                                          fontSize: 13.5,
                                          color: Colors.white70,
                                        ),
                                      ),
                                    ],
                                    if (tags.isNotEmpty) ...[
                                      const SizedBox(height: 10),
                                      Wrap(
                                        spacing: 8,
                                        runSpacing: 6,
                                        children: [
                                          for (final t in tags.take(6))
                                            Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                horizontal: 9,
                                                vertical: 3,
                                              ),
                                              decoration: BoxDecoration(
                                                color: Colors.white12,
                                                borderRadius:
                                                    BorderRadius.circular(8),
                                              ),
                                              child: Text(
                                                t,
                                                style: const TextStyle(
                                                  fontSize: 11.5,
                                                  color: Colors.white,
                                                ),
                                              ),
                                            ),
                                        ],
                                      ),
                                    ],
                                    if (_detail?['description'] != null) ...[
                                      const SizedBox(height: 12),
                                      Text(
                                        '${_detail!['description']}',
                                        maxLines: 3,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 13.5,
                                          height: 1.45,
                                          color: c.textMuted,
                                        ),
                                      ),
                                    ],
                                    const SizedBox(height: 18),
                                    OvpFocusRegion(
                                      memoryKey: 'ovp/tv/detail/actions',
                                      debugLabel: 'tv-detail-actions',
                                      child: Wrap(
                                        spacing: 12,
                                        runSpacing: 10,
                                        children: [
                                          OvpFocusable(
                                            autofocus: true,
                                            borderRadius: 14,
                                            focusScale: 1.05,
                                            onSelect: _enterTvFullscreen,
                                            child: Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                horizontal: 22,
                                                vertical: 11,
                                              ),
                                              decoration: BoxDecoration(
                                                color: c.accent,
                                                borderRadius:
                                                    BorderRadius.circular(14),
                                              ),
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Icon(
                                                    Icons.play_arrow_rounded,
                                                    color: c.onAccent,
                                                    size: 22,
                                                  ),
                                                  const SizedBox(width: 6),
                                                  Text(
                                                    '全屏播放',
                                                    style: TextStyle(
                                                      color: c.onAccent,
                                                      fontSize: 15,
                                                      fontWeight:
                                                          FontWeight.w700,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                          OvpFocusable(
                                            borderRadius: 14,
                                            focusScale: 1.04,
                                            onSelect: _toggleFavorite,
                                            child: Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                horizontal: 18,
                                                vertical: 11,
                                              ),
                                              decoration: BoxDecoration(
                                                color: isFav
                                                    ? c.accentTint
                                                    : c.surface2,
                                                borderRadius:
                                                    BorderRadius.circular(14),
                                                border: Border.all(
                                                  color: isFav
                                                      ? c.accent
                                                      : c.border,
                                                ),
                                              ),
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Icon(
                                                    isFav
                                                        ? Icons.favorite
                                                        : Icons.favorite_border,
                                                    size: 18,
                                                    color: isFav
                                                        ? c.accent
                                                        : c.textPrimary,
                                                  ),
                                                  const SizedBox(width: 6),
                                                  Text(
                                                    isFav ? '已收藏' : '收藏追更',
                                                    style: TextStyle(
                                                      fontSize: 14,
                                                      color: isFav
                                                          ? c.accent
                                                          : c.textPrimary,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                          OvpFocusable(
                                            borderRadius: 14,
                                            focusScale: 1.04,
                                            onSelect: _openSourceSwitcher,
                                            child: Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                horizontal: 18,
                                                vertical: 11,
                                              ),
                                              decoration: BoxDecoration(
                                                color: c.surface2,
                                                borderRadius:
                                                    BorderRadius.circular(14),
                                                border: Border.all(
                                                  color: c.border,
                                                ),
                                              ),
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Icon(
                                                    Icons.swap_horiz,
                                                    size: 18,
                                                    color: c.textPrimary,
                                                  ),
                                                  const SizedBox(width: 6),
                                                  Text(
                                                    '跨源换源',
                                                    style: TextStyle(
                                                      fontSize: 14,
                                                      color: c.textPrimary,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(32, 8, 32, 4),
                      child: Text(
                        _error!,
                        style: TextStyle(color: c.danger, fontSize: 13),
                      ),
                    ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(32, 12, 32, 10),
                    child: LuminousSectionHeader(
                      title: '选集（点击直接全屏播放）',
                      badge: '${episodes.length} 集',
                    ),
                  ),
                  SizedBox(
                    height: 62,
                    child: OvpFocusRegion(
                      memoryKey: 'ovp/tv/detail/episodes',
                      debugLabel: 'tv-detail-episodes',
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 32,
                          vertical: 6,
                        ),
                        itemCount: episodes.length,
                        separatorBuilder: (_, _) => const SizedBox(width: 12),
                        itemBuilder: (_, idx) {
                          final ep = episodes[idx];
                          final eid = ep['id']?.toString() ?? '';
                          final active = _selectedEpisodeId == eid;
                          final label =
                              '${ep['label'] ?? ep['title'] ?? "第${(ep['index'] as num? ?? idx) + 1}集"}';
                          return OvpFocusable(
                            borderRadius: 12,
                            focusScale: 1.05,
                            entry: active,
                            onSelect: () async {
                              setState(() => _selectedEpisodeId = eid);
                              await _setFullscreen(true);
                              await _prepareAndPlay(reason: 'play');
                            },
                            child: Container(
                              alignment: Alignment.center,
                              constraints: const BoxConstraints(
                                minWidth: 84,
                                maxWidth: 220,
                              ),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 18,
                              ),
                              decoration: BoxDecoration(
                                color: active ? c.accentTint : c.surface1,
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color: active ? c.accent : c.border,
                                  width: active ? 1.2 : 0.8,
                                ),
                              ),
                              child: Text(
                                label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: active
                                      ? FontWeight.w700
                                      : FontWeight.w500,
                                  color: active ? c.accent : c.textPrimary,
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                  const SizedBox(height: 24),
                ],
              ),
      );
    }

    final playerWidget = AspectRatio(
      aspectRatio: 16 / 9,
      child: playerCore,
    );

    if (isDesktopLayout) {
      final c = OvpColors.of(context);
      final tags = ((_detail?['tags'] as List?) ?? const [])
          .map((e) => '$e')
          .where((s) => s.trim().isNotEmpty)
          .toList();
      final metaParts = <String>[
        if (_detail?['year'] != null) '${_detail!['year']}',
        if (_detail?['type'] != null) '${_detail!['type']}',
        if (_detail?['status'] != null) '${_detail!['status']}',
        if (_detail?['episodeCount'] != null) '${_detail!['episodeCount']}集',
      ];
      final histEntry = ((widget.state.librarySnapshot['history']
              as Map?)?['${widget.pluginId}::${widget.mediaId}'])
          as Map?;
      final watchedMap = (histEntry?['episodes'] as Map?) ?? const {};
      final totalPages = (episodes.length / 50).ceil();
      final safePage =
          totalPages == 0 ? 0 : _episodePage.clamp(0, totalPages - 1);
      final pagedEpisodes = episodes.skip(safePage * 50).take(50).toList();
      final maxStageH =
          (MediaQuery.sizeOf(context).height - 190).clamp(320.0, 600.0);

      return Scaffold(
        appBar: AppBar(
          title: Text(title, overflow: TextOverflow.ellipsis),
          actions: [
            IconButton(
              onPressed: _toggleFavorite,
              icon: Icon(isFav ? Icons.favorite : Icons.favorite_border),
              tooltip: isFav ? '取消收藏' : '收藏并追更',
            ),
            IconButton(
              onPressed: _openSourceSwitcher,
              icon: const Icon(Icons.swap_horiz),
              tooltip: '跨来源换源',
            ),
            IconButton(
              onPressed: () => showModalBottomSheet<void>(
                context: context,
                isScrollControlled: true,
                builder: (_) => SizedBox(
                  height: MediaQuery.sizeOf(context).height * 0.7,
                  child: CommentsPanel(
                    state: widget.state,
                    pluginId: widget.pluginId,
                    target: {
                      'kind': 'media',
                      'mediaId': widget.mediaId,
                      'episodeId': _selectedEpisodeId,
                    },
                  ),
                ),
              ),
              icon: const Icon(Icons.comment_outlined),
              tooltip: '评论',
            ),
          ],
        ),
        body: _loading
            ? const Center(child: CircularProgressIndicator())
            : Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: ListView(
                      padding: EdgeInsets.zero,
                      children: [
                        RepaintBoundary(
                          child: ColoredBox(
                            color: Colors.black,
                            child: ConstrainedBox(
                              constraints: BoxConstraints(maxHeight: maxStageH),
                              child: Center(child: playerWidget),
                            ),
                          ),
                        ),
                        if (_error != null)
                          Padding(
                            padding: const EdgeInsets.all(14),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(
                                  child: SelectableText(
                                    _error!,
                                    style: TextStyle(
                                      color:
                                          Theme.of(context).colorScheme.error,
                                      fontSize: 12.5,
                                    ),
                                  ),
                                ),
                                TextButton(
                                  onPressed: _detail == null
                                      ? _loadDetail
                                      : () {
                                          _autoRefreshAttempts = 0;
                                          _refreshPlayback(
                                            preservePosition: true,
                                          );
                                        },
                                  child: const Text('重试'),
                                ),
                              ],
                            ),
                          ),
                        Padding(
                          padding: const EdgeInsets.all(18),
                          child: Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(16),
                            decoration: BoxDecoration(
                              color: c.surface1,
                              borderRadius: BorderRadius.circular(c.cardRadius),
                              border: Border.all(color: c.border, width: 0.8),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  title,
                                  style: TextStyle(
                                    fontSize: 21,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: -0.3,
                                    color: c.textPrimary,
                                  ),
                                ),
                                if (metaParts.isNotEmpty) ...[
                                  const SizedBox(height: 6),
                                  Text(
                                    metaParts.join(' · '),
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      color: c.textMuted,
                                    ),
                                  ),
                                ],
                                if (tags.isNotEmpty) ...[
                                  const SizedBox(height: 10),
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 6,
                                    children: [
                                      for (final tag in tags.take(10))
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                            vertical: 3,
                                          ),
                                          decoration: BoxDecoration(
                                            color: c.surface2,
                                            borderRadius:
                                                BorderRadius.circular(6),
                                          ),
                                          child: Text(
                                            tag,
                                            style: TextStyle(
                                              fontSize: 11.5,
                                              color: c.textMuted,
                                            ),
                                          ),
                                        ),
                                    ],
                                  ),
                                ],
                                if (_detail?['description'] != null) ...[
                                  const SizedBox(height: 10),
                                  Text(
                                    '${_detail!['description']}',
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      height: 1.5,
                                      color: c.textMuted,
                                    ),
                                  ),
                                ],
                                const SizedBox(height: 14),
                                Wrap(
                                  spacing: 10,
                                  runSpacing: 8,
                                  children: [
                                    FilledButton.tonalIcon(
                                      onPressed: () => _setDisplayMode(
                                        _PlayerDisplayMode.landscapeFull,
                                      ),
                                      icon: const Icon(
                                        Icons.fullscreen_rounded,
                                        size: 18,
                                      ),
                                      label: const Text('全屏播放'),
                                    ),
                                    FilledButton.tonalIcon(
                                      onPressed: _toggleFavorite,
                                      icon: Icon(
                                        isFav
                                            ? Icons.favorite
                                            : Icons.favorite_border,
                                        size: 17,
                                      ),
                                      label: Text(isFav ? '已收藏' : '收藏'),
                                    ),
                                    FilledButton.tonalIcon(
                                      onPressed: _openSourceSwitcher,
                                      icon: const Icon(
                                        Icons.swap_horiz,
                                        size: 17,
                                      ),
                                      label: const Text('跨源换源'),
                                    ),
                                    FilledButton.tonalIcon(
                                      onPressed: () =>
                                          showModalBottomSheet<void>(
                                        context: context,
                                        isScrollControlled: true,
                                        builder: (_) => SizedBox(
                                          height:
                                              MediaQuery.sizeOf(context)
                                                      .height *
                                                  0.7,
                                          child: CommentsPanel(
                                            state: widget.state,
                                            pluginId: widget.pluginId,
                                            target: {
                                              'kind': 'media',
                                              'mediaId': widget.mediaId,
                                              'episodeId': _selectedEpisodeId,
                                            },
                                          ),
                                        ),
                                      ),
                                      icon: const Icon(
                                        Icons.comment_outlined,
                                        size: 17,
                                      ),
                                      label: const Text('评论'),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  VerticalDivider(width: 1, thickness: 1, color: c.border),
                  RepaintBoundary(
                    child: SizedBox(
                    width: 340,
                    child: ColoredBox(
                      color: c.surface1,
                      child: ListView(
                        padding: const EdgeInsets.all(16),
                        children: [
                          if (playlists.isNotEmpty) ...[
                            LuminousSectionHeader(
                              title: '播放线路',
                              badge: '${playlists.length} 条',
                            ),
                            const SizedBox(height: 10),
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: [
                                for (final pl in playlists)
                                  ChoiceChip(
                                    label: Text('${pl['label'] ?? pl['id']}'),
                                    selected:
                                        _selectedPlaylistId ==
                                        pl['id']?.toString(),
                                    onSelected: (_) {
                                      final plId = pl['id']?.toString();
                                      if (plId != null && plId.isNotEmpty) {
                                        _switchPlaylist(plId, playlists);
                                      }
                                    },
                                  ),
                              ],
                            ),
                            const SizedBox(height: 16),
                          ],
                          if (streams.length > 1) ...[
                            LuminousSectionHeader(
                              title: '清晰度 / 候选流',
                              badge: '${streams.length} 路',
                            ),
                            const SizedBox(height: 10),
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: [
                                for (final st in streams)
                                  ChoiceChip(
                                    label: Text('${st['label']}'),
                                    selected:
                                        _selectedStreamIndex ==
                                        (st['index'] as num).toInt(),
                                    onSelected: (_) {
                                      setState(
                                        () => _selectedStreamIndex =
                                            (st['index'] as num).toInt(),
                                      );
                                      unawaited(
                                        _prepareAndPlay(
                                          reason: 'play',
                                          startPos: _lastPosition,
                                        ),
                                      );
                                    },
                                  ),
                              ],
                            ),
                            const SizedBox(height: 16),
                          ],
                          LuminousSectionHeader(
                            title: '选集',
                            badge: '${episodes.length} 集',
                          ),
                          if (totalPages > 1) ...[
                            const SizedBox(height: 8),
                            SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: Row(
                                children: [
                                  for (var i = 0; i < totalPages; i++)
                                    Padding(
                                      padding: const EdgeInsets.only(right: 6),
                                      child: ChoiceChip(
                                        label: Text(
                                          '${i * 50 + 1}–${((i + 1) * 50).clamp(0, episodes.length)}',
                                        ),
                                        selected: safePage == i,
                                        onSelected: (_) =>
                                            setState(() => _episodePage = i),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ],
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              for (var i = 0; i < pagedEpisodes.length; i++)
                                Builder(
                                  builder: (_) {
                                    final ep = pagedEpisodes[i];
                                    final eid = ep['id']?.toString() ?? '';
                                    final active = _selectedEpisodeId == eid;
                                    final watched = watchedMap.containsKey(eid);
                                    final label =
                                        '${ep['label'] ?? ep['title'] ?? "第${(ep['index'] as num? ?? (safePage * 50 + i)) + 1}集"}';
                                    return InkWell(
                                      borderRadius: BorderRadius.circular(8),
                                      onTap: () {
                                        setState(
                                          () => _selectedEpisodeId = eid,
                                        );
                                        unawaited(
                                          _prepareAndPlay(reason: 'play'),
                                        );
                                      },
                                      child: Container(
                                        constraints: const BoxConstraints(
                                          minWidth: 68,
                                          maxWidth: 280,
                                        ),
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 12,
                                          vertical: 8,
                                        ),
                                        decoration: BoxDecoration(
                                          color: active
                                              ? c.accentTint
                                              : c.surface2,
                                          borderRadius:
                                              BorderRadius.circular(8),
                                          border: Border.all(
                                            color:
                                                active ? c.accent : c.border,
                                            width: active ? 1.1 : 0.7,
                                          ),
                                        ),
                                        child: Text(
                                          label,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          textAlign: TextAlign.center,
                                          style: TextStyle(
                                            fontSize: 12.5,
                                            fontWeight: active
                                                ? FontWeight.w700
                                                : FontWeight.w500,
                                            color: active
                                                ? c.accent
                                                : (watched
                                                      ? c.textDim
                                                      : c.textPrimary),
                                          ),
                                        ),
                                      ),
                                    );
                                  },
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                  ),
                ],
              ),
      );
    }

    return Scaffold(
      appBar: AppBar(
        title: Text(title, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            onPressed: _toggleFavorite,
            icon: Icon(isFav ? Icons.favorite : Icons.favorite_border),
            tooltip: isFav ? '取消收藏' : '收藏并追更',
          ),
          IconButton(
            onPressed: _openSourceSwitcher,
            icon: const Icon(Icons.swap_horiz),
            tooltip: '跨来源换源',
          ),
          IconButton(
            onPressed: () => showModalBottomSheet<void>(
              context: context,
              isScrollControlled: true,
              builder: (_) => SizedBox(
                height: MediaQuery.sizeOf(context).height * 0.7,
                child: CommentsPanel(
                  state: widget.state,
                  pluginId: widget.pluginId,
                  target: {
                    'kind': 'media',
                    'mediaId': widget.mediaId,
                    'episodeId': _selectedEpisodeId,
                  },
                ),
              ),
            ),
            icon: const Icon(Icons.comment_outlined),
            tooltip: '评论',
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              children: [
                playerWidget,
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: SelectableText(
                            _error!,
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.error,
                              fontSize: 12.5,
                            ),
                          ),
                        ),
                        TextButton(
                          onPressed: _detail == null
                              ? _loadDetail
                              : () {
                                  _autoRefreshAttempts = 0;
                                  _refreshPlayback(preservePosition: true);
                                },
                          child: const Text('重试'),
                        ),
                      ],
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 14, 14, 28),
                  child: Builder(
                    builder: (context) {
                      final c = OvpColors.of(context);
                      final tags = ((_detail?['tags'] as List?) ?? const [])
                          .map((e) => '$e')
                          .where((s) => s.trim().isNotEmpty)
                          .toList();
                      final metaParts = <String>[
                        if (_detail?['year'] != null) '${_detail!['year']}',
                        if (_detail?['type'] != null) '${_detail!['type']}',
                        if (_detail?['status'] != null) '${_detail!['status']}',
                        if (_detail?['episodeCount'] != null)
                          '${_detail!['episodeCount']}集',
                      ];
                      final histEntry = ((widget.state.librarySnapshot['history']
                              as Map?)?['${widget.pluginId}::${widget.mediaId}'])
                          as Map?;
                      final watchedMap =
                          (histEntry?['episodes'] as Map?) ?? const {};

                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          // Metadata Card
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(14),
                            decoration: BoxDecoration(
                              color: c.surface1,
                              borderRadius: BorderRadius.circular(c.cardRadius),
                              border: Border.all(color: c.border, width: 0.8),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  title,
                                  style: TextStyle(
                                    fontSize: 19,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: -0.3,
                                    color: c.textPrimary,
                                  ),
                                ),
                                if (metaParts.isNotEmpty) ...[
                                  const SizedBox(height: 6),
                                  Text(
                                    metaParts.join(' · '),
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: c.textMuted,
                                    ),
                                  ),
                                ],
                                if (tags.isNotEmpty) ...[
                                  const SizedBox(height: 10),
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 6,
                                    children: [
                                      for (final tag in tags.take(8))
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                            vertical: 3,
                                          ),
                                          decoration: BoxDecoration(
                                            color: c.surface2,
                                            borderRadius:
                                                BorderRadius.circular(6),
                                          ),
                                          child: Text(
                                            tag,
                                            style: TextStyle(
                                              fontSize: 11,
                                              color: c.textMuted,
                                            ),
                                          ),
                                        ),
                                    ],
                                  ),
                                ],
                                if (_detail?['description'] != null) ...[
                                  const SizedBox(height: 10),
                                  Text(
                                    '${_detail!['description']}',
                                    style: TextStyle(
                                      fontSize: 13,
                                      height: 1.5,
                                      color: c.textMuted,
                                    ),
                                  ),
                                ],
                                if (!widget.state.isTvMode) ...[
                                  const SizedBox(height: 12),
                                  Wrap(
                                    spacing: 8,
                                    runSpacing: 8,
                                    children: [
                                      FilledButton.tonalIcon(
                                        onPressed: () => _setDisplayMode(
                                          _PlayerDisplayMode.portraitFull,
                                        ),
                                        icon: const Icon(
                                          Icons.stay_current_portrait_rounded,
                                          size: 17,
                                        ),
                                        label: const Text('竖屏播放'),
                                      ),
                                      FilledButton.tonalIcon(
                                        onPressed: () => _setDisplayMode(
                                          _PlayerDisplayMode.landscapeFull,
                                        ),
                                        icon: const Icon(
                                          Icons.fullscreen_rounded,
                                          size: 18,
                                        ),
                                        label: const Text('横屏全屏'),
                                      ),
                                    ],
                                  ),
                                ],
                                const SizedBox(height: 14),
                                // Quick Action Pill Row
                                OvpFocusRegion(
                                  memoryKey: 'ovp/detail/actions',
                                  debugLabel: 'detail-actions',
                                  child: Row(
                                    children: [
                                      if (widget.state.isTvMode) ...[
                                        Expanded(
                                          child: OvpFocusable(
                                            autofocus: true,
                                            borderRadius: 12,
                                            focusScale: 1.03,
                                            onSelect: () => _setFullscreen(true),
                                            child: Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                horizontal: 8,
                                                vertical: 9,
                                              ),
                                              decoration: BoxDecoration(
                                                color: c.accent,
                                                borderRadius:
                                                    BorderRadius.circular(12),
                                              ),
                                              child: Row(
                                                mainAxisAlignment:
                                                    MainAxisAlignment.center,
                                                children: [
                                                  Icon(
                                                    Icons.fullscreen,
                                                    size: 16,
                                                    color: c.onAccent,
                                                  ),
                                                  const SizedBox(width: 5),
                                                  Flexible(
                                                    child: Text(
                                                      '全屏播放',
                                                      maxLines: 1,
                                                      overflow:
                                                          TextOverflow.ellipsis,
                                                      style: TextStyle(
                                                        fontSize: 12.5,
                                                        fontWeight:
                                                            FontWeight.w700,
                                                        color: c.onAccent,
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                      ],
                                      Expanded(
                                        child: OvpFocusable(
                                          borderRadius: 12,
                                          focusScale: 1.03,
                                          onSelect: _toggleFavorite,
                                          child: Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 8,
                                              vertical: 9,
                                            ),
                                            decoration: BoxDecoration(
                                              color: isFav
                                                  ? c.accentTint
                                                  : c.surface2,
                                              borderRadius:
                                                  BorderRadius.circular(12),
                                            ),
                                            child: Row(
                                              mainAxisAlignment:
                                                  MainAxisAlignment.center,
                                              children: [
                                                Icon(
                                                  isFav
                                                      ? Icons.favorite
                                                      : Icons.favorite_border,
                                                  size: 16,
                                                  color: isFav
                                                      ? c.accent
                                                      : c.textPrimary,
                                                ),
                                                const SizedBox(width: 5),
                                                Flexible(
                                                  child: Text(
                                                    isFav ? '已收藏' : '收藏',
                                                    maxLines: 1,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                      fontSize: 12.5,
                                                      fontWeight:
                                                          FontWeight.w600,
                                                      color: isFav
                                                          ? c.accent
                                                          : c.textPrimary,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      Expanded(
                                        child: OvpFocusable(
                                          borderRadius: 12,
                                          focusScale: 1.03,
                                          onSelect: _openSourceSwitcher,
                                          child: Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 8,
                                              vertical: 9,
                                            ),
                                            decoration: BoxDecoration(
                                              color: c.surface2,
                                              borderRadius:
                                                  BorderRadius.circular(12),
                                            ),
                                            child: Row(
                                              mainAxisAlignment:
                                                  MainAxisAlignment.center,
                                              children: [
                                                Icon(
                                                  Icons.swap_horiz,
                                                  size: 16,
                                                  color: c.textPrimary,
                                                ),
                                                const SizedBox(width: 5),
                                                Flexible(
                                                  child: Text(
                                                    '跨源换源',
                                                    maxLines: 1,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                      fontSize: 12.5,
                                                      fontWeight:
                                                          FontWeight.w600,
                                                      color: c.textPrimary,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      Expanded(
                                        child: OvpFocusable(
                                          borderRadius: 12,
                                          focusScale: 1.03,
                                          onSelect: () =>
                                              showModalBottomSheet<void>(
                                            context: context,
                                            isScrollControlled: true,
                                            builder: (_) => SizedBox(
                                              height:
                                                  MediaQuery.sizeOf(context)
                                                          .height *
                                                      0.7,
                                              child: CommentsPanel(
                                                state: widget.state,
                                                pluginId: widget.pluginId,
                                                target: {
                                                  'kind': 'media',
                                                  'mediaId': widget.mediaId,
                                                  'episodeId':
                                                      _selectedEpisodeId,
                                                },
                                              ),
                                            ),
                                          ),
                                          child: Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 8,
                                              vertical: 9,
                                            ),
                                            decoration: BoxDecoration(
                                              color: c.surface2,
                                              borderRadius:
                                                  BorderRadius.circular(12),
                                            ),
                                            child: Row(
                                              mainAxisAlignment:
                                                  MainAxisAlignment.center,
                                              children: [
                                                Icon(
                                                  Icons.comment_outlined,
                                                  size: 16,
                                                  color: c.textPrimary,
                                                ),
                                                const SizedBox(width: 5),
                                                Flexible(
                                                  child: Text(
                                                    '评论',
                                                    maxLines: 1,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                      fontSize: 12.5,
                                                      fontWeight:
                                                          FontWeight.w600,
                                                      color: c.textPrimary,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (streams.length > 1) ...[
                            const SizedBox(height: 14),
                            Text(
                              '候选流',
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                                color: c.textMuted,
                              ),
                            ),
                            const SizedBox(height: 8),
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: [
                                for (final st in streams)
                                  ChoiceChip(
                                    label: Text('${st['label']}'),
                                    selected:
                                        _selectedStreamIndex ==
                                        (st['index'] as num).toInt(),
                                    onSelected: (_) {
                                      setState(
                                        () => _selectedStreamIndex =
                                            (st['index'] as num).toInt(),
                                      );
                                      _prepareAndPlay(reason: 'play');
                                    },
                                  ),
                              ],
                            ),
                          ],
                          const SizedBox(height: 14),
                          // Episode Card
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(14),
                            decoration: BoxDecoration(
                              color: c.surface1,
                              borderRadius: BorderRadius.circular(c.cardRadius),
                              border: Border.all(color: c.border, width: 0.8),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (playlists.length > 1) ...[
                                  Wrap(
                                    spacing: 8,
                                    runSpacing: 6,
                                    children: [
                                      for (final pl in playlists)
                                        ChoiceChip(
                                          label: Text(
                                            '${pl['label'] ?? pl['id']}',
                                          ),
                                          selected:
                                              _selectedPlaylistId ==
                                              pl['id']?.toString(),
                                          onSelected: (_) {
                                            final plId = pl['id']?.toString();
                                            if (plId != null &&
                                                plId.isNotEmpty) {
                                              _switchPlaylist(plId, playlists);
                                            }
                                          },
                                        ),
                                    ],
                                  ),
                                  const SizedBox(height: 12),
                                ],
                                LuminousSectionHeader(
                                  title: '选集',
                                  badge: '${episodes.length} 集',
                                ),
                                const SizedBox(height: 10),
                                OvpFocusRegion(
                                  memoryKey: 'ovp/detail/episodes',
                                  debugLabel: 'detail-episodes',
                                  child: Wrap(
                                    spacing: 8,
                                    runSpacing: 8,
                                    children: [
                                      for (final ep in episodes)
                                        Builder(
                                          builder: (_) {
                                            final eid =
                                                ep['id']?.toString() ?? '';
                                            final active =
                                                _selectedEpisodeId == eid;
                                            final watched =
                                                watchedMap.containsKey(eid);
                                            final label =
                                                '${ep['label'] ?? ep['title'] ?? "第${(ep['index'] as num? ?? 0) + 1}集"}';
                                            return OvpFocusable(
                                              borderRadius: 8,
                                              focusScale: 1.05,
                                              entry: active,
                                              semanticLabel: label,
                                              onSelect: () {
                                                setState(
                                                  () =>
                                                      _selectedEpisodeId = eid,
                                                );
                                                _prepareAndPlay(reason: 'play');
                                              },
                                              child: Container(
                                                constraints:
                                                    const BoxConstraints(
                                                  minWidth: 56,
                                                  maxWidth: 220,
                                                ),
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                  horizontal: 12,
                                                  vertical: 8,
                                                ),
                                                decoration: BoxDecoration(
                                                  color: active
                                                      ? c.accentTint
                                                      : c.surface2,
                                                  borderRadius:
                                                      BorderRadius.circular(8),
                                                  border: Border.all(
                                                    color: active
                                                        ? c.accent
                                                        : c.border,
                                                    width: active ? 1.1 : 0.7,
                                                  ),
                                                ),
                                                child: Text(
                                                  label,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  textAlign: TextAlign.center,
                                                  style: TextStyle(
                                                    fontSize: 12.5,
                                                    fontWeight: active
                                                        ? FontWeight.w700
                                                        : FontWeight.w500,
                                                    color: active
                                                        ? c.accent
                                                        : (watched
                                                              ? c.textDim
                                                              : c.textPrimary),
                                                  ),
                                                ),
                                              ),
                                            );
                                          },
                                        ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ],
            ),
    );
  }
}
