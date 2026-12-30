import 'dart:ui' show ImageFilter, lerpDouble;

import 'package:flutter/services.dart';
import 'package:flutter/material.dart';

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
    this.cardRadius = 16,
    this.chipRadius = 12,
    this.auraPrimary = const Color(0xFF38BDF8),
    this.auraSecondary = const Color(0xFF6366F1),
    this.glassFill = const Color(0xB3161A24),
    this.glassBorder = const Color(0x22FFFFFF),
    this.glassHighlight = const Color(0x36FFFFFF),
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
  final Color auraPrimary;
  final Color auraSecondary;
  final Color glassFill;
  final Color glassBorder;
  final Color glassHighlight;

  static const obsidianDark = OvpColors(
    canvas: Color(0xFF08090C),
    surface1: Color(0xFF12141A),
    surface2: Color(0xFF1A1D25),
    surface3: Color(0xFF242834),
    border: Color(0x12FFFFFF),
    accent: Color(0xFFE5B869),
    onAccent: Color(0xFF1A1306),
    accentTint: Color(0x22E5B869),
    textPrimary: Color(0xFFF5F5F7),
    textMuted: Color(0xFF9A9FA8),
    textDim: Color(0xFF636873),
    success: Color(0xFF34D399),
    danger: Color(0xFFF87171),
    cardRadius: 16,
    chipRadius: 12,
    auraPrimary: Color(0xFFE5B869),
    auraSecondary: Color(0xFF2B3040),
    glassFill: Color(0xAD12141A),
    glassBorder: Color(0x18FFFFFF),
    glassHighlight: Color(0x26FFFFFF),
  );

  static const obsidianLight = OvpColors(
    canvas: Color(0xFFF5F4F1),
    surface1: Color(0xFFFFFFFF),
    surface2: Color(0xFFECEAE4),
    surface3: Color(0xFFE1DED6),
    border: Color(0x12000000),
    accent: Color(0xFF9A6B20),
    onAccent: Color(0xFFFFFFFF),
    accentTint: Color(0x1A9A6B20),
    textPrimary: Color(0xFF121316),
    textMuted: Color(0xFF5A5C63),
    textDim: Color(0xFF8C8E96),
    success: Color(0xFF059669),
    danger: Color(0xFFDC2626),
    cardRadius: 16,
    chipRadius: 12,
    auraPrimary: Color(0xFF9A6B20),
    auraSecondary: Color(0xFFE1DED6),
    glassFill: Color(0xD6FFFFFF),
    glassBorder: Color(0x12000000),
    glassHighlight: Color(0xEBFFFFFF),
  );

  static const crimsonDark = OvpColors(
    canvas: Color(0xFF09080A),
    surface1: Color(0xFF131015),
    surface2: Color(0xFF1C1820),
    surface3: Color(0xFF26212B),
    border: Color(0x12FFFFFF),
    accent: Color(0xFFF43F5E),
    onAccent: Color(0xFFFFFFFF),
    accentTint: Color(0x24F43F5E),
    textPrimary: Color(0xFFF6F4F5),
    textMuted: Color(0xFFA29CA0),
    textDim: Color(0xFF6B6569),
    success: Color(0xFF34D399),
    danger: Color(0xFFFB7185),
    cardRadius: 14,
    chipRadius: 12,
    auraPrimary: Color(0xFFF43F5E),
    auraSecondary: Color(0xFF2B222C),
    glassFill: Color(0xAD131015),
    glassBorder: Color(0x18FFFFFF),
    glassHighlight: Color(0x26FFFFFF),
  );

  static const crimsonLight = OvpColors(
    canvas: Color(0xFFF6F3F4),
    surface1: Color(0xFFFFFFFF),
    surface2: Color(0xFFEDE7E9),
    surface3: Color(0xFFE3DCDE),
    border: Color(0x12000000),
    accent: Color(0xFFDC2626),
    onAccent: Color(0xFFFFFFFF),
    accentTint: Color(0x1ADC2626),
    textPrimary: Color(0xFF181416),
    textMuted: Color(0xFF5F565A),
    textDim: Color(0xFF8C8286),
    success: Color(0xFF059669),
    danger: Color(0xFFB91C1C),
    cardRadius: 14,
    chipRadius: 12,
    auraPrimary: Color(0xFFDC2626),
    auraSecondary: Color(0xFFE3DCDE),
    glassFill: Color(0xD6FFFFFF),
    glassBorder: Color(0x12000000),
    glassHighlight: Color(0xEBFFFFFF),
  );

  static const emeraldDark = OvpColors(
    canvas: Color(0xFF080C0B),
    surface1: Color(0xFF101615),
    surface2: Color(0xFF18211F),
    surface3: Color(0xFF212C2A),
    border: Color(0x12FFFFFF),
    accent: Color(0xFF10B981),
    onAccent: Color(0xFF03261B),
    accentTint: Color(0x2410B981),
    textPrimary: Color(0xFFF0F5F3),
    textMuted: Color(0xFF96A5A0),
    textDim: Color(0xFF62726D),
    success: Color(0xFF34D399),
    danger: Color(0xFFF87171),
    cardRadius: 16,
    chipRadius: 12,
    auraPrimary: Color(0xFF10B981),
    auraSecondary: Color(0xFF1F2B28),
    glassFill: Color(0xAD101615),
    glassBorder: Color(0x18FFFFFF),
    glassHighlight: Color(0x26FFFFFF),
  );

  static const emeraldLight = OvpColors(
    canvas: Color(0xFFF1F5F4),
    surface1: Color(0xFFFFFFFF),
    surface2: Color(0xFFE5ECEA),
    surface3: Color(0xFFD9E3E0),
    border: Color(0x12000000),
    accent: Color(0xFF059669),
    onAccent: Color(0xFFFFFFFF),
    accentTint: Color(0x1A059669),
    textPrimary: Color(0xFF131E1B),
    textMuted: Color(0xFF526660),
    textDim: Color(0xFF7E928C),
    success: Color(0xFF047857),
    danger: Color(0xFFDC2626),
    cardRadius: 16,
    chipRadius: 12,
    auraPrimary: Color(0xFF059669),
    auraSecondary: Color(0xFFD9E3E0),
    glassFill: Color(0xD6FFFFFF),
    glassBorder: Color(0x12000000),
    glassHighlight: Color(0xEBFFFFFF),
  );

  static const amberDark = OvpColors(
    canvas: Color(0xFF0C0A08),
    surface1: Color(0xFF161310),
    surface2: Color(0xFF201C18),
    surface3: Color(0xFF2B2520),
    border: Color(0x12FFFFFF),
    accent: Color(0xFFF59E0B),
    onAccent: Color(0xFF261802),
    accentTint: Color(0x24F59E0B),
    textPrimary: Color(0xFFF6F3EF),
    textMuted: Color(0xFFA8A096),
    textDim: Color(0xFF726B62),
    success: Color(0xFF34D399),
    danger: Color(0xFFF87171),
    cardRadius: 16,
    chipRadius: 12,
    auraPrimary: Color(0xFFF59E0B),
    auraSecondary: Color(0xFF2B251F),
    glassFill: Color(0xAD161310),
    glassBorder: Color(0x18FFFFFF),
    glassHighlight: Color(0x26FFFFFF),
  );

  static const amberLight = OvpColors(
    canvas: Color(0xFFF5F3EE),
    surface1: Color(0xFFFFFFFF),
    surface2: Color(0xFFEBE7DF),
    surface3: Color(0xFFE0DBD1),
    border: Color(0x12000000),
    accent: Color(0xFFD97706),
    onAccent: Color(0xFFFFFFFF),
    accentTint: Color(0x1AD97706),
    textPrimary: Color(0xFF1D1914),
    textMuted: Color(0xFF625A4F),
    textDim: Color(0xFF90887C),
    success: Color(0xFF059669),
    danger: Color(0xFFDC2626),
    cardRadius: 16,
    chipRadius: 12,
    auraPrimary: Color(0xFFD97706),
    auraSecondary: Color(0xFFE0DBD1),
    glassFill: Color(0xD6FFFFFF),
    glassBorder: Color(0x12000000),
    glassHighlight: Color(0xEBFFFFFF),
  );

  static const amethystDark = OvpColors(
    canvas: Color(0xFF0A090F),
    surface1: Color(0xFF13111B),
    surface2: Color(0xFF1C1927),
    surface3: Color(0xFF262235),
    border: Color(0x12FFFFFF),
    accent: Color(0xFFA855F7),
    onAccent: Color(0xFFFFFFFF),
    accentTint: Color(0x24A855F7),
    textPrimary: Color(0xFFF5F3F8),
    textMuted: Color(0xFFA19CAE),
    textDim: Color(0xFF6E697A),
    success: Color(0xFF34D399),
    danger: Color(0xFFF87171),
    cardRadius: 18,
    chipRadius: 14,
    auraPrimary: Color(0xFFA855F7),
    auraSecondary: Color(0xFF272236),
    glassFill: Color(0xAD13111B),
    glassBorder: Color(0x18FFFFFF),
    glassHighlight: Color(0x26FFFFFF),
  );

  static const amethystLight = OvpColors(
    canvas: Color(0xFFF3F2F7),
    surface1: Color(0xFFFFFFFF),
    surface2: Color(0xFFE8E6F0),
    surface3: Color(0xFFDCDAE8),
    border: Color(0x12000000),
    accent: Color(0xFF7C3AED),
    onAccent: Color(0xFFFFFFFF),
    accentTint: Color(0x1A7C3AED),
    textPrimary: Color(0xFF181521),
    textMuted: Color(0xFF5D576E),
    textDim: Color(0xFF8A849B),
    success: Color(0xFF059669),
    danger: Color(0xFFDC2626),
    cardRadius: 18,
    chipRadius: 14,
    auraPrimary: Color(0xFF7C3AED),
    auraSecondary: Color(0xFFDCDAE8),
    glassFill: Color(0xD6FFFFFF),
    glassBorder: Color(0x12000000),
    glassHighlight: Color(0xEBFFFFFF),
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
    Color? auraPrimary,
    Color? auraSecondary,
    Color? glassFill,
    Color? glassBorder,
    Color? glassHighlight,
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
      auraPrimary: auraPrimary ?? this.auraPrimary,
      auraSecondary: auraSecondary ?? this.auraSecondary,
      glassFill: glassFill ?? this.glassFill,
      glassBorder: glassBorder ?? this.glassBorder,
      glassHighlight: glassHighlight ?? this.glassHighlight,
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
      auraPrimary: Color.lerp(auraPrimary, other.auraPrimary, t)!,
      auraSecondary: Color.lerp(auraSecondary, other.auraSecondary, t)!,
      glassFill: Color.lerp(glassFill, other.glassFill, t)!,
      glassBorder: Color.lerp(glassBorder, other.glassBorder, t)!,
      glassHighlight: Color.lerp(glassHighlight, other.glassHighlight, t)!,
    );
  }
}

class OvpTheme {
  const OvpTheme._();

  static const List<UiStyleMeta> styles = [
    UiStyleMeta(
      style: UiStyle.obsidian,
      name: '曜石影院',
      tagline: '极黑影院 · 香槟金',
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
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        foregroundColor: c.textPrimary,
        systemOverlayStyle: overlayStyleFor(brightness),
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: TextStyle(
          color: c.textPrimary,
          fontSize: 18,
          fontWeight: FontWeight.w700,
          letterSpacing: -0.3,
        ),
      ),
      cardTheme: CardThemeData(
        elevation: 0,
        color: c.glassFill,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(c.cardRadius),
          side: BorderSide(color: c.glassBorder, width: 0.9),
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
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        hintStyle: TextStyle(color: c.textDim, fontSize: 13.5),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(26),
          borderSide: BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(26),
          borderSide: BorderSide.none,
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(26),
          borderSide: BorderSide(color: c.accent.withAlpha(140), width: 1.1),
        ),
      ),
      tabBarTheme: TabBarThemeData(
        dividerColor: c.glassBorder,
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
          borderRadius: BorderRadius.circular(22),
          side: BorderSide(color: c.glassBorder),
        ),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: c.surface1,
        surfaceTintColor: Colors.transparent,
        showDragHandle: true,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
        ),
      ),
      dividerTheme: DividerThemeData(color: c.glassBorder, thickness: 0.7),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          shape: const StadiumBorder(),
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 11),
          textStyle: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: c.textPrimary,
          side: BorderSide(color: c.glassBorder, width: 0.9),
          shape: const StadiumBorder(),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          textStyle: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
        ),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: SegmentedButton.styleFrom(
          backgroundColor: c.glassFill,
          selectedBackgroundColor: c.accentTint,
          selectedForegroundColor: c.accent,
          foregroundColor: c.textMuted,
          side: BorderSide(color: c.glassBorder),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          visualDensity: VisualDensity.compact,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          textStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
        ),
      ),
      navigationRailTheme: NavigationRailThemeData(
        backgroundColor: Colors.transparent,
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
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: c.glassBorder, width: 0.8),
        ),
      ),
      listTileTheme: ListTileThemeData(
        iconColor: c.textMuted,
        textColor: c.textPrimary,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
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
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: c.glassBorder),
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
        isDark ? (strong ? 132 : 84) : (strong ? 28 : 14),
      ),
      blurRadius: strong ? 28 : 16,
      offset: Offset(0, strong ? 10 : 6),
    ),
  ];
}

/// Bottom scroll clearance so content scrolls cleanly behind the floating mobile dock.
double ovpFloatingNavBottomPadding(
  BuildContext context, {
  required bool isTv,
}) {
  if (isTv || MediaQuery.sizeOf(context).width >= 900) return 24.0;
  return 96.0 + MediaQuery.paddingOf(context).bottom;
}

/// Reusable Lumina Glass surface container.
///
/// Enable [useBlur] only on fixed/floating chrome (nav bars, floating player
/// capsules, modal sheets) — keep it `false` inside scrolling poster grids and
/// TV mode to maintain steady 60/120fps.
class LuminaGlassBox extends StatelessWidget {
  const LuminaGlassBox({
    super.key,
    required this.child,
    this.borderRadius = 18.0,
    this.customBorderRadius,
    this.padding,
    this.margin,
    this.blurSigma = 16.0,
    this.useBlur = false,
    this.tintColor,
    this.borderColor,
    this.borderWidth = 0.8,
    this.shadows,
    this.width,
    this.height,
  });

  final Widget child;
  final double borderRadius;
  final BorderRadius? customBorderRadius;
  final EdgeInsetsGeometry? padding;
  final EdgeInsetsGeometry? margin;
  final double blurSigma;
  final bool useBlur;
  final Color? tintColor;
  final Color? borderColor;
  final double borderWidth;
  final List<BoxShadow>? shadows;
  final double? width;
  final double? height;

  @override
  Widget build(BuildContext context) {
    final c = OvpColors.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final br = customBorderRadius ?? BorderRadius.circular(borderRadius);
    final baseFill = tintColor ?? c.glassFill;
    final topSheen = Color.alphaBlend(
      Colors.white.withAlpha(isDark ? 12 : 48),
      baseFill,
    );
    final inner = DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: br,
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [topSheen, baseFill],
        ),
        border: Border.all(
          color: borderColor ?? c.glassBorder,
          width: borderWidth,
        ),
      ),
      child: padding != null ? Padding(padding: padding!, child: child) : child,
    );

    final clipped = ClipRRect(
      borderRadius: br,
      child: useBlur && blurSigma > 0
          ? BackdropFilter(
              filter: ImageFilter.blur(sigmaX: blurSigma, sigmaY: blurSigma),
              child: inner,
            )
          : inner,
    );

    if (margin == null && shadows == null && width == null && height == null) {
      return clipped;
    }
    return Container(
      width: width,
      height: height,
      margin: margin,
      decoration: BoxDecoration(
        borderRadius: br,
        boxShadow: shadows,
      ),
      child: clipped,
    );
  }
}

/// Paints a deep multi-point cinema aurora gradient behind a screen without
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
    return ColoredBox(
      color: c.canvas,
      child: Stack(
        fit: StackFit.expand,
        children: [
          IgnorePointer(
            child: RepaintBoundary(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: RadialGradient(
                    center: const Alignment(0, -1.2),
                    radius: 1.25,
                    colors: [
                      isDark
                          ? c.auraPrimary.withAlpha(22)
                          : Colors.white.withAlpha(180),
                      Colors.transparent,
                    ],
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

/// Clean editorial cinema section header (Apple TV+ / Infuse style).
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
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      children: [
        Expanded(
          child: Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w800,
              letterSpacing: -0.4,
              color: c.textPrimary,
            ),
          ),
        ),
        if (badge != null && badge!.trim().isNotEmpty) ...[
          const SizedBox(width: 8),
          Text(
            badge!.trim(),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: c.textDim,
            ),
          ),
        ],
        ?trailing,
      ],
    );
  }
}
