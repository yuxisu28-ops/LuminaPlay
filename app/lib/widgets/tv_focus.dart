import 'package:dpad/dpad.dart';
import 'package:material_ui/material_ui.dart';

import '../theme/ovp_theme.dart';

/// Logical TV navigation region backed by `dpad`'s [DpadRegion].
/// Remembers the last-focused item when navigating away and back.
class OvpFocusRegion extends StatelessWidget {
  const OvpFocusRegion({
    super.key,
    required this.child,
    this.memoryKey,
    this.enter = DpadEnterBehavior.restore,
    this.horizontalEdge = DpadEdgeBehavior.leave,
    this.verticalEdge = DpadEdgeBehavior.leave,
    this.leftEdge,
    this.rightEdge,
    this.upEdge,
    this.downEdge,
    this.debugLabel,
  });

  final Widget child;
  final String? memoryKey;
  final DpadEnterBehavior enter;
  final DpadEdgeBehavior horizontalEdge;
  final DpadEdgeBehavior verticalEdge;
  final DpadEdgeBehavior? leftEdge;
  final DpadEdgeBehavior? rightEdge;
  final DpadEdgeBehavior? upEdge;
  final DpadEdgeBehavior? downEdge;
  final String? debugLabel;

  @override
  Widget build(BuildContext context) {
    return DpadRegion(
      memoryKey: memoryKey,
      enter: enter,
      horizontalEdge: horizontalEdge,
      verticalEdge: verticalEdge,
      leftEdge: leftEdge,
      rightEdge: rightEdge,
      upEdge: upEdge,
      downEdge: downEdge,
      debugLabel: debugLabel,
      child: child,
    );
  }
}

/// TV/remote-ready focus wrapper built on `dpad`'s [DpadFocusable].
///
/// Renders zero extra chrome when unfocused so mobile touch appearance stays
/// clean, and animates a luminous scale + glowing accent ring when focused by
/// a D-pad, keyboard, or game controller.
class OvpFocusable extends StatelessWidget {
  const OvpFocusable({
    super.key,
    required this.child,
    this.onSelect,
    this.onLongSelect,
    this.onFocusChange,
    this.autofocus = false,
    this.enabled = true,
    this.entry = false,
    this.focusNode,
    this.borderRadius = 12,
    this.focusScale = 1.04,
    this.semanticLabel,
    this.debugLabel,
    this.excludeChildFocus = true,
    this.tapToSelect = true,
  });

  final Widget child;
  final VoidCallback? onSelect;
  final VoidCallback? onLongSelect;
  final ValueChanged<bool>? onFocusChange;
  final bool autofocus;
  final bool enabled;
  final bool entry;
  final FocusNode? focusNode;
  final double borderRadius;
  final double focusScale;
  final String? semanticLabel;
  final String? debugLabel;
  final bool excludeChildFocus;
  final bool tapToSelect;

  @override
  Widget build(BuildContext context) {
    final c = OvpColors.of(context);
    final radius = BorderRadius.circular(borderRadius);
    return DpadFocusable(
      onSelect: onSelect,
      onLongSelect: onLongSelect,
      onFocusChange: onFocusChange,
      autofocus: autofocus,
      enabled: enabled,
      entry: entry,
      focusNode: focusNode,
      semanticLabel: semanticLabel,
      debugLabel: debugLabel,
      excludeChildFocus: excludeChildFocus,
      tapToSelect: tapToSelect && onSelect != null,
      autoScroll: true,
      scrollPadding: 24,
      effects: [
        DpadScaleEffect(
          scale: focusScale,
          pressedScale: 1.0,
          duration: const Duration(milliseconds: 150),
        ),
        DpadGlowEffect(
          color: c.accent,
          blurRadius: 16,
          spreadRadius: 1,
          opacity: 0.45,
          borderRadius: radius,
          duration: const Duration(milliseconds: 150),
        ),
        DpadBorderEffect(
          color: c.accent,
          width: 2.2,
          borderRadius: radius,
          duration: const Duration(milliseconds: 150),
        ),
      ],
      child: child,
    );
  }
}
