import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/material.dart';

import '../theme/ovp_theme.dart';
import '../widgets/tv_focus.dart';
import 'platform_player_adapters.dart';
import 'video_player_adapter.dart';

/// Imperative handle allowing parent pages to let [OvpPlayerSurface] consume
/// system/remote back presses (closing the TV drawer or blocking exit while locked).
class OvpPlayerController {
  bool Function()? _onBack;

  bool handleBackPress() => _onBack?.call() ?? false;
}

/// Full gesture & overlay controller wrapping any [VideoPlayerAdapter]:
/// - Tap to toggle overlay controls (auto-hides after 3.5s)
/// - Double-tap to play/pause
/// - Horizontal swipe: fixed 20-second precision seek preview with cancel zone
/// - Left/right vertical swipe: brightness / volume adjustment indicators
/// - Long press: temporary 2.0x speed boost
/// - Screen lock button to prevent accidental touches
/// - Fit mode toggle (`contain` / `cover`), playback rate menu, subtitle picker
/// - Monotonic progress heartbeat (`start` / `heartbeat` / `pause` / `end`)
class OvpPlayerSurface extends StatefulWidget {
  const OvpPlayerSurface({
    super.key,
    required this.adapter,
    this.title,
    this.episodeKey,
    this.skip,
    this.subtitles = const [],
    this.fullscreen = false,
    this.portraitFullscreen = false,
    this.onToggleFullscreen,
    this.onTogglePortraitFullscreen,
    this.onBackFullscreen,
    this.onOpenEpisodesSheet,
    this.onNextEpisode,
    this.onPreviousEpisode,
    this.controller,
    this.onOpenSourceSwitch,
    this.onProgressEvent,
    this.onRefreshRequested,
    this.tvMode = false,
    this.playlists = const [],
    this.activePlaylistId,
    this.onSelectPlaylist,
    this.episodes = const [],
    this.activeEpisodeId,
    this.onSelectEpisode,
    this.streams = const [],
    this.selectedStreamIndex = 0,
    this.onSelectStream,
    this.compactPreview = false,
  });

  final VideoPlayerAdapter adapter;
  final String? title;
  final String? episodeKey;
  final Map<String, Object?>? skip;
  final List<SubtitleTrackRef> subtitles;
  final bool fullscreen;
  final bool portraitFullscreen;
  final VoidCallback? onToggleFullscreen;
  final VoidCallback? onTogglePortraitFullscreen;
  final VoidCallback? onBackFullscreen;
  final VoidCallback? onOpenEpisodesSheet;
  final VoidCallback? onNextEpisode;
  final VoidCallback? onPreviousEpisode;
  final OvpPlayerController? controller;
  final VoidCallback? onOpenSourceSwitch;
  final void Function(String event, Duration position, Duration duration)?
  onProgressEvent;
  final VoidCallback? onRefreshRequested;
  final bool tvMode;
  final List<Map<String, Object?>> playlists;
  final String? activePlaylistId;
  final ValueChanged<String>? onSelectPlaylist;
  final List<Map<String, Object?>> episodes;
  final String? activeEpisodeId;
  final ValueChanged<String>? onSelectEpisode;
  final List<Map<String, Object?>> streams;
  final int selectedStreamIndex;
  final ValueChanged<int>? onSelectStream;
  final bool compactPreview;

  @override
  State<OvpPlayerSurface> createState() => _OvpPlayerSurfaceState();
}

class _OvpPlayerSurfaceState extends State<OvpPlayerSurface> {
  final FocusNode _playerFocusNode = FocusNode();
  final ValueNotifier<({Duration pos, Duration dur})> _progressNotifier =
      ValueNotifier((pos: Duration.zero, dur: Duration.zero));
  PlayerStateSnapshot _state = const PlayerStateSnapshot();
  StreamSubscription<PlayerStateSnapshot>? _sub;
  Timer? _hideTimer;
  Timer? _heartbeatTimer;

  bool _showControls = true;
  bool _showTvDrawer = false;
  int _tvDrawerTab = 0; // 0: 选集, 1: 倍速, 2: 线路与画面
  bool _locked = false;
  VideoFitMode _fit = VideoFitMode.contain;
  String? _selectedSub;
  double? _preBoostRate;
  bool _holdSpeed = false;
  bool _speedLocked = false;
  bool _lockArmed = false;
  double _brightness = 1.0;

  // Vertical swipe state (center 40% switches episodes in portrait fullscreen).
  double _vDragStartX = 0;
  double _vDragDeltaY = 0;
  bool _episodeSwiping = false;

  // Horizontal swipe seek preview state (fixed 20s full-width span per spec).
  bool _seeking = false;
  bool _seekCancelled = false;
  double _seekStartX = 0;
  double _seekStartY = 0;
  Duration _seekBasePos = Duration.zero;
  Duration _seekPreviewPos = Duration.zero;

  // Vertical swipe indicator.
  String? _hudText;
  Timer? _hudTimer;
  bool _startedReported = false;
  int _lastHoverScheduleMs = 0;

  @override
  void initState() {
    super.initState();
    widget.controller?._onBack = _handleBackPress;
    _state = widget.adapter.currentSnapshot;
    _progressNotifier.value = (pos: _state.position, dur: _state.duration);
    if (_state.playing) {
      _startedReported = true;
      _startHeartbeat();
    }
    _sub = widget.adapter.stateStream.listen((snap) {
      if (!mounted) return;
      final prev = _state;
      final wasPlaying = prev.playing;
      final intro = _introWindow();
      final wasInIntro = intro != null &&
          prev.position >= intro.start &&
          prev.position < intro.end;
      final nowInIntro = intro != null &&
          snap.position >= intro.start &&
          snap.position < intro.end;
      final needsRebuild = snap.playing != prev.playing ||
          snap.buffering != prev.buffering ||
          snap.rate != prev.rate ||
          snap.volume != prev.volume ||
          snap.muted != prev.muted ||
          snap.error != prev.error ||
          wasInIntro != nowInIntro;

      _state = snap;
      final nextProgress = (pos: snap.position, dur: snap.duration);
      if (_progressNotifier.value != nextProgress) {
        _progressNotifier.value = nextProgress;
      }
      if (needsRebuild) {
        setState(() {});
      }
      if (snap.playing && !wasPlaying) {
        if (!_startedReported) {
          _startedReported = true;
          widget.onProgressEvent?.call('start', snap.position, snap.duration);
        }
        _startHeartbeat();
        _scheduleAutoHide();
      } else if (!snap.playing && wasPlaying) {
        _stopHeartbeat();
        widget.onProgressEvent?.call('pause', snap.position, snap.duration);
      }
      if (snap.duration > Duration.zero &&
          snap.position >= snap.duration - const Duration(milliseconds: 300) &&
          _startedReported) {
        _startedReported = false;
        widget.onProgressEvent?.call('end', snap.position, snap.duration);
      }
    });
    _scheduleAutoHide();
  }

  void _startHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      widget.onProgressEvent?.call(
        'heartbeat',
        _state.position,
        _state.duration,
      );
    });
  }

  void _stopHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
  }

  void _scheduleAutoHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(milliseconds: 3500), () {
      if (mounted && _state.playing && !_seeking) {
        setState(() => _showControls = false);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted &&
              !widget.compactPreview &&
              !_showControls &&
              !_showTvDrawer) {
            _playerFocusNode.requestFocus();
          }
        });
      }
    });
  }

  void _flashHud(String text) {
    _hudTimer?.cancel();
    setState(() => _hudText = text);
    _hudTimer = Timer(const Duration(milliseconds: 900), () {
      if (mounted) setState(() => _hudText = null);
    });
  }

  bool _handleBackPress() {
    if (_showTvDrawer) {
      _closeTvDrawer();
      return true;
    }
    if (_locked) {
      setState(() => _showControls = true);
      _flashHud('屏幕已锁定，请先点击左侧解锁');
      return true;
    }
    return false;
  }

  @override
  void didUpdateWidget(covariant OvpPlayerSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      if (oldWidget.controller?._onBack == _handleBackPress) {
        oldWidget.controller?._onBack = null;
      }
      widget.controller?._onBack = _handleBackPress;
    }
    if (oldWidget.episodeKey != widget.episodeKey) {
      _startedReported = false;
    }
    if (oldWidget.compactPreview && !widget.compactPreview) {
      _showControls = true;
      _scheduleAutoHide();
    }
  }

  ({Duration start, Duration end})? _introWindow() {
    final skip = widget.skip;
    if (skip == null) return null;
    final flatEnd = skip['introEndSec'] as num?;
    if (flatEnd != null && flatEnd > 0) {
      return (
        start: Duration.zero,
        end: Duration(milliseconds: (flatEnd * 1000).round().clamp(0, 1 << 30)),
      );
    }
    final intro = skip['intro'];
    if (intro is! Map) return null;
    final startNum = (intro['startSec'] ?? intro['start']) as num?;
    final endNum = (intro['endSec'] ?? intro['end']) as num?;
    if (endNum == null || endNum <= 0) return null;
    final startMs = ((startNum ?? 0) * 1000).round().clamp(0, 1 << 30);
    final endMs = (endNum * 1000).round().clamp(0, 1 << 30);
    if (endMs <= startMs) return null;
    return (
      start: Duration(milliseconds: startMs),
      end: Duration(milliseconds: endMs),
    );
  }

  @override
  void dispose() {
    if (widget.controller?._onBack == _handleBackPress) {
      widget.controller?._onBack = null;
    }
    _sub?.cancel();
    _hideTimer?.cancel();
    _heartbeatTimer?.cancel();
    _hudTimer?.cancel();
    _progressNotifier.dispose();
    _playerFocusNode.dispose();
    super.dispose();
  }

  String _fmt(Duration d) {
    final totalSec = d.inSeconds.clamp(0, 359999);
    final h = totalSec ~/ 3600;
    final m = (totalSec % 3600) ~/ 60;
    final s = totalSec % 60;
    if (h > 0) {
      return '$h:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
    }
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  KeyEventResult _handleRemoteKey(FocusNode node, KeyEvent event, int durMs) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;

    if (key == LogicalKeyboardKey.audioVolumeMute ||
        key == LogicalKeyboardKey.keyM) {
      widget.adapter.setMuted(!_state.muted);
      _flashHud(!_state.muted ? '已静音' : '取消静音');
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyF && widget.onToggleFullscreen != null) {
      widget.onToggleFullscreen!();
      return KeyEventResult.handled;
    }
    if ((key == LogicalKeyboardKey.mediaTrackPrevious ||
            key == LogicalKeyboardKey.keyP) &&
        widget.onPreviousEpisode != null) {
      widget.onPreviousEpisode!();
      return KeyEventResult.handled;
    }
    if ((key == LogicalKeyboardKey.mediaTrackNext ||
            key == LogicalKeyboardKey.keyN) &&
        widget.onNextEpisode != null) {
      widget.onNextEpisode!();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaPlayPause ||
        key == LogicalKeyboardKey.space) {
      if (_state.playing) {
        widget.adapter.pause();
        _flashHud('已暂停');
      } else {
        widget.adapter.play();
        _flashHud('继续播放');
      }
      setState(() => _showControls = true);
      _scheduleAutoHide();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaRewind) {
      final targetMs = (_state.position.inMilliseconds - 10000).clamp(0, durMs);
      final target = Duration(milliseconds: targetMs);
      widget.adapter.seek(target);
      _flashHud('快退 10s · ${_fmt(target)}');
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaFastForward) {
      final targetMs = (_state.position.inMilliseconds + 10000).clamp(0, durMs);
      final target = Duration(milliseconds: targetMs);
      widget.adapter.seek(target);
      _flashHud('快进 10s · ${_fmt(target)}');
      return KeyEventResult.handled;
    }

    if (widget.tvMode && _showTvDrawer) {
      if (key == LogicalKeyboardKey.escape ||
          key == LogicalKeyboardKey.goBack) {
        _closeTvDrawer();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    if (key == LogicalKeyboardKey.escape &&
        widget.fullscreen &&
        widget.onBackFullscreen != null) {
      widget.onBackFullscreen!();
      return KeyEventResult.handled;
    }

    // When controls are hidden, D-pad arrows & OK drive direct playback control.
    if (!_showControls) {
      if (key == LogicalKeyboardKey.select ||
          key == LogicalKeyboardKey.enter ||
          key == LogicalKeyboardKey.numpadEnter) {
        if (_state.playing) {
          widget.adapter.pause();
          _flashHud('已暂停');
        } else {
          widget.adapter.play();
          _flashHud('继续播放');
        }
        setState(() => _showControls = true);
        _scheduleAutoHide();
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowLeft) {
        final targetMs = (_state.position.inMilliseconds - 10000).clamp(
          0,
          durMs,
        );
        final target = Duration(milliseconds: targetMs);
        widget.adapter.seek(target);
        _flashHud(
          '快退 10s · ${_fmt(target)} / ${_fmt(_state.duration)}',
        );
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowRight) {
        final targetMs = (_state.position.inMilliseconds + 10000).clamp(
          0,
          durMs,
        );
        final target = Duration(milliseconds: targetMs);
        widget.adapter.seek(target);
        _flashHud(
          '快进 10s · ${_fmt(target)} / ${_fmt(_state.duration)}',
        );
        return KeyEventResult.handled;
      }
      if (widget.tvMode &&
          (key == LogicalKeyboardKey.arrowDown ||
              key == LogicalKeyboardKey.contextMenu)) {
        _openTvDrawer();
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowUp ||
          key == LogicalKeyboardKey.arrowDown ||
          key == LogicalKeyboardKey.contextMenu ||
          key == LogicalKeyboardKey.info) {
        setState(() => _showControls = true);
        _scheduleAutoHide();
        return KeyEventResult.handled;
      }
    } else if (key == LogicalKeyboardKey.contextMenu ||
        key == LogicalKeyboardKey.info) {
      setState(() => _showControls = false);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_showControls) {
          _playerFocusNode.requestFocus();
        }
      });
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _openTvDrawer() {
    _hideTimer?.cancel();
    setState(() {
      _showControls = false;
      _showTvDrawer = true;
    });
  }

  void _closeTvDrawer() {
    setState(() => _showTvDrawer = false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_showControls && !_showTvDrawer) {
        _playerFocusNode.requestFocus();
      }
    });
  }

  Widget _buildTvDrawer(BuildContext context) {
    final c = OvpColors.of(context);
    final rates = const [0.75, 1.0, 1.25, 1.5, 2.0];
    final tabLabels = const ['选集', '倍速', '线路与画面'];

    return Positioned(
      left: 12,
      right: 12,
      bottom: 12,
      child: LuminaGlassBox(
        useBlur: false,
        borderRadius: 22,
        tintColor: const Color(0xEB10131C),
        borderColor: Colors.white.withAlpha(34),
        padding: const EdgeInsets.fromLTRB(20, 14, 20, 18),
        shadows: ovpSoftShadow(context, strong: true),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            OvpFocusRegion(
              memoryKey: 'ovp/tv/player-drawer/tabs',
              debugLabel: 'tv-drawer-tabs',
              child: Row(
                children: [
                  for (var i = 0; i < tabLabels.length; i++)
                    Padding(
                      padding: const EdgeInsets.only(right: 10),
                      child: OvpFocusable(
                        autofocus: i == _tvDrawerTab,
                        borderRadius: 16,
                        focusScale: 1.04,
                        onSelect: () => setState(() => _tvDrawerTab = i),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 6,
                          ),
                          decoration: BoxDecoration(
                            color: _tvDrawerTab == i
                                ? c.accentTint
                                : Colors.white10,
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(
                              color: _tvDrawerTab == i
                                  ? c.accent
                                  : Colors.white24,
                              width: 0.9,
                            ),
                          ),
                          child: Text(
                            tabLabels[i],
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: _tvDrawerTab == i
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                              color: _tvDrawerTab == i
                                  ? c.accent
                                  : Colors.white70,
                            ),
                          ),
                        ),
                      ),
                    ),
                  const Spacer(),
                  OvpFocusable(
                    borderRadius: 16,
                    focusScale: 1.04,
                    onSelect: _closeTvDrawer,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white10,
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: const Text(
                        '收起',
                        style: TextStyle(fontSize: 12.5, color: Colors.white70),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            SizedBox(
              height: 46,
              child: OvpFocusRegion(
                memoryKey: 'ovp/tv/player-drawer/items-$_tvDrawerTab',
                debugLabel: 'tv-drawer-items',
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  children: [
                    if (_tvDrawerTab == 0) ...[
                      if (widget.episodes.isEmpty)
                        const Center(
                          child: Text(
                            '当前暂无其他分集',
                            style: TextStyle(color: Colors.white60),
                          ),
                        ),
                      for (final ep in widget.episodes)
                        Builder(
                          builder: (_) {
                            final eid = ep['id']?.toString() ?? '';
                            final active = eid == widget.activeEpisodeId;
                            final label =
                                '${ep['label'] ?? ep['title'] ?? "第${(ep['index'] as num? ?? 0) + 1}集"}';
                            return Padding(
                              padding: const EdgeInsets.only(right: 10),
                              child: OvpFocusable(
                                borderRadius: 10,
                                focusScale: 1.05,
                                entry: active,
                                onSelect: () {
                                  widget.onSelectEpisode?.call(eid);
                                  _closeTvDrawer();
                                },
                                child: Container(
                                  alignment: Alignment.center,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                  ),
                                  decoration: BoxDecoration(
                                    color:
                                        active ? c.accent : Colors.white12,
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Text(
                                    label,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: active
                                          ? FontWeight.w700
                                          : FontWeight.w500,
                                      color:
                                          active ? c.onAccent : Colors.white,
                                    ),
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                    ] else if (_tvDrawerTab == 1) ...[
                      for (final r in rates)
                        Padding(
                          padding: const EdgeInsets.only(right: 10),
                          child: OvpFocusable(
                            borderRadius: 10,
                            focusScale: 1.05,
                            entry: (_state.rate - r).abs() < 0.01,
                            onSelect: () {
                              widget.adapter.setRate(r);
                              _flashHud('${r}x 倍速');
                              _closeTvDrawer();
                            },
                            child: Container(
                              alignment: Alignment.center,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 18,
                              ),
                              decoration: BoxDecoration(
                                color: (_state.rate - r).abs() < 0.01
                                    ? c.accent
                                    : Colors.white12,
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Text(
                                '${r}x',
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w700,
                                  color: (_state.rate - r).abs() < 0.01
                                      ? c.onAccent
                                      : Colors.white,
                                ),
                              ),
                            ),
                          ),
                        ),
                    ] else ...[
                      for (final st in widget.streams)
                        Builder(
                          builder: (_) {
                            final idx = (st['index'] as num?)?.toInt() ?? 0;
                            final active = idx == widget.selectedStreamIndex;
                            return Padding(
                              padding: const EdgeInsets.only(right: 10),
                              child: OvpFocusable(
                                borderRadius: 10,
                                focusScale: 1.05,
                                onSelect: () {
                                  widget.onSelectStream?.call(idx);
                                  _closeTvDrawer();
                                },
                                child: Container(
                                  alignment: Alignment.center,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                  ),
                                  decoration: BoxDecoration(
                                    color: active ? c.accent : Colors.white12,
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Text(
                                    '${st['label'] ?? "线路 ${idx + 1}"}',
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                      color:
                                          active ? c.onAccent : Colors.white,
                                    ),
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                      Padding(
                        padding: const EdgeInsets.only(right: 10),
                        child: OvpFocusable(
                          borderRadius: 10,
                          focusScale: 1.05,
                          onSelect: () {
                            setState(() {
                              _fit = _fit == VideoFitMode.contain
                                  ? VideoFitMode.cover
                                  : VideoFitMode.contain;
                            });
                            _closeTvDrawer();
                          },
                          child: Container(
                            alignment: Alignment.center,
                            padding: const EdgeInsets.symmetric(horizontal: 14),
                            decoration: BoxDecoration(
                              color: Colors.white12,
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Text(
                              _fit == VideoFitMode.contain ? '画面：适应' : '画面：铺满',
                              style: const TextStyle(
                                fontSize: 13,
                                color: Colors.white,
                              ),
                            ),
                          ),
                        ),
                      ),
                      if (widget.onOpenSourceSwitch != null)
                        OvpFocusable(
                          borderRadius: 10,
                          focusScale: 1.05,
                          onSelect: () {
                            _closeTvDrawer();
                            widget.onOpenSourceSwitch!();
                          },
                          child: Container(
                            alignment: Alignment.center,
                            padding: const EdgeInsets.symmetric(horizontal: 14),
                            decoration: BoxDecoration(
                              color: Colors.white12,
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: const Text(
                              '跨源换源',
                              style: TextStyle(
                                fontSize: 13,
                                color: Colors.white,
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
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      focusNode: _playerFocusNode,
      autofocus: !widget.compactPreview,
      canRequestFocus:
          !widget.compactPreview &&
          (!widget.tvMode || (!_showControls && !_showTvDrawer)),
      skipTraversal: widget.compactPreview || _showControls || _showTvDrawer,
      onKeyEvent: (node, event) => _handleRemoteKey(
        node,
        event,
        _state.duration.inMilliseconds.clamp(1, 1 << 31),
      ),
      child: ColoredBox(
        color: Colors.black,
        child: MouseRegion(
          onHover: (_) {
            if (widget.compactPreview || _locked) return;
            final nowMs = DateTime.now().millisecondsSinceEpoch;
            if (!_showControls) {
              setState(() => _showControls = true);
              _lastHoverScheduleMs = nowMs;
              _scheduleAutoHide();
            } else if (nowMs - _lastHoverScheduleMs >= 400) {
              _lastHoverScheduleMs = nowMs;
              _scheduleAutoHide();
            }
          },
          child: Stack(
        fit: StackFit.expand,
        children: [
          RepaintBoundary(
            child: buildAdapterVideoWidget(
              widget.adapter,
              fit: _fit == VideoFitMode.cover ? BoxFit.cover : BoxFit.contain,
            ),
          ),
          // Real visual dimming overlay for left-edge brightness gesture.
          if (_brightness < 0.99)
            IgnorePointer(
              child: ColoredBox(
                color: Colors.black.withAlpha(
                  ((1.0 - _brightness) * 180).round().clamp(0, 180),
                ),
              ),
            ),
          // Gesture capture layer
          IgnorePointer(
            ignoring: widget.compactPreview,
            child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {
              setState(() => _showControls = !_showControls);
              if (_showControls) _scheduleAutoHide();
            },
            onDoubleTap: _locked
                ? null
                : () {
                    if (_state.playing) {
                      widget.adapter.pause();
                      _flashHud('已暂停');
                    } else {
                      widget.adapter.play();
                      _flashHud('继续播放');
                    }
                  },
            onLongPressStart: _locked
                ? null
                : (_) {
                    _preBoostRate = _speedLocked ? 1.0 : _state.rate;
                    setState(() {
                      _holdSpeed = true;
                      _lockArmed = false;
                    });
                    widget.adapter.setRate(2.0);
                    unawaited(HapticFeedback.lightImpact());
                  },
            onLongPressMoveUpdate: _locked
                ? null
                : (details) {
                    if (!_holdSpeed) return;
                    final armed = details.offsetFromOrigin.dy < -64;
                    if (armed != _lockArmed) {
                      setState(() => _lockArmed = armed);
                    }
                  },
            onLongPressEnd: _locked
                ? null
                : (_) {
                    final lockNow = _lockArmed;
                    setState(() {
                      _holdSpeed = false;
                      _lockArmed = false;
                      if (lockNow) _speedLocked = true;
                    });
                    if (!lockNow && !_speedLocked && _preBoostRate != null) {
                      widget.adapter.setRate(_preBoostRate!);
                      _preBoostRate = null;
                    }
                  },
            onHorizontalDragStart: _locked
                ? null
                : (details) {
                    setState(() {
                      _seeking = true;
                      _seekCancelled = false;
                      _seekStartX = details.localPosition.dx;
                      _seekStartY = details.localPosition.dy;
                      _seekBasePos = _state.position;
                      _seekPreviewPos = _state.position;
                    });
                  },
            onHorizontalDragUpdate: _locked
                ? null
                : (details) {
                    final dx = details.localPosition.dx - _seekStartX;
                    final dy = details.localPosition.dy - _seekStartY;
                    final cancelled = dy < -48;
                    // Fixed 20-second scale per 240px horizontal drag.
                    final deltaSec = (dx / 240.0) * 20.0;
                    final liveDurMs =
                        _state.duration.inMilliseconds.clamp(1, 1 << 31);
                    final targetMs = (_seekBasePos.inMilliseconds +
                            (deltaSec * 1000).round())
                        .clamp(0, liveDurMs);
                    setState(() {
                      _seekCancelled = cancelled;
                      _seekPreviewPos = Duration(milliseconds: targetMs);
                    });
                  },
            onHorizontalDragEnd: _locked
                ? null
                : (_) {
                    if (!_seekCancelled) {
                      widget.adapter.seek(_seekPreviewPos);
                    } else {
                      _flashHud('已取消拖动定位');
                    }
                    setState(() => _seeking = false);
                  },
            onVerticalDragStart: _locked
                ? null
                : (details) {
                    final width = context.size?.width ?? 360;
                    _vDragStartX = details.localPosition.dx;
                    _vDragDeltaY = 0;
                    _episodeSwiping = widget.portraitFullscreen &&
                        (widget.onNextEpisode != null ||
                            widget.onPreviousEpisode != null) &&
                        _vDragStartX >= width * 0.3 &&
                        _vDragStartX <= width * 0.7;
                  },
            onVerticalDragUpdate: _locked
                ? null
                : (details) {
                    final width = context.size?.width ?? 360;
                    if (_episodeSwiping) {
                      _vDragDeltaY += details.delta.dy;
                      if (_vDragDeltaY < -72 && widget.onNextEpisode != null) {
                        _flashHud('松开切换下一集');
                      } else if (_vDragDeltaY > 72 &&
                          widget.onPreviousEpisode != null) {
                        _flashHud('松开切换上一集');
                      }
                      return;
                    }
                    final isLeft = details.localPosition.dx < width / 2;
                    final delta = -details.delta.dy / 220.0;
                    if (isLeft) {
                      _brightness = (_brightness + delta).clamp(0.05, 1.0);
                      _flashHud('亮度 ${(_brightness * 100).round()}%');
                    } else {
                      final next = (_state.volume + delta).clamp(0.0, 1.0);
                      widget.adapter.setVolume(next);
                      _flashHud('音量 ${(next * 100).round()}%');
                    }
                  },
            onVerticalDragEnd: _locked
                ? null
                : (_) {
                    if (!_episodeSwiping) return;
                    final dy = _vDragDeltaY;
                    _episodeSwiping = false;
                    _vDragDeltaY = 0;
                    if (dy < -72 && widget.onNextEpisode != null) {
                      widget.onNextEpisode!();
                    } else if (dy > 72 && widget.onPreviousEpisode != null) {
                      widget.onPreviousEpisode!();
                    }
                  },
          ),
          ),
          // Buffering spinner
          if (_state.buffering && _state.error == null)
            const IgnorePointer(
              child: Center(child: CircularProgressIndicator()),
            ),
          // Playback error overlay
          if (_state.error != null)
            Center(
              child: Container(
                margin: const EdgeInsets.all(16),
                padding: const EdgeInsets.all(14),
                constraints: const BoxConstraints(maxWidth: 420, maxHeight: 190),
                decoration: BoxDecoration(
                  color: Colors.black87,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: Colors.redAccent.withAlpha(140)),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.error_outline, color: Colors.redAccent, size: 18),
                        SizedBox(width: 6),
                        Text(
                          '播放失败',
                          style: TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.w600,
                            fontSize: 13.5,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Flexible(
                      child: SingleChildScrollView(
                        child: SelectableText(
                          _state.error!,
                          style: const TextStyle(color: Colors.white70, fontSize: 11.5),
                        ),
                      ),
                    ),
                    if (widget.onRefreshRequested != null) ...[
                      const SizedBox(height: 8),
                      FilledButton.tonal(
                        onPressed: widget.onRefreshRequested,
                        child: const Text('重试播放'),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          // Skip-intro floating pill
          Builder(
            builder: (_) {
              final intro = _introWindow();
              if (intro == null ||
                  _state.position < intro.start ||
                  _state.position >= intro.end) {
                return const SizedBox.shrink();
              }
              return Positioned(
                right: 14,
                bottom: _showControls ? 104 : 18,
                child: OvpFocusRegion(
                  debugLabel: 'player-skip-intro',
                  child: LuminaGlassBox(
                    useBlur: !widget.tvMode,
                    blurSigma: 14,
                    borderRadius: 22,
                    tintColor: const Color(0x9E0E1118),
                    borderColor: Colors.white.withAlpha(42),
                    child: TextButton.icon(
                      style: TextButton.styleFrom(
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 8,
                        ),
                      ),
                      onPressed: () {
                        widget.adapter.seek(intro.end);
                        _flashHud('已跳过片头');
                      },
                      icon: const Icon(Icons.fast_forward, size: 18),
                      label: const Text('跳过片头'),
                    ),
                  ),
                ),
              );
            },
          ),
          // Horizontal seek preview pill
          if (_seeking)
            IgnorePointer(
              child: Center(
                child: LuminaGlassBox(
                  useBlur: !widget.tvMode,
                  blurSigma: 14,
                  borderRadius: 22,
                  tintColor: _seekCancelled
                      ? Colors.red.shade900.withAlpha(200)
                      : const Color(0xA60E1118),
                  borderColor: Colors.white.withAlpha(40),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 18,
                    vertical: 10,
                  ),
                  child: Text(
                    _seekCancelled
                        ? '松开取消定位'
                        : '${_fmt(_seekPreviewPos)} / ${_fmt(_state.duration)}',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ),
            ),
          // Transient HUD pill
          if (_hudText != null && !_seeking)
            IgnorePointer(
              child: Center(
                child: LuminaGlassBox(
                  useBlur: !widget.tvMode,
                  blurSigma: 14,
                  borderRadius: 20,
                  tintColor: const Color(0xA60E1118),
                  borderColor: Colors.white.withAlpha(36),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  child: Text(
                    _hudText!,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ),
            ),
          // Speed status / lock pill
          if (!widget.compactPreview && (_holdSpeed || _speedLocked))
            Positioned(
              top: MediaQuery.paddingOf(context).top + 48,
              left: 0,
              right: 0,
              child: Center(
                child: GestureDetector(
                  onTap: () {
                    if (_speedLocked) {
                      setState(() => _speedLocked = false);
                      widget.adapter.setRate(1.0);
                    }
                  },
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: _speedLocked ? Colors.blueAccent : Colors.black87,
                      borderRadius: BorderRadius.circular(18),
                    ),
                    child: Text(
                      _holdSpeed
                          ? (_lockArmed ? '松开锁定 2.0x' : '2.0x 倍速中 · 上滑锁定')
                          : '2.0x 已锁定 · 点按解除',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          // Controls overlay
          if (_showControls && !widget.compactPreview)
            SafeArea(
              child: _locked
                  ? Align(
                      alignment: Alignment.centerLeft,
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: LuminaGlassBox(
                          useBlur: !widget.tvMode,
                          blurSigma: 14,
                          borderRadius: 22,
                          tintColor: const Color(0x9E0E1118),
                          borderColor: Colors.white.withAlpha(38),
                          child: IconButton(
                            onPressed: () => setState(() => _locked = false),
                            icon: const Icon(Icons.lock, color: Colors.white),
                            tooltip: '解锁屏幕',
                          ),
                        ),
                      ),
                    )
                  : Column(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        // Floating frosted glass top bar
                        Padding(
                          padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
                          child: LuminaGlassBox(
                            useBlur: !widget.tvMode,
                            blurSigma: 22,
                            borderRadius: 20,
                            tintColor: const Color(0x880E1016),
                            borderColor: Colors.white.withAlpha(32),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 4,
                            ),
                            child: Row(
                              children: [
                                if (widget.fullscreen &&
                                    widget.onBackFullscreen != null)
                                  IconButton(
                                    visualDensity: VisualDensity.compact,
                                    constraints: const BoxConstraints.tightFor(
                                      width: 34,
                                      height: 34,
                                    ),
                                    padding: EdgeInsets.zero,
                                    iconSize: 20,
                                    onPressed: widget.onBackFullscreen,
                                    icon: const Icon(
                                      Icons.arrow_back_rounded,
                                      color: Colors.white,
                                    ),
                                    tooltip: '退出全屏',
                                  ),
                                Expanded(
                                  child: Text(
                                    widget.title ?? '',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                                if (widget.onOpenSourceSwitch != null)
                                  IconButton(
                                    visualDensity: VisualDensity.compact,
                                    constraints: const BoxConstraints.tightFor(
                                      width: 34,
                                      height: 34,
                                    ),
                                    padding: EdgeInsets.zero,
                                    iconSize: 20,
                                    onPressed: widget.onOpenSourceSwitch,
                                    icon: const Icon(
                                      Icons.swap_horiz,
                                      color: Colors.white,
                                    ),
                                    tooltip: '换源',
                                  ),
                                if (widget.onRefreshRequested != null)
                                  IconButton(
                                    visualDensity: VisualDensity.compact,
                                    constraints: const BoxConstraints.tightFor(
                                      width: 34,
                                      height: 34,
                                    ),
                                    padding: EdgeInsets.zero,
                                    iconSize: 20,
                                    onPressed: widget.onRefreshRequested,
                                    icon: const Icon(
                                      Icons.refresh,
                                      color: Colors.white,
                                    ),
                                    tooltip: '刷新地址',
                                  ),
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  constraints: const BoxConstraints.tightFor(
                                    width: 34,
                                    height: 34,
                                  ),
                                  padding: EdgeInsets.zero,
                                  iconSize: 20,
                                  onPressed: () =>
                                      setState(() => _locked = true),
                                  icon: const Icon(
                                    Icons.lock_open,
                                    color: Colors.white,
                                  ),
                                  tooltip: '锁定误触',
                                ),
                              ],
                            ),
                          ),
                        ),
                        // Floating frosted glass bottom dock (seek bar + controls)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                          child: LuminaGlassBox(
                            useBlur: !widget.tvMode,
                            blurSigma: 22,
                            borderRadius: 20,
                            tintColor: const Color(0x880E1016),
                            borderColor: Colors.white.withAlpha(32),
                            padding: const EdgeInsets.fromLTRB(6, 4, 6, 4),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                ValueListenableBuilder<
                                  ({Duration pos, Duration dur})
                                >(
                                  valueListenable: _progressNotifier,
                                  builder: (context, progress, _) {
                                    final liveDur = progress.dur;
                                    final pos = progress.pos;
                                    final durMs = liveDur.inMilliseconds
                                        .clamp(1, 1 << 31);
                                    final posMs =
                                        pos.inMilliseconds.clamp(0, durMs);
                                    return Row(
                                      children: [
                                        Text(
                                          _fmt(pos),
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 11.5,
                                            fontFeatures: [
                                              FontFeature.tabularFigures(),
                                            ],
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                        Expanded(
                                          child: SliderTheme(
                                            data: SliderTheme.of(context)
                                                .copyWith(
                                                  trackHeight: 3.5,
                                                  activeTrackColor: Theme.of(
                                                    context,
                                                  ).colorScheme.primary,
                                                  inactiveTrackColor:
                                                      Colors.white24,
                                                  thumbColor: Colors.white,
                                                  thumbShape:
                                                      const RoundSliderThumbShape(
                                                        enabledThumbRadius: 6.0,
                                                      ),
                                                  overlayShape:
                                                      const RoundSliderOverlayShape(
                                                        overlayRadius: 13,
                                                      ),
                                                ),
                                            child: Slider(
                                              value: posMs.toDouble(),
                                              max: durMs.toDouble(),
                                              onChanged: (v) {
                                                widget.adapter.seek(
                                                  Duration(
                                                    milliseconds: v.round(),
                                                  ),
                                                );
                                                _scheduleAutoHide();
                                              },
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                        Text(
                                          _fmt(liveDur),
                                          style: const TextStyle(
                                            color: Colors.white70,
                                            fontSize: 11.5,
                                            fontFeatures: [
                                              FontFeature.tabularFigures(),
                                            ],
                                          ),
                                        ),
                                      ],
                                    );
                                  },
                                ),
                              OvpFocusRegion(
                                debugLabel: 'player-controls',
                                child: LayoutBuilder(
                                  builder: (context, constraints) {
                                    final isWideBar =
                                        constraints.maxWidth >= 560;
                                    final hasPlaylists =
                                        widget.playlists.length > 1 &&
                                        widget.onSelectPlaylist != null;
                                    final hasStreams =
                                        widget.streams.length > 1 &&
                                        widget.onSelectStream != null;
                                    final hasLineSwitch =
                                        !widget.tvMode &&
                                        (hasPlaylists || hasStreams);
                                    final showEpisodesBtn =
                                        !widget.tvMode &&
                                        widget.onOpenEpisodesSheet != null &&
                                        widget.episodes.isNotEmpty &&
                                        (widget.fullscreen || isWideBar);
                                    final effectiveVolume =
                                        _state.muted ? 0.0 : _state.volume;
                                    return Row(
                                      children: [
                                        IconButton(
                                          visualDensity: VisualDensity.compact,
                                          constraints:
                                              const BoxConstraints.tightFor(
                                                width: 34,
                                                height: 34,
                                              ),
                                          padding: EdgeInsets.zero,
                                          iconSize: 20,
                                          onPressed: () {
                                            if (_state.playing) {
                                              widget.adapter.pause();
                                            } else {
                                              widget.adapter.play();
                                            }
                                            _scheduleAutoHide();
                                          },
                                          icon: Icon(
                                            _state.playing
                                                ? Icons.pause
                                                : Icons.play_arrow,
                                            color: Colors.white,
                                          ),
                                        ),
                                        if (widget.onPreviousEpisode != null &&
                                            (isWideBar || widget.fullscreen))
                                          IconButton(
                                            visualDensity:
                                                VisualDensity.compact,
                                            constraints:
                                                const BoxConstraints.tightFor(
                                                  width: 34,
                                                  height: 34,
                                                ),
                                            padding: EdgeInsets.zero,
                                            iconSize: 20,
                                            onPressed: widget.onPreviousEpisode,
                                            icon: const Icon(
                                              Icons.skip_previous,
                                              color: Colors.white,
                                            ),
                                            tooltip: '上一集',
                                          ),
                                        if (widget.onNextEpisode != null)
                                          IconButton(
                                            visualDensity:
                                                VisualDensity.compact,
                                            constraints:
                                                const BoxConstraints.tightFor(
                                                  width: 34,
                                                  height: 34,
                                                ),
                                            padding: EdgeInsets.zero,
                                            iconSize: 20,
                                            onPressed: widget.onNextEpisode,
                                            icon: const Icon(
                                              Icons.skip_next,
                                              color: Colors.white,
                                            ),
                                            tooltip: '下一集',
                                          ),
                                        IconButton(
                                          visualDensity: VisualDensity.compact,
                                          constraints:
                                              const BoxConstraints.tightFor(
                                                width: 34,
                                                height: 34,
                                              ),
                                          padding: EdgeInsets.zero,
                                          iconSize: 20,
                                          onPressed: () => widget.adapter
                                              .setMuted(!_state.muted),
                                          icon: Icon(
                                            _state.muted
                                                ? Icons.volume_off
                                                : Icons.volume_up,
                                            color: Colors.white,
                                          ),
                                          tooltip:
                                              _state.muted ? '取消静音' : '静音',
                                        ),
                                        if (!widget.tvMode && isWideBar)
                                          SizedBox(
                                            width: 72,
                                            child: SliderTheme(
                                              data: SliderTheme.of(context)
                                                  .copyWith(
                                                    trackHeight: 2.0,
                                                    activeTrackColor:
                                                        Colors.white,
                                                    inactiveTrackColor:
                                                        Colors.white24,
                                                    thumbColor: Colors.white,
                                                    thumbShape:
                                                        const RoundSliderThumbShape(
                                                          enabledThumbRadius:
                                                              4.5,
                                                        ),
                                                    overlayShape:
                                                        const RoundSliderOverlayShape(
                                                          overlayRadius: 10,
                                                        ),
                                                  ),
                                              child: Slider(
                                                value: effectiveVolume
                                                    .clamp(0.0, 1.0),
                                                onChanged: (v) {
                                                  if (_state.muted && v > 0) {
                                                    widget.adapter
                                                        .setMuted(false);
                                                  }
                                                  widget.adapter.setVolume(v);
                                                  _scheduleAutoHide();
                                                },
                                              ),
                                            ),
                                          ),
                                        const Spacer(),
                                        if (showEpisodesBtn)
                                          isWideBar
                                              ? Tooltip(
                                                  message: '选集',
                                                  child: InkWell(
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                          6,
                                                        ),
                                                    onTap: widget
                                                        .onOpenEpisodesSheet,
                                                    child: const Padding(
                                                      padding:
                                                          EdgeInsets.symmetric(
                                                            horizontal: 8,
                                                            vertical: 6,
                                                          ),
                                                      child: Row(
                                                        mainAxisSize:
                                                            MainAxisSize.min,
                                                        children: [
                                                          Icon(
                                                            Icons
                                                                .format_list_numbered_rounded,
                                                            size: 16,
                                                            color: Colors.white,
                                                          ),
                                                          SizedBox(width: 4),
                                                          Text(
                                                            '选集',
                                                            style: TextStyle(
                                                              color:
                                                                  Colors.white,
                                                              fontSize: 12,
                                                            ),
                                                          ),
                                                        ],
                                                      ),
                                                    ),
                                                  ),
                                                )
                                              : IconButton(
                                                  visualDensity:
                                                      VisualDensity.compact,
                                                  constraints:
                                                      const BoxConstraints.tightFor(
                                                        width: 32,
                                                        height: 32,
                                                      ),
                                                  padding: EdgeInsets.zero,
                                                  iconSize: 19,
                                                  onPressed: widget
                                                      .onOpenEpisodesSheet,
                                                  icon: const Icon(
                                                    Icons
                                                        .format_list_numbered_rounded,
                                                    color: Colors.white,
                                                  ),
                                                  tooltip: '选集',
                                                ),
                                        if (hasLineSwitch)
                                          PopupMenuButton<String>(
                                            tooltip: '换线',
                                            onSelected: (val) {
                                              if (val.startsWith('pl:')) {
                                                final plId = val.substring(3);
                                                widget.onSelectPlaylist?.call(
                                                  plId,
                                                );
                                                _flashHud('已切换线路');
                                              } else if (val.startsWith(
                                                'st:',
                                              )) {
                                                final idx = int.tryParse(
                                                  val.substring(3),
                                                );
                                                if (idx != null) {
                                                  widget.onSelectStream?.call(
                                                    idx,
                                                  );
                                                  _flashHud('已切换清晰度');
                                                }
                                              }
                                              _scheduleAutoHide();
                                            },
                                            itemBuilder: (_) {
                                              final items =
                                                  <PopupMenuEntry<String>>[];
                                              if (hasPlaylists) {
                                                for (final pl
                                                    in widget.playlists) {
                                                  final plId =
                                                      pl['id']?.toString() ??
                                                      '';
                                                  final label =
                                                      '${pl['label'] ?? plId}';
                                                  final active =
                                                      plId ==
                                                      widget.activePlaylistId;
                                                  items.add(
                                                    PopupMenuItem<String>(
                                                      value: 'pl:$plId',
                                                      child: Text(
                                                        '线路 · $label${active ? " ✓" : ""}',
                                                      ),
                                                    ),
                                                  );
                                                }
                                              }
                                              if (hasPlaylists && hasStreams) {
                                                items.add(
                                                  const PopupMenuDivider(),
                                                );
                                              }
                                              if (hasStreams) {
                                                for (final st
                                                    in widget.streams) {
                                                  final idx =
                                                      (st['index'] as num?)
                                                          ?.toInt() ??
                                                      0;
                                                  final label =
                                                      '${st['label'] ?? "线路 ${idx + 1}"}';
                                                  final active =
                                                      idx ==
                                                      widget
                                                          .selectedStreamIndex;
                                                  items.add(
                                                    PopupMenuItem<String>(
                                                      value: 'st:$idx',
                                                      child: Text(
                                                        '$label${active ? " ✓" : ""}',
                                                      ),
                                                    ),
                                                  );
                                                }
                                              }
                                              return items;
                                            },
                                            child: isWideBar
                                                ? const Padding(
                                                    padding:
                                                        EdgeInsets.symmetric(
                                                          horizontal: 8,
                                                          vertical: 6,
                                                        ),
                                                    child: Row(
                                                      mainAxisSize:
                                                          MainAxisSize.min,
                                                      children: [
                                                        Icon(
                                                          Icons
                                                              .alt_route_rounded,
                                                          size: 16,
                                                          color: Colors.white,
                                                        ),
                                                        SizedBox(width: 4),
                                                        Text(
                                                          '换线',
                                                          style: TextStyle(
                                                            color: Colors.white,
                                                            fontSize: 12,
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                  )
                                                : const SizedBox(
                                                    width: 32,
                                                    height: 32,
                                                    child: Center(
                                                      child: Icon(
                                                        Icons.alt_route_rounded,
                                                        size: 19,
                                                        color: Colors.white,
                                                      ),
                                                    ),
                                                  ),
                                          ),
                                        PopupMenuButton<double>(
                                          tooltip: '倍速',
                                          initialValue: _state.rate,
                                          onSelected: (r) {
                                            widget.adapter.setRate(r);
                                            _flashHud('${r}x');
                                          },
                                          child: Padding(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 4,
                                              vertical: 6,
                                            ),
                                            child: Text(
                                              '${_state.rate}x',
                                              style: const TextStyle(
                                                color: Colors.white,
                                                fontSize: 11.5,
                                              ),
                                            ),
                                          ),
                                          itemBuilder: (_) => const [
                                            PopupMenuItem(
                                              value: 0.75,
                                              child: Text('0.75x'),
                                            ),
                                            PopupMenuItem(
                                              value: 1.0,
                                              child: Text('1.0x'),
                                            ),
                                            PopupMenuItem(
                                              value: 1.25,
                                              child: Text('1.25x'),
                                            ),
                                            PopupMenuItem(
                                              value: 1.5,
                                              child: Text('1.5x'),
                                            ),
                                            PopupMenuItem(
                                              value: 2.0,
                                              child: Text('2.0x'),
                                            ),
                                          ],
                                        ),
                                        if (widget.subtitles.isNotEmpty)
                                          PopupMenuButton<String?>(
                                            tooltip: '字幕',
                                            padding: EdgeInsets.zero,
                                            constraints:
                                                const BoxConstraints.tightFor(
                                                  width: 34,
                                                  height: 34,
                                                ),
                                            iconSize: 20,
                                            icon: const Icon(
                                              Icons.subtitles,
                                              color: Colors.white,
                                            ),
                                            onSelected: (url) {
                                              setState(
                                                () => _selectedSub = url,
                                              );
                                              widget.adapter.selectSubtitle(
                                                url,
                                              );
                                            },
                                            itemBuilder: (_) => [
                                              const PopupMenuItem(
                                                value: null,
                                                child: Text('关闭字幕'),
                                              ),
                                              for (final sub
                                                  in widget.subtitles)
                                                PopupMenuItem(
                                                  value: sub.url,
                                                  child: Text(
                                                    '${sub.label ?? sub.language ?? "字幕"}'
                                                    '${_selectedSub == sub.url ? " ✓" : ""}',
                                                  ),
                                                ),
                                            ],
                                          ),
                                        IconButton(
                                          visualDensity: VisualDensity.compact,
                                          constraints:
                                              const BoxConstraints.tightFor(
                                                width: 34,
                                                height: 34,
                                              ),
                                          padding: EdgeInsets.zero,
                                          iconSize: 20,
                                          onPressed: () => setState(() {
                                            _fit = _fit == VideoFitMode.contain
                                                ? VideoFitMode.cover
                                                : VideoFitMode.contain;
                                          }),
                                          icon: Icon(
                                            _fit == VideoFitMode.contain
                                                ? Icons.aspect_ratio
                                                : Icons.fit_screen,
                                            color: Colors.white,
                                          ),
                                          tooltip: '切换画面比例',
                                        ),
                                        if (widget.tvMode) ...[
                                          const SizedBox(width: 8),
                                          const Flexible(
                                            child: Text(
                                              '按 ↓ 选集/倍速 · ←/→ 快进退',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                color: Colors.white54,
                                                fontSize: 11.5,
                                              ),
                                            ),
                                          ),
                                        ],
                                        if (!widget.tvMode &&
                                            widget.onTogglePortraitFullscreen !=
                                                null)
                                          IconButton(
                                            visualDensity:
                                                VisualDensity.compact,
                                            constraints:
                                                const BoxConstraints.tightFor(
                                                  width: 32,
                                                  height: 32,
                                                ),
                                            padding: EdgeInsets.zero,
                                            iconSize: 19,
                                            onPressed: widget
                                                .onTogglePortraitFullscreen,
                                            icon: Icon(
                                              widget.portraitFullscreen
                                                  ? Icons.close_fullscreen_rounded
                                                  : Icons
                                                        .stay_current_portrait_rounded,
                                              color: Colors.white,
                                            ),
                                            tooltip: widget.portraitFullscreen
                                                ? '退出竖屏全屏'
                                                : '竖屏播放',
                                          ),
                                        if (widget.onToggleFullscreen != null)
                                          IconButton(
                                            visualDensity:
                                                VisualDensity.compact,
                                            constraints:
                                                const BoxConstraints.tightFor(
                                                  width: 32,
                                                  height: 32,
                                                ),
                                            padding: EdgeInsets.zero,
                                            iconSize: 19,
                                            onPressed:
                                                widget.onToggleFullscreen,
                                            icon: Icon(
                                              (widget.fullscreen &&
                                                      !widget
                                                          .portraitFullscreen)
                                                  ? Icons.fullscreen_exit
                                                  : Icons.fullscreen,
                                              color: Colors.white,
                                            ),
                                            tooltip: (widget.fullscreen &&
                                                    !widget.portraitFullscreen)
                                                ? '退出全屏'
                                                : '横屏全屏',
                                          ),
                                      ],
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
            ),
          if (widget.tvMode && _showTvDrawer) _buildTvDrawer(context),
        ],
      ),
      ),
    ),
    );
  }
}
