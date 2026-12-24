import 'package:flutter/material.dart';

import '../../core/accent_colors.dart';
import '../../core/i18n.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';

/// Collapsible 18-color accent picker shared by Settings and Display settings.
///
/// Starts collapsed by default to keep settings compact: displays the active
/// accent name, a 5-dot overlapping preview cluster, and an animated chevron.
/// Tapping the header smoothly expands an adaptive circular swatch grid
/// (3×6 on phones, 6×3 on wide layouts) with reduced-motion and `pumpAndSettle`
/// safety.
class CollapsibleAccentColorPicker extends StatefulWidget {
  const CollapsibleAccentColorPicker({
    super.key,
    required this.selectedIndex,
    required this.onSelected,
    this.initiallyExpanded = false,
    this.iconColor,
  });

  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final bool initiallyExpanded;
  final Color? iconColor;

  @override
  State<CollapsibleAccentColorPicker> createState() => _CollapsibleAccentColorPickerState();
}

class _CollapsibleAccentColorPickerState extends State<CollapsibleAccentColorPicker> {
  late bool _expanded = widget.initiallyExpanded;

  int get _normalizedIndex {
    final len = accentPresets.length;
    if (len == 0) return 0;
    return ((widget.selectedIndex % len) + len) % len;
  }

  List<Color> _previewDots(int activeIdx) {
    final len = accentPresets.length;
    if (len <= 5) return [for (final p in accentPresets) p.color];
    const offsets = [0, 3, 6, 10, 14];
    return [for (final offset in offsets) accentPresets[(activeIdx + offset) % len].color];
  }

  void _toggle() => setState(() => _expanded = !_expanded);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final isZh = I18n.isZh;
    final activeIdx = _normalizedIndex;
    final activePreset = accentPresets[activeIdx];
    final activeName = activePreset.label(isZh: isZh);
    final pillBg = scheme.surfaceContainerHigh.withValues(alpha: dark ? 0.68 : 0.78);
    final reduce = MewMotion.reduceMotion(context);
    final animDuration = MewMotion.duration(context, MewMotion.standard);
    final toggleHint = _expanded ? MewL10n.collapseColors : MewL10n.expandColors;
    final paletteBody = _expanded
        ? Padding(
            padding: const EdgeInsets.fromLTRB(12, 2, 12, 14),
            child: Container(
              key: const ValueKey('accent-picker-grid'),
              padding: const EdgeInsets.fromLTRB(10, 12, 10, 10),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHigh.withValues(alpha: dark ? 0.42 : 0.46),
                borderRadius: MewRadius.rMd,
                border: Border.all(color: mew.subtleBorder, width: 0.85),
              ),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final cols = constraints.maxWidth >= 460 ? 6 : 3;
                  final rows = (accentPresets.length / cols).ceil();
                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (var r = 0; r < rows; r++) ...[
                        if (r > 0) const SizedBox(height: 6),
                        Row(
                          children: [
                            for (var c = 0; c < cols; c++) ...[
                              if (c > 0) const SizedBox(width: 6),
                              Expanded(
                                child: r * cols + c < accentPresets.length
                                    ? _AccentSwatchTile(
                                        index: r * cols + c,
                                        preset: accentPresets[r * cols + c],
                                        selected: activeIdx == r * cols + c,
                                        isZh: isZh,
                                        onTap: () => widget.onSelected(r * cols + c),
                                      )
                                    : const SizedBox.shrink(),
                              ),
                            ],
                          ],
                        ),
                      ],
                    ],
                  );
                },
              ),
            ),
          )
        : const SizedBox(width: double.infinity, height: 0);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Tooltip(
          message: toggleHint,
          child: Semantics(
            button: true,
            expanded: _expanded,
            label: '${t('主题色', 'Accent color')}, $activeName, $toggleHint',
            child: InkWell(
              key: const ValueKey('accent-picker-toggle'),
              borderRadius: MewRadius.rMd,
              onTap: _toggle,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 14, 12),
                child: Row(
                  children: [
                    IconBadge(Icons.palette_outlined, color: widget.iconColor ?? activePreset.color),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            t('主题色', 'Accent color'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodyLarge?.copyWith(fontWeight: FontWeight.w500),
                          ),
                          const SizedBox(height: 2),
                          Row(
                            children: [
                              Container(
                                width: 9,
                                height: 9,
                                decoration: BoxDecoration(
                                  color: activePreset.color,
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: scheme.onSurface.withValues(alpha: dark ? 0.28 : 0.14),
                                    width: 0.75,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  '$activeName · ${MewL10n.accentCountLabel(accentPresets.length)}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.fromLTRB(7, 5, 5, 5),
                      decoration: BoxDecoration(
                        color: pillBg,
                        borderRadius: MewRadius.rPill,
                        border: Border.all(color: mew.cardBorder.withValues(alpha: 0.85), width: 0.8),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _MiniAccentCluster(colors: _previewDots(activeIdx), ringColor: pillBg),
                          const SizedBox(width: 4),
                          AnimatedRotation(
                            turns: _expanded ? 0.5 : 0.0,
                            duration: animDuration,
                            curve: MewMotion.decelerate,
                            child: Icon(Icons.keyboard_arrow_down_rounded, size: 18, color: scheme.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        if (reduce)
          paletteBody
        else
          AnimatedSize(
            duration: MewMotion.standard,
            curve: MewMotion.decelerate,
            alignment: Alignment.topCenter,
            clipBehavior: Clip.hardEdge,
            child: paletteBody,
          ),
      ],
    );
  }
}

class _MiniAccentCluster extends StatelessWidget {
  const _MiniAccentCluster({required this.colors, required this.ringColor});

  final List<Color> colors;
  final Color ringColor;

  @override
  Widget build(BuildContext context) {
    const dotSize = 13.0;
    const step = 8.5;
    final width = colors.isEmpty ? 0.0 : dotSize + (colors.length - 1) * step;
    return SizedBox(
      width: width,
      height: dotSize,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          for (var i = colors.length - 1; i >= 0; i--)
            Positioned(
              left: i * step,
              top: 0,
              child: Container(
                width: dotSize,
                height: dotSize,
                decoration: BoxDecoration(
                  color: colors[i],
                  shape: BoxShape.circle,
                  border: Border.all(color: ringColor, width: 1.5),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _AccentSwatchTile extends StatelessWidget {
  const _AccentSwatchTile({
    required this.index,
    required this.preset,
    required this.selected,
    required this.isZh,
    required this.onTap,
  });

  final int index;
  final AccentPreset preset;
  final bool selected;
  final bool isZh;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final fast = MewMotion.duration(context, MewMotion.fast);
    final label = preset.label(isZh: isZh);
    final color = preset.color;

    return Tooltip(
      message: label,
      child: Semantics(
        button: true,
        selected: selected,
        label: label,
        child: Pressable(
          key: ValueKey('accent-swatch-$index'),
          scale: 0.94,
          onTap: onTap,
          child: AnimatedContainer(
            duration: fast,
            curve: MewMotion.decelerate,
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 7),
            decoration: BoxDecoration(
              color: selected ? color.withValues(alpha: dark ? 0.22 : 0.12) : Colors.transparent,
              borderRadius: MewRadius.rSm,
              border: Border.all(
                color: selected ? color.withValues(alpha: dark ? 0.55 : 0.42) : Colors.transparent,
                width: 0.9,
              ),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                AnimatedContainer(
                  duration: fast,
                  curve: MewMotion.decelerate,
                  width: 34,
                  height: 34,
                  padding: EdgeInsets.all(selected ? 2.5 : 0),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: selected ? scheme.onSurface : Colors.transparent, width: 1.9),
                    boxShadow: selected
                        ? [BoxShadow(color: color.withValues(alpha: 0.36), blurRadius: 10, offset: const Offset(0, 3))]
                        : null,
                  ),
                  child: AnimatedScale(
                    scale: selected ? 1.0 : 0.92,
                    duration: fast,
                    curve: MewMotion.spring,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [Color.lerp(color, Colors.white, 0.16)!, color],
                        ),
                        shape: BoxShape.circle,
                        border: Border.all(color: Colors.white.withValues(alpha: dark ? 0.14 : 0.28), width: 0.7),
                      ),
                      child: selected ? const Icon(Icons.check_rounded, size: 16, color: Colors.white) : null,
                    ),
                  ),
                ),
                const SizedBox(height: 5),
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.labelSmall?.copyWith(
                    fontSize: 10.5,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    color: selected ? scheme.onSurface : scheme.onSurfaceVariant,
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
