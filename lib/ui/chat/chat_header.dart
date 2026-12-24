import 'package:flutter/material.dart';

import '../../core/i18n.dart';
import '../theme.dart';
import '../widgets/motion.dart';

/// Keep the message gradient visible between the floating controls.
class ChatHeader extends StatelessWidget implements PreferredSizeWidget {
  const ChatHeader({
    super.key,
    required this.title,
    required this.assistant,
    required this.model,
    required this.provider,
    required this.onDrawer,
    required this.onRename,
    required this.onModel,
    required this.onNew,
    required this.onMenu,
    required this.inMap,
    required this.hasMessages,
    required this.onCloseMap,
    this.focusReading = false,
  });

  final String title, assistant;
  final String? model, provider;
  final VoidCallback? onDrawer;
  final VoidCallback onRename, onModel, onNew, onCloseMap;
  final ValueChanged<String> onMenu;
  final bool inMap, hasMessages;
  final bool focusReading;

  @override
  Size get preferredSize => const Size.fromHeight(kToolbarHeight + 4);

  void _unfocusAnd(VoidCallback? callback) {
    FocusManager.instance.primaryFocus?.unfocus();
    callback?.call();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final leading = inMap || onDrawer != null;
    final subtitle = '${assistant.isEmpty ? 'MewBot' : assistant} / ${model ?? t('选择模型', 'Pick model')}';
    final vendor = provider?.isNotEmpty == true ? ' ($provider)' : '';
    final hint = t('切换模型', 'Switch model');
    final disableAnim = MewMotion.reduceMotion(context);

    return Material(
      color: Colors.transparent,
      child: SafeArea(
        bottom: false,
        child: SizedBox(
          height: preferredSize.height,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                if (leading) ...[
                  _HeaderActionButton(
                    key: ValueKey(inMap ? 'chat-header-back' : 'chat-header-drawer'),
                    tooltip: inMap ? t('返回对话', 'Back to chat') : t('对话列表', 'Chats'),
                    onTap: () => _unfocusAnd(inMap ? onCloseMap : onDrawer),
                    child: AnimatedSwitcher(
                      duration: disableAnim ? Duration.zero : MewMotion.fast,
                      switchInCurve: MewMotion.decelerate,
                      switchOutCurve: MewMotion.exit,
                      transitionBuilder: (child, animation) => FadeTransition(
                        opacity: animation,
                        child: ScaleTransition(scale: Tween(begin: 0.82, end: 1.0).animate(animation), child: child),
                      ),
                      child: inMap
                          ? CustomPaint(
                              key: const ValueKey('glyph-back'),
                              size: const Size.square(20),
                              painter: _BackGlyphPainter(color: colors.onSurface),
                            )
                          : CustomPaint(
                              key: const ValueKey('glyph-sidebar'),
                              size: const Size.square(20),
                              painter: _SidebarGlyphPainter(color: colors.onSurface, accent: colors.primary),
                            ),
                    ),
                  ),
                  const SizedBox(width: 10),
                ],
                Expanded(
                  child: MediaQuery.withClampedTextScaling(
                    maxScaleFactor: 1.25,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        InkWell(
                          onTap: hasMessages ? () => _unfocusAnd(onRename) : null,
                          borderRadius: MewRadius.rXs,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 1),
                            child: Text(
                              title.isEmpty ? t('新对话', 'New chat') : title,
                              key: const ValueKey('chat-title'),
                              style: theme.textTheme.titleSmall?.copyWith(
                                fontSize: 15.5,
                                fontWeight: FontWeight.w700,
                                letterSpacing: -0.25,
                                height: 1.25,
                              ),
                              overflow: TextOverflow.ellipsis,
                              maxLines: 1,
                            ),
                          ),
                        ),
                        const SizedBox(height: 2),
                        Tooltip(
                          message: '$hint · $subtitle$vendor',
                          child: LayoutBuilder(
                            builder: (context, box) => Material(
                              color: mew.glassSurface.withValues(alpha: dark ? 0.82 : 0.90),
                              shape: StadiumBorder(
                                side: BorderSide(color: mew.cardBorder.withValues(alpha: 0.82), width: 0.75),
                              ),
                              clipBehavior: Clip.antiAlias,
                              child: InkWell(
                                key: const ValueKey('chat-header-model'),
                                onTap: () => _unfocusAnd(onModel),
                                child: Padding(
                                  padding: const EdgeInsets.fromLTRB(9, 3, 6, 3),
                                  child: DefaultTextStyle(
                                    style: theme.textTheme.labelSmall!.copyWith(
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.w500,
                                      height: 1.25,
                                      letterSpacing: 0.05,
                                      color: colors.onSurfaceVariant,
                                    ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Container(
                                          width: 6,
                                          height: 6,
                                          decoration: BoxDecoration(
                                            color: model == null ? colors.outline : colors.primary,
                                            shape: BoxShape.circle,
                                          ),
                                        ),
                                        const SizedBox(width: 5),
                                        Flexible(child: Text(subtitle)),
                                        if (vendor.isNotEmpty)
                                          ConstrainedBox(
                                            constraints: BoxConstraints(maxWidth: box.maxWidth * 0.4),
                                            child: Text(vendor),
                                          ),
                                        const SizedBox(width: 2),
                                        Icon(
                                          Icons.keyboard_arrow_down_rounded,
                                          size: 13,
                                          color: colors.onSurfaceVariant.withValues(alpha: 0.8),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                _HeaderActionButton(
                  key: const ValueKey('chat-header-new'),
                  tooltip: t('新对话', 'New chat'),
                  onTap: () => _unfocusAnd(onNew),
                  child: CustomPaint(
                    size: const Size.square(19),
                    painter: _NewChatGlyphPainter(color: colors.onSurface, accent: colors.primary),
                  ),
                ),
                const SizedBox(width: 6),
                _HeaderActionButton(
                  key: const ValueKey('chat-header-more'),
                  tooltip: t('更多', 'More'),
                  onTap: () {
                    FocusManager.instance.primaryFocus?.unfocus();
                    _showMenu(context);
                  },
                  child: CustomPaint(
                    size: const Size.square(19),
                    painter: _MoreDotsGlyphPainter(color: colors.onSurface),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _showMenu(BuildContext context) async {
    final menu = <(String, IconData, String)>[
      if (hasMessages) ...[
        (
          'map',
          inMap ? Icons.forum_outlined : Icons.map_outlined,
          inMap ? t('返回对话', 'Back to chat') : t('对话地图', 'Conversation map'),
        ),
        ('search', Icons.search_rounded, t('搜索消息', 'Search messages')),
        ('branch', Icons.call_split_rounded, MewL10n.branchConversation),
        (
          'focus',
          focusReading ? Icons.fullscreen_exit_rounded : Icons.chrome_reader_mode_outlined,
          focusReading ? MewL10n.exitFocusMode : MewL10n.focusReadingMode,
        ),
        ('export', Icons.ios_share_rounded, t('导出对话', 'Export chat')),
      ],
      ('style', Icons.auto_fix_high_rounded, MewL10n.responseStyleTitle),
      ('prompt', Icons.tune_rounded, t('本对话系统提示词', 'Chat system prompt')),
      ('usage', Icons.data_usage_rounded, t('用量统计', 'Token usage')),
      if (hasMessages) ('delete', Icons.delete_outline_rounded, t('删除对话', 'Delete chat')),
    ];
    final action = await showGeneralDialog<String>(
      context: context,
      barrierDismissible: true,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      barrierColor: Colors.transparent,
      transitionDuration: MewMotion.duration(context, MewMotion.fast),
      pageBuilder: (context, _, _) => _ChatMenu(items: menu),
      transitionBuilder: (context, animation, _, child) {
        final progress = animation.drive(CurveTween(curve: MewMotion.decelerate));
        // Match the toolbar's safe area and right inset, even after rotation.
        return SafeArea(
          child: Padding(
            padding: EdgeInsets.fromLTRB(12, preferredSize.height + 2, 12, 12),
            child: Align(
              alignment: Alignment.topRight,
              child: FadeTransition(
                opacity: progress,
                child: ScaleTransition(
                  alignment: const Alignment(0.84, -1),
                  scale: progress.drive(Tween(begin: 0.92, end: 1.0)),
                  child: child,
                ),
              ),
            ),
          ),
        );
      },
    );
    if (context.mounted && action != null) onMenu(action);
  }
}

/// Tactile soft-tonal circular icon button with subtle rim & shadow.
class _HeaderActionButton extends StatelessWidget {
  const _HeaderActionButton({super.key, required this.tooltip, required this.onTap, required this.child});

  final String tooltip;
  final VoidCallback? onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;

    return Semantics(
      button: true,
      enabled: onTap != null,
      label: tooltip,
      child: Tooltip(
        message: tooltip,
        child: MewPressScale(
          onTap: onTap,
          scale: 0.90,
          child: Container(
            width: 39,
            height: 39,
            decoration: BoxDecoration(
              color: mew.glassSurface.withValues(alpha: dark ? 0.9 : 0.95),
              shape: BoxShape.circle,
              border: Border.all(color: mew.cardBorder.withValues(alpha: dark ? 0.88 : 0.92), width: 0.85),
              boxShadow: MewShadows.soft(context),
            ),
            child: Center(child: child),
          ),
        ),
      ),
    );
  }
}

class _ChatMenu extends StatelessWidget {
  const _ChatMenu({required this.items});
  final List<(String, IconData, String)> items;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    const radius = BorderRadius.all(Radius.circular(26));
    return Semantics(
      namesRoute: true,
      label: MaterialLocalizations.of(context).popupMenuLabel,
      child: Container(
        key: const ValueKey('chat-menu'),
        width: 88 + MediaQuery.textScalerOf(context).scale(128),
        decoration: BoxDecoration(borderRadius: radius, boxShadow: MewShadows.popover(context)),
        child: Material(
          color: mew.elevatedSurface,
          shape: RoundedRectangleBorder(
            borderRadius: radius,
            side: BorderSide(color: mew.cardBorder.withValues(alpha: dark ? 0.92 : 0.95), width: 0.9),
          ),
          clipBehavior: Clip.antiAlias,
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(7),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final (action, icon, label) in items) ...[
                  if (action == 'delete' || (action == 'style' && items.first.$1 != 'style'))
                    Divider(height: 9, indent: 10, endIndent: 10, color: mew.cardBorder.withValues(alpha: 0.8)),
                  InkWell(
                    borderRadius: MewRadius.rSm,
                    onTap: () => Navigator.pop(context, action),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 42),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                        child: Row(
                          children: [
                            Container(
                              width: 30,
                              height: 30,
                              decoration: BoxDecoration(
                                color: (action == 'delete' ? colors.error : colors.primary).withValues(alpha: 0.11),
                                shape: BoxShape.circle,
                              ),
                              child: Icon(icon, size: 16.5, color: action == 'delete' ? colors.error : colors.primary),
                            ),
                            const SizedBox(width: 11),
                            Expanded(
                              child: Text(
                                label,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  fontSize: 13.5,
                                  color: action == 'delete' ? colors.error : colors.onSurface,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Minimal sidebar panel glyph: clean rounded frame with subtle tinted rail.
class _SidebarGlyphPainter extends CustomPainter {
  const _SidebarGlyphPainter({required this.color, required this.accent});
  final Color color;
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final rect = Rect.fromLTWH(w * 0.08, h * 0.14, w * 0.84, h * 0.72);
    final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(4.4));
    final splitX = rect.left + rect.width * 0.36;

    // Soft accent wash inside the left sidebar rail.
    canvas.save();
    canvas.clipRRect(rrect);
    canvas.drawRect(
      Rect.fromLTRB(rect.left, rect.top, splitX, rect.bottom),
      Paint()..color = accent.withValues(alpha: 0.18),
    );
    canvas.restore();

    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.65
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    canvas.drawRRect(rrect, stroke);
    canvas.drawLine(Offset(splitX, rect.top + 0.6), Offset(splitX, rect.bottom - 0.6), stroke);

    // Two crisp micro lines inside the rail suggesting conversation items.
    final dash = Paint()
      ..color = color.withValues(alpha: 0.82)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.45
      ..strokeCap = StrokeCap.round;
    final dashLeft = rect.left + 2.4;
    final dashRight = splitX - 2.2;
    if (dashRight > dashLeft) {
      canvas.drawLine(
        Offset(dashLeft, rect.top + rect.height * 0.35),
        Offset(dashRight, rect.top + rect.height * 0.35),
        dash,
      );
      canvas.drawLine(
        Offset(dashLeft, rect.top + rect.height * 0.63),
        Offset(dashLeft + (dashRight - dashLeft) * 0.72, rect.top + rect.height * 0.63),
        dash,
      );
    }
  }

  @override
  bool shouldRepaint(_SidebarGlyphPainter oldDelegate) => oldDelegate.color != color || oldDelegate.accent != accent;
}

/// Refined back-arrow glyph shown when returning from the conversation map.
class _BackGlyphPainter extends CustomPainter {
  const _BackGlyphPainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final cy = h * 0.5;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.8
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final chevron = Path()
      ..moveTo(w * 0.47, h * 0.24)
      ..lineTo(w * 0.21, cy)
      ..lineTo(w * 0.47, h * 0.76);
    canvas.drawPath(chevron, paint);
    canvas.drawLine(Offset(w * 0.25, cy), Offset(w * 0.80, cy), paint);
  }

  @override
  bool shouldRepaint(_BackGlyphPainter oldDelegate) => oldDelegate.color != color;
}

/// Modern compose / new-chat glyph: open rounded square + sleek diagonal stylus.
class _NewChatGlyphPainter extends CustomPainter {
  const _NewChatGlyphPainter({required this.color, required this.accent});
  final Color color;
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final left = w * 0.13;
    final top = h * 0.19;
    final right = w * 0.81;
    final bottom = h * 0.87;
    const r = 4.0;

    final boxStroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.65
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final box = Path()
      ..moveTo(w * 0.54, top)
      ..lineTo(left + r, top)
      ..quadraticBezierTo(left, top, left, top + r)
      ..lineTo(left, bottom - r)
      ..quadraticBezierTo(left, bottom, left + r, bottom)
      ..lineTo(right - r, bottom)
      ..quadraticBezierTo(right, bottom, right, bottom - r)
      ..lineTo(right, h * 0.46);
    canvas.drawPath(box, boxStroke);

    // Sleek stylus dipping diagonally into the open top-right corner.
    final pen = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.75
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(Offset(w * 0.48, h * 0.52), Offset(w * 0.85, h * 0.15), pen);

    // Subtle accent glint at the stylus tip.
    canvas.drawCircle(Offset(w * 0.45, h * 0.55), 1.35, Paint()..color = accent);
  }

  @override
  bool shouldRepaint(_NewChatGlyphPainter oldDelegate) => oldDelegate.color != color || oldDelegate.accent != accent;
}

/// Three crisp, evenly balanced horizontal dots for the overflow menu.
class _MoreDotsGlyphPainter extends CustomPainter {
  const _MoreDotsGlyphPainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = color;
    final cy = size.height * 0.5;
    final r = 1.55;
    for (final x in [size.width * 0.22, size.width * 0.50, size.width * 0.78]) {
      canvas.drawCircle(Offset(x, cy), r, paint);
    }
  }

  @override
  bool shouldRepaint(_MoreDotsGlyphPainter oldDelegate) => oldDelegate.color != color;
}
