import 'dart:async' show unawaited;
import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme.dart';
import 'desktop_layout.dart';

/// Shared timing and easing tokens for MewHub's micro-interactions and transitions.
class MewMotion {
  const MewMotion._();

  static const Duration instant = Duration(milliseconds: 110);
  static const Duration fast = Duration(milliseconds: 180);
  static const Duration standard = Duration(milliseconds: 280);
  static const Duration emphasized = Duration(milliseconds: 380);
  static const Duration slow = Duration(milliseconds: 520);

  /// Snappy start, feather-soft landing — primary curve for panels, lists, and progress.
  static const Curve decelerate = Cubic(0.22, 1.0, 0.36, 1.0);

  /// Material-emphasized ease for layout morphs and surface transitions.
  static const Curve standardCurve = Cubic(0.2, 0.0, 0.0, 1.0);

  /// Subtle tactile spring for press releases, popovers, and status badges.
  static const Curve spring = Cubic(0.34, 1.32, 0.64, 1.0);

  /// Crisp acceleration curve for exits and dismissals.
  static const Curve exit = Cubic(0.4, 0.0, 1.0, 1.0);

  static bool reduceMotion(BuildContext context) => MediaQuery.disableAnimationsOf(context);

  static Duration duration(BuildContext context, Duration base) => reduceMotion(context) ? Duration.zero : base;
}

/// Smooth dark-mode-safe route transition with gentle slide and fade.
class MewPageRoute<T> extends PageRouteBuilder<T> {
  MewPageRoute({
    required WidgetBuilder builder,
    super.settings,
    Duration duration = MewMotion.emphasized,
    bool slideFromBottom = false,
  }) : super(
         transitionDuration: duration,
         reverseTransitionDuration: MewMotion.standard,
         pageBuilder: (context, animation, secondaryAnimation) => builder(context),
         transitionsBuilder: (context, animation, secondaryAnimation, child) {
           if (MewMotion.reduceMotion(context)) return child;
           final beginOffset = slideFromBottom ? const Offset(0, 0.06) : const Offset(0.05, 0);
           final opacity = animation.drive(
             Tween<double>(
               begin: 0.0,
               end: 1.0,
             ).chain(CurveTween(curve: const Interval(0.0, 0.72, curve: Curves.easeOut))),
           );
           final position = animation.drive(
             Tween<Offset>(begin: beginOffset, end: Offset.zero).chain(CurveTween(curve: MewMotion.decelerate)),
           );
           return FadeTransition(
             opacity: opacity,
             child: SlideTransition(position: position, child: child),
           );
         },
       );
}

/// Shrinks slightly while pressed, springs back on release.
class Pressable extends StatefulWidget {
  const Pressable({
    super.key,
    required this.child,
    this.onTap,
    this.onLongPress,
    this.scale = 0.96,
    this.haptic = true,
    this.pressedOpacity = 1.0,
  });
  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final double scale;
  final bool haptic;
  final double pressedOpacity;

  @override
  State<Pressable> createState() => _PressableState();
}

class _PressableState extends State<Pressable> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: MewMotion.instant,
    reverseDuration: const Duration(milliseconds: 240),
  );

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  void _pressDown(bool reduce) {
    if (!reduce) _c.forward();
  }

  void _pressUp(bool reduce) {
    if (!reduce) {
      _c.reverse();
    } else if (_c.value != 0) {
      _c.value = 0;
    }
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null || widget.onLongPress != null;
    final reduce = MewMotion.reduceMotion(context);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: enabled ? (_) => _pressDown(reduce) : null,
      onTapUp: enabled ? (_) => _pressUp(reduce) : null,
      onTapCancel: enabled ? () => _pressUp(reduce) : null,
      onTap: widget.onTap == null
          ? null
          : () {
              if (widget.haptic) HapticFeedback.selectionClick();
              widget.onTap!();
            },
      onLongPress: widget.onLongPress == null
          ? null
          : () {
              HapticFeedback.mediumImpact();
              widget.onLongPress!();
            },
      child: reduce
          ? widget.child
          : AnimatedBuilder(
              animation: _c,
              builder: (context, child) {
                final t = _c.status == AnimationStatus.reverse
                    ? MewMotion.decelerate.transform(_c.value)
                    : Curves.easeOutCubic.transform(_c.value);
                final s = 1 - (1 - widget.scale) * t;
                final scaled = Transform.scale(scale: s, child: child);
                if (widget.pressedOpacity >= 0.999) return scaled;
                return Opacity(opacity: lerpDouble(1.0, widget.pressedOpacity, t)!, child: scaled);
              },
              child: widget.child,
            ),
    );
  }
}

/// Tactile micro-scale + gentle opacity feedback for cards, header buttons, and list items.
class MewPressScale extends StatelessWidget {
  const MewPressScale({
    super.key,
    required this.child,
    this.onTap,
    this.onLongPress,
    this.scale = 0.97,
    this.pressedOpacity = 0.92,
    this.haptic = true,
    this.enabled = true,
  });

  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final double scale;
  final double pressedOpacity;
  final bool haptic;
  final bool enabled;

  @override
  Widget build(BuildContext context) => Pressable(
    onTap: enabled ? onTap : null,
    onLongPress: enabled ? onLongPress : null,
    scale: scale,
    pressedOpacity: pressedOpacity,
    haptic: haptic,
    child: child,
  );
}

/// Fades + slides children in, staggered by [index]. Respects reduced motion
/// and skips animation when mounted inside an already-scrolled or scrolling
/// viewport so off-screen groups allocate zero `OpacityLayer` during scroll.
class EntranceFx extends StatefulWidget {
  const EntranceFx({
    super.key,
    required this.child,
    this.index = 0,
    this.dy = 8,
    this.baseDelayMs = 0,
    this.dx = 0,
    this.scale = 1.0,
    this.durationMs = 220,
  });
  final Widget child;
  final int index;
  final double dy;
  final int baseDelayMs;
  final double dx;
  final double scale;
  final int durationMs;

  @override
  State<EntranceFx> createState() => _EntranceFxState();
}

class _EntranceFxState extends State<EntranceFx> with SingleTickerProviderStateMixin {
  AnimationController? _controller;
  CurvedAnimation? _curved;
  Animation<Offset>? _position;
  Animation<double>? _scale;
  bool _initialized = false;
  bool _completed = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_initialized) return;
    _initialized = true;

    final scrollable = Scrollable.maybeOf(context);
    final isScrolledOrScrolling =
        scrollable != null &&
        scrollable.position.hasPixels &&
        (scrollable.position.pixels > 8.0 || scrollable.position.isScrollingNotifier.value);
    if (MewMotion.reduceMotion(context) || MewDesktop.isDesktop || isScrolledOrScrolling) {
      _completed = true;
      return;
    }

    final delay = (widget.baseDelayMs.clamp(0, 180) + (widget.index.clamp(0, 4) * 18)).clamp(0, 72);
    final total = math.max(1, widget.durationMs + delay);
    final controller = AnimationController(
      vsync: this,
      duration: Duration(milliseconds: total),
    );
    final curved = CurvedAnimation(
      parent: controller,
      curve: Interval(delay / total, 1.0, curve: MewMotion.decelerate),
    );
    _controller = controller;
    _curved = curved;
    // SlideTransition expects fractional offsets relative to child size.
    final beginOffset = Offset((widget.dx / 240.0).clamp(-0.15, 0.15), (widget.dy / 200.0).clamp(-0.12, 0.12));
    _position = curved.drive(Tween<Offset>(begin: beginOffset, end: Offset.zero));
    if ((widget.scale - 1.0).abs() > 0.001) {
      _scale = curved.drive(Tween<double>(begin: widget.scale, end: 1.0));
    }
    controller.addStatusListener((status) {
      if (status == AnimationStatus.completed && mounted && !_completed) {
        setState(() => _completed = true);
      }
    });
    unawaited(controller.forward());
  }

  @override
  void dispose() {
    _curved?.dispose();
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_completed || _curved == null || _position == null) return widget.child;
    Widget out = widget.child;
    if (_scale != null) {
      out = ScaleTransition(scale: _scale!, child: out);
    }
    return FadeTransition(
      opacity: _curved!,
      child: SlideTransition(position: _position!, child: out),
    );
  }
}

/// Smooth fade + gentle slide switcher for live status labels, transfer phases, and dynamic tiles.
class MewAnimatedSwitcher extends StatelessWidget {
  const MewAnimatedSwitcher({
    super.key,
    required this.child,
    this.duration = MewMotion.standard,
    this.slideOffset = 6.0,
    this.alignment = Alignment.center,
  });

  final Widget child;
  final Duration duration;
  final double slideOffset;
  final AlignmentGeometry alignment;

  @override
  Widget build(BuildContext context) {
    final effectiveDuration = MewMotion.duration(context, duration);
    if (effectiveDuration == Duration.zero) return child;
    return AnimatedSwitcher(
      duration: effectiveDuration,
      reverseDuration: MewMotion.fast,
      switchInCurve: MewMotion.decelerate,
      switchOutCurve: MewMotion.exit,
      layoutBuilder: (currentChild, previousChildren) =>
          Stack(alignment: alignment, children: [...previousChildren, ?currentChild]),
      transitionBuilder: (child, animation) => FadeTransition(
        opacity: animation,
        child: AnimatedBuilder(
          animation: animation,
          builder: (context, inner) =>
              Transform.translate(offset: Offset(0, (1 - animation.value) * slideOffset), child: inner),
          child: child,
        ),
      ),
      child: child,
    );
  }
}

/// Smooth surface container that animates colour, border, and shadow changes without jank.
class MewAnimatedSurface extends StatelessWidget {
  const MewAnimatedSurface({
    super.key,
    required this.child,
    this.duration = MewMotion.fast,
    this.padding,
    this.margin,
    this.color,
    this.borderColor,
    this.borderWidth = 0.85,
    this.borderRadius,
    this.boxShadow,
    this.width,
    this.height,
    this.alignment,
    this.clipBehavior = Clip.antiAlias,
  });

  final Widget child;
  final Duration duration;
  final EdgeInsetsGeometry? padding;
  final EdgeInsetsGeometry? margin;
  final Color? color;
  final Color? borderColor;
  final double borderWidth;
  final BorderRadius? borderRadius;
  final List<BoxShadow>? boxShadow;
  final double? width;
  final double? height;
  final AlignmentGeometry? alignment;
  final Clip clipBehavior;

  @override
  Widget build(BuildContext context) {
    final radius = borderRadius ?? MewRadius.rMd;
    return AnimatedContainer(
      duration: MewMotion.duration(context, duration),
      curve: MewMotion.decelerate,
      width: width,
      height: height,
      margin: margin,
      padding: padding,
      alignment: alignment,
      clipBehavior: clipBehavior,
      decoration: BoxDecoration(
        color: color,
        borderRadius: radius,
        border: borderColor == null ? null : Border.all(color: borderColor!, width: borderWidth),
        boxShadow: boxShadow,
      ),
      child: child,
    );
  }
}

/// Smooth rounded progress bar for determinate (0..1) and indeterminate (`null`) transfers.
///
/// Determinate states use a finite [TweenAnimationBuilder] with zero repeating tickers so
/// `pumpAndSettle` always completes cleanly in widget tests.
class MewAnimatedProgressBar extends StatefulWidget {
  const MewAnimatedProgressBar({
    super.key,
    this.value,
    this.height = 8,
    this.color,
    this.glowColor,
    this.trackColor,
    this.borderRadius,
  });

  /// Fraction from `0.0` to `1.0`, or `null` for an indeterminate sweep.
  final double? value;
  final double height;
  final Color? color;
  final Color? glowColor;
  final Color? trackColor;
  final BorderRadius? borderRadius;

  @override
  State<MewAnimatedProgressBar> createState() => _MewAnimatedProgressBarState();
}

class _MewAnimatedProgressBarState extends State<MewAnimatedProgressBar> with SingleTickerProviderStateMixin {
  AnimationController? _indeterminate;

  void _syncTicker(bool needTicker) {
    if (needTicker) {
      _indeterminate ??= AnimationController(vsync: this, duration: const Duration(milliseconds: 1350));
      if (!_indeterminate!.isAnimating) _indeterminate!.repeat();
    } else {
      _indeterminate?.stop();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTicker(widget.value == null && !MewMotion.reduceMotion(context));
  }

  @override
  void didUpdateWidget(MewAnimatedProgressBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncTicker(widget.value == null && !MewMotion.reduceMotion(context));
  }

  @override
  void dispose() {
    _indeterminate?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.resolve(theme);
    final dark = theme.brightness == Brightness.dark;
    final fill = widget.color ?? scheme.primary;
    final glow = widget.glowColor ?? Color.lerp(fill, mew.accentGlow, 0.45)!;
    final track = widget.trackColor ?? fill.withValues(alpha: dark ? 0.18 : 0.12);
    final radius = widget.borderRadius ?? MewRadius.rPill;
    final reduce = MewMotion.reduceMotion(context);

    Widget barFill() => DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: radius,
        gradient: LinearGradient(colors: [fill, glow]),
      ),
    );

    return RepaintBoundary(
      child: ClipRRect(
        borderRadius: radius,
        child: SizedBox(
          height: widget.height,
          width: double.infinity,
          child: ColoredBox(
            color: track,
            child: widget.value != null
                ? TweenAnimationBuilder<double>(
                    tween: Tween<double>(end: widget.value!.clamp(0.0, 1.0)),
                    duration: reduce ? Duration.zero : MewMotion.standard,
                    curve: MewMotion.decelerate,
                    builder: (context, progress, child) => Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: FractionallySizedBox(widthFactor: progress, heightFactor: 1, child: child),
                    ),
                    child: barFill(),
                  )
                : LayoutBuilder(
                    builder: (context, constraints) {
                      final w = constraints.maxWidth;
                      if (w <= 0) return const SizedBox.shrink();
                      final segmentWidth = w * 0.34;
                      if (reduce || _indeterminate == null) {
                        return Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: SizedBox(width: segmentWidth, height: widget.height, child: barFill()),
                        );
                      }
                      return AnimatedBuilder(
                        animation: _indeterminate!,
                        builder: (context, child) {
                          final t = Curves.easeInOutCubic.transform(_indeterminate!.value);
                          final left = lerpDouble(-segmentWidth, w, t)!;
                          return Stack(
                            children: [Positioned(left: left, top: 0, bottom: 0, width: segmentWidth, child: child!)],
                          );
                        },
                        child: barFill(),
                      );
                    },
                  ),
          ),
        ),
      ),
    );
  }
}

/// Static warm/cool ambient radial washes behind content (zero idle repaints).
class AmbientBackground extends StatelessWidget {
  const AmbientBackground({super.key, required this.child, this.intensity = 1.0});
  final Widget child;
  final double intensity;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final reduce = MewMotion.reduceMotion(context);
    final Widget background = reduce
        ? ColoredBox(color: scheme.surface)
        : MewDesktop.isDesktop
        ? DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Color.alphaBlend(
                    scheme.primary.withValues(alpha: ((dark ? 0.055 : 0.045) * intensity).clamp(0.0, 1.0)),
                    scheme.surface,
                  ),
                  scheme.surface,
                  Color.alphaBlend(
                    mew.ambientCool.withValues(alpha: ((dark ? 0.04 : 0.07) * intensity).clamp(0.0, 1.0)),
                    Color.alphaBlend(
                      mew.ambientWarm.withValues(alpha: ((dark ? 0.03 : 0.08) * intensity).clamp(0.0, 1.0)),
                      scheme.surface,
                    ),
                  ),
                ],
                stops: const [0.0, 0.52, 1.0],
              ),
            ),
          )
        : Stack(
            fit: StackFit.expand,
            children: [
              ColoredBox(color: scheme.surface),
              CustomPaint(
                isComplex: true,
                willChange: false,
                painter: _StaticBlobPainter(
                  t: 0.08,
                  colors: [
                    scheme.primary.withValues(alpha: ((dark ? 0.10 : 0.13) * intensity).clamp(0.0, 1.0)),
                    mew.ambientWarm.withValues(alpha: ((dark ? 0.05 : 0.22) * intensity).clamp(0.0, 1.0)),
                    mew.ambientCool.withValues(alpha: ((dark ? 0.05 : 0.20) * intensity).clamp(0.0, 1.0)),
                  ],
                ),
              ),
            ],
          );
    return Stack(
      fit: StackFit.expand,
      children: [
        RepaintBoundary(child: background),
        child,
      ],
    );
  }
}

class _StaticBlobPainter extends CustomPainter {
  const _StaticBlobPainter({required this.t, required this.colors});
  final double t;
  final List<Color> colors;

  @override
  void paint(Canvas canvas, Size size) {
    final a = t * 2 * math.pi;
    final centers = [
      Offset(size.width * (0.2 + 0.12 * math.sin(a)), size.height * (0.15 + 0.06 * math.cos(a * 0.8))),
      Offset(size.width * (0.85 + 0.08 * math.cos(a * 1.1)), size.height * (0.35 + 0.08 * math.sin(a * 0.9))),
      Offset(size.width * (0.4 + 0.15 * math.cos(a * 0.7)), size.height * (0.85 + 0.05 * math.sin(a * 1.3))),
    ];
    final radius = size.shortestSide * 0.75;
    for (var i = 0; i < centers.length; i++) {
      final paint = Paint()
        ..shader = RadialGradient(colors: [colors[i], colors[i].withValues(alpha: 0)])
            .createShader(Rect.fromCircle(center: centers[i], radius: radius));
      canvas.drawCircle(centers[i], radius, paint);
    }
  }

  @override
  bool shouldRepaint(_StaticBlobPainter old) => old.t != t || !listEquals(old.colors, colors);
}

/// Three softly bouncing dots shown while the model is thinking.
class TypingDots extends StatefulWidget {
  const TypingDots({super.key, this.color, this.size = 7});
  final Color? color;
  final double size;

  @override
  State<TypingDots> createState() => _TypingDotsState();
}

class _TypingDotsState extends State<TypingDots> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 1100));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MewMotion.reduceMotion(context)) {
      _c.stop();
    } else if (!_c.isAnimating) {
      _c.repeat();
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = widget.color ?? Theme.of(context).colorScheme.primary;
    final reduce = MewMotion.reduceMotion(context);
    if (reduce) {
      return RepaintBoundary(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: List.generate(
            3,
            (i) => Padding(
              padding: EdgeInsets.symmetric(horizontal: widget.size * 0.28),
              child: Container(
                width: widget.size,
                height: widget.size,
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.45 + i * 0.2),
                  shape: BoxShape.circle,
                ),
              ),
            ),
          ),
        ),
      );
    }
    return RepaintBoundary(
      child: AnimatedBuilder(
        animation: _c,
        builder: (context, _) => Row(
          mainAxisSize: MainAxisSize.min,
          children: List.generate(3, (i) {
            final phase = (_c.value - i * 0.16) % 1.0;
            final v = math.sin(phase * math.pi).clamp(0.0, 1.0);
            return Padding(
              padding: EdgeInsets.symmetric(horizontal: widget.size * 0.28),
              child: Transform.translate(
                offset: Offset(0, -v * widget.size * 0.7),
                child: Container(
                  width: widget.size,
                  height: widget.size,
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: 0.35 + 0.65 * v),
                    shape: BoxShape.circle,
                  ),
                ),
              ),
            );
          }),
        ),
      ),
    );
  }
}
