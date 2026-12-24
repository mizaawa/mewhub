import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import '../../ai/provider_config.dart';
import '../../core/i18n.dart';
import '../../core/site_icon.dart';
import '../../data/provider_branding.dart';
import '../theme.dart';

/// Circular provider emblem badge with edge-to-edge HD artwork rendering,
/// light/dark hairline rim calibration, soft specular sheen, and jewel-gradient
/// typographic monogram fallback for custom providers.
class ProviderLogo extends StatefulWidget {
  const ProviderLogo({super.key, required this.provider, this.size = 42, this.showStatusDot = false});

  final ProviderConfig provider;
  final double size;

  /// When true, renders a subtle configured/active status dot on the lower-right corner.
  final bool showStatusDot;

  @override
  State<ProviderLogo> createState() => _ProviderLogoState();
}

class _ProviderLogoState extends State<ProviderLogo> {
  http.Client? _client;
  Future<Uint8List?>? _liveIcon;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void didUpdateWidget(ProviderLogo oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.provider.isZako != widget.provider.isZako) _refresh();
  }

  void _refresh() {
    _client?.close();
    _client = widget.provider.isZako ? http.Client() : null;
    _liveIcon = _client == null ? null : loadSiteIcon(Uri.parse(zakoBaseUrl), client: _client);
  }

  @override
  void dispose() {
    _client?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.provider;
    final size = widget.size;
    final brightness = Theme.of(context).brightness;
    final dark = brightness == Brightness.dark;
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    final style = p.brandStyle;
    final asset = p.iconAsset;
    const shape = CircleBorder();
    final rimColor = _rimColor(style, dark, scheme);

    Widget content;
    if (asset == null) {
      content = _MonogramContent(monogram: p.monogram, size: size, dark: dark);
    } else {
      content = _buildAssetContent(asset, style, size, dark);
    }

    final tile = Container(
      width: size,
      height: size,
      decoration: ShapeDecoration(
        gradient: style.gradientFor(brightness),
        shape: shape,
        shadows: [
          BoxShadow(
            color: dark
                ? Colors.black.withValues(alpha: 0.36)
                : style.accent.withValues(alpha: style.surface == ProviderIconSurface.monogram ? 0.26 : 0.16),
            blurRadius: size * 0.24,
            offset: Offset(0, size * 0.06),
          ),
        ],
      ),
      child: ClipPath(
        clipper: const ShapeBorderClipper(shape: shape),
        child: Stack(
          fit: StackFit.expand,
          children: [
            content,
            // Delicate top-edge specular sheen for tactile spherical glass depth.
            IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    stops: const [0.0, 0.38, 1.0],
                    colors: [
                      Colors.white.withValues(alpha: dark ? 0.10 : 0.18),
                      Colors.white.withValues(alpha: 0.0),
                      Colors.black.withValues(alpha: dark ? 0.10 : 0.03),
                    ],
                  ),
                ),
              ),
            ),
            // Crisp inner hairline rim calibrated for light pearl and dark obsidian artwork.
            IgnorePointer(
              child: DecoratedBox(
                decoration: ShapeDecoration(
                  shape: CircleBorder(
                    side: BorderSide(color: rimColor, width: dark ? 1.0 : 0.95),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );

    Widget result = Semantics(label: '${p.name} logo', image: true, child: tile);

    if (widget.showStatusDot) {
      final hasKey = p.keys.isNotEmpty;
      final active = p.enabled && hasKey;
      final dotColor = active
          ? mew.success
          : p.enabled
          ? mew.warning
          : scheme.outline;
      final dotSize = (size * 0.25).clamp(9.5, 12.5);
      result = Stack(
        clipBehavior: Clip.none,
        children: [
          result,
          Positioned(
            right: -0.5,
            bottom: -0.5,
            child: Container(
              width: dotSize,
              height: dotSize,
              decoration: BoxDecoration(
                color: dotColor,
                shape: BoxShape.circle,
                border: Border.all(color: scheme.surfaceContainerLowest, width: 1.8),
              ),
            ),
          ),
        ],
      );
    }

    return result;
  }

  Color _rimColor(ProviderBrandStyle style, bool dark, ColorScheme scheme) => switch (style.surface) {
    ProviderIconSurface.darkBadge => dark ? Colors.white.withValues(alpha: 0.20) : Colors.black.withValues(alpha: 0.10),
    ProviderIconSurface.lightMonochromeBadge =>
      dark ? Colors.white.withValues(alpha: 0.16) : style.accent.withValues(alpha: 0.24),
    ProviderIconSurface.fullBleedArt => switch (style.backdropTone) {
      ProviderBackdropTone.light => dark ? Colors.white.withValues(alpha: 0.18) : style.accent.withValues(alpha: 0.26),
      ProviderBackdropTone.dark => dark ? Colors.white.withValues(alpha: 0.22) : Colors.black.withValues(alpha: 0.12),
      ProviderBackdropTone.vibrant =>
        dark ? Colors.white.withValues(alpha: 0.18) : style.accent.withValues(alpha: 0.30),
    },
    ProviderIconSurface.monogram => dark ? Colors.white.withValues(alpha: 0.22) : Colors.white.withValues(alpha: 0.38),
    ProviderIconSurface.tintedGlyph =>
      dark ? style.accent.withValues(alpha: 0.34) : style.accent.withValues(alpha: 0.22),
  };

  Widget _buildAssetContent(String asset, ProviderBrandStyle style, double size, bool dark) {
    final fit = style.surface == ProviderIconSurface.fullBleedArt ? BoxFit.cover : BoxFit.contain;
    Widget buildFallback() => Image.asset(asset, fit: fit, filterQuality: FilterQuality.high);

    Widget image = _liveIcon == null
        ? buildFallback()
        : FutureBuilder<Uint8List?>(
            future: _liveIcon,
            builder: (context, snapshot) => snapshot.data == null
                ? buildFallback()
                : Image.memory(
                    snapshot.data!,
                    fit: fit,
                    filterQuality: FilterQuality.high,
                    errorBuilder: (_, _, _) => buildFallback(),
                  ),
          );

    if (dark && style.darkColorMatrix != null) {
      image = ColorFiltered(colorFilter: ColorFilter.matrix(style.darkColorMatrix!), child: image);
    }

    if (style.assetScale != 1.0) {
      image = Transform.scale(scale: style.assetScale, child: image);
    }

    final pad = size * style.paddingFraction;
    if (pad > 0) {
      image = Padding(padding: EdgeInsets.all(pad), child: image);
    }
    return image;
  }
}

class _MonogramContent extends StatelessWidget {
  const _MonogramContent({required this.monogram, required this.size, required this.dark});

  final String monogram;
  final double size;
  final bool dark;

  @override
  Widget build(BuildContext context) {
    final isTwo = monogram.characters.length >= 2;
    return Stack(
      fit: StackFit.expand,
      children: [
        // Soft orbital highlight & depth orbs tailored to the circular silhouette.
        Positioned(
          top: -size * 0.26,
          right: -size * 0.22,
          child: Container(
            width: size * 0.76,
            height: size * 0.76,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: Colors.white.withValues(alpha: dark ? 0.12 : 0.18),
            ),
          ),
        ),
        Positioned(
          bottom: -size * 0.32,
          left: -size * 0.24,
          child: Container(
            width: size * 0.68,
            height: size * 0.68,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: Colors.black.withValues(alpha: dark ? 0.18 : 0.08),
            ),
          ),
        ),
        Center(
          child: Text(
            monogram,
            maxLines: 1,
            style: TextStyle(
              fontSize: size * (isTwo ? 0.34 : 0.43),
              fontWeight: FontWeight.w800,
              letterSpacing: isTwo ? -0.4 : 0,
              height: 1.0,
              color: const Color(0xFFFFFDF9),
              shadows: [Shadow(color: Colors.black.withValues(alpha: 0.22), blurRadius: 4, offset: const Offset(0, 1))],
            ),
          ),
        ),
      ],
    );
  }
}

class OfficialProviderTag extends StatelessWidget {
  const OfficialProviderTag({super.key});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
      decoration: BoxDecoration(
        color: scheme.primaryContainer,
        borderRadius: MewRadius.rPill,
        border: Border.all(color: scheme.primary.withValues(alpha: 0.24), width: 0.8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.verified_rounded, size: 11.5, color: scheme.primary),
          const SizedBox(width: 3),
          Text(
            t('官方', 'Official'),
            style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: scheme.onPrimaryContainer),
          ),
        ],
      ),
    );
  }
}
