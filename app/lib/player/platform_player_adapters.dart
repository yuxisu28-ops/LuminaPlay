import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import 'video_player_adapter.dart';

/// Creates the right [VideoPlayerAdapter] for the current platform:
/// - HarmonyOS (OHOS): native ArkTS AVPlayer texture adapter over platform channels
/// - Android / iOS / Windows / macOS / Linux: `media_kit` (libmpv) adapter
VideoPlayerAdapter createPlatformVideoPlayerAdapter() {
  if (Platform.operatingSystem == 'ohos') {
    return OhosAvPlayerAdapter();
  }
  return MediaKitVideoPlayerAdapter();
}

/// `media_kit` (libmpv) implementation covering Android, iOS, Windows, macOS, and Linux.
class MediaKitVideoPlayerAdapter implements VideoPlayerAdapter {
  MediaKitVideoPlayerAdapter() {
    _player = Player(
      configuration: const PlayerConfiguration(
        bufferSize: 32 * 1024 * 1024,
      ),
    );
    _initFuture = _initPlayerAndController();
    _bindStreams();
  }

  late final Player _player;
  VideoController? _controller;
  Future<void>? _initFuture;
  bool _usingMediacodecEmbed = false;
  bool _voFallbackAttempted = false;
  final _stateCtrl = StreamController<PlayerStateSnapshot>.broadcast();
  final List<StreamSubscription<Object?>> _subs = [];
  PlayerStateSnapshot _snapshot = const PlayerStateSnapshot();
  List<SubtitleTrackRef> _subtitles = const [];
  String? _activeSubtitleUrl;
  double _preMuteVolume = 0.7;
  Duration _lastEmittedPosition = Duration.zero;
  Duration _lastEmittedBuffer = Duration.zero;
  bool _disposed = false;

  /// Preferred desktop libmpv decoding strategy (`'auto' | 'software' | 'hardware'`).
  static String preferredHwdecMode = 'auto';

  /// Resolves the safest `hwdec` value for desktop `libmpv` video output.
  ///
  /// On Windows/Linux, `media_kit_video` renders via a double-buffered mutex-locked
  /// ANGLE/EGL surface (`enableHardwareAcceleration: true`). Using `auto-copy`
  /// avoids zero-copy `AVHWDeviceContext` / surface-interop flicker while keeping
  /// hardware acceleration when supported; `software` (`hwdec=no`) decodes on CPU
  /// and still presents cleanly on the GPU surface without using `MPV_RENDER_API_TYPE_SW`.
  static String? resolveDesktopHwdec({
    required String os,
    String mode = 'auto',
  }) {
    if (os != 'windows' && os != 'macos' && os != 'linux') return null;
    if (mode == 'software') return 'no';
    if (mode == 'hardware') return 'auto';
    if (os == 'windows' || os == 'linux') return 'auto-copy';
    return 'auto-safe';
  }

  Future<void> _initPlayerAndController() async {
    final platform = _player.platform;
    if (platform is NativePlayer) {
      try {
        await platform.setProperty('demuxer-lavf-o', 'allowed_extensions=ALL');
        await platform.setProperty('network-timeout', '20');
        await platform.setProperty('hls-bitrate', 'max');
        if (Platform.isMacOS || Platform.isWindows || Platform.isLinux) {
          if (Platform.isMacOS) {
            await platform.setProperty('framedrop', 'vo');
          }
          await platform.setProperty('vd-lavc-threads', '0');
          await platform.setProperty('cache', 'yes');
          await platform.setProperty('demuxer-max-bytes', '33554432');
          await platform.setProperty('demuxer-max-back-bytes', '16777216');
        }
      } catch (err) {
        debugPrint('[media_kit config] $err');
      }
    }

    var config = VideoControllerConfiguration(
      enableHardwareAcceleration: true,
      hwdec: resolveDesktopHwdec(
        os: Platform.operatingSystem,
        mode: preferredHwdecMode,
      ),
    );
    if (Platform.isAndroid) {
      bool isEmulator = false;
      try {
        isEmulator = await const MethodChannel(
              'com.alexmercerind/media_kit_video',
            ).invokeMethod<bool>('Utils.IsEmulator') ??
            false;
      } catch (_) {}
      if (isEmulator) {
        _usingMediacodecEmbed = true;
        config = const VideoControllerConfiguration(
          vo: 'mediacodec_embed',
          hwdec: 'mediacodec',
          enableHardwareAcceleration: true,
        );
      }
    }

    if (_disposed) return;
    _controller = VideoController(_player, configuration: config);
    try {
      await _controller!.platform.future.timeout(const Duration(seconds: 5));
    } catch (err) {
      debugPrint('[media_kit controller init] $err');
    }
  }

  Future<void> _fallbackToMediacodecEmbed() async {
    final platform = _player.platform;
    if (platform is NativePlayer) {
      try {
        await platform.setProperty('hwdec', 'mediacodec');
        await platform.setProperty('vo', 'mediacodec_embed');
        await platform.setProperty('vid', 'auto');
      } catch (err) {
        debugPrint('[media_kit fallback] $err');
      }
    }
  }

  VideoController? get videoController => _controller;

  void _emit(PlayerStateSnapshot next) {
    if (_disposed) return;
    _snapshot = next;
    _stateCtrl.add(next);
  }

  /// Filters non-fatal mpv warnings (such as missing audio output on iOS
  /// Simulator where upstream `media_kit_libs_ios_video` builds `Mpv.framework`
  /// with `-Daudiounit=disabled`, or harmless `hwdec=auto-safe` probe/fallback
  /// errors like `Failed to allocate AVHWDeviceContext.`) so they do not mask
  /// active video playback.
  static bool isNonFatalMediaKitError(String err) {
    final lower = err.toLowerCase();
    if (lower.contains('could not open/initialize audio device') ||
        lower.contains('failed to initialize an audio output') ||
        lower.contains('audio: no audio') ||
        lower.contains('avhwdevicecontext') ||
        lower.contains('falling back to software') ||
        lower.contains('cannot load libcuda')) {
      return true;
    }
    final isHwdecTopic =
        lower.contains('hardware decoding') ||
        lower.contains('hwdec') ||
        lower.contains('d3d11va') ||
        lower.contains('dxva2') ||
        lower.contains('videotoolbox') ||
        lower.contains('vaapi') ||
        lower.contains('nvdec');
    final isProbeFailure =
        lower.contains('fail') ||
        lower.contains('unable') ||
        lower.contains('unsupported') ||
        lower.contains('cannot') ||
        lower.contains('could not');
    return isHwdecTopic && isProbeFailure;
  }

  void _bindStreams() {
    _subs.add(
      _player.stream.playing.listen((playing) {
        _emit(
          playing
              ? _copy(playing: true, clearError: true)
              : _copy(playing: false),
        );
      }),
    );
    _subs.add(
      _player.stream.error.listen((err) {
        debugPrint('[media_kit error] $err');
        if (isNonFatalMediaKitError(err)) return;
        _emit(_copy(error: err, buffering: false));
      }),
    );
    if (Platform.isAndroid || kDebugMode) {
      _subs.add(
        _player.stream.log.listen((log) {
          if (log.level == 'error' ||
              log.level == 'fatal' ||
              log.level == 'warn') {
            debugPrint('[mpv ${log.level}] ${log.prefix}: ${log.text}');
          }
          if (Platform.isAndroid &&
              !_usingMediacodecEmbed &&
              !_voFallbackAttempted &&
              log.prefix.startsWith('vo/gpu') &&
              log.text.contains('Could not create EGL context')) {
            _voFallbackAttempted = true;
            _usingMediacodecEmbed = true;
            _fallbackToMediacodecEmbed();
          }
        }),
      );
    }
    _subs.add(
      _player.stream.buffering.listen((buffering) {
        _emit(_copy(buffering: buffering));
      }),
    );
    _subs.add(
      _player.stream.position.listen((position) {
        final nearEnd = _snapshot.duration > Duration.zero &&
            position >= _snapshot.duration - const Duration(milliseconds: 400);
        if (!nearEnd &&
            position != Duration.zero &&
            (position - _lastEmittedPosition).abs() <
                const Duration(milliseconds: 250)) {
          return;
        }
        final shouldClearError =
            _snapshot.error != null &&
            _snapshot.playing &&
            position > _lastEmittedPosition;
        _lastEmittedPosition = position;
        _emit(
          shouldClearError
              ? _copy(position: position, clearError: true)
              : _copy(position: position),
        );
      }),
    );
    _subs.add(
      _player.stream.duration.listen((duration) {
        _emit(_copy(duration: duration));
      }),
    );
    _subs.add(
      _player.stream.buffer.listen((bufferEnd) {
        final ahead = bufferEnd - _snapshot.position;
        final clamped = ahead.isNegative ? Duration.zero : ahead;
        if ((clamped - _lastEmittedBuffer).abs() <
            const Duration(milliseconds: 500)) {
          return;
        }
        _lastEmittedBuffer = clamped;
        _emit(_copy(bufferedAhead: clamped));
      }),
    );
    _subs.add(
      _player.stream.rate.listen((rate) {
        _emit(_copy(rate: rate));
      }),
    );
    _subs.add(
      _player.stream.volume.listen((vol) {
        final nextVol = (vol / 100.0).clamp(0.0, 1.0);
        if (nextVol > 0.0) {
          _preMuteVolume = nextVol;
        }
        _emit(_copy(volume: nextVol, muted: nextVol == 0.0));
      }),
    );
  }

  PlayerStateSnapshot _copy({
    bool? playing,
    bool? buffering,
    Duration? position,
    Duration? duration,
    Duration? bufferedAhead,
    double? rate,
    double? volume,
    bool? muted,
    String? error,
    bool clearError = false,
  }) {
    return PlayerStateSnapshot(
      playing: playing ?? _snapshot.playing,
      buffering: buffering ?? _snapshot.buffering,
      position: position ?? _snapshot.position,
      duration: duration ?? _snapshot.duration,
      bufferedAhead: bufferedAhead ?? _snapshot.bufferedAhead,
      rate: rate ?? _snapshot.rate,
      volume: volume ?? _snapshot.volume,
      muted: muted ?? _snapshot.muted,
      error: clearError ? null : (error ?? _snapshot.error),
    );
  }

  @override
  PlayerStateSnapshot get currentSnapshot => _snapshot;

  @override
  Stream<PlayerStateSnapshot> get stateStream => _stateCtrl.stream;

  @override
  MediaCapabilitiesReport probeCapabilities() {
    return const MediaCapabilitiesReport(
      codecs: ['h264', 'hevc', 'av1'],
      formats: ['hls', 'progressive'],
    );
  }

  @override
  Future<void> open({
    required String url,
    Duration startPosition = Duration.zero,
    List<SubtitleTrackRef> subtitles = const [],
  }) async {
    _subtitles = subtitles;
    _activeSubtitleUrl = null;
    _lastEmittedPosition = Duration.zero;
    _lastEmittedBuffer = Duration.zero;
    _emit(_copy(buffering: true, clearError: true));
    await _initFuture;
    await _player.open(
      Media(url, start: startPosition > Duration.zero ? startPosition : null),
      play: true,
    );
    final def = subtitles.where((s) => s.isDefault).firstOrNull;
    if (def != null) {
      await selectSubtitle(def.url);
    }
  }

  @override
  Future<void> play() => _player.play();

  @override
  Future<void> pause() => _player.pause();

  @override
  Future<void> seek(Duration position) {
    _lastEmittedPosition = position;
    _lastEmittedBuffer = Duration.zero;
    return _player.seek(position);
  }

  @override
  Future<void> setRate(double rate) => _player.setRate(rate);

  @override
  Future<void> setVolume(double volume) async {
    final clamped = volume.clamp(0.0, 1.0);
    if (clamped > 0.0) {
      _preMuteVolume = clamped;
    }
    await _player.setVolume(clamped * 100.0);
    _emit(_copy(volume: clamped, muted: clamped == 0.0));
  }

  @override
  Future<void> setMuted(bool muted) async {
    if (muted) {
      if (_snapshot.volume > 0.0) {
        _preMuteVolume = _snapshot.volume;
      }
      await _player.setVolume(0.0);
      _emit(_copy(muted: true, volume: 0.0));
    } else {
      final restored = _preMuteVolume > 0.0 ? _preMuteVolume : 0.7;
      await _player.setVolume(restored * 100.0);
      _emit(_copy(muted: false, volume: restored));
    }
  }

  @override
  Future<void> selectSubtitle(String? trackUrl) async {
    _activeSubtitleUrl = trackUrl;
    if (trackUrl == null || trackUrl.isEmpty) {
      await _player.setSubtitleTrack(SubtitleTrack.no());
      return;
    }
    final match = _subtitles.where((s) => s.url == trackUrl).firstOrNull;
    await _player.setSubtitleTrack(
      SubtitleTrack.uri(
        trackUrl,
        title: match?.label ?? match?.language,
        language: match?.language,
      ),
    );
  }

  String? get activeSubtitleUrl => _activeSubtitleUrl;

  Widget buildVideoSurface({BoxFit fit = BoxFit.contain}) {
    final ctrl = _controller;
    if (ctrl == null) {
      return const ColoredBox(color: Colors.black);
    }
    return Video(
      controller: ctrl,
      fit: fit,
      filterQuality: FilterQuality.low,
      controls: NoVideoControls,
    );
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    await _player.dispose();
    await _stateCtrl.close();
  }
}

/// HarmonyOS (OpenHarmony) adapter delegating to ArkTS `@ohos.multimedia.media`
/// AVPlayer backed by Flutter's `TextureRegistry`.
class OhosAvPlayerAdapter implements VideoPlayerAdapter {
  static const _methodChannel = MethodChannel('dev.ovp/avplayer');
  static const _eventChannel = EventChannel('dev.ovp/avplayer/events');
  static Stream<Object?>? _sharedEventStream;
  static int _nextPlayerId = 1;

  static Stream<Object?> _eventStream() {
    return _sharedEventStream ??= _eventChannel.receiveBroadcastStream();
  }

  final int _playerId = _nextPlayerId++;
  final _stateCtrl = StreamController<PlayerStateSnapshot>.broadcast();
  final ValueNotifier<({int? textureId, int width, int height})>
  _surfaceNotifier = ValueNotifier((textureId: null, width: 16, height: 9));
  StreamSubscription<Object?>? _eventSub;
  PlayerStateSnapshot _snapshot = const PlayerStateSnapshot();
  bool _disposed = false;

  int? get textureId => _surfaceNotifier.value.textureId;

  int get playerId => _playerId;

  Future<void> _ensureEvents() async {
    if (_eventSub != null) return;
    _eventSub = _eventStream().listen((event) {
      if (_disposed || event is! Map) return;
      final evPlayerId = (event['playerId'] as num?)?.toInt();
      if (evPlayerId != _playerId) return;
      final videoWidth = (event['videoWidth'] as num?)?.toInt() ?? 0;
      final videoHeight = (event['videoHeight'] as num?)?.toInt() ?? 0;
      if (videoWidth > 0 && videoHeight > 0) {
        final cur = _surfaceNotifier.value;
        if (cur.width != videoWidth || cur.height != videoHeight) {
          _surfaceNotifier.value = (
            textureId: cur.textureId,
            width: videoWidth,
            height: videoHeight,
          );
        }
      }
      _snapshot = PlayerStateSnapshot(
        playing: event['playing'] == true,
        buffering: event['buffering'] == true,
        position: Duration(
          milliseconds: (event['positionMs'] as num? ?? 0).toInt(),
        ),
        duration: Duration(
          milliseconds: (event['durationMs'] as num? ?? 0).toInt(),
        ),
        bufferedAhead: Duration(
          milliseconds: (event['bufferedAheadMs'] as num? ?? 0).toInt(),
        ),
        rate: (event['rate'] as num? ?? 1.0).toDouble(),
        volume: (event['volume'] as num? ?? 0.7).toDouble(),
        muted: event['muted'] == true,
        error: event['error']?.toString(),
      );
      if (!_disposed && !_stateCtrl.isClosed) {
        _stateCtrl.add(_snapshot);
      }
    }, onError: (_) {});
  }

  @override
  PlayerStateSnapshot get currentSnapshot => _snapshot;

  @override
  Stream<PlayerStateSnapshot> get stateStream => _stateCtrl.stream;

  @override
  MediaCapabilitiesReport probeCapabilities() {
    return const MediaCapabilitiesReport(
      codecs: ['h264', 'hevc'],
      formats: ['hls', 'progressive'],
    );
  }

  @override
  Future<void> open({
    required String url,
    Duration startPosition = Duration.zero,
    List<SubtitleTrackRef> subtitles = const [],
  }) async {
    _snapshot = PlayerStateSnapshot(
      playing: false,
      buffering: true,
      position: startPosition,
      duration: _snapshot.duration,
      rate: _snapshot.rate,
      volume: _snapshot.volume,
      muted: _snapshot.muted,
    );
    if (!_disposed && !_stateCtrl.isClosed) {
      _stateCtrl.add(_snapshot);
    }
    await _ensureEvents();
    final res = await _methodChannel.invokeMethod<int>('open', {
      'playerId': _playerId,
      'url': url,
      'startPositionMs': startPosition.inMilliseconds,
      'subtitles': subtitles
          .map((s) => {'url': s.url, 'label': s.label, 'language': s.language})
          .toList(),
    });
    if (!_disposed && res != null) {
      final cur = _surfaceNotifier.value;
      _surfaceNotifier.value = (
        textureId: res,
        width: cur.width,
        height: cur.height,
      );
    }
    final def = subtitles.where((s) => s.isDefault).firstOrNull;
    if (!_disposed && def != null) {
      await selectSubtitle(def.url);
    }
  }

  @override
  Future<void> play() =>
      _methodChannel.invokeMethod<void>('play', {'playerId': _playerId});

  @override
  Future<void> pause() =>
      _methodChannel.invokeMethod<void>('pause', {'playerId': _playerId});

  @override
  Future<void> seek(Duration position) => _methodChannel.invokeMethod<void>(
    'seek',
    {'playerId': _playerId, 'positionMs': position.inMilliseconds},
  );

  @override
  Future<void> setRate(double rate) => _methodChannel.invokeMethod<void>(
    'setRate',
    {'playerId': _playerId, 'rate': rate},
  );

  @override
  Future<void> setVolume(double volume) => _methodChannel.invokeMethod<void>(
    'setVolume',
    {'playerId': _playerId, 'volume': volume.clamp(0.0, 1.0)},
  );

  @override
  Future<void> setMuted(bool muted) => _methodChannel.invokeMethod<void>(
    'setMuted',
    {'playerId': _playerId, 'muted': muted},
  );

  @override
  Future<void> selectSubtitle(String? trackUrl) => _methodChannel
      .invokeMethod<void>('selectSubtitle', {
        'playerId': _playerId,
        'url': trackUrl,
      });

  Widget buildVideoSurface({BoxFit fit = BoxFit.contain}) {
    return ValueListenableBuilder<({int? textureId, int width, int height})>(
      valueListenable: _surfaceNotifier,
      builder: (context, surface, _) {
        final tid = surface.textureId;
        if (tid == null) {
          return const ColoredBox(color: Colors.black);
        }
        return SizedBox.expand(
          child: FittedBox(
            fit: fit,
            clipBehavior: Clip.hardEdge,
            child: SizedBox(
              width: surface.width.toDouble(),
              height: surface.height.toDouble(),
              child: Texture(textureId: tid),
            ),
          ),
        );
      },
    );
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _eventSub?.cancel();
    _eventSub = null;
    try {
      await _methodChannel.invokeMethod<void>('dispose', {
        'playerId': _playerId,
      });
    } catch (_) {}
    _surfaceNotifier.dispose();
    await _stateCtrl.close();
  }
}

/// Pure helper widget rendering whichever [VideoPlayerAdapter] is active.
Widget buildAdapterVideoWidget(
  VideoPlayerAdapter adapter, {
  BoxFit fit = BoxFit.contain,
}) {
  if (adapter is MediaKitVideoPlayerAdapter) {
    return adapter.buildVideoSurface(fit: fit);
  }
  if (adapter is OhosAvPlayerAdapter) {
    return adapter.buildVideoSurface(fit: fit);
  }
  return const ColoredBox(
    color: Colors.black,
    child: Center(
      child: Icon(Icons.play_circle_outline, size: 56, color: Colors.white54),
    ),
  );
}
