import 'dart:async';

import 'package:flutter/material.dart';

import '../state/app_state.dart';
import '../theme/ovp_theme.dart';
import 'tv_focus.dart';

/// Extracts a plain HTTP(S) cover URL string from either a string or a
/// protocol `ImageRef` resource object (`{ url, headers?, transform? }`).
String? extractPlainCoverUrl(Object? coverRef) {
  if (coverRef is String) {
    final trimmed = coverRef.trim();
    return trimmed.isEmpty ? null : trimmed;
  }
  if (coverRef is Map) {
    final raw = coverRef['url']?.toString().trim() ?? '';
    return raw.isEmpty ? null : raw;
  }
  return null;
}

/// Manages batched `assets.prepare` loopback proxy sessions for a widget's
/// lifetime and guarantees deterministic `media.release` cleanup.
class AssetSessionManager {
  AssetSessionManager(this.state);

  static const int _batchSize = 120;

  final OvpAppState state;
  final List<String> _sessionIds = [];
  final Map<String, String> _urlByKey = {};
  int _generation = 0;
  bool _disposed = false;

  String? urlFor(String key) => _urlByKey[key];

  Future<void> prepareForPlugin(
    String pluginId,
    Map<String, Object?> keyToCoverRef, {
    bool clearPrevious = false,
  }) async {
    if (_disposed) return;
    if (clearPrevious) {
      await releaseAll();
    }
    final gen = _generation;

    final entries = <MapEntry<String, Object>>[];
    for (final entry in keyToCoverRef.entries) {
      final ref = entry.value;
      if (ref == null || _urlByKey.containsKey(entry.key)) continue;
      if (ref is String && ref.trim().isEmpty) continue;
      entries.add(MapEntry(entry.key, ref));
    }
    if (entries.isEmpty) return;

    for (var start = 0; start < entries.length; start += _batchSize) {
      if (_disposed || gen != _generation) return;
      final end = (start + _batchSize).clamp(0, entries.length);
      final chunk = entries.sublist(start, end);
      final prepared = await state.prepareAssets(
        pluginId,
        chunk.map((e) => e.value).toList(),
      );
      if (_disposed || gen != _generation) {
        if (prepared.sessionId != null) {
          unawaited(state.releaseMediaSession(prepared.sessionId));
        }
        return;
      }
      if (prepared.sessionId != null && prepared.sessionId!.isNotEmpty) {
        _sessionIds.add(prepared.sessionId!);
      }
      final count = prepared.urls.length < chunk.length
          ? prepared.urls.length
          : chunk.length;
      for (var i = 0; i < count; i++) {
        final url = prepared.urls[i];
        if (url.isNotEmpty) {
          _urlByKey[chunk[i].key] = url;
        }
      }
    }
  }

  Future<void> releaseAll() async {
    _generation++;
    _urlByKey.clear();
    if (_sessionIds.isEmpty) return;
    final stale = List<String>.from(_sessionIds);
    _sessionIds.clear();
    for (final sid in stale) {
      await state.releaseMediaSession(sid);
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _generation++;
    _urlByKey.clear();
    final stale = List<String>.from(_sessionIds);
    _sessionIds.clear();
    for (final sid in stale) {
      unawaited(state.releaseMediaSession(sid));
    }
  }
}

/// Poster image widget backed by a loopback proxy URL with graceful initials
/// fallback when the cover is missing, still loading, or fails to load.
class MediaPosterImage extends StatelessWidget {
  const MediaPosterImage({
    super.key,
    required this.url,
    required this.title,
    this.fit = BoxFit.cover,
    this.cacheWidth,
  });

  final String? url;
  final String title;
  final BoxFit fit;
  final int? cacheWidth;

  @override
  Widget build(BuildContext context) {
    final trimmedUrl = url?.trim();
    if (trimmedUrl == null || trimmedUrl.isEmpty) {
      return _PosterFallback(title: title);
    }
    return Image.network(
      trimmedUrl,
      fit: fit,
      cacheWidth: cacheWidth,
      filterQuality: FilterQuality.low,
      gaplessPlayback: true,
      loadingBuilder: (context, child, progress) {
        if (progress == null) return child;
        return _PosterFallback(title: title);
      },
      errorBuilder: (context, _, _) => _PosterFallback(title: title),
    );
  }
}

/// Elevated streaming poster card with a soft shadow, subtle bottom vignette,
/// frosted badge pill, and padded title/metadata footer below the artwork.
class MediaPosterCard extends StatelessWidget {
  const MediaPosterCard({
    super.key,
    required this.url,
    required this.title,
    this.subtitle,
    this.badge,
    this.watched = false,
    this.progressFraction,
    this.aspectRatio = 2 / 3,
    this.cacheWidth = 360,
    this.onTap,
    this.onLongPress,
    this.trailingAction,
  });

  final String? url;
  final String title;
  final String? subtitle;
  final String? badge;
  final bool watched;
  final double? progressFraction;
  final double aspectRatio;
  final int? cacheWidth;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final Widget? trailingAction;

  @override
  Widget build(BuildContext context) {
    final c = OvpColors.of(context);
    final cardR = c.cardRadius.clamp(10.0, 18.0);
    final pillText = badge?.trim().isNotEmpty == true
        ? badge!.trim()
        : (watched ? '已看' : null);

    final artwork = Stack(
      fit: StackFit.expand,
      children: [
        MediaPosterImage(
          url: url,
          title: title,
          cacheWidth: cacheWidth,
        ),
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          height: 34,
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  Colors.transparent,
                  Colors.black.withAlpha(110),
                ],
              ),
            ),
          ),
        ),
        if (pillText != null)
          Positioned(
            top: 7,
            right: 7,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
              decoration: BoxDecoration(
                color: Colors.black.withAlpha(175),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.white24, width: 0.6),
              ),
              child: Text(
                pillText,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 9.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        if (trailingAction != null)
          Positioned(top: 5, left: 5, child: trailingAction!),
        if (progressFraction != null && progressFraction! > 0)
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: LinearProgressIndicator(
              value: progressFraction!.clamp(0.0, 1.0),
              minHeight: 3.5,
              backgroundColor: Colors.white24,
              valueColor: AlwaysStoppedAnimation<Color>(c.accent),
            ),
          ),
      ],
    );

    return RepaintBoundary(
      child: OvpFocusable(
        onSelect: onTap,
        onLongSelect: onLongPress,
        borderRadius: cardR,
        focusScale: 1.04,
        semanticLabel: title,
        child: DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(cardR),
            boxShadow: ovpSoftShadow(context),
          ),
          child: Material(
            color: c.surface1,
            clipBehavior: Clip.antiAlias,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(cardR),
              side: BorderSide(color: c.border, width: 0.8),
            ),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final hasBoundedHeight = constraints.hasBoundedHeight;
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize:
                      hasBoundedHeight ? MainAxisSize.max : MainAxisSize.min,
                  children: [
                    if (hasBoundedHeight)
                      Expanded(
                        child: SizedBox(width: double.infinity, child: artwork),
                      )
                    else
                      AspectRatio(aspectRatio: aspectRatio, child: artwork),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(9, 8, 9, 9),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              height: 1.25,
                              color: c.textPrimary,
                            ),
                          ),
                          if (subtitle != null &&
                              subtitle!.trim().isNotEmpty) ...[
                            const SizedBox(height: 3),
                            Text(
                              subtitle!.trim(),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 10.5,
                                color: c.textMuted,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

/// Cinema spotlight hero banner used at the top of the catalog page.
class FeaturedHeroCard extends StatelessWidget {
  const FeaturedHeroCard({
    super.key,
    required this.url,
    required this.title,
    this.subtitle,
    this.badge,
    this.sourceLabel,
    this.height = 204,
    this.fullBleed = false,
    this.onTap,
  });

  final String? url;
  final String title;
  final String? subtitle;
  final String? badge;
  final String? sourceLabel;
  final double height;
  final bool fullBleed;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = OvpColors.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final radius = (c.cardRadius + 4).clamp(14.0, 22.0);
    final tagText = badge?.trim().isNotEmpty == true
        ? badge!.trim()
        : (sourceLabel?.trim().isNotEmpty == true
            ? sourceLabel!.trim()
            : '焦点推荐');

    return OvpFocusable(
      onSelect: onTap,
      borderRadius: radius,
      focusScale: 1.02,
      semanticLabel: title,
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(radius),
          boxShadow: ovpSoftShadow(context, strong: true),
        ),
        child: Material(
          color: c.surface1,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(radius),
            side: BorderSide(
              color: Colors.white.withAlpha(isDark ? 28 : 40),
              width: 0.8,
            ),
          ),
          child: SizedBox(
            width: double.infinity,
            height: height,
            child: Stack(
              fit: StackFit.expand,
              children: [
                MediaPosterImage(
                  url: url,
                  title: title,
                  fit: BoxFit.cover,
                  cacheWidth: 720,
                ),
                DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      stops: const [0.0, 0.42, 1.0],
                      colors: [
                        Colors.black.withAlpha(35),
                        Colors.black.withAlpha(90),
                        Colors.black.withAlpha(232),
                      ],
                    ),
                  ),
                ),
                Positioned(
                  top: 12,
                  left: 12,
                  child: Container(
                    constraints: const BoxConstraints(maxWidth: 200),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black.withAlpha(155),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: Colors.white24, width: 0.6),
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
                            boxShadow: [
                              BoxShadow(
                                color: c.accent.withAlpha(180),
                                blurRadius: 6,
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            tagText,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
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
                ),
                Positioned(
                  left: 14,
                  right: 14,
                  bottom: 14,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 18,
                                fontWeight: FontWeight.w700,
                                height: 1.2,
                                letterSpacing: -0.2,
                              ),
                            ),
                            if (subtitle != null &&
                                subtitle!.trim().isNotEmpty) ...[
                              const SizedBox(height: 4),
                              Text(
                                subtitle!.trim(),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white70,
                                  fontSize: 12,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(width: 12),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 7,
                        ),
                        decoration: BoxDecoration(
                          color: c.accent,
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.play_arrow_rounded,
                              size: 16,
                              color: c.onAccent,
                            ),
                            const SizedBox(width: 3),
                            Text(
                              '播放',
                              style: TextStyle(
                                color: c.onAccent,
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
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
        ),
      ),
    );
  }
}

/// 16:9 widescreen cinema "Up Next" card for recent playback history.
class ResumeWatchCard extends StatelessWidget {
  const ResumeWatchCard({
    super.key,
    required this.url,
    required this.title,
    required this.subtitle,
    required this.progress,
    this.onTap,
  });

  final String? url;
  final String title;
  final String subtitle;
  final double progress;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = OvpColors.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    const stillR = 12.0;
    return OvpFocusable(
      onSelect: onTap,
      borderRadius: stillR,
      focusScale: 1.03,
      semanticLabel: title,
      child: SizedBox(
        width: 208,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(stillR),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(stillR),
                    boxShadow: ovpSoftShadow(context),
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(stillR),
                    child: SizedBox(
                      width: 208,
                      height: 114,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          MediaPosterImage(
                            url: url,
                            title: title,
                            fit: BoxFit.cover,
                            cacheWidth: 420,
                          ),
                          const DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                stops: [0.45, 1.0],
                                colors: [
                                  Colors.transparent,
                                  Color(0xAA000000),
                                ],
                              ),
                            ),
                          ),
                          IgnorePointer(
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(stillR),
                                border: Border.all(
                                  color: Colors.white.withAlpha(
                                    isDark ? 22 : 30,
                                  ),
                                  width: 0.6,
                                ),
                              ),
                            ),
                          ),
                          Center(
                            child: Container(
                              width: 34,
                              height: 34,
                              decoration: BoxDecoration(
                                color: Colors.black.withAlpha(135),
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: Colors.white.withAlpha(90),
                                  width: 0.8,
                                ),
                              ),
                              child: const Icon(
                                Icons.play_arrow_rounded,
                                size: 20,
                                color: Colors.white,
                              ),
                            ),
                          ),
                          Positioned(
                            left: 0,
                            right: 0,
                            bottom: 0,
                            child: LinearProgressIndicator(
                              value: progress.clamp(0.0, 1.0),
                              minHeight: 3,
                              backgroundColor: Colors.white24,
                              valueColor:
                                  AlwaysStoppedAnimation<Color>(c.accent),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(2, 7, 2, 0),
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: c.textPrimary,
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(2, 2, 2, 0),
                  child: Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: c.textMuted),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _PosterFallback extends StatelessWidget {
  const _PosterFallback({required this.title});

  final String title;

  String _initials() {
    final clean = title.trim();
    if (clean.isEmpty) return '';
    return clean.runes.take(2).map(String.fromCharCode).join();
  }

  @override
  Widget build(BuildContext context) {
    final c = OvpColors.of(context);
    final initials = _initials();
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [c.surface3, c.surface1],
        ),
      ),
      child: Center(
        child: initials.isNotEmpty
            ? Padding(
                padding: const EdgeInsets.all(8),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    initials,
                    maxLines: 1,
                    style: TextStyle(
                      color: c.textDim,
                      fontSize: 18,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 1.2,
                    ),
                  ),
                ),
              )
            : Icon(
                Icons.movie_outlined,
                color: c.textDim,
                size: 28,
              ),
      ),
    );
  }
}
