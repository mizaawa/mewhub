import 'package:flutter/material.dart';

import '../../core/i18n.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';

class UserProfileHeader extends StatefulWidget {
  const UserProfileHeader({super.key, required this.name, required this.avatar, required this.onTap});

  final String name;
  final String avatar;
  final VoidCallback onTap;

  @override
  State<UserProfileHeader> createState() => _UserProfileHeaderState();
}

class _UserProfileHeaderState extends State<UserProfileHeader> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final displayName = widget.name.trim().isEmpty ? 'Mew' : widget.name.trim();
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
      child: AnimatedScale(
        scale: _pressed ? 0.985 : 1.0,
        duration: MewMotion.duration(context, MewMotion.instant),
        curve: MewMotion.decelerate,
        child: DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: MewRadius.rMd,
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                Color.alphaBlend(Colors.white.withValues(alpha: dark ? 0.055 : 0.65), mew.cardSurface),
                mew.cardSurface,
              ],
            ),
            border: Border.all(color: mew.cardBorder.withValues(alpha: dark ? 0.90 : 0.88), width: 0.9),
            boxShadow: MewShadows.soft(context),
          ),
          child: Material(
            color: Colors.transparent,
            shape: const RoundedRectangleBorder(borderRadius: MewRadius.rMd),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              key: const ValueKey('user-profile-header'),
              hoverColor: scheme.primary.withValues(alpha: dark ? 0.09 : 0.045),
              onTap: widget.onTap,
              onHighlightChanged: (v) {
                if (_pressed != v) setState(() => _pressed = v);
              },
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                child: Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(2.5),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(color: scheme.primary.withValues(alpha: 0.32), width: 1.5),
                      ),
                      child: ClipOval(
                        child: AvatarView(value: widget.avatar, fallback: displayName, size: 46),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleSmall?.copyWith(
                              fontSize: 15.5,
                              fontWeight: FontWeight.w700,
                              letterSpacing: -0.2,
                              height: 1.2,
                            ),
                          ),
                          const SizedBox(height: 2.5),
                          Text(
                            _greeting(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.2),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      width: 32,
                      height: 32,
                      decoration: BoxDecoration(
                        color: mew.accentSoft.withValues(alpha: dark ? 0.85 : 0.95),
                        shape: BoxShape.circle,
                        border: Border.all(color: mew.cardBorder.withValues(alpha: 0.72), width: 0.75),
                      ),
                      child: Center(
                        child: CustomPaint(
                          size: const Size.square(15),
                          painter: _ProfileEditGlyphPainter(color: scheme.primary),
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
    );
  }

  String _greeting() {
    final hour = DateTime.now().hour;
    if (hour < 12) return t('早上好', 'Good morning');
    if (hour < 18) return t('下午好', 'Good afternoon');
    return t('晚上好', 'Good evening');
  }
}

/// Minimal stylus glyph indicating the profile card can be edited.
class _ProfileEditGlyphPainter extends CustomPainter {
  const _ProfileEditGlyphPainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final pen = Path()
      ..moveTo(w * 0.20, h * 0.80)
      ..lineTo(w * 0.27, h * 0.57)
      ..lineTo(w * 0.69, h * 0.15)
      ..quadraticBezierTo(w * 0.77, h * 0.08, w * 0.85, h * 0.16)
      ..quadraticBezierTo(w * 0.92, h * 0.23, w * 0.85, h * 0.31)
      ..lineTo(w * 0.43, h * 0.73)
      ..close();
    canvas.drawPath(pen, paint);
    canvas.drawLine(Offset(w * 0.57, h * 0.27), Offset(w * 0.73, h * 0.43), paint);
  }

  @override
  bool shouldRepaint(_ProfileEditGlyphPainter oldDelegate) => oldDelegate.color != color;
}
