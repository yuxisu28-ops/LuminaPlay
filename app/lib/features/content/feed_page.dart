import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../player/platform_player_adapters.dart';
import '../../player/video_player_adapter.dart';
import '../../state/app_state.dart';
import '../../theme/ovp_theme.dart';
import '../../widgets/media_poster.dart';
import 'comments_panel.dart';

class FeedPage extends StatefulWidget {
  const FeedPage({
    super.key,
    required this.state,
    required this.pluginId,
    required this.onOpenMedia,
    this.adapterBuilder,
  });

  final OvpAppState state;
  final String pluginId;
  final void Function(String pluginId, String mediaId) onOpenMedia;
  final VideoPlayerAdapter Function()? adapterBuilder;

  @override
  State<FeedPage> createState() => _FeedPageState();
}

class _FeedPageState extends State<FeedPage> with WidgetsBindingObserver {
  final PageController _pageCtrl = PageController();
  late final AssetSessionManager _assets = AssetSessionManager(widget.state);

  final List<Map<String, Object?>> _items = [];
  final Set<String> _seen = {};
  String? _cursor;
  bool _loading = false;
  String? _error;

  VideoPlayerAdapter? _adapter;
  StreamSubscription<PlayerStateSnapshot>? _adapterSub;
  final ValueNotifier<PlayerStateSnapshot> _progressNotifier =
      ValueNotifier(const PlayerStateSnapshot());
  PlayerStateSnapshot _playerSnap = const PlayerStateSnapshot();
  String? _activeSessionId;
  int _activeIndex = 0;
  int _playSeq = 0;
  bool _initialMuteApplied = false;
  bool _loadingStream = false;
  String? _playError;
  bool _wasPlaying = false;
  bool _advancedForCurrent = false;
  bool _cleanMode = false;
  bool _holdSpeed = false;
  bool _speedLocked = false;
  bool _lockArmed = false;
  bool _scrubbing = false;
  double _scrubValueMs = 0.0;
  bool _gestureScrubbing = false;
  double _gestureStartX = 0;
  Duration _gestureBasePos = Duration.zero;
  Duration _gestureTargetPos = Duration.zero;
  BoxFit _videoFit = BoxFit.cover;

  double get _effectiveRate => (_holdSpeed || _speedLocked) ? 2.0 : 1.0;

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

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadMore();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      _adapter?.pause();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _playSeq++;
    unawaited(widget.state.releaseMediaSession(_activeSessionId));
    _adapterSub?.cancel();
    _adapter?.dispose();
    _progressNotifier.dispose();
    _pageCtrl.dispose();
    _assets.dispose();
    super.dispose();
  }

  Future<void> _loadMore() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final raw = (await widget.state.callPlugin(
        widget.pluginId,
        'feed.list',
        {'cursor': _cursor},
      )) as Map?;
      final incoming = ((raw?['items'] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => e.cast<String, Object?>())
          .toList();
      if (!mounted) return;
      final hadItems = _items.isNotEmpty;
      final added = <Map<String, Object?>>[];
      for (final item in incoming) {
        final id = item['id']?.toString() ?? '';
        if (id.isNotEmpty && _seen.add(id)) {
          _items.add(item);
          added.add(item);
        }
      }
      final next = raw?['next']?.toString();
      setState(() {
        _cursor = next == _cursor ? null : next;
        _loading = false;
      });
      final coverMap = <String, Object?>{};
      for (final it in added) {
        final id = it['id']?.toString() ?? '';
        final cover = it['cover'];
        if (id.isNotEmpty && cover != null) coverMap[id] = cover;
      }
      if (coverMap.isNotEmpty) {
        unawaited(
          _assets.prepareForPlugin(widget.pluginId, coverMap).then((_) {
            if (mounted) setState(() {});
          }),
        );
      }
      if (!hadItems && _items.isNotEmpty) {
        unawaited(_playIndex(0));
      }
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _error = err.toString();
        _loading = false;
      });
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
      if (completed && widget.state.autoNext) {
        _advancedForCurrent = true;
        if (_activeIndex + 1 < _items.length && _pageCtrl.hasClients) {
          _pageCtrl.nextPage(
            duration: const Duration(milliseconds: 280),
            curve: Curves.easeOut,
          );
        }
      }
    });
  }

  Future<void> _playIndex(int index) async {
    if (index < 0 || index >= _items.length) return;
    final seq = ++_playSeq;
    _activeIndex = index;
    _wasPlaying = false;
    _advancedForCurrent = false;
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

    final item = _items[index];
    final mid = item['id']?.toString() ?? '';
    String? epId = item['entryEpisodeId']?.toString();
    String? playlistId;

    try {
      if (epId == null || epId.isEmpty) {
        final detail = (await widget.state.callPlugin(
          widget.pluginId,
          'media.getDetail',
          {'id': mid},
        )) as Map?;
        if (!mounted || seq != _playSeq) return;
        final playlists = ((detail?['playlists'] as List?) ?? const [])
            .whereType<Map>()
            .toList();
        if (playlists.isNotEmpty) {
          playlistId = playlists.first['id']?.toString();
          final eps = ((playlists.first['episodes'] as List?) ?? const [])
              .whereType<Map>()
              .toList();
          if (eps.isNotEmpty) epId = eps.first['id']?.toString();
        }
      }
      if (epId == null || epId.isEmpty) {
        throw StateError('该条目暂无可播放分集');
      }
      final res = (await widget.state.bridge.hostDispatch('media.prepare', {
        'id': widget.pluginId,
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
      _ensureAdapter();
      await _adapter!.open(url: '${res['url']}');
      if (!_initialMuteApplied && widget.state.effectiveStartMuted) {
        _initialMuteApplied = true;
        await _adapter!.setMuted(true);
      }
      if (_speedLocked) {
        await _adapter!.setRate(2.0);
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

  @override
  Widget build(BuildContext context) {
    final favMap =
        (widget.state.librarySnapshot['favorites'] as Map?) ?? const {};

    return Scaffold(
      backgroundColor: Colors.black,
      extendBodyBehindAppBar: true,
      appBar: _cleanMode
          ? null
          : AppBar(
              backgroundColor: Colors.transparent,
              foregroundColor: Colors.white,
              systemOverlayStyle: OvpTheme.overlayStyleFor(Brightness.dark),
              elevation: 0,
              title: const Text('竖屏信息流'),
            ),
      body: _items.isEmpty && _loading
          ? const Center(child: CircularProgressIndicator())
          : _items.isEmpty
          ? Center(
              child: Text(
                _error ?? '暂无信息流内容',
                style: const TextStyle(color: Colors.white70),
              ),
            )
          : PageView.builder(
              controller: _pageCtrl,
              scrollDirection: Axis.vertical,
              itemCount: _items.length,
              onPageChanged: (idx) {
                if (idx >= _items.length - 2 && _cursor != null) {
                  unawaited(_loadMore());
                }
                unawaited(_playIndex(idx));
              },
              itemBuilder: (context, idx) {
                final item = _items[idx];
                final mid = item['id']?.toString() ?? '';
                final title = item['title']?.toString() ?? '';
                final desc = item['description']?.toString();
                final isActive = idx == _activeIndex;
                final isFav = favMap.containsKey('${widget.pluginId}::$mid');
                final showVideo = isActive &&
                    _adapter != null &&
                    !_loadingStream &&
                    _playError == null;
                final topInset = MediaQuery.paddingOf(context).top;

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
                        padding: const EdgeInsets.symmetric(
                          vertical: 3,
                          horizontal: 6,
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 40,
                              height: 40,
                              decoration: BoxDecoration(
                                color: Colors.black.withAlpha(110),
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: Colors.white.withAlpha(36),
                                  width: 0.7,
                                ),
                              ),
                              child: Icon(
                                icon,
                                size: 20,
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
                                shadows: [
                                  Shadow(color: Colors.black87, blurRadius: 4),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                }

                return Stack(
                  fit: StackFit.expand,
                  children: [
                    Opacity(
                      opacity: showVideo && _videoFit == BoxFit.contain
                          ? 0.28
                          : 1.0,
                      child: MediaPosterImage(
                        url: _assets.urlFor(mid),
                        title: title,
                      ),
                    ),
                    if (showVideo)
                      RepaintBoundary(
                        child: buildAdapterVideoWidget(_adapter!, fit: _videoFit),
                      ),
                    if (!_cleanMode)
                      const IgnorePointer(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: [
                                Colors.black38,
                                Colors.transparent,
                                Colors.transparent,
                                Color(0xDC080B0F),
                              ],
                              stops: [0.0, 0.22, 0.54, 1.0],
                            ),
                          ),
                        ),
                      ),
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
                          () => _gestureTargetPos = Duration(
                            milliseconds: targetMs,
                          ),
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
                          child: isActive &&
                                  (_loadingStream || _playerSnap.buffering)
                              ? const CircularProgressIndicator(
                                  color: Colors.white70,
                                )
                              : isActive &&
                                      !_playerSnap.playing &&
                                      _playError == null &&
                                      _adapter != null
                                  ? GestureDetector(
                                      onTap: () =>
                                          unawaited(_adapter!.play()),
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
                                    Shadow(
                                      color: Colors.black87,
                                      blurRadius: 10,
                                    ),
                                  ],
                                ),
                              ),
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
                                    ? OvpColors.of(context).accent
                                    : Colors.black.withAlpha(175),
                                borderRadius: BorderRadius.circular(20),
                              ),
                              child: Text(
                                _holdSpeed
                                    ? (_lockArmed
                                        ? '松开锁定 2.0x'
                                        : '2.0x 倍速中 · 上滑锁定')
                                    : '2.0x 已锁定 · 点按解除',
                                style: const TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    if (!_cleanMode) ...[
                    Positioned(
                      right: 8,
                      bottom: 100,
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
                          const SizedBox(height: 6),
                          labeledAction(
                            tooltip: isFav ? '取消收藏' : '收藏',
                            icon: isFav
                                ? Icons.favorite_rounded
                                : Icons.favorite_border_rounded,
                            iconColor:
                                isFav ? Colors.pinkAccent : Colors.white,
                            label: isFav ? '已收藏' : '收藏',
                            onPressed: () async {
                              if (isFav) {
                                await widget.state.bridge.hostDispatch(
                                  'library.favorite.remove',
                                  {
                                    'pluginId': widget.pluginId,
                                    'mediaId': mid,
                                  },
                                );
                              } else {
                                widget.state.rememberCoverRef(
                                  widget.pluginId,
                                  mid,
                                  item['cover'],
                                );
                                await widget.state.bridge.hostDispatch(
                                  'library.favorite.upsert',
                                  {
                                    'pluginId': widget.pluginId,
                                    'mediaId': mid,
                                    'title': title,
                                    'cover':
                                        extractPlainCoverUrl(item['cover']),
                                    'addedAtMs':
                                        DateTime.now().millisecondsSinceEpoch,
                                    'trackUpdates': false,
                                  },
                                );
                              }
                              await widget.state.refreshLibrarySnapshot();
                              if (mounted) setState(() {});
                            },
                          ),
                          const SizedBox(height: 6),
                          labeledAction(
                            tooltip: '评论',
                            icon: Icons.comment_outlined,
                            label: '评论',
                            onPressed: () => showModalBottomSheet<void>(
                              context: context,
                              isScrollControlled: true,
                              builder: (_) => SizedBox(
                                height:
                                    MediaQuery.sizeOf(context).height * 0.65,
                                child: CommentsPanel(
                                  state: widget.state,
                                  pluginId: widget.pluginId,
                                  target: {
                                    'kind': 'media',
                                    'mediaId': mid,
                                    'episodeId':
                                        item['entryEpisodeId']?.toString(),
                                  },
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(height: 6),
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
                          const SizedBox(height: 6),
                          labeledAction(
                            tooltip: '播放完整视频',
                            icon: Icons.open_in_new_rounded,
                            label: '详情',
                            onPressed: () {
                              _adapter?.pause();
                              widget.onOpenMedia(widget.pluginId, mid);
                            },
                          ),
                        ],
                      ),
                    ),
                    Positioned(
                      left: 16,
                      right: 76,
                      bottom: 44,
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
                              fontSize: 18,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          if (desc != null && desc.isNotEmpty) ...[
                            const SizedBox(height: 4),
                            Text(
                              desc,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 12.5,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    if (isActive &&
                        _adapter != null &&
                        _playerSnap.duration > Duration.zero)
                      Positioned(
                        left: 12,
                        right: 12,
                        bottom: 8,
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
                                    ? _gestureTargetPos.inMilliseconds
                                        .toDouble()
                                    : (_scrubbing
                                        ? _scrubValueMs
                                        : snap.position.inMilliseconds
                                            .toDouble()))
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
                                    fontFeatures: [
                                      FontFeature.tabularFigures(),
                                    ],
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
                                      overlayShape:
                                          const RoundSliderOverlayShape(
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
                                      onChanged: (v) =>
                                          setState(() => _scrubValueMs = v),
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
                                    fontFeatures: [
                                      FontFeature.tabularFigures(),
                                    ],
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
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 7,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.black87,
                                borderRadius: BorderRadius.circular(18),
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
                );
              },
            ),
    );
  }
}
