import 'dart:async';

/// Video fit modes exposed to the player gesture layer.
enum VideoFitMode { contain, cover }

/// Actual codec/container capabilities reported by the active platform player
/// backend (e.g. media_kit on 5 platforms, AVPlayer on HarmonyOS).
class MediaCapabilitiesReport {
  const MediaCapabilitiesReport({
    required this.codecs,
    required this.formats,
  });

  final List<String> codecs;
  final List<String> formats;

  Map<String, Object?> toJson() => {
    'codecs': codecs,
    'formats': formats,
  };
}

class SubtitleTrackRef {
  const SubtitleTrackRef({
    required this.url,
    required this.format,
    this.language,
    this.label,
    this.isDefault = false,
  });

  final String url;
  final String format;
  final String? language;
  final String? label;
  final bool isDefault;
}

class PlayerStateSnapshot {
  const PlayerStateSnapshot({
    this.playing = false,
    this.buffering = false,
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.bufferedAhead = Duration.zero,
    this.rate = 1.0,
    this.volume = 0.7,
    this.muted = false,
    this.error,
  });

  final bool playing;
  final bool buffering;
  final Duration position;
  final Duration duration;
  final Duration bufferedAhead;
  final double rate;
  final double volume;
  final bool muted;
  final String? error;
}

/// Platform-agnostic video player contract implemented by media_kit (Android,
/// iOS, Windows, macOS, Linux) and native AVPlayer texture adapter (OHOS).
abstract interface class VideoPlayerAdapter {
  PlayerStateSnapshot get currentSnapshot;
  Stream<PlayerStateSnapshot> get stateStream;
  MediaCapabilitiesReport probeCapabilities();

  Future<void> open({
    required String url,
    Duration startPosition = Duration.zero,
    List<SubtitleTrackRef> subtitles = const [],
  });

  Future<void> play();
  Future<void> pause();
  Future<void> seek(Duration position);
  Future<void> setRate(double rate);
  Future<void> setVolume(double volume);
  Future<void> setMuted(bool muted);
  Future<void> selectSubtitle(String? trackUrl);
  Future<void> dispose();
}
