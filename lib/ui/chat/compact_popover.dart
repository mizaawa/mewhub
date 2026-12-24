import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme.dart';
import '../widgets/motion.dart';

/// One compact action row rendered inside [showAnchoredPopoverMenu].
class CompactPopoverAction<T> {
  const CompactPopoverAction({
    required this.value,
    required this.icon,
    required this.label,
    this.key,
    this.destructive = false,
    this.dividerBefore = false,
  });

  final T value;
  final IconData icon;
  final String label;
  final Key? key;
  final bool destructive;
  final bool dividerBefore;
}

/// Computes the global bounding rect of [context]'s render box for anchoring.
Rect anchorRectOf(BuildContext context) {
  final render = context.findRenderObject();
  if (render is RenderBox && render.hasSize && render.attached) {
    return render.localToGlobal(Offset.zero) & render.size;
  }
  final size = MediaQuery.sizeOf(context);
  return Rect.fromCenter(center: Offset(size.width / 2, size.height / 2), width: 48, height: 48);
}

/// Displays a compact, anchored floating context menu positioned right next to
/// [anchorRect] and clamped strictly within the viewport safe area.
Future<T?> showAnchoredPopoverMenu<T>(
  BuildContext context, {
  required Rect anchorRect,
  required List<CompactPopoverAction<T>> actions,
  Key? menuKey,
  double? preferredWidth,
  bool alignRight = false,
}) async {
  if (actions.isEmpty) return null;
  FocusManager.instance.primaryFocus?.unfocus();
  final theme = Theme.of(context);
  final dark = theme.brightness == Brightness.dark;
  final disableAnim = MewMotion.reduceMotion(context);
  final media = MediaQuery.of(context);
  final availableBelow =
      media.size.height - math.max(media.padding.bottom, media.viewInsets.bottom) - anchorRect.bottom;
  final estimatedHeight = actions.length * 42.0 + 24.0;
  final openUpward = availableBelow < estimatedHeight && anchorRect.top > availableBelow;

  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: true,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: Colors.black.withValues(alpha: dark ? 0.26 : 0.08),
    transitionDuration: disableAnim ? Duration.zero : MewMotion.fast,
    pageBuilder: (dialogContext, _, _) => _AnchoredPopoverScaffold<T>(
      anchorRect: anchorRect,
      actions: actions,
      menuKey: menuKey,
      preferredWidth: preferredWidth,
      alignRight: alignRight,
    ),
    transitionBuilder: (dialogContext, animation, _, child) {
      if (disableAnim) return child;
      final progress = animation.drive(CurveTween(curve: MewMotion.decelerate));
      return FadeTransition(
        opacity: progress,
        child: ScaleTransition(
          alignment: Alignment(alignRight ? 0.65 : -0.45, openUpward ? 0.6 : -0.6),
          scale: progress.drive(Tween<double>(begin: 0.92, end: 1.0)),
          child: child,
        ),
      );
    },
  );
}

class _AnchoredPopoverScaffold<T> extends StatelessWidget {
  const _AnchoredPopoverScaffold({
    required this.anchorRect,
    required this.actions,
    this.menuKey,
    this.preferredWidth,
    required this.alignRight,
  });

  final Rect anchorRect;
  final List<CompactPopoverAction<T>> actions;
  final Key? menuKey;
  final double? preferredWidth;
  final bool alignRight;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final safeInsets = EdgeInsets.fromLTRB(
      media.padding.left + 10,
      media.padding.top + 10,
      media.padding.right + 10,
      math.max(media.padding.bottom, media.viewInsets.bottom) + 10,
    );
    final maxWidth = math.max(176.0, media.size.width - safeInsets.horizontal);
    final width = (preferredWidth ?? (96 + media.textScaler.scale(112))).clamp(176.0, maxWidth);

    return Material(
      type: MaterialType.transparency,
      child: CustomSingleChildLayout(
        delegate: _AnchoredPopoverLayoutDelegate(
          anchorRect: anchorRect,
          safeInsets: safeInsets,
          alignRight: alignRight,
        ),
        child: _CompactPopoverCard<T>(key: menuKey, width: width, actions: actions),
      ),
    );
  }
}

class _AnchoredPopoverLayoutDelegate extends SingleChildLayoutDelegate {
  const _AnchoredPopoverLayoutDelegate({required this.anchorRect, required this.safeInsets, required this.alignRight});

  final Rect anchorRect;
  final EdgeInsets safeInsets;
  final bool alignRight;

  static const _gap = 6.0;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) => BoxConstraints(
    maxWidth: math.max(0, constraints.maxWidth - safeInsets.horizontal),
    maxHeight: math.max(0, constraints.maxHeight - safeInsets.vertical),
  );

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final minX = safeInsets.left;
    final maxX = math.max(minX, size.width - safeInsets.right - childSize.width);
    final preferredX = alignRight ? anchorRect.right - childSize.width : anchorRect.left + 12;
    final x = preferredX.clamp(minX, maxX);

    final minY = safeInsets.top;
    final maxY = math.max(minY, size.height - safeInsets.bottom - childSize.height);
    final belowY = anchorRect.bottom + _gap;
    final aboveY = anchorRect.top - _gap - childSize.height;

    final double y;
    if (belowY <= maxY) {
      y = belowY.clamp(minY, maxY);
    } else if (aboveY >= minY) {
      y = aboveY.clamp(minY, maxY);
    } else {
      y = (belowY - maxY).abs() <= (minY - aboveY).abs() ? maxY : minY;
    }
    return Offset(x, y);
  }

  @override
  bool shouldRelayout(_AnchoredPopoverLayoutDelegate oldDelegate) =>
      oldDelegate.anchorRect != anchorRect ||
      oldDelegate.safeInsets != safeInsets ||
      oldDelegate.alignRight != alignRight;
}

class _CompactPopoverCard<T> extends StatelessWidget {
  const _CompactPopoverCard({super.key, required this.width, required this.actions});

  final double width;
  final List<CompactPopoverAction<T>> actions;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    const radius = MewRadius.rMd;

    return Semantics(
      namesRoute: true,
      label: MaterialLocalizations.of(context).popupMenuLabel,
      child: Container(
        width: width,
        decoration: BoxDecoration(borderRadius: radius, boxShadow: MewShadows.popover(context)),
        child: Material(
          color: mew.elevatedSurface,
          shape: RoundedRectangleBorder(
            borderRadius: radius,
            side: BorderSide(color: mew.cardBorder.withValues(alpha: dark ? 0.92 : 0.95), width: 0.9),
          ),
          clipBehavior: Clip.antiAlias,
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(6),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final action in actions) ...[
                  if (action.dividerBefore)
                    Divider(height: 9, indent: 10, endIndent: 10, color: mew.cardBorder.withValues(alpha: 0.8)),
                  _PopoverRow<T>(action: action),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _PopoverRow<T> extends StatelessWidget {
  const _PopoverRow({required this.action});

  final CompactPopoverAction<T> action;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final accent = action.destructive ? scheme.error : scheme.primary;
    final textColor = action.destructive ? scheme.error : scheme.onSurface;
    return InkWell(
      key: action.key,
      borderRadius: MewRadius.rSm,
      onTap: () {
        HapticFeedback.selectionClick();
        Navigator.of(context).pop(action.value);
      },
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 40),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
          child: Row(
            children: [
              Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(color: accent.withValues(alpha: 0.11), shape: BoxShape.circle),
                child: Icon(action.icon, size: 16, color: accent),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  action.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w500,
                    color: textColor,
                    height: 1.25,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
