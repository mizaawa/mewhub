import 'package:animations/animations.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/accent_colors.dart';

/// MewHub palette: warm milk-white surfaces with a soft caramel / latte accent.
///
/// These are the colours as designed around Caramel. Every theme reads them
/// through [mewRetint], so surfaces, text and lines follow the chosen accent.
class MewColors {
  static const cream = Color(0xFFFBF7F1);
  static const milk = Color(0xFFFFFDF9);
  static const porcelain = Color(0xFFF4EEE5);
  static const oat = Color(0xFFEAE1D4);
  static const latte = Color(0xFFC9A27E);
  static const caramel = Color(0xFFB07D52);
  static const cocoa = Color(0xFF4A3B30);
  static const ink = Color(0xFF2B2420);
  static const mute = Color(0xFF8C7E72);

  static const nightBase = Color(0xFF16130F);
  static const nightSurface = Color(0xFF201C17);
  static const nightRaised = Color(0xFF2A251F);
  static const nightLine = Color(0xFF3A332B);

  static const accents = accentColors;
  static const presets = accentPresets;
  static const accentNames = accentColorNames;
  static AccentPreset presetAt(int index) => accentPresetAt(index);
}

/// Moves a colour designed around Caramel to the same place around [accent]:
/// the hue turns with the accent and the saturation scales with the accent's,
/// while lightness and alpha stay, so contrast carries over. Caramel itself and
/// colourless white, black and greys come back unchanged.
Color mewRetint(Color designed, Color accent) {
  if (accent == MewColors.caramel) return designed;
  final source = HSLColor.fromColor(designed);
  if (source.saturation == 0) return designed;
  final from = HSLColor.fromColor(MewColors.caramel);
  final to = HSLColor.fromColor(accent);
  return source
      .withHue((source.hue + to.hue - from.hue) % 360)
      .withSaturation(clampDouble(source.saturation * to.saturation / from.saturation, 0, 1))
      .toColor();
}

/// MewHub colours drawn outside the Material [ColorScheme], tinted for the
/// accent exactly like the scheme's surfaces.
@immutable
class MewThemeColors extends ThemeExtension<MewThemeColors> {
  const MewThemeColors({
    required this.accentGlow,
    required this.accentPartner,
    required this.ambientWarm,
    required this.ambientCool,
    required this.codeSurface,
    required this.inlineCode,
    required this.toastSurface,
    required this.plotSeries,
    this.cardSurface = MewColors.milk,
    this.cardBorder = const Color(0xFFE7DDD0),
    this.subtleBorder = const Color(0xFFF0E7DB),
    this.elevatedSurface = const Color(0xFFFFFEFC),
    this.glassSurface = const Color(0xFFFFFCF7),
    this.accentSoft = const Color(0xFFF5ECE3),
    this.success = const Color(0xFF2E8B57),
    this.warning = const Color(0xFFC47F17),
    this.shadowColor = const Color(0xFF6B4E33),
  });

  factory MewThemeColors.forAccent(Color accent, Brightness brightness) {
    final dark = brightness == Brightness.dark;
    Color tone(Color designed) => mewRetint(designed, accent);
    final night = tone(MewColors.nightBase);
    return MewThemeColors(
      accentGlow: tone(const Color(0xFFE7B98F)),
      accentPartner: tone(const Color(0xFF7E9C8B)),
      ambientWarm: tone(const Color(0xFFF2C9A8)),
      ambientCool: tone(const Color(0xFFE8D9F2)),
      codeSurface: tone(dark ? const Color(0xFF1C1915) : const Color(0xFFF7F2EB)),
      inlineCode: tone(dark ? const Color(0xFFF3D9C2) : const Color(0xFF8B4F28)),
      toastSurface: tone(dark ? const Color(0xFF332D26) : MewColors.cocoa),
      plotSeries: _plotSeriesFor(accent, dark),
      cardSurface: tone(dark ? const Color(0xFF211D18) : MewColors.milk),
      cardBorder: tone(dark ? MewColors.nightLine : const Color(0xFFE7DDD0)),
      subtleBorder: tone(dark ? const Color(0xFF2E2822) : const Color(0xFFF0E7DB)),
      elevatedSurface: tone(dark ? const Color(0xFF2A241E) : const Color(0xFFFFFEFC)),
      glassSurface: tone(dark ? const Color(0xFF241F1A) : const Color(0xFFFFFCF7)),
      accentSoft: dark ? Color.lerp(accent, night, 0.78)! : Color.lerp(accent, Colors.white, 0.87)!,
      success: dark ? const Color(0xFF6BC497) : const Color(0xFF2E8B57),
      warning: dark ? const Color(0xFFE6B45C) : const Color(0xFFC47F17),
      shadowColor: dark ? Colors.black : tone(const Color(0xFF6B4E33)),
    );
  }

  /// Light end of accent gradients: user bubbles, the send button, filled tiles.
  final Color accentGlow;

  /// A companion data colour that stays apart from the accent (token output share).
  final Color accentPartner;

  /// Soft washes drifting behind the chat and onboarding.
  final Color ambientWarm;
  final Color ambientCool;

  final Color codeSurface;
  final Color inlineCode;
  final Color toastSurface;

  /// Curve colours of the Cartesian plot, in the order functions take them.
  final List<Color> plotSeries;

  /// Refined elevated card fill and hairline border tokens.
  final Color cardSurface;
  final Color cardBorder;
  final Color subtleBorder;

  /// Floating surface tint for popovers, menus, and detached pills.
  final Color elevatedSurface;

  /// Translucent chrome base for header icon pills and frosted controls.
  final Color glassSurface;

  /// Whisper-soft accent fill for active rows, tonal chips, and icon halos.
  final Color accentSoft;

  /// Semantic status tones harmonized with warm light & dark surfaces.
  final Color success;
  final Color warning;

  /// Ambient drop shadow base colour.
  final Color shadowColor;

  /// Colours of the surrounding theme; plain themes (tests, previews) get Caramel.
  static MewThemeColors of(BuildContext context) => resolve(Theme.of(context));

  static MewThemeColors resolve(ThemeData theme) =>
      theme.extension<MewThemeColors>() ?? MewThemeColors.forAccent(MewColors.caramel, theme.brightness);

  @override
  MewThemeColors copyWith({
    Color? accentGlow,
    Color? accentPartner,
    Color? ambientWarm,
    Color? ambientCool,
    Color? codeSurface,
    Color? inlineCode,
    Color? toastSurface,
    List<Color>? plotSeries,
    Color? cardSurface,
    Color? cardBorder,
    Color? subtleBorder,
    Color? elevatedSurface,
    Color? glassSurface,
    Color? accentSoft,
    Color? success,
    Color? warning,
    Color? shadowColor,
  }) => MewThemeColors(
    accentGlow: accentGlow ?? this.accentGlow,
    accentPartner: accentPartner ?? this.accentPartner,
    ambientWarm: ambientWarm ?? this.ambientWarm,
    ambientCool: ambientCool ?? this.ambientCool,
    codeSurface: codeSurface ?? this.codeSurface,
    inlineCode: inlineCode ?? this.inlineCode,
    toastSurface: toastSurface ?? this.toastSurface,
    plotSeries: plotSeries ?? this.plotSeries,
    cardSurface: cardSurface ?? this.cardSurface,
    cardBorder: cardBorder ?? this.cardBorder,
    subtleBorder: subtleBorder ?? this.subtleBorder,
    elevatedSurface: elevatedSurface ?? this.elevatedSurface,
    glassSurface: glassSurface ?? this.glassSurface,
    accentSoft: accentSoft ?? this.accentSoft,
    success: success ?? this.success,
    warning: warning ?? this.warning,
    shadowColor: shadowColor ?? this.shadowColor,
  );

  @override
  MewThemeColors lerp(covariant ThemeExtension<MewThemeColors>? other, double t) {
    if (other is! MewThemeColors) return this;
    return MewThemeColors(
      accentGlow: Color.lerp(accentGlow, other.accentGlow, t)!,
      accentPartner: Color.lerp(accentPartner, other.accentPartner, t)!,
      ambientWarm: Color.lerp(ambientWarm, other.ambientWarm, t)!,
      ambientCool: Color.lerp(ambientCool, other.ambientCool, t)!,
      codeSurface: Color.lerp(codeSurface, other.codeSurface, t)!,
      inlineCode: Color.lerp(inlineCode, other.inlineCode, t)!,
      toastSurface: Color.lerp(toastSurface, other.toastSurface, t)!,
      plotSeries: [for (var i = 0; i < plotSeries.length; i++) Color.lerp(plotSeries[i], other.plotSeries[i], t)!],
      cardSurface: Color.lerp(cardSurface, other.cardSurface, t)!,
      cardBorder: Color.lerp(cardBorder, other.cardBorder, t)!,
      subtleBorder: Color.lerp(subtleBorder, other.subtleBorder, t)!,
      elevatedSurface: Color.lerp(elevatedSurface, other.elevatedSurface, t)!,
      glassSurface: Color.lerp(glassSurface, other.glassSurface, t)!,
      accentSoft: Color.lerp(accentSoft, other.accentSoft, t)!,
      success: Color.lerp(success, other.success, t)!,
      warning: Color.lerp(warning, other.warning, t)!,
      shadowColor: Color.lerp(shadowColor, other.shadowColor, t)!,
    );
  }

  // Value equality, so rebuilding with the same accent does not restart the
  // app-wide theme animation.
  @override
  bool operator ==(Object other) =>
      other is MewThemeColors &&
      other.accentGlow == accentGlow &&
      other.accentPartner == accentPartner &&
      other.ambientWarm == ambientWarm &&
      other.ambientCool == ambientCool &&
      other.codeSurface == codeSurface &&
      other.inlineCode == inlineCode &&
      other.toastSurface == toastSurface &&
      listEquals(other.plotSeries, plotSeries) &&
      other.cardSurface == cardSurface &&
      other.cardBorder == cardBorder &&
      other.subtleBorder == subtleBorder &&
      other.elevatedSurface == elevatedSurface &&
      other.glassSurface == glassSurface &&
      other.accentSoft == accentSoft &&
      other.success == success &&
      other.warning == warning &&
      other.shadowColor == shadowColor;

  @override
  int get hashCode => Object.hash(
    accentGlow,
    accentPartner,
    ambientWarm,
    ambientCool,
    codeSurface,
    inlineCode,
    toastSurface,
    Object.hashAll(plotSeries),
    cardSurface,
    cardBorder,
    subtleBorder,
    elevatedSurface,
    glassSurface,
    accentSoft,
    success,
    warning,
    shadowColor,
  );
}

/// Consistent corner radii shared across MewHub surfaces and interactive controls.
class MewRadius {
  const MewRadius._();

  static const double xs = 14.0;
  static const double sm = 18.0;
  static const double md = 24.0;
  static const double lg = 28.0;
  static const double xl = 32.0;
  static const double sheet = 34.0;
  static const double pill = 999.0;

  static const BorderRadius rXs = BorderRadius.all(Radius.circular(xs));
  static const BorderRadius rSm = BorderRadius.all(Radius.circular(sm));
  static const BorderRadius rMd = BorderRadius.all(Radius.circular(md));
  static const BorderRadius rLg = BorderRadius.all(Radius.circular(lg));
  static const BorderRadius rXl = BorderRadius.all(Radius.circular(xl));
  static const BorderRadius rSheet = BorderRadius.all(Radius.circular(sheet));
  static const BorderRadius rPill = BorderRadius.all(Radius.circular(pill));
}

/// Adaptive visual-effects policy tuned for smooth rendering on Linux desktop
/// (especially Wayland + KDE Plasma / KWin) without sacrificing visual craft.
abstract final class MewPerf {
  /// Whether [platform] (or [defaultTargetPlatform]) is native Linux desktop.
  static bool isLinuxPlatform([TargetPlatform? platform]) =>
      !kIsWeb && (platform ?? defaultTargetPlatform) == TargetPlatform.linux;

  /// Whether [platform] (or [defaultTargetPlatform]) is any native desktop OS.
  static bool isDesktopPlatform([TargetPlatform? platform]) {
    if (kIsWeb) return false;
    final target = platform ?? defaultTargetPlatform;
    return target == TargetPlatform.linux || target == TargetPlatform.windows || target == TargetPlatform.macOS;
  }

  static bool get isLinux => isLinuxPlatform();

  static bool get isDesktop => isDesktopPlatform();

  /// Real-time `BackdropFilter(ImageFilter.blur)` forces expensive full-surface
  /// GPU readbacks / multi-pass blurs on every frame. Disable it on Linux and
  /// desktop platforms (and when reduced motion is active), falling back to
  /// crisp, high-opacity frosted surfaces.
  static bool shouldUseBackdropBlur(BuildContext context, {TargetPlatform? platform}) {
    if (MediaQuery.disableAnimationsOf(context)) return false;
    return !isDesktopPlatform(platform);
  }

  /// Simplifies stacked multi-pass Gaussian shadows on Linux where HiDPI /
  /// Wayland fractional-scale buffers multiply blur kernel pixel cost.
  static bool shouldSimplifyShadows(BuildContext context, {TargetPlatform? platform}) =>
      isLinuxPlatform(platform) || MediaQuery.disableAnimationsOf(context);

  /// Target surface alpha for frosted overlays depending on whether live blur
  /// is active.
  static double frostedOpacity({required bool dark, required bool blurEnabled}) =>
      dark ? (blurEnabled ? 0.84 : 0.94) : (blurEnabled ? 0.88 : 0.96);

  /// Resolves an adaptive frosted surface color: slightly translucent when live
  /// backdrop blur is enabled, or crisp high-opacity luxury tint when disabled.
  static Color frostedSurface(BuildContext context, {Color? baseColor, TargetPlatform? platform}) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final mew = MewThemeColors.resolve(theme);
    final blurEnabled = shouldUseBackdropBlur(context, platform: platform);
    final base = baseColor ?? mew.glassSurface;
    return base.withValues(
      alpha: frostedOpacity(dark: dark, blurEnabled: blurEnabled),
    );
  }

  /// Minimum interval between incremental Markdown tail ticks while streaming.
  /// Linux uses a slightly calmer cadence (~25 Hz) to cut GTK3/Wayland
  /// full-window re-layout and frame commit pressure while remaining smooth.
  static Duration streamingTickInterval([TargetPlatform? platform]) =>
      isLinuxPlatform(platform) ? const Duration(milliseconds: 40) : const Duration(milliseconds: 24);

  /// Tunes Flutter's decoded image cache on desktop platforms so HiDPI / Wayland
  /// fractional-scaled surfaces do not bloat GPU texture memory or thrash on
  /// large conversation threads.
  static void configureDesktopImageCache({ImageCache? cache, TargetPlatform? platform}) {
    final target = cache ?? PaintingBinding.instance.imageCache;
    if (isLinuxPlatform(platform)) {
      target.maximumSize = 250;
      target.maximumSizeBytes = 96 << 20;
    } else if (isDesktopPlatform(platform)) {
      target.maximumSize = 400;
      target.maximumSizeBytes = 128 << 20;
    }
  }
}

/// Tailored elevation shadows calibrated for both warm milk-white and espresso-night themes.
class MewShadows {
  const MewShadows._();

  /// Whisper-soft lift for hairline cards in light mode; clean hairline-only in dark mode.
  static List<BoxShadow> soft(BuildContext context) {
    final theme = Theme.of(context);
    final mew = MewThemeColors.resolve(theme);
    final simplify = MewPerf.shouldSimplifyShadows(context);
    if (theme.brightness == Brightness.dark) {
      return [
        BoxShadow(
          color: mew.shadowColor.withValues(alpha: simplify ? 0.18 : 0.22),
          blurRadius: simplify ? 7 : 12,
          offset: Offset(0, simplify ? 2 : 4),
        ),
      ];
    }
    if (simplify) {
      return [BoxShadow(color: mew.shadowColor.withValues(alpha: 0.06), blurRadius: 8, offset: const Offset(0, 2))];
    }
    return [
      BoxShadow(color: mew.shadowColor.withValues(alpha: 0.055), blurRadius: 14, offset: const Offset(0, 4)),
      BoxShadow(color: mew.shadowColor.withValues(alpha: 0.025), blurRadius: 3, offset: const Offset(0, 1)),
    ];
  }

  /// Crisp layered shadow for compact anchored popovers and floating menus.
  static List<BoxShadow> popover(BuildContext context) {
    final theme = Theme.of(context);
    final mew = MewThemeColors.resolve(theme);
    final simplify = MewPerf.shouldSimplifyShadows(context);
    if (theme.brightness == Brightness.dark) {
      if (simplify) {
        return [BoxShadow(color: Colors.black.withValues(alpha: 0.44), blurRadius: 16, offset: const Offset(0, 6))];
      }
      return [
        BoxShadow(color: Colors.black.withValues(alpha: 0.52), blurRadius: 28, offset: const Offset(0, 12)),
        BoxShadow(color: Colors.black.withValues(alpha: 0.28), blurRadius: 8, offset: const Offset(0, 2)),
      ];
    }
    if (simplify) {
      return [BoxShadow(color: mew.shadowColor.withValues(alpha: 0.13), blurRadius: 14, offset: const Offset(0, 6))];
    }
    return [
      BoxShadow(color: mew.shadowColor.withValues(alpha: 0.14), blurRadius: 26, offset: const Offset(0, 10)),
      BoxShadow(color: mew.shadowColor.withValues(alpha: 0.06), blurRadius: 6, offset: const Offset(0, 2)),
    ];
  }

  /// Gentle floating lift for docked bars, pills, and prominent controls.
  static List<BoxShadow> floating(BuildContext context) {
    final theme = Theme.of(context);
    final mew = MewThemeColors.resolve(theme);
    final simplify = MewPerf.shouldSimplifyShadows(context);
    if (theme.brightness == Brightness.dark) {
      return [
        BoxShadow(
          color: Colors.black.withValues(alpha: simplify ? 0.30 : 0.36),
          blurRadius: simplify ? 12 : 20,
          offset: Offset(0, simplify ? 4 : 8),
        ),
      ];
    }
    if (simplify) {
      return [BoxShadow(color: mew.shadowColor.withValues(alpha: 0.09), blurRadius: 12, offset: const Offset(0, 4))];
    }
    return [
      BoxShadow(color: mew.shadowColor.withValues(alpha: 0.10), blurRadius: 20, offset: const Offset(0, 6)),
      BoxShadow(color: mew.shadowColor.withValues(alpha: 0.04), blurRadius: 4, offset: const Offset(0, 1)),
    ];
  }
}

/// Plot curve colours per accent, light then dark. Slot 1 is the accent made
/// vivid enough to read as a line; the rest are a categorical palette ordered
/// so that neighbouring curves, and any two of the first three, stay apart
/// for protanopia, deuteranopia and full colour vision in both modes
/// (validated with the data-viz palette checks against the plot paper).
const _plotSeriesByAccent = <int, (List<Color>, List<Color>)>{
  0xFFB07D52: (
    [
      Color(0xFFA25A00),
      Color(0xFF1BAF7A),
      Color(0xFF2A78D6),
      Color(0xFFE34948),
      Color(0xFF6250D6),
      Color(0xFFEDA100),
      Color(0xFFE87BA4),
      Color(0xFF008300),
    ],
    [
      Color(0xFFC36E03),
      Color(0xFF199E70),
      Color(0xFF3987E5),
      Color(0xFFE66767),
      Color(0xFF9085E9),
      Color(0xFFC98500),
      Color(0xFFD55181),
      Color(0xFF008300),
    ],
  ),
  0xFFC48A9A: (
    [
      Color(0xFFB75576),
      Color(0xFF008300),
      Color(0xFF2A78D6),
      Color(0xFFEDA100),
      Color(0xFFE87BA4),
      Color(0xFF6250D6),
      Color(0xFFEB6834),
      Color(0xFF1BAF7A),
    ],
    [
      Color(0xFFC46181),
      Color(0xFF008300),
      Color(0xFF3987E5),
      Color(0xFFC98500),
      Color(0xFFD55181),
      Color(0xFF9085E9),
      Color(0xFFD95926),
      Color(0xFF199E70),
    ],
  ),
  0xFF7E9C8B: (
    [
      Color(0xFF3E9A6F),
      Color(0xFFEDA100),
      Color(0xFF2A78D6),
      Color(0xFF008300),
      Color(0xFFE87BA4),
      Color(0xFF6250D6),
      Color(0xFFEB6834),
      Color(0xFF1BAF7A),
    ],
    [
      Color(0xFF4CA77B),
      Color(0xFFC98500),
      Color(0xFF3987E5),
      Color(0xFF008300),
      Color(0xFFD55181),
      Color(0xFF9085E9),
      Color(0xFFD95926),
      Color(0xFF199E70),
    ],
  ),
  0xFF8A93B8: (
    [
      Color(0xFF6372C6),
      Color(0xFF008300),
      Color(0xFFE87BA4),
      Color(0xFFEDA100),
      Color(0xFF2A78D6),
      Color(0xFF1BAF7A),
      Color(0xFF6250D6),
      Color(0xFFE34948),
    ],
    [
      Color(0xFF6F7ED4),
      Color(0xFF008300),
      Color(0xFFD55181),
      Color(0xFFC98500),
      Color(0xFF3987E5),
      Color(0xFF199E70),
      Color(0xFF9085E9),
      Color(0xFFE66767),
    ],
  ),
  0xFF6F98AD: (
    [
      Color(0xFF0486B2),
      Color(0xFFEB6834),
      Color(0xFF6250D6),
      Color(0xFF1BAF7A),
      Color(0xFF2A78D6),
      Color(0xFFEDA100),
      Color(0xFFE87BA4),
      Color(0xFF008300),
    ],
    [
      Color(0xFF0486B2),
      Color(0xFFD95926),
      Color(0xFF9085E9),
      Color(0xFF199E70),
      Color(0xFF3987E5),
      Color(0xFFC98500),
      Color(0xFFD55181),
      Color(0xFF008300),
    ],
  ),
  0xFFB8956A: (
    [
      Color(0xFF885703),
      Color(0xFF1BAF7A),
      Color(0xFF2A78D6),
      Color(0xFFE34948),
      Color(0xFF6250D6),
      Color(0xFFEDA100),
      Color(0xFFE87BA4),
      Color(0xFF008300),
    ],
    [
      Color(0xFFB67703),
      Color(0xFF199E70),
      Color(0xFF3987E5),
      Color(0xFFE66767),
      Color(0xFF9085E9),
      Color(0xFFC98500),
      Color(0xFFD55181),
      Color(0xFF008300),
    ],
  ),
  0xFFD97762: (
    [
      Color(0xFFCC543A),
      Color(0xFF1BAF7A),
      Color(0xFF2A78D6),
      Color(0xFFEDA100),
      Color(0xFF6250D6),
      Color(0xFFE87BA4),
      Color(0xFF008300),
      Color(0xFFE34948),
    ],
    [
      Color(0xFFE0694F),
      Color(0xFF199E70),
      Color(0xFF3987E5),
      Color(0xFFC98500),
      Color(0xFF9085E9),
      Color(0xFFD55181),
      Color(0xFF008300),
      Color(0xFFE66767),
    ],
  ),
  0xFFC85A5A: (
    [
      Color(0xFFB83E3E),
      Color(0xFF1BAF7A),
      Color(0xFF2A78D6),
      Color(0xFFEDA100),
      Color(0xFF6250D6),
      Color(0xFFE87BA4),
      Color(0xFF008300),
      Color(0xFFEB6834),
    ],
    [
      Color(0xFFD95959),
      Color(0xFF199E70),
      Color(0xFF3987E5),
      Color(0xFFC98500),
      Color(0xFF9085E9),
      Color(0xFFD55181),
      Color(0xFF008300),
      Color(0xFFD95926),
    ],
  ),
  0xFFA8648B: (
    [
      Color(0xFF9C4476),
      Color(0xFF1BAF7A),
      Color(0xFF2A78D6),
      Color(0xFFEDA100),
      Color(0xFFEB6834),
      Color(0xFF6250D6),
      Color(0xFF008300),
      Color(0xFFE87BA4),
    ],
    [
      Color(0xFFBF5C94),
      Color(0xFF199E70),
      Color(0xFF3987E5),
      Color(0xFFC98500),
      Color(0xFFD95926),
      Color(0xFF9085E9),
      Color(0xFF008300),
      Color(0xFFD55181),
    ],
  ),
  0xFF9B7EC8: (
    [
      Color(0xFF7952B8),
      Color(0xFF1BAF7A),
      Color(0xFFEB6834),
      Color(0xFF2A78D6),
      Color(0xFFEDA100),
      Color(0xFFE87BA4),
      Color(0xFF008300),
      Color(0xFFE34948),
    ],
    [
      Color(0xFF9470CF),
      Color(0xFF199E70),
      Color(0xFFD95926),
      Color(0xFF3987E5),
      Color(0xFFC98500),
      Color(0xFFD55181),
      Color(0xFF008300),
      Color(0xFFE66767),
    ],
  ),
  0xFF5678C2: (
    [
      Color(0xFF3961B8),
      Color(0xFFEB6834),
      Color(0xFF1BAF7A),
      Color(0xFFEDA100),
      Color(0xFFE87BA4),
      Color(0xFF008300),
      Color(0xFF6250D6),
      Color(0xFFE34948),
    ],
    [
      Color(0xFF547DD6),
      Color(0xFFD95926),
      Color(0xFF199E70),
      Color(0xFFC98500),
      Color(0xFFD55181),
      Color(0xFF008300),
      Color(0xFF9085E9),
      Color(0xFFE66767),
    ],
  ),
  0xFF4F93C9: (
    [
      Color(0xFF2878B8),
      Color(0xFFEB6834),
      Color(0xFF1BAF7A),
      Color(0xFF6250D6),
      Color(0xFFEDA100),
      Color(0xFFE87BA4),
      Color(0xFF008300),
      Color(0xFFE34948),
    ],
    [
      Color(0xFF4494D4),
      Color(0xFFD95926),
      Color(0xFF199E70),
      Color(0xFF9085E9),
      Color(0xFFC98500),
      Color(0xFFD55181),
      Color(0xFF008300),
      Color(0xFFE66767),
    ],
  ),
  0xFF4E9E9A: (
    [
      Color(0xFF1F8A85),
      Color(0xFFEB6834),
      Color(0xFF6250D6),
      Color(0xFFEDA100),
      Color(0xFF2A78D6),
      Color(0xFFE87BA4),
      Color(0xFF008300),
      Color(0xFFE34948),
    ],
    [
      Color(0xFF3BA6A0),
      Color(0xFFD95926),
      Color(0xFF9085E9),
      Color(0xFFC98500),
      Color(0xFF3987E5),
      Color(0xFFD55181),
      Color(0xFF008300),
      Color(0xFFE66767),
    ],
  ),
  0xFF6B9E6E: (
    [
      Color(0xFF3E8C43),
      Color(0xFF2A78D6),
      Color(0xFFEB6834),
      Color(0xFF6250D6),
      Color(0xFFEDA100),
      Color(0xFFE87BA4),
      Color(0xFF1BAF7A),
      Color(0xFFE34948),
    ],
    [
      Color(0xFF57A85C),
      Color(0xFF3987E5),
      Color(0xFFD95926),
      Color(0xFF9085E9),
      Color(0xFFC98500),
      Color(0xFFD55181),
      Color(0xFF199E70),
      Color(0xFFE66767),
    ],
  ),
  0xFF4F8468: (
    [
      Color(0xFF2D7D53),
      Color(0xFFEDA100),
      Color(0xFF2A78D6),
      Color(0xFFEB6834),
      Color(0xFF6250D6),
      Color(0xFFE87BA4),
      Color(0xFF1BAF7A),
      Color(0xFFE34948),
    ],
    [
      Color(0xFF469E70),
      Color(0xFFC98500),
      Color(0xFF3987E5),
      Color(0xFFD95926),
      Color(0xFF9085E9),
      Color(0xFFD55181),
      Color(0xFF199E70),
      Color(0xFFE66767),
    ],
  ),
  0xFFD4884A: (
    [
      Color(0xFFBD6720),
      Color(0xFF1BAF7A),
      Color(0xFF2A78D6),
      Color(0xFF6250D6),
      Color(0xFFE87BA4),
      Color(0xFF008300),
      Color(0xFFE34948),
      Color(0xFFEDA100),
    ],
    [
      Color(0xFFD98036),
      Color(0xFF199E70),
      Color(0xFF3987E5),
      Color(0xFF9085E9),
      Color(0xFFD55181),
      Color(0xFF008300),
      Color(0xFFE66767),
      Color(0xFFC98500),
    ],
  ),
  0xFFC59B43: (
    [
      Color(0xFFA6791C),
      Color(0xFF2A78D6),
      Color(0xFF1BAF7A),
      Color(0xFFE34948),
      Color(0xFF6250D6),
      Color(0xFFE87BA4),
      Color(0xFF008300),
      Color(0xFFEB6834),
    ],
    [
      Color(0xFFC99832),
      Color(0xFF3987E5),
      Color(0xFF199E70),
      Color(0xFFE66767),
      Color(0xFF9085E9),
      Color(0xFFD55181),
      Color(0xFF008300),
      Color(0xFFD95926),
    ],
  ),
  0xFF7A808A: (
    [
      Color(0xFF566070),
      Color(0xFFEB6834),
      Color(0xFF1BAF7A),
      Color(0xFF2A78D6),
      Color(0xFFEDA100),
      Color(0xFF6250D6),
      Color(0xFFE87BA4),
      Color(0xFF008300),
    ],
    [
      Color(0xFF7C889C),
      Color(0xFFD95926),
      Color(0xFF199E70),
      Color(0xFF3987E5),
      Color(0xFFC98500),
      Color(0xFF9085E9),
      Color(0xFFD55181),
      Color(0xFF008300),
    ],
  ),
};

// The same validated hues in their reference order, for any other accent.
const _defaultPlotSeries = (
  [
    Color(0xFF2A78D6),
    Color(0xFFEB6834),
    Color(0xFF1BAF7A),
    Color(0xFFEDA100),
    Color(0xFFE87BA4),
    Color(0xFF008300),
    Color(0xFF6250D6),
    Color(0xFFE34948),
  ],
  [
    Color(0xFF3987E5),
    Color(0xFFD95926),
    Color(0xFF199E70),
    Color(0xFFC98500),
    Color(0xFFD55181),
    Color(0xFF008300),
    Color(0xFF9085E9),
    Color(0xFFE66767),
  ],
);

List<Color> _plotSeriesFor(Color accent, bool dark) {
  final (light, night) = _plotSeriesByAccent[accent.toARGB32()] ?? _defaultPlotSeries;
  return dark ? night : light;
}

/// System bars keep the app canvas visible behind gesture and three-button
/// navigation on Android. In particular, SystemUiOverlayStyle.light/dark both
/// hard-code a black navigation bar, which leaves a black strip below pages.
SystemUiOverlayStyle mewSystemUiOverlayStyle(Brightness brightness) => SystemUiOverlayStyle(
  systemNavigationBarColor: Colors.transparent,
  systemNavigationBarDividerColor: Colors.transparent,
  systemNavigationBarIconBrightness: brightness == Brightness.dark ? Brightness.light : Brightness.dark,
  systemNavigationBarContrastEnforced: false,
  statusBarColor: Colors.transparent,
  statusBarIconBrightness: brightness == Brightness.dark ? Brightness.light : Brightness.dark,
  statusBarBrightness: brightness == Brightness.dark ? Brightness.dark : Brightness.light,
  systemStatusBarContrastEnforced: false,
);

// animations uses material_ui's Theme, not Flutter's inherited Material
// Theme. Its default fill is light even when our Navigator is in dark mode.
class _ThemedSharedAxisTransitions extends PageTransitionsBuilder {
  const _ThemedSharedAxisTransitions();

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => SharedAxisTransition(
    transitionType: SharedAxisTransitionType.horizontal,
    animation: animation,
    secondaryAnimation: secondaryAnimation,
    fillColor: Theme.of(context).scaffoldBackgroundColor,
    child: child,
  );
}

// Lightweight single-layer transition for Linux desktop (especially Wayland /
// KDE Plasma HiDPI buffers), avoiding SharedAxisTransition's dual full-screen
// offscreen OpacityLayers and opaque fill overdraw during route pushes.
class _LinuxFastPageTransitions extends PageTransitionsBuilder {
  const _LinuxFastPageTransitions();

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    if (MediaQuery.disableAnimationsOf(context)) return child;
    const curve = Cubic(0.22, 1.0, 0.36, 1.0);
    final opacity = animation.drive(CurveTween(curve: curve));
    final position = animation.drive(
      Tween<Offset>(begin: const Offset(0.025, 0), end: Offset.zero).chain(CurveTween(curve: curve)),
    );
    return FadeTransition(
      opacity: opacity,
      child: SlideTransition(position: position, child: child),
    );
  }
}

// Value-equal WidgetStateProperty so MewTheme.light(i) == MewTheme.light(i)
// always holds and MaterialApp never restarts theme animations unnecessarily.
@immutable
class _SelectedColorProperty implements WidgetStateProperty<Color> {
  const _SelectedColorProperty({required this.selected, required this.unselected});
  final Color selected;
  final Color unselected;

  @override
  Color resolve(Set<WidgetState> states) => states.contains(WidgetState.selected) ? selected : unselected;

  @override
  bool operator ==(Object other) =>
      other is _SelectedColorProperty && other.selected == selected && other.unselected == unselected;

  @override
  int get hashCode => Object.hash(selected, unselected);
}

@immutable
class _ScrollbarColorProperty implements WidgetStateProperty<Color> {
  const _ScrollbarColorProperty({required this.idle, required this.hovered, required this.dragged});
  final Color idle;
  final Color hovered;
  final Color dragged;

  @override
  Color resolve(Set<WidgetState> states) {
    if (states.contains(WidgetState.dragged)) return dragged;
    if (states.contains(WidgetState.hovered)) return hovered;
    return idle;
  }

  @override
  bool operator ==(Object other) =>
      other is _ScrollbarColorProperty && other.idle == idle && other.hovered == hovered && other.dragged == dragged;

  @override
  int get hashCode => Object.hash(idle, hovered, dragged);
}

class MewTheme {
  static final Map<(Brightness, int, TargetPlatform), ThemeData> _cache = {};

  static ThemeData light(int accent) => _cached(Brightness.light, accentColorAt(accent));
  static ThemeData dark(int accent) => _cached(Brightness.dark, accentColorAt(accent));

  static ThemeData _cached(Brightness b, Color accent) {
    final key = (b, accent.toARGB32(), defaultTargetPlatform);
    return _cache.putIfAbsent(key, () => _build(b, accent));
  }

  static ColorScheme _scheme(Brightness b, Color accent) {
    final dark = b == Brightness.dark;
    // The milk / latte neutrals are designed around Caramel; tint them for the
    // chosen accent so backgrounds, text and lines change along with it.
    Color tone(Color designed) => mewRetint(designed, accent);
    final night = tone(MewColors.nightBase);
    return ColorScheme.fromSeed(seedColor: accent, brightness: b).copyWith(
      primary: dark ? Color.lerp(accent, Colors.white, 0.18) : accent,
      onPrimary: Colors.white,
      surface: dark ? night : tone(MewColors.cream),
      onSurface: tone(dark ? const Color(0xFFF1EAE1) : MewColors.ink),
      onSurfaceVariant: tone(dark ? const Color(0xFFB5A99C) : MewColors.mute),
      surfaceContainerLowest: tone(dark ? const Color(0xFF110E0B) : Colors.white),
      surfaceContainerLow: tone(dark ? MewColors.nightSurface : MewColors.milk),
      surfaceContainer: tone(dark ? MewColors.nightSurface : MewColors.porcelain),
      surfaceContainerHigh: tone(dark ? MewColors.nightRaised : const Color(0xFFEFE7DC)),
      surfaceContainerHighest: tone(dark ? const Color(0xFF332D26) : MewColors.oat),
      outline: tone(dark ? const Color(0xFF5A5046) : const Color(0xFFD9CDBE)),
      outlineVariant: tone(dark ? MewColors.nightLine : const Color(0xFFEAE0D3)),
      secondaryContainer: dark ? Color.lerp(accent, night, 0.72) : Color.lerp(accent, Colors.white, 0.80),
      onSecondaryContainer: tone(dark ? const Color(0xFFF6EDE3) : MewColors.cocoa),
      primaryContainer: dark ? Color.lerp(accent, night, 0.6) : Color.lerp(accent, Colors.white, 0.72),
      onPrimaryContainer: dark ? Colors.white : tone(MewColors.cocoa),
      shadow: dark ? Colors.black : tone(const Color(0xFF7A5C3E)),
    );
  }

  static ThemeData _build(Brightness b, Color accent) {
    final dark = b == Brightness.dark;
    final scheme = _scheme(b, accent);
    final mew = MewThemeColors.forAccent(accent, b);
    final base = ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      brightness: b,
      scaffoldBackgroundColor: scheme.surface,
      // Avoid InkSparkle's custom GLSL fragment shader on desktop (especially
      // Linux OpenGL/Wayland) to prevent tap-time shader compilation/uniform
      // frame spikes; InkRipple renders crisp pure geometry with zero shaders.
      splashFactory: MewPerf.isDesktop ? InkRipple.splashFactory : InkSparkle.splashFactory,
      // Press feedback tinted with the accent instead of Material's neutral
      // grey, so ripples and highlights belong to the milk / caramel palette.
      splashColor: scheme.primary.withValues(alpha: dark ? 0.16 : 0.10),
      highlightColor: scheme.primary.withValues(alpha: dark ? 0.10 : 0.06),
      hoverColor: scheme.primary.withValues(alpha: 0.05),
      focusColor: scheme.primary.withValues(alpha: 0.10),
    );
    final text = base.textTheme.apply(bodyColor: scheme.onSurface, displayColor: scheme.onSurface);
    final popupBg = mewRetint(dark ? MewColors.nightRaised : MewColors.cocoa, accent);
    final overlaySurface = Color.alphaBlend(
      scheme.primary.withValues(alpha: dark ? 0.045 : 0.028),
      Color.alphaBlend(mew.cardSurface.withValues(alpha: dark ? 0.90 : 0.72), mew.elevatedSurface),
    );
    final hairline = BorderSide(color: mew.cardBorder.withValues(alpha: dark ? 0.88 : 0.92), width: 0.85);
    return base.copyWith(
      extensions: [mew],
      textTheme: text.copyWith(
        displaySmall: text.displaySmall?.copyWith(fontWeight: FontWeight.w800, letterSpacing: -0.9, height: 1.12),
        headlineMedium: text.headlineMedium?.copyWith(fontWeight: FontWeight.w800, letterSpacing: -0.6, height: 1.18),
        headlineSmall: text.headlineSmall?.copyWith(fontWeight: FontWeight.w700, letterSpacing: -0.45, height: 1.24),
        titleLarge: text.titleLarge?.copyWith(fontWeight: FontWeight.w700, letterSpacing: -0.35, height: 1.25),
        titleMedium: text.titleMedium?.copyWith(fontWeight: FontWeight.w600, letterSpacing: -0.15, height: 1.3),
        titleSmall: text.titleSmall?.copyWith(fontWeight: FontWeight.w600, letterSpacing: -0.05, height: 1.35),
        bodyLarge: text.bodyLarge?.copyWith(height: 1.55),
        bodyMedium: text.bodyMedium?.copyWith(height: 1.48),
        bodySmall: text.bodySmall?.copyWith(height: 1.42, color: scheme.onSurfaceVariant),
        labelLarge: text.labelLarge?.copyWith(fontWeight: FontWeight.w600, letterSpacing: 0.05),
        labelMedium: text.labelMedium?.copyWith(fontWeight: FontWeight.w600, letterSpacing: 0.15),
        labelSmall: text.labelSmall?.copyWith(fontWeight: FontWeight.w600, letterSpacing: 0.25),
      ),
      pageTransitionsTheme: const PageTransitionsTheme(
        builders: {
          TargetPlatform.android: _ThemedSharedAxisTransitions(),
          TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
          TargetPlatform.macOS: CupertinoPageTransitionsBuilder(),
          TargetPlatform.windows: _ThemedSharedAxisTransitions(),
          TargetPlatform.linux: _LinuxFastPageTransitions(),
        },
      ),
      appBarTheme: AppBarTheme(
        backgroundColor: scheme.surface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleSpacing: 16,
        titleTextStyle: text.titleLarge?.copyWith(
          fontWeight: FontWeight.w700,
          fontSize: 19,
          letterSpacing: -0.35,
          color: scheme.onSurface,
        ),
        iconTheme: IconThemeData(color: scheme.onSurface, size: 22),
        actionsIconTheme: IconThemeData(color: scheme.onSurface, size: 22),
        systemOverlayStyle: mewSystemUiOverlayStyle(b),
      ),
      cardTheme: CardThemeData(
        color: mew.cardSurface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(borderRadius: MewRadius.rMd, side: hairline),
      ),
      dividerTheme: DividerThemeData(
        color: scheme.outlineVariant.withValues(alpha: dark ? 0.76 : 0.80),
        thickness: 0.6,
        space: 1,
      ),
      listTileTheme: ListTileThemeData(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        iconColor: scheme.onSurfaceVariant,
        titleTextStyle: text.bodyLarge?.copyWith(fontWeight: FontWeight.w500, height: 1.32),
        subtitleTextStyle: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.35),
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 3),
        horizontalTitleGap: 14,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: scheme.surfaceContainerLow,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
        hintStyle: text.bodyMedium?.copyWith(color: scheme.onSurfaceVariant.withValues(alpha: 0.72)),
        labelStyle: text.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
        floatingLabelStyle: text.labelLarge?.copyWith(color: scheme.primary),
        border: OutlineInputBorder(
          borderRadius: MewRadius.rMd,
          borderSide: BorderSide(color: mew.cardBorder, width: 0.9),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: MewRadius.rMd,
          borderSide: BorderSide(color: mew.cardBorder, width: 0.9),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: MewRadius.rMd,
          borderSide: BorderSide(color: scheme.primary, width: 1.5),
        ),
        errorBorder: OutlineInputBorder(
          borderRadius: MewRadius.rMd,
          borderSide: BorderSide(color: scheme.error, width: 1.1),
        ),
        focusedErrorBorder: OutlineInputBorder(
          borderRadius: MewRadius.rMd,
          borderSide: BorderSide(color: scheme.error, width: 1.5),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          elevation: 0,
          minimumSize: const Size(0, 48),
          shape: const StadiumBorder(),
          padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 13),
          textStyle: text.labelLarge?.copyWith(fontWeight: FontWeight.w600, letterSpacing: -0.05),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(0, 46),
          shape: const StadiumBorder(),
          side: BorderSide(color: mew.cardBorder, width: 1.0),
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
          textStyle: text.labelLarge?.copyWith(fontWeight: FontWeight.w600),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          shape: const StadiumBorder(),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          textStyle: text.labelLarge?.copyWith(fontWeight: FontWeight.w600),
        ),
      ),
      iconButtonTheme: IconButtonThemeData(style: IconButton.styleFrom(shape: const StadiumBorder())),
      switchTheme: SwitchThemeData(
        thumbColor: const _SelectedColorProperty(selected: Colors.white, unselected: Colors.white),
        trackColor: _SelectedColorProperty(
          selected: scheme.primary,
          unselected: scheme.outline.withValues(alpha: dark ? 0.42 : 0.36),
        ),
        trackOutlineColor: const WidgetStatePropertyAll<Color>(Colors.transparent),
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: scheme.primary,
        linearTrackColor: scheme.primary.withValues(alpha: dark ? 0.16 : 0.12),
        circularTrackColor: scheme.primary.withValues(alpha: dark ? 0.16 : 0.12),
        borderRadius: MewRadius.rPill,
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: overlaySurface,
        surfaceTintColor: Colors.transparent,
        showDragHandle: true,
        dragHandleColor: scheme.outline.withValues(alpha: 0.45),
        dragHandleSize: const Size(38, 4),
        clipBehavior: Clip.antiAlias,
        shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(MewRadius.sheet))),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: overlaySurface,
        surfaceTintColor: Colors.transparent,
        elevation: dark ? 10 : 6,
        shadowColor: mew.shadowColor.withValues(alpha: dark ? 0.45 : 0.14),
        insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
        actionsPadding: const EdgeInsets.fromLTRB(20, 12, 20, 18),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(24),
          side: BorderSide(color: mew.cardBorder.withValues(alpha: dark ? 0.92 : 0.96), width: 0.95),
        ),
        titleTextStyle: text.titleMedium?.copyWith(
          fontSize: 17,
          fontWeight: FontWeight.w700,
          letterSpacing: -0.2,
          height: 1.35,
          color: scheme.onSurface,
        ),
        contentTextStyle: text.bodyMedium?.copyWith(fontSize: 13.8, color: scheme.onSurfaceVariant, height: 1.5),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: mew.elevatedSurface,
        surfaceTintColor: Colors.transparent,
        shadowColor: mew.shadowColor.withValues(alpha: dark ? 0.45 : 0.18),
        shape: RoundedRectangleBorder(borderRadius: MewRadius.rMd, side: hairline),
        elevation: 8,
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: popupBg,
        contentTextStyle: const TextStyle(color: Colors.white),
        shape: const RoundedRectangleBorder(borderRadius: MewRadius.rMd),
      ),
      chipTheme: ChipThemeData(
        backgroundColor: mew.cardSurface,
        selectedColor: scheme.secondaryContainer,
        checkmarkColor: scheme.primary,
        side: BorderSide(color: mew.cardBorder, width: 0.85),
        shape: const StadiumBorder(),
        labelStyle: text.labelMedium?.copyWith(color: scheme.onSurface),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      ),
      drawerTheme: DrawerThemeData(backgroundColor: scheme.surface, surfaceTintColor: Colors.transparent, elevation: 0),
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(
          color: popupBg,
          borderRadius: MewRadius.rSm,
          border: Border.all(color: Colors.white.withValues(alpha: 0.08), width: 0.7),
        ),
        textStyle: text.labelSmall?.copyWith(color: Colors.white, fontWeight: FontWeight.w500),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      ),
      scrollbarTheme: ScrollbarThemeData(
        interactive: true,
        thickness: const WidgetStatePropertyAll<double>(6),
        radius: const Radius.circular(MewRadius.pill),
        crossAxisMargin: 2,
        mainAxisMargin: 4,
        thumbColor: _ScrollbarColorProperty(
          idle: scheme.onSurfaceVariant.withValues(alpha: dark ? 0.28 : 0.24),
          hovered: scheme.onSurfaceVariant.withValues(alpha: dark ? 0.50 : 0.44),
          dragged: scheme.primary.withValues(alpha: dark ? 0.72 : 0.65),
        ),
        trackColor: const WidgetStatePropertyAll<Color>(Colors.transparent),
        trackBorderColor: const WidgetStatePropertyAll<Color>(Colors.transparent),
      ),
    );
  }
}
