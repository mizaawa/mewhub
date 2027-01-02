import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../ai/model_registry.dart';
import '../../core/i18n.dart';
import '../../core/paths.dart';
import '../theme.dart';
import 'motion.dart';

OverlayEntry? _toastEntry;

/// Brief notice shown as a pill under the status bar, clear of the composer
/// and its buttons. Only one is visible at a time; it has its own close button
/// and lets touches through everywhere else.
void toast(BuildContext context, String msg, {bool error = false}) {
  final overlay = Overlay.maybeOf(context, rootOverlay: true);
  if (overlay == null) return;
  _toastEntry?.remove();
  late final OverlayEntry entry;
  void close() {
    if (identical(_toastEntry, entry)) _toastEntry = null;
    if (entry.mounted) entry.remove();
  }

  entry = OverlayEntry(
    builder: (_) => _Toast(
      message: msg,
      error: error,
      duration: Duration(milliseconds: error ? 4000 : 2200),
      onClosed: close,
    ),
  );
  _toastEntry = entry;
  overlay.insert(entry);
}

class _Toast extends StatefulWidget {
  const _Toast({required this.message, required this.error, required this.duration, required this.onClosed});
  final String message;
  final bool error;
  final Duration duration;
  final VoidCallback onClosed;

  @override
  State<_Toast> createState() => _ToastState();
}

class _ToastState extends State<_Toast> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: MewMotion.standard,
    reverseDuration: MewMotion.fast,
  );
  late final CurvedAnimation _curve = CurvedAnimation(
    parent: _c,
    curve: MewMotion.spring,
    reverseCurve: MewMotion.exit,
  );
  bool _closing = false;
  bool _started = false;
  late final Timer _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer(widget.duration, _dismiss);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_started) {
      _started = true;
      if (MewMotion.reduceMotion(context)) {
        _c.value = 1;
      } else {
        unawaited(_c.forward());
      }
    }
  }

  Future<void> _dismiss() async {
    if (_closing || !mounted) return;
    _closing = true;
    if (!MewMotion.reduceMotion(context)) {
      await _c.reverse();
    }
    widget.onClosed();
  }

  @override
  void dispose() {
    _timer.cancel();
    _curve.dispose();
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final bg = MewThemeColors.resolve(theme).toastSurface;
    final fg = Colors.white.withValues(alpha: 0.96);
    final accent = widget.error ? const Color(0xFFFFA8A0) : Color.lerp(scheme.primary, Colors.white, 0.45)!;
    return Positioned(
      left: 0,
      right: 0,
      top: MediaQuery.paddingOf(context).top + kToolbarHeight + 6,
      child: Center(
        child: RepaintBoundary(
          child: FadeTransition(
            opacity: _c,
            child: AnimatedBuilder(
              animation: _curve,
              builder: (context, child) => Transform.translate(
                offset: Offset(0, -12 * (1 - _curve.value)),
                child: Transform.scale(scale: 0.93 + 0.07 * _curve.value, child: child),
              ),
              child: Dismissible(
                key: const ValueKey('toast'),
                direction: DismissDirection.up,
                onDismissed: (_) => widget.onClosed(),
                child: Material(
                  color: Colors.transparent,
                  child: Container(
                    constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width - 40),
                    padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
                    decoration: BoxDecoration(
                      color: bg,
                      borderRadius: MewRadius.rPill,
                      border: Border.all(color: Colors.white.withValues(alpha: 0.10), width: 0.8),
                      boxShadow: MewShadows.floating(context),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          widget.error ? Icons.error_outline_rounded : Icons.check_circle_rounded,
                          color: accent,
                          size: 18,
                        ),
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            widget.message,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodyMedium?.copyWith(color: fg, height: 1.3),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Semantics(
                          button: true,
                          label: t('关闭提示', 'Dismiss'),
                          child: InkResponse(
                            onTap: _dismiss,
                            radius: 18,
                            child: Container(
                              width: 28,
                              height: 28,
                              decoration: BoxDecoration(
                                color: Colors.white.withValues(alpha: 0.12),
                                shape: BoxShape.circle,
                              ),
                              child: Icon(Icons.close_rounded, size: 15, color: fg),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

Future<void> copyText(BuildContext context, String text) async {
  await Clipboard.setData(ClipboardData(text: text));
  if (context.mounted) toast(context, t('已复制', 'Copied'));
}

/// Displays a modal dialog using a GPU-friendly scale (`0.95 -> 1.0`) and fade
/// transition with a theme-tinted scrim, respecting reduced motion.
Future<T?> showMewDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
  Color? barrierColor,
  String? barrierLabel,
  bool useSafeArea = true,
  bool useRootNavigator = true,
  RouteSettings? routeSettings,
  Offset? anchorPoint,
}) {
  final theme = Theme.of(context);
  final dark = theme.brightness == Brightness.dark;
  final mew = MewThemeColors.resolve(theme);
  final reduce = MewMotion.reduceMotion(context);
  final scrim =
      barrierColor ??
      Color.alphaBlend(
        mew.shadowColor.withValues(alpha: dark ? 0.20 : 0.08),
        Colors.black.withValues(alpha: dark ? 0.50 : 0.26),
      );
  final label = barrierLabel ?? MaterialLocalizations.of(context).modalBarrierDismissLabel;
  final navigator = Navigator.of(context, rootNavigator: useRootNavigator);
  final themes = InheritedTheme.capture(from: context, to: navigator.context);

  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: barrierDismissible,
    barrierLabel: label,
    barrierColor: scrim,
    useRootNavigator: useRootNavigator,
    routeSettings: routeSettings,
    anchorPoint: anchorPoint,
    transitionDuration: MewMotion.duration(context, MewMotion.fast),
    pageBuilder: (dialogContext, animation, secondaryAnimation) {
      Widget dialog = Builder(builder: builder);
      if (useSafeArea) {
        dialog = SafeArea(child: dialog);
      }
      return themes.wrap(dialog);
    },
    transitionBuilder: (dialogContext, animation, secondaryAnimation, child) {
      if (reduce) return child;
      final curve = animation.status == AnimationStatus.reverse ? MewMotion.exit : MewMotion.decelerate;
      final curved = animation.drive(CurveTween(curve: curve));
      final scale = curved.drive(Tween<double>(begin: 0.95, end: 1.0));
      return FadeTransition(
        opacity: curved,
        child: ScaleTransition(scale: scale, child: child),
      );
    },
  );
}

Widget _dialogTitle(BuildContext context, IconData icon, String title, {Color? color}) {
  final theme = Theme.of(context);
  final scheme = theme.colorScheme;
  final tint = color ?? scheme.primary;
  return Row(
    crossAxisAlignment: CrossAxisAlignment.center,
    children: [
      IconBadge(icon, color: tint, size: 34, iconSize: 18),
      const SizedBox(width: 12),
      Expanded(
        child: Text(
          title,
          style:
              theme.dialogTheme.titleTextStyle ??
              theme.textTheme.titleMedium?.copyWith(
                fontSize: 17,
                fontWeight: FontWeight.w700,
                letterSpacing: -0.2,
                height: 1.35,
                color: scheme.onSurface,
              ),
        ),
      ),
    ],
  );
}

Widget _dialogCancelButton(BuildContext context, VoidCallback onPressed) {
  final theme = Theme.of(context);
  final scheme = theme.colorScheme;
  final mew = MewThemeColors.resolve(theme);
  final dark = theme.brightness == Brightness.dark;
  return TextButton(
    style: TextButton.styleFrom(
      minimumSize: const Size(0, 42),
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
      foregroundColor: scheme.onSurfaceVariant,
      backgroundColor: mew.cardSurface.withValues(alpha: dark ? 0.65 : 0.78),
      shape: StadiumBorder(
        side: BorderSide(color: mew.cardBorder.withValues(alpha: dark ? 0.90 : 0.94), width: 0.9),
      ),
      textStyle: theme.textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w600),
    ),
    onPressed: onPressed,
    child: Text(t('取消', 'Cancel')),
  );
}

Widget _dialogConfirmButton(
  BuildContext context, {
  required String label,
  required VoidCallback onPressed,
  bool destructive = false,
}) {
  final theme = Theme.of(context);
  final scheme = theme.colorScheme;
  return FilledButton(
    style: FilledButton.styleFrom(
      minimumSize: const Size(0, 42),
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
      backgroundColor: destructive ? scheme.error : scheme.primary,
      foregroundColor: destructive ? scheme.onError : scheme.onPrimary,
      shape: const StadiumBorder(),
      textStyle: theme.textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w600),
    ),
    onPressed: onPressed,
    child: Text(label),
  );
}

Future<bool> confirm(
  BuildContext context,
  String title, {
  String? message,
  String? ok,
  bool destructive = false,
}) async {
  final r = await showMewDialog<bool>(
    context: context,
    builder: (ctx) {
      final scheme = Theme.of(ctx).colorScheme;
      final accent = destructive ? scheme.error : scheme.primary;
      return AlertDialog(
        titlePadding: const EdgeInsets.fromLTRB(24, 22, 24, 0),
        contentPadding: const EdgeInsets.fromLTRB(24, 14, 24, 8),
        title: _dialogTitle(
          ctx,
          destructive ? Icons.delete_outline_rounded : Icons.help_outline_rounded,
          title,
          color: accent,
        ),
        content: message == null ? null : Text(message),
        actionsOverflowButtonSpacing: 8,
        actions: [
          _dialogCancelButton(ctx, () => Navigator.pop(ctx, false)),
          _dialogConfirmButton(
            ctx,
            label: ok ?? t('确定', 'OK'),
            destructive: destructive,
            onPressed: () => Navigator.pop(ctx, true),
          ),
        ],
      );
    },
  );
  return r ?? false;
}

Future<String?> promptText(
  BuildContext context,
  String title, {
  String initial = '',
  String? hint,
  int maxLines = 1,
  String? ok,
}) {
  return showMewDialog<String>(
    context: context,
    builder: (_) => _PromptDialog(title: title, initial: initial, hint: hint, maxLines: maxLines, ok: ok),
  );
}

class _PromptDialog extends StatefulWidget {
  const _PromptDialog({required this.title, required this.initial, this.hint, this.maxLines = 1, this.ok});

  final String title;
  final String initial;
  final String? hint;
  final int maxLines;
  final String? ok;

  @override
  State<_PromptDialog> createState() => _PromptDialogState();
}

class _PromptDialogState extends State<_PromptDialog> {
  late final TextEditingController _controller = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.resolve(theme);
    const fieldRadius = BorderRadius.all(Radius.circular(14));
    return AlertDialog(
      titlePadding: const EdgeInsets.fromLTRB(24, 22, 24, 0),
      contentPadding: const EdgeInsets.fromLTRB(24, 14, 24, 8),
      title: _dialogTitle(context, Icons.edit_outlined, widget.title),
      content: TextField(
        controller: _controller,
        autofocus: false,
        maxLines: widget.maxLines,
        minLines: 1,
        decoration: InputDecoration(
          hintText: widget.hint,
          filled: true,
          fillColor: mew.cardSurface,
          contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          border: OutlineInputBorder(
            borderRadius: fieldRadius,
            borderSide: BorderSide(color: mew.cardBorder, width: 0.9),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: fieldRadius,
            borderSide: BorderSide(color: mew.cardBorder, width: 0.9),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: fieldRadius,
            borderSide: BorderSide(color: scheme.primary, width: 1.4),
          ),
        ),
        onSubmitted: widget.maxLines == 1 ? (v) => Navigator.pop(context, v) : null,
      ),
      actionsOverflowButtonSpacing: 8,
      actions: [
        _dialogCancelButton(context, () => Navigator.pop(context)),
        _dialogConfirmButton(
          context,
          label: widget.ok ?? t('确定', 'OK'),
          onPressed: () => Navigator.pop(context, _controller.text),
        ),
      ],
    );
  }
}

/// Elevated hairline card container consistent across chat, settings, providers, and backup views.
class MewCard extends StatefulWidget {
  const MewCard({
    super.key,
    required this.child,
    this.padding,
    this.margin,
    this.color,
    this.borderColor,
    this.borderRadius,
    this.onTap,
    this.onLongPress,
    this.elevated = false,
    this.clipBehavior = Clip.antiAlias,
  });

  final Widget child;
  final EdgeInsetsGeometry? padding;
  final EdgeInsetsGeometry? margin;
  final Color? color;
  final Color? borderColor;
  final BorderRadius? borderRadius;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final bool elevated;
  final Clip clipBehavior;

  @override
  State<MewCard> createState() => _MewCardState();
}

class _MewCardState extends State<MewCard> {
  bool _pressed = false;

  void _setPressed(bool value) {
    if (_pressed == value) return;
    setState(() => _pressed = value);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final mew = MewThemeColors.resolve(theme);
    final dark = theme.brightness == Brightness.dark;
    final radius = widget.borderRadius ?? MewRadius.rMd;
    final surface = widget.color ?? (widget.elevated ? mew.elevatedSurface : mew.cardSurface);
    final outline = widget.borderColor ?? mew.cardBorder.withValues(alpha: dark ? 0.88 : 0.92);
    final interactive = widget.onTap != null || widget.onLongPress != null;
    final animateScale = interactive && !MewPerf.isLinux && !MewMotion.reduceMotion(context);

    Widget content = widget.padding == null ? widget.child : Padding(padding: widget.padding!, child: widget.child);
    if (interactive) {
      content = InkWell(
        borderRadius: radius,
        onHighlightChanged: animateScale ? _setPressed : null,
        onTap: widget.onTap == null
            ? null
            : () {
                unawaited(HapticFeedback.selectionClick());
                widget.onTap!();
              },
        onLongPress: widget.onLongPress == null
            ? null
            : () {
                unawaited(HapticFeedback.mediumImpact());
                widget.onLongPress!();
              },
        child: content,
      );
    }
    content = Material(type: MaterialType.transparency, child: content);

    Widget box = Container(
      margin: widget.margin,
      clipBehavior: widget.clipBehavior,
      decoration: BoxDecoration(
        color: surface,
        borderRadius: radius,
        border: Border.all(color: outline, width: 0.85),
        boxShadow: widget.elevated ? MewShadows.floating(context) : (dark ? null : MewShadows.soft(context)),
      ),
      child: content,
    );

    if (animateScale) {
      box = AnimatedScale(
        scale: _pressed ? 0.985 : 1.0,
        duration: _pressed ? MewMotion.instant : MewMotion.fast,
        curve: MewMotion.decelerate,
        child: box,
      );
    }
    return box;
  }
}

/// Adaptive frosted surface container that renders a real-time [BackdropFilter]
/// on mobile GPUs where blur is cheap, and automatically degrades to a crisp,
/// high-opacity luxury tinted surface on Linux / desktop / reduced-motion to
/// prevent full-surface GPU readback stalls under Wayland / KWin.
class MewFrostedSurface extends StatelessWidget {
  const MewFrostedSurface({
    super.key,
    required this.child,
    this.padding,
    this.margin,
    this.borderRadius,
    this.baseColor,
    this.border,
    this.boxShadow,
    this.sigma = 12.0,
    this.isolateRepaint = true,
  });

  final Widget child;
  final EdgeInsetsGeometry? padding;
  final EdgeInsetsGeometry? margin;
  final BorderRadius? borderRadius;
  final Color? baseColor;
  final BoxBorder? border;
  final List<BoxShadow>? boxShadow;
  final double sigma;
  final bool isolateRepaint;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final mew = MewThemeColors.resolve(theme);
    final dark = theme.brightness == Brightness.dark;
    final useBlur = MewPerf.shouldUseBackdropBlur(context);
    final radius = borderRadius ?? MewRadius.rMd;
    final fill = MewPerf.frostedSurface(context, baseColor: baseColor);
    final effectiveBorder =
        border ?? Border.all(color: mew.cardBorder.withValues(alpha: dark ? 0.88 : 0.94), width: 0.85);

    Widget surface = Container(
      padding: padding,
      decoration: BoxDecoration(color: fill, borderRadius: radius, border: effectiveBorder, boxShadow: boxShadow),
      child: child,
    );

    if (useBlur && sigma > 0) {
      surface = ClipRRect(
        borderRadius: radius,
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
          child: surface,
        ),
      );
    }

    if (margin != null) {
      surface = Padding(padding: margin!, child: surface);
    }
    return isolateRepaint ? RepaintBoundary(child: surface) : surface;
  }
}

/// Compact tonal capsule for status indicators, metrics, counts, and capability tags.
class MewPillBadge extends StatelessWidget {
  const MewPillBadge({
    super.key,
    required this.label,
    this.icon,
    this.color,
    this.foregroundColor,
    this.compact = false,
    this.dot = false,
  });

  final String label;
  final IconData? icon;
  final Color? color;
  final Color? foregroundColor;
  final bool compact;
  final bool dot;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final tint = color ?? scheme.primary;
    final fg = foregroundColor ?? (dark ? Color.lerp(tint, Colors.white, 0.25)! : tint);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: compact ? 7 : 9, vertical: compact ? 2.5 : 4),
      decoration: BoxDecoration(
        color: tint.withValues(alpha: dark ? 0.18 : 0.11),
        borderRadius: MewRadius.rPill,
        border: Border.all(color: tint.withValues(alpha: dark ? 0.28 : 0.18), width: 0.75),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (dot) ...[
            Container(
              width: compact ? 5.5 : 6.5,
              height: compact ? 5.5 : 6.5,
              decoration: BoxDecoration(color: fg, shape: BoxShape.circle),
            ),
            SizedBox(width: compact ? 5 : 6),
          ] else if (icon != null) ...[
            Icon(icon, size: compact ? 12 : 13.5, color: fg),
            SizedBox(width: compact ? 4 : 5),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: (compact ? theme.textTheme.labelSmall : theme.textTheme.labelMedium)?.copyWith(
                color: fg,
                fontWeight: FontWeight.w600,
                height: 1.1,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Standalone section header with optional subtitle and trailing control.
class MewSectionHeader extends StatelessWidget {
  const MewSectionHeader({
    super.key,
    required this.title,
    this.subtitle,
    this.trailing,
    this.padding = const EdgeInsets.fromLTRB(20, 16, 20, 8),
  });

  final String title;
  final String? subtitle;
  final Widget? trailing;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      padding: padding,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: scheme.primary,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.2,
                  ),
                ),
                if (subtitle != null) ...[
                  const SizedBox(height: 2),
                  Text(subtitle!, style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
                ],
              ],
            ),
          ),
          if (trailing != null) ...[const SizedBox(width: 8), trailing!],
        ],
      ),
    );
  }
}

/// Tactile tonal/hairline icon button for top bars, toolbars, and inline actions.
class MewIconButton extends StatelessWidget {
  const MewIconButton({
    super.key,
    required this.icon,
    required this.onTap,
    this.tooltip,
    this.color,
    this.backgroundColor,
    this.borderColor,
    this.size = 38,
    this.iconSize = 20,
    this.radius = MewRadius.pill,
    this.active = false,
  });

  final IconData icon;
  final VoidCallback? onTap;
  final String? tooltip;
  final Color? color;
  final Color? backgroundColor;
  final Color? borderColor;
  final double size;
  final double iconSize;
  final double radius;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.resolve(theme);
    final dark = theme.brightness == Brightness.dark;
    final fg = color ?? (active ? scheme.primary : scheme.onSurface);
    final bg = backgroundColor ?? (active ? mew.accentSoft : mew.glassSurface.withValues(alpha: dark ? 0.85 : 0.92));
    final rim =
        borderColor ?? (active ? scheme.primary.withValues(alpha: 0.32) : mew.cardBorder.withValues(alpha: 0.85));

    Widget button = MewPressScale(
      onTap: onTap,
      scale: 0.92,
      child: MewAnimatedSurface(
        width: size,
        height: size,
        alignment: Alignment.center,
        color: bg,
        borderColor: rim,
        borderRadius: BorderRadius.circular(radius),
        child: Icon(icon, size: iconSize, color: onTap == null ? fg.withValues(alpha: 0.38) : fg),
      ),
    );

    if (tooltip != null) {
      button = Tooltip(message: tooltip!, child: button);
    }
    return button;
  }
}

/// Section title + rounded group of tiles used across settings pages.
class SettingsGroup extends StatelessWidget {
  const SettingsGroup({
    super.key,
    this.title,
    required this.children,
    this.index = 0,
    this.footer,
    this.trailing,
    this.dividerIndent = 58,
    this.padding,
  });
  final String? title;
  final List<Widget> children;
  final int index;
  final String? footer;
  final Widget? trailing;
  final double dividerIndent;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.resolve(theme);
    final dark = theme.brightness == Brightness.dark;
    final items = <Widget>[];
    for (var i = 0; i < children.length; i++) {
      items.add(children[i]);
      if (i < children.length - 1) {
        items.add(Divider(indent: dividerIndent, endIndent: 16, height: 1, thickness: 0.55));
      }
    }
    final labelStyle = theme.textTheme.labelLarge?.copyWith(
      color: scheme.primary,
      fontWeight: FontWeight.w700,
      letterSpacing: 0.2,
    );
    final footStyle = theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.45);
    return EntranceFx(
      index: index,
      child: Padding(
        padding: padding ?? const EdgeInsets.fromLTRB(16, 8, 16, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (title != null || trailing != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(6, 4, 6, 8),
                child: Row(
                  children: [
                    if (title != null) Expanded(child: Text(title!, style: labelStyle)),
                    ?trailing,
                  ],
                ),
              ),
            RepaintBoundary(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: MewRadius.rLg,
                  boxShadow: dark ? null : MewShadows.soft(context),
                ),
                child: Card(
                  color: mew.cardSurface,
                  clipBehavior: Clip.hardEdge,
                  shape: RoundedRectangleBorder(
                    borderRadius: MewRadius.rLg,
                    side: BorderSide(color: mew.cardBorder.withValues(alpha: dark ? 0.88 : 0.92), width: 0.85),
                  ),
                  child: Column(children: items),
                ),
              ),
            ),
            if (footer != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 10, 0),
                child: Text(footer!, style: footStyle),
              ),
          ],
        ),
      ),
    );
  }
}

class IconBadge extends StatelessWidget {
  const IconBadge(this.icon, {super.key, this.color, this.size = 36, this.iconSize = 19, this.radius = MewRadius.pill});
  final IconData icon;
  final Color? color;
  final double size;
  final double iconSize;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final c = color ?? theme.colorScheme.primary;
    final iconColor = dark ? Color.lerp(c, Colors.white, 0.22)! : c;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            c.withValues(alpha: dark ? 0.24 : 0.16),
            c.withValues(alpha: dark ? 0.12 : 0.08),
          ],
        ),
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(color: c.withValues(alpha: dark ? 0.26 : 0.18), width: 0.75),
      ),
      child: Icon(icon, size: iconSize, color: iconColor),
    );
  }
}

/// Emoji / image / monogram avatar.
class AvatarView extends StatelessWidget {
  const AvatarView({super.key, required this.value, this.fallback = '', this.size = 36, this.bordered = false});
  final String value;
  final String fallback;
  final double size;
  final bool bordered;

  bool get _isImage => value.contains('/') || value.endsWith('.png') || value.endsWith('.jpg');

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final cachePx = (size * dpr).round().clamp(32, 512);
    Widget inner;
    if (value.startsWith('asset:')) {
      final isAppIcon = value == 'asset:assets/images/icon.png';
      final assetCachePx = isAppIcon ? (size * 1.4 * dpr).round().clamp(48, 512) : cachePx;
      inner = Image.asset(
        value.substring('asset:'.length),
        fit: BoxFit.cover,
        width: size,
        height: size,
        cacheWidth: assetCachePx,
        cacheHeight: assetCachePx,
        filterQuality: FilterQuality.medium,
        errorBuilder: (context, error, stack) => _mono(context),
      );
      if (isAppIcon) {
        inner = Transform.scale(scale: 1.35, child: inner);
      }
    } else if (value.isNotEmpty && _isImage) {
      inner = Image.file(
        File(AppPaths.resolve(value)),
        fit: BoxFit.cover,
        width: size,
        height: size,
        cacheWidth: cachePx,
        cacheHeight: cachePx,
        filterQuality: FilterQuality.medium,
        errorBuilder: (context, error, stack) => _mono(context),
      );
    } else if (value.isNotEmpty) {
      inner = Center(
        child: Text(value, style: TextStyle(fontSize: size * 0.52)),
      );
    } else {
      inner = _mono(context);
    }
    return Container(
      width: size,
      height: size,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: scheme.secondaryContainer,
        shape: BoxShape.circle,
        border: bordered ? Border.all(color: mew.cardBorder.withValues(alpha: 0.7), width: 0.75) : null,
      ),
      child: inner,
    );
  }

  Widget _mono(BuildContext context) {
    final family = ModelRegistry.family(fallback);
    final String label;
    if (family.isNotEmpty) {
      label = family.substring(0, 1);
    } else if (fallback.isEmpty) {
      label = '?';
    } else {
      label = fallback.characters.first.toUpperCase();
    }
    final color = Theme.of(context).colorScheme.onSecondaryContainer;
    return Center(
      child: Text(
        label,
        style: TextStyle(fontSize: size * 0.42, fontWeight: FontWeight.w700, color: color),
      ),
    );
  }
}

class EmptyState extends StatelessWidget {
  const EmptyState({super.key, required this.icon, required this.title, this.subtitle, this.action});
  final IconData icon;
  final String title;
  final String? subtitle;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final tt = theme.textTheme;
    return Center(
      child: EntranceFx(
        scale: 0.97,
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 76,
                height: 76,
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      scheme.primary.withValues(alpha: dark ? 0.24 : 0.16),
                      scheme.secondaryContainer.withValues(alpha: dark ? 0.65 : 0.9),
                    ],
                  ),
                  borderRadius: MewRadius.rPill,
                  border: Border.all(color: scheme.primary.withValues(alpha: dark ? 0.28 : 0.16), width: 0.9),
                  boxShadow: MewShadows.soft(context),
                ),
                child: Icon(icon, size: 34, color: scheme.primary),
              ),
              const SizedBox(height: 18),
              Text(
                title,
                style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                textAlign: TextAlign.center,
              ),
              if (subtitle != null) ...[
                const SizedBox(height: 6),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 280),
                  child: Text(
                    subtitle!,
                    style: tt.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
                    textAlign: TextAlign.center,
                  ),
                ),
              ],
              if (action != null) ...[const SizedBox(height: 20), action!],
            ],
          ),
        ),
      ),
    );
  }
}

/// Action entry displayed inside [showMewPopoverMenu].
class MewPopoverAction<T> {
  const MewPopoverAction({
    required this.value,
    required this.icon,
    required this.label,
    this.destructive = false,
    this.accentColor,
    this.trailing,
  });

  final T value;
  final IconData icon;
  final String label;
  final bool destructive;
  final Color? accentColor;
  final Widget? trailing;
}

/// Shows a sleek, compact anchored floating popover menu positioned beside [anchorRect],
/// automatically flipping above/below and clamping inside viewport safe-area bounds.
Future<T?> showMewPopoverMenu<T>({
  required BuildContext context,
  required Rect anchorRect,
  required List<MewPopoverAction<T>> actions,
  double minWidth = 188,
  double maxWidth = 236,
  VoidCallback? onDismiss,
}) async {
  if (actions.isEmpty) return null;
  final theme = Theme.of(context);
  final dark = theme.brightness == Brightness.dark;
  final reduce = MewMotion.reduceMotion(context);
  final result = await showGeneralDialog<T>(
    context: context,
    barrierDismissible: true,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: Colors.black.withValues(alpha: dark ? 0.28 : 0.10),
    transitionDuration: reduce ? Duration.zero : MewMotion.fast,
    pageBuilder: (dialogContext, animation, secondaryAnimation) {
      final padding = MediaQuery.paddingOf(dialogContext);
      final screen = MediaQuery.sizeOf(dialogContext);
      final spaceBelow = (screen.height - padding.bottom - 12) - (anchorRect.bottom + 6);
      final spaceAbove = (anchorRect.top - 6) - (padding.top + 12);
      final preferBelow = spaceBelow >= 180 || spaceBelow >= spaceAbove;
      final alignment = preferBelow ? Alignment.topLeft : Alignment.bottomLeft;
      final maxHeight = math.max(120.0, screen.height - padding.top - padding.bottom - 24);

      return CustomSingleChildLayout(
        delegate: _MewPopoverLayoutDelegate(anchorRect: anchorRect, safePadding: padding, preferBelow: preferBelow),
        child: _MewPopoverCard<T>(
          actions: actions,
          minWidth: minWidth,
          maxWidth: maxWidth,
          maxHeight: maxHeight,
          scaleAlignment: alignment,
          animation: animation,
          reduceMotion: reduce,
        ),
      );
    },
  );
  onDismiss?.call();
  return result;
}

class _MewPopoverLayoutDelegate extends SingleChildLayoutDelegate {
  _MewPopoverLayoutDelegate({required this.anchorRect, required this.safePadding, required this.preferBelow});

  final Rect anchorRect;
  final EdgeInsets safePadding;
  final bool preferBelow;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) => BoxConstraints.loose(constraints.biggest);

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    const edgeMargin = 12.0;
    const gap = 6.0;
    final minX = safePadding.left + edgeMargin;
    final maxX = math.max(minX, size.width - safePadding.right - edgeMargin - childSize.width);
    final preferredX = anchorRect.right - childSize.width;
    final dx = (preferredX >= minX ? preferredX : anchorRect.left).clamp(minX, maxX);

    final minY = safePadding.top + edgeMargin;
    final maxY = math.max(minY, size.height - safePadding.bottom - edgeMargin - childSize.height);
    final belowY = anchorRect.bottom + gap;
    final aboveY = anchorRect.top - gap - childSize.height;
    final fitsBelow = belowY + childSize.height <= size.height - safePadding.bottom - edgeMargin;
    final fitsAbove = aboveY >= minY;
    final rawY = preferBelow
        ? (fitsBelow || !fitsAbove ? belowY : aboveY)
        : (fitsAbove || !fitsBelow ? aboveY : belowY);
    final dy = rawY.clamp(minY, maxY);
    return Offset(dx, dy);
  }

  @override
  bool shouldRelayout(_MewPopoverLayoutDelegate oldDelegate) =>
      oldDelegate.anchorRect != anchorRect ||
      oldDelegate.safePadding != safePadding ||
      oldDelegate.preferBelow != preferBelow;
}

class _MewPopoverCard<T> extends StatelessWidget {
  const _MewPopoverCard({
    required this.actions,
    required this.minWidth,
    required this.maxWidth,
    required this.maxHeight,
    required this.scaleAlignment,
    required this.animation,
    required this.reduceMotion,
  });

  final List<MewPopoverAction<T>> actions;
  final double minWidth;
  final double maxWidth;
  final double maxHeight;
  final Alignment scaleAlignment;
  final Animation<double> animation;
  final bool reduceMotion;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.resolve(theme);
    final dark = theme.brightness == Brightness.dark;

    final rows = <Widget>[];
    for (var i = 0; i < actions.length; i++) {
      final action = actions[i];
      if (action.destructive && i > 0 && !actions[i - 1].destructive) {
        rows.add(
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 10),
            child: Divider(height: 1, thickness: 0.6, color: mew.cardBorder.withValues(alpha: 0.8)),
          ),
        );
      }
      final fg = action.destructive ? scheme.error : (action.accentColor ?? scheme.onSurface);
      final iconFg = action.destructive ? scheme.error : (action.accentColor ?? scheme.onSurfaceVariant);
      rows.add(
        Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: MewRadius.rSm,
            onTap: () {
              HapticFeedback.selectionClick();
              Navigator.of(context).pop(action.value);
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Row(
                children: [
                  Icon(action.icon, size: 18, color: iconFg),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Text(
                      action.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(color: fg, fontWeight: FontWeight.w500, height: 1.2),
                    ),
                  ),
                  if (action.trailing != null) ...[const SizedBox(width: 8), action.trailing!],
                ],
              ),
            ),
          ),
        ),
      );
    }

    final card = Material(
      color: Colors.transparent,
      child: ConstrainedBox(
        constraints: BoxConstraints(minWidth: minWidth, maxWidth: maxWidth, maxHeight: maxHeight),
        child: Container(
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: mew.elevatedSurface,
            borderRadius: MewRadius.rLg,
            border: Border.all(color: mew.cardBorder.withValues(alpha: dark ? 0.92 : 0.95), width: 0.85),
            boxShadow: MewShadows.popover(context),
          ),
          child: SingleChildScrollView(
            child: IntrinsicWidth(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: rows,
              ),
            ),
          ),
        ),
      ),
    );

    if (reduceMotion) return card;
    final opacity = animation.drive(CurveTween(curve: MewMotion.decelerate));
    final scale = animation.drive(Tween<double>(begin: 0.92, end: 1.0).chain(CurveTween(curve: MewMotion.decelerate)));
    return FadeTransition(
      opacity: opacity,
      child: ScaleTransition(alignment: scaleAlignment, scale: scale, child: card),
    );
  }
}
