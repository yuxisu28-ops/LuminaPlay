import 'dart:ui' show lerpDouble;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../state/app_state.dart';

@immutable
class UiStyleMeta {
  const UiStyleMeta({
    required this.style,
    required this.name,
    required this.tagline,
  });

  final UiStyle style;
  final String name;
  final String tagline;
}

/// Semantic color & shape tokens exposed via `Theme.of(context).extension<OvpColors>()`.
/// Supports 5 selectable presets across both dark and light modes.
@immutable
class OvpColors extends ThemeExtension<OvpColors> {
  const OvpColors({
    required this.canvas,
    required this.surface1,
    required this.surface2,
    required this.surface3,
    required this.border,
    required this.accent,
    required this.onAccent,
    required this.accentTint,
    required this.textPrimary,
    required this.textMuted,
    required this.textDim,
    required this.success,
    required this.danger,
    this.cardRadius = 12,
    this.chipRadius = 8,
  });

  final Color canvas;
  final Color surface1;
  final Color surface2;
  final Color surface3;
  final Color border;
  final Color accent;
  final Color onAccent;
  final Color accentTint;
  final Color textPrimary;
  final Color textMuted;
  final Color textDim;
  final Color success;
  final Color danger;
  final double cardRadius;
  final double chipRadius;

  static const obsidianDark = OvpColors(
    canvas: Color(0xFF111317),
    surface1: Color(0xFF191C22),
    surface2: Color(0xFF22262F),
    surface3: Color(0xFF2B303B),
    border: Color(0x14FFFFFF),
    accent: Color(0xFF38BDF8),
    onAccent: Color(0xFF042433),
    accentTint: Color(0x2438BDF8),
    textPrimary: Color(0xFFF3F4F6),
    textMuted: Color(0xFF9CA3AF),
    textDim: Color(0xFF6B7280),
    success: Color(0xFF34D399),
    danger: Color(0xFFF87171),
    cardRadius: 12,
    chipRadius: 8,
  );

  static const obsidianLight = OvpColors(
    canvas: Color(0xFFF3F1EB),
    surface1: Color(0xFFFCFBF7),
    surface2: Color(0xFFECEAE2),
    surface3: Color(0xFFE2DFD5),
    border: Color(0x14000000),
    accent: Color(0xFF0B69C7),
    onAccent: Color(0xFFFFFFFF),
    accentTint: Color(0x1C0B69C7),
    textPrimary: Color(0xFF17191C),
    textMuted: Color(0xFF5A606B),
    textDim: Color(0xFF8A909B),
    success: Color(0xFF059669),
    danger: Color(0xFFDC2626),
    cardRadius: 12,
    chipRadius: 8,
  );

  static const crimsonDark = OvpColors(
    canvas: Color(0xFF0D0C0E),
    surface1: Color(0xFF171519),
    surface2: Color(0xFF221F25),
    surface3: Color(0xFF2D2931),
    border: Color(0x16FFFFFF),
    accent: Color(0xFFF43F5E),
    onAccent: Color(0xFFFFFFFF),
    accentTint: Color(0x26F43F5E),
    textPrimary: Color(0xFFF5F3F4),
    textMuted: Color(0xFFA19BA3),
    textDim: Color(0xFF6F6A73),
    success: Color(0xFF34D399),
    danger: Color(0xFFFB7185),
    cardRadius: 8,
    chipRadius: 6,
  );

  static const crimsonLight = OvpColors(
    canvas: Color(0xFFF7F5F5),
    surface1: Color(0xFFFFFFFF),
    surface2: Color(0xFFEFEBEB),
    surface3: Color(0xFFE5DFDF),
    border: Color(0x14000000),
    accent: Color(0xFFDC2626),
    onAccent: Color(0xFFFFFFFF),
    accentTint: Color(0x1ADC2626),
    textPrimary: Color(0xFF181416),
    textMuted: Color(0xFF5E5559),
    textDim: Color(0xFF8F858A),
    success: Color(0xFF059669),
    danger: Color(0xFFB91C1C),
    cardRadius: 8,
    chipRadius: 6,
  );

  static const emeraldDark = OvpColors(
    canvas: Color(0xFF0C1311),
    surface1: Color(0xFF131E1B),
    surface2: Color(0xFF1B2A26),
    surface3: Color(0xFF243732),
    border: Color(0x16FFFFFF),
    accent: Color(0xFF10B981),
    onAccent: Color(0xFF03261B),
    accentTint: Color(0x2610B981),
    textPrimary: Color(0xFFECF5F1),
    textMuted: Color(0xFF93ABA2),
    textDim: Color(0xFF627A71),
    success: Color(0xFF34D399),
    danger: Color(0xFFF87171),
    cardRadius: 12,
    chipRadius: 10,
  );

  static const emeraldLight = OvpColors(
    canvas: Color(0xFFEEF4F1),
    surface1: Color(0xFFF9FCFA),
    surface2: Color(0xFFE2ECE7),
    surface3: Color(0xFFD4E3DC),
    border: Color(0x14000000),
    accent: Color(0xFF059669),
    onAccent: Color(0xFFFFFFFF),
    accentTint: Color(0x1C059669),
    textPrimary: Color(0xFF13201B),
    textMuted: Color(0xFF4F665E),
    textDim: Color(0xFF7D948B),
    success: Color(0xFF047857),
    danger: Color(0xFFDC2626),
    cardRadius: 12,
    chipRadius: 10,
  );

  static const amberDark = OvpColors(
    canvas: Color(0xFF14120F),
    surface1: Color(0xFF1E1B16),
    surface2: Color(0xFF29241D),
    surface3: Color(0xFF352F26),
    border: Color(0x16FFFFFF),
    accent: Color(0xFFF59E0B),
    onAccent: Color(0xFF261802),
    accentTint: Color(0x26F59E0B),
    textPrimary: Color(0xFFF5F1EA),
    textMuted: Color(0xFFA89E90),
    textDim: Color(0xFF786E61),
    success: Color(0xFF34D399),
    danger: Color(0xFFF87171),
    cardRadius: 10,
    chipRadius: 8,
  );

  static const amberLight = OvpColors(
    canvas: Color(0xFFF6F1E7),
    surface1: Color(0xFFFDFBF6),
    surface2: Color(0xFFEDE5D6),
    surface3: Color(0xFFE2D8C5),
    border: Color(0x14000000),
    accent: Color(0xFFD97706),
    onAccent: Color(0xFFFFFFFF),
    accentTint: Color(0x1CD97706),
    textPrimary: Color(0xFF1E1A14),
    textMuted: Color(0xFF645A4C),
    textDim: Color(0xFF948978),
    success: Color(0xFF059669),
    danger: Color(0xFFDC2626),
    cardRadius: 10,
    chipRadius: 8,
  );

  static const amethystDark = OvpColors(
    canvas: Color(0xFF11101A),
    surface1: Color(0xFF1A1826),
    surface2: Color(0xFF242134),
    surface3: Color(0xFF2F2B43),
    border: Color(0x16FFFFFF),
    accent: Color(0xFFA855F7),
    onAccent: Color(0xFFFFFFFF),
    accentTint: Color(0x26A855F7),
    textPrimary: Color(0xFFF3F0FA),
    textMuted: Color(0xFFA099B8),
    textDim: Color(0xFF6E6787),
    success: Color(0xFF34D399),
    danger: Color(0xFFF87171),
    cardRadius: 16,
    chipRadius: 12,
  );

  static const amethystLight = OvpColors(
    canvas: Color(0xFFF3F1F9),
    surface1: Color(0xFFFCFBFD),
    surface2: Color(0xFFE9E4F4),
    surface3: Color(0xFFDDD6EC),
    border: Color(0x14000000),
    accent: Color(0xFF7C3AED),
    onAccent: Color(0xFFFFFFFF),
    accentTint: Color(0x1C7C3AED),
    textPrimary: Color(0xFF191624),
    textMuted: Color(0xFF5D5673),
    textDim: Color(0xFF8C84A3),
    success: Color(0xFF059669),
    danger: Color(0xFFDC2626),
    cardRadius: 16,
    chipRadius: 12,
  );

  static const dark = obsidianDark;
  static const light = obsidianLight;

  static OvpColors forStyle(UiStyle style, Brightness brightness) {
    final isDark = brightness == Brightness.dark;
    return switch (style) {
      UiStyle.obsidian => isDark ? obsidianDark : obsidianLight,
      UiStyle.crimson => isDark ? crimsonDark : crimsonLight,
      UiStyle.emerald => isDark ? emeraldDark : emeraldLight,
      UiStyle.amber => isDark ? amberDark : amberLight,
      UiStyle.amethyst => isDark ? amethystDark : amethystLight,
    };
  }

  static OvpColors of(BuildContext context) {
    final ext = Theme.of(context).extension<OvpColors>();
    if (ext != null) return ext;
    return Theme.of(context).brightness == Brightness.dark ? dark : light;
  }

  @override
  OvpColors copyWith({
    Color? canvas,
    Color? surface1,
    Color? surface2,
    Color? surface3,
    Color? border,
    Color? accent,
    Color? onAccent,
    Color? accentTint,
    Color? textPrimary,
    Color? textMuted,
    Color? textDim,
    Color? success,
    Color? danger,
    double? cardRadius,
    double? chipRadius,
  }) {
    return OvpColors(
      canvas: canvas ?? this.canvas,
      surface1: surface1 ?? this.surface1,
      surface2: surface2 ?? this.surface2,
      surface3: surface3 ?? this.surface3,
      border: border ?? this.border,
      accent: accent ?? this.accent,
      onAccent: onAccent ?? this.onAccent,
      accentTint: accentTint ?? this.accentTint,
      textPrimary: textPrimary ?? this.textPrimary,
      textMuted: textMuted ?? this.textMuted,
      textDim: textDim ?? this.textDim,
      success: success ?? this.success,
      danger: danger ?? this.danger,
      cardRadius: cardRadius ?? this.cardRadius,
      chipRadius: chipRadius ?? this.chipRadius,
    );
  }

  @override
  OvpColors lerp(ThemeExtension<OvpColors>? other, double t) {
    if (other is! OvpColors) return this;
    return OvpColors(
      canvas: Color.lerp(canvas, other.canvas, t)!,
      surface1: Color.lerp(surface1, other.surface1, t)!,
      surface2: Color.lerp(surface2, other.surface2, t)!,
      surface3: Color.lerp(surface3, other.surface3, t)!,
      border: Color.lerp(border, other.border, t)!,
      accent: Color.lerp(accent, other.accent, t)!,
      onAccent: Color.lerp(onAccent, other.onAccent, t)!,
      accentTint: Color.lerp(accentTint, other.accentTint, t)!,
      textPrimary: Color.lerp(textPrimary, other.textPrimary, t)!,
      textMuted: Color.lerp(textMuted, other.textMuted, t)!,
      textDim: Color.lerp(textDim, other.textDim, t)!,
      success: Color.lerp(success, other.success, t)!,
      danger: Color.lerp(danger, other.danger, t)!,
      cardRadius: lerpDouble(cardRadius, other.cardRadius, t)!,
      chipRadius: lerpDouble(chipRadius, other.chipRadius, t)!,
    );
  }
}

class OvpTheme {
  const OvpTheme._();

  static const List<UiStyleMeta> styles = [
    UiStyleMeta(
      style: UiStyle.obsidian,
      name: '曜石影院',
      tagline: '深邃黑曜 · 冰蓝',
    ),
    UiStyleMeta(
      style: UiStyle.crimson,
      name: '绯红剧场',
      tagline: '极黑影院 · 绯红',
    ),
    UiStyleMeta(
      style: UiStyle.emerald,
      name: '极光翡翠',
      tagline: '松影墨绿 · 翡翠',
    ),
    UiStyleMeta(
      style: UiStyle.amber,
      name: '琥珀胶片',
      tagline: '暖咖暗室 · 琥珀',
    ),
    UiStyleMeta(
      style: UiStyle.amethyst,
      name: '紫晶霓虹',
      tagline: '靛蓝夜幕 · 紫晶',
    ),
  ];

  static UiStyleMeta meta(UiStyle style) =>
      styles.firstWhere((m) => m.style == style);

  static ThemeData dark([UiStyle style = UiStyle.obsidian]) =>
      _build(Brightness.dark, OvpColors.forStyle(style, Brightness.dark));

  static SystemUiOverlayStyle overlayStyleFor(Brightness brightness) {
    final isDark = brightness == Brightness.dark;
    return SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
      statusBarBrightness: isDark ? Brightness.dark : Brightness.light,
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarIconBrightness:
          isDark ? Brightness.light : Brightness.dark,
    );
  }

  static ThemeData light([UiStyle style = UiStyle.obsidian]) =>
      _build(Brightness.light, OvpColors.forStyle(style, Brightness.light));

  static ThemeData _build(Brightness brightness, OvpColors c) {
    final scheme = ColorScheme(
      brightness: brightness,
      primary: c.accent,
      onPrimary: c.onAccent,
      primaryContainer: c.accentTint,
      onPrimaryContainer: c.accent,
      secondary: c.accent,
      onSecondary: c.onAccent,
      secondaryContainer: c.surface2,
      onSecondaryContainer: c.textPrimary,
      error: c.danger,
      onError: Colors.white,
      errorContainer: c.danger.withAlpha(36),
      onErrorContainer: c.danger,
      surface: c.canvas,
      onSurface: c.textPrimary,
      onSurfaceVariant: c.textMuted,
      surfaceContainerLowest: c.canvas,
      surfaceContainerLow: c.surface1,
      surfaceContainer: c.surface1,
      surfaceContainerHigh: c.surface2,
      surfaceContainerHighest: c.surface3,
      outline: c.border,
      outlineVariant: c.border,
    );

    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: scheme,
      scaffoldBackgroundColor: c.canvas,
      extensions: [c],
      appBarTheme: AppBarTheme(
        backgroundColor: c.canvas,
        foregroundColor: c.textPrimary,
        systemOverlayStyle: overlayStyleFor(brightness),
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: TextStyle(
          color: c.textPrimary,
          fontSize: 18,
          fontWeight: FontWeight.w600,
          letterSpacing: -0.2,
        ),
      ),
      cardTheme: CardThemeData(
        elevation: 0,
        color: c.surface1,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(c.cardRadius),
          side: BorderSide(color: c.border, width: 0.8),
        ),
      ),
      chipTheme: ChipThemeData(
        showCheckmark: false,
        backgroundColor: c.surface1,
        selectedColor: c.accentTint,
        disabledColor: c.surface1,
        side: WidgetStateBorderSide.resolveWith(
          (states) => BorderSide(
            color: states.contains(WidgetState.selected)
                ? c.accent.withAlpha(140)
                : c.border,
            width: 0.8,
          ),
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        labelPadding: const EdgeInsets.symmetric(horizontal: 2),
        labelStyle: TextStyle(
          color: c.textMuted,
          fontSize: 12.5,
          fontWeight: FontWeight.w500,
        ),
        secondaryLabelStyle: TextStyle(
          color: c.accent,
          fontSize: 12.5,
          fontWeight: FontWeight.w600,
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: c.surface2,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        hintStyle: TextStyle(color: c.textDim, fontSize: 13.5),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: c.border),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: c.border),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: c.accent, width: 1.2),
        ),
      ),
      tabBarTheme: TabBarThemeData(
        dividerColor: c.border,
        dividerHeight: 0.8,
        indicatorColor: c.accent,
        indicatorSize: TabBarIndicatorSize.label,
        labelColor: c.textPrimary,
        unselectedLabelColor: c.textMuted,
        labelStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
        unselectedLabelStyle: const TextStyle(
          fontSize: 14,
          fontWeight: FontWeight.w500,
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: c.surface1,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: c.border),
        ),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: c.surface1,
        surfaceTintColor: Colors.transparent,
        showDragHandle: true,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
        ),
      ),
      dividerTheme: DividerThemeData(color: c.border, thickness: 0.7),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: c.textPrimary,
          side: BorderSide(color: c.border, width: 1),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
        ),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: SegmentedButton.styleFrom(
          backgroundColor: c.surface2,
          selectedBackgroundColor: c.accentTint,
          selectedForegroundColor: c.accent,
          foregroundColor: c.textMuted,
          side: BorderSide(color: c.border),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
          visualDensity: VisualDensity.compact,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
          textStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
        ),
      ),
      navigationRailTheme: NavigationRailThemeData(
        backgroundColor: c.canvas,
        indicatorColor: c.accentTint,
        selectedIconTheme: IconThemeData(color: c.accent),
        unselectedIconTheme: IconThemeData(color: c.textMuted),
        selectedLabelTextStyle: TextStyle(
          color: c.accent,
          fontWeight: FontWeight.w600,
          fontSize: 12,
        ),
        unselectedLabelTextStyle: TextStyle(
          color: c.textMuted,
          fontSize: 12,
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: c.surface3,
        contentTextStyle: TextStyle(color: c.textPrimary, fontSize: 13),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
      listTileTheme: ListTileThemeData(
        iconColor: c.textMuted,
        textColor: c.textPrimary,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
      expansionTileTheme: ExpansionTileThemeData(
        iconColor: c.textMuted,
        collapsedIconColor: c.textMuted,
        shape: const Border(),
        collapsedShape: const Border(),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: c.surface2,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: c.border),
        ),
      ),
    );
  }
}

/// Returns soft ambient elevation shadows tuned for both dark and light modes.
List<BoxShadow> ovpSoftShadow(BuildContext context, {bool strong = false}) {
  final isDark = Theme.of(context).brightness == Brightness.dark;
  return [
    BoxShadow(
      color: Colors.black.withAlpha(
        isDark ? (strong ? 110 : 72) : (strong ? 26 : 14),
      ),
      blurRadius: strong ? 22 : 14,
      offset: Offset(0, strong ? 8 : 5),
    ),
  ];
}

/// Paints a soft luminous ambient glow over the top 220px of a screen without
/// reducing text contrast.
class LuminousAuraBackdrop extends StatelessWidget {
  const LuminousAuraBackdrop({
    super.key,
    required this.child,
    this.safeTop = false,
  });

  final Widget child;
  final bool safeTop;

  @override
  Widget build(BuildContext context) {
    final c = OvpColors.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final topInset = safeTop ? MediaQuery.paddingOf(context).top : 0.0;
    return ColoredBox(
      color: c.canvas,
      child: Stack(
        fit: StackFit.expand,
        children: [
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            height: 220 + topInset,
            child: IgnorePointer(
              child: RepaintBoundary(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: RadialGradient(
                      center: const Alignment(0, -1.05),
                      radius: 1.35,
                      colors: [
                        c.accent.withAlpha(isDark ? 34 : 22),
                        Colors.transparent,
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (safeTop)
            SafeArea(
              top: true,
              bottom: false,
              left: false,
              right: false,
              child: child,
            )
          else
            child,
        ],
      ),
    );
  }
}

/// Consistent section header with a slim vertical accent bar and optional pill.
class LuminousSectionHeader extends StatelessWidget {
  const LuminousSectionHeader({
    super.key,
    required this.title,
    this.badge,
    this.trailing,
  });

  final String title;
  final String? badge;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final c = OvpColors.of(context);
    return Row(
      children: [
        Container(
          width: 3.5,
          height: 15,
          decoration: BoxDecoration(
            color: c.accent,
            borderRadius: BorderRadius.circular(2),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.2,
              color: c.textPrimary,
            ),
          ),
        ),
        if (badge != null && badge!.trim().isNotEmpty) ...[
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
            decoration: BoxDecoration(
              color: c.surface2,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(
              badge!.trim(),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w500,
                color: c.textMuted,
              ),
            ),
          ),
        ],
        ?trailing,
      ],
    );
  }
}
