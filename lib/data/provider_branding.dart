import 'package:flutter/material.dart';

import '../ai/provider_config.dart';

const zakoProviderId = 'p-zako';
const zakoWebsiteHost = 'zakoapi.ai';
const zakoBaseUrl = 'https://api.$zakoWebsiteHost';
const zakoWebsite = 'https://$zakoWebsiteHost';

/// Website icons bundled with the app; provenance is in assets/providers/SOURCES.json.
const providerIconAssets = {
  zakoProviderId: 'assets/providers/zako.png',
  'p-openai': 'assets/providers/openai.png',
  'p-anthropic': 'assets/providers/anthropic.png',
  'p-gemini': 'assets/providers/gemini.png',
  'p-deepseek': 'assets/providers/deepseek.png',
  'p-openrouter': 'assets/providers/openrouter.png',
  'p-siliconflow': 'assets/providers/siliconflow.png',
  'p-moonshot': 'assets/providers/moonshot.png',
  'p-dashscope': 'assets/providers/dashscope.png',
  'p-volc': 'assets/providers/volc.png',
  'p-zhipu': 'assets/providers/zhipu.png',
  'p-xai': 'assets/providers/xai.png',
};

/// How a bundled provider icon asset should be framed inside its circular badge.
enum ProviderIconSurface {
  /// Transparent brand glyph floating on a soft brand-tinted gradient backdrop.
  tintedGlyph,

  /// Edge-to-edge illustrated or emblem artwork filling the circular tile cleanly.
  fullBleedArt,

  /// Baked dark-background badge framed with a matching obsidian surface and luminous rim.
  darkBadge,

  /// Baked light-background monochrome badge that inverts cleanly in dark mode.
  lightMonochromeBadge,

  /// Curated deterministic gradient monogram badge for custom providers without an asset.
  monogram,
}

/// Optical luminance profile of full-bleed provider artwork, used to calibrate
/// the delicate hairline rim across light and dark card surfaces.
enum ProviderBackdropTone {
  /// Rich saturated or warm mid-tone artwork that harmonizes with an accent rim.
  vibrant,

  /// Bright pearl/white artwork needing a crisp hairline rim on light cards.
  light,

  /// Deep obsidian/midnight artwork benefiting from a subtle luminous rim on dark cards.
  dark,
}

/// Visual styling metadata for rendering a provider's icon tile across light and dark themes.
@immutable
class ProviderBrandStyle {
  const ProviderBrandStyle({
    required this.accent,
    required this.lightBgStart,
    required this.lightBgEnd,
    required this.darkBgStart,
    required this.darkBgEnd,
    required this.surface,
    this.backdropTone = ProviderBackdropTone.vibrant,
    this.paddingFraction = 0.0,
    this.assetScale = 1.0,
    this.darkColorMatrix,
  });

  final Color accent;
  final Color lightBgStart;
  final Color lightBgEnd;
  final Color darkBgStart;
  final Color darkBgEnd;
  final ProviderIconSurface surface;
  final ProviderBackdropTone backdropTone;
  final double paddingFraction;
  final double assetScale;
  final List<double>? darkColorMatrix;

  LinearGradient gradientFor(Brightness brightness) {
    final dark = brightness == Brightness.dark;
    return LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: dark ? [darkBgStart, darkBgEnd] : [lightBgStart, lightBgEnd],
    );
  }
}

/// Tuned per-provider styling matching each bundled full-bleed 512×512 HD brand emblem
/// (and untouched Zako AI artwork). All 12 render edge-to-edge with zero dark inversion.
const Map<String, ProviderBrandStyle> builtInProviderBrandStyles = {
  zakoProviderId: ProviderBrandStyle(
    accent: Color(0xFFB87B5A),
    lightBgStart: Color(0xFFF6E7DC),
    lightBgEnd: Color(0xFFEBD2C2),
    darkBgStart: Color(0xFF33251D),
    darkBgEnd: Color(0xFF261B15),
    surface: ProviderIconSurface.fullBleedArt,
    backdropTone: ProviderBackdropTone.vibrant,
  ),
  'p-openai': ProviderBrandStyle(
    accent: Color(0xFF10A37F),
    lightBgStart: Color(0xFF16352F),
    lightBgEnd: Color(0xFF0A1517),
    darkBgStart: Color(0xFF16352F),
    darkBgEnd: Color(0xFF0A1517),
    surface: ProviderIconSurface.fullBleedArt,
    backdropTone: ProviderBackdropTone.dark,
  ),
  'p-anthropic': ProviderBrandStyle(
    accent: Color(0xFFD97757),
    lightBgStart: Color(0xFFE07C5C),
    lightBgEnd: Color(0xFFC15E3E),
    darkBgStart: Color(0xFFE07C5C),
    darkBgEnd: Color(0xFFC15E3E),
    surface: ProviderIconSurface.fullBleedArt,
    backdropTone: ProviderBackdropTone.vibrant,
  ),
  'p-gemini': ProviderBrandStyle(
    accent: Color(0xFF4F8DF5),
    lightBgStart: Color(0xFFFFFFFF),
    lightBgEnd: Color(0xFFE1EDFD),
    darkBgStart: Color(0xFFFFFFFF),
    darkBgEnd: Color(0xFFE1EDFD),
    surface: ProviderIconSurface.fullBleedArt,
    backdropTone: ProviderBackdropTone.light,
  ),
  'p-deepseek': ProviderBrandStyle(
    accent: Color(0xFF4D6BFD),
    lightBgStart: Color(0xFF5471FD),
    lightBgEnd: Color(0xFF354DE1),
    darkBgStart: Color(0xFF5471FD),
    darkBgEnd: Color(0xFF354DE1),
    surface: ProviderIconSurface.fullBleedArt,
    backdropTone: ProviderBackdropTone.vibrant,
  ),
  'p-openrouter': ProviderBrandStyle(
    accent: Color(0xFF6B7CFF),
    lightBgStart: Color(0xFF23283E),
    lightBgEnd: Color(0xFF0F111D),
    darkBgStart: Color(0xFF23283E),
    darkBgEnd: Color(0xFF0F111D),
    surface: ProviderIconSurface.fullBleedArt,
    backdropTone: ProviderBackdropTone.dark,
  ),
  'p-siliconflow': ProviderBrandStyle(
    accent: Color(0xFF7C3AED),
    lightBgStart: Color(0xFF8546F5),
    lightBgEnd: Color(0xFF5521C1),
    darkBgStart: Color(0xFF8546F5),
    darkBgEnd: Color(0xFF5521C1),
    surface: ProviderIconSurface.fullBleedArt,
    backdropTone: ProviderBackdropTone.vibrant,
  ),
  'p-moonshot': ProviderBrandStyle(
    accent: Color(0xFF64B5F6),
    lightBgStart: Color(0xFF192744),
    lightBgEnd: Color(0xFF0C101C),
    darkBgStart: Color(0xFF192744),
    darkBgEnd: Color(0xFF0C101C),
    surface: ProviderIconSurface.fullBleedArt,
    backdropTone: ProviderBackdropTone.dark,
  ),
  'p-dashscope': ProviderBrandStyle(
    accent: Color(0xFF635BFF),
    lightBgStart: Color(0xFF5A4EF0),
    lightBgEnd: Color(0xFF312599),
    darkBgStart: Color(0xFF5A4EF0),
    darkBgEnd: Color(0xFF312599),
    surface: ProviderIconSurface.fullBleedArt,
    backdropTone: ProviderBackdropTone.vibrant,
  ),
  'p-volc': ProviderBrandStyle(
    accent: Color(0xFF1A6BFF),
    lightBgStart: Color(0xFFFFFFFF),
    lightBgEnd: Color(0xFFE0ECFD),
    darkBgStart: Color(0xFFFFFFFF),
    darkBgEnd: Color(0xFFE0ECFD),
    surface: ProviderIconSurface.fullBleedArt,
    backdropTone: ProviderBackdropTone.light,
  ),
  'p-zhipu': ProviderBrandStyle(
    accent: Color(0xFF345CFF),
    lightBgStart: Color(0xFF3962FC),
    lightBgEnd: Color(0xFF1D36C5),
    darkBgStart: Color(0xFF3962FC),
    darkBgEnd: Color(0xFF1D36C5),
    surface: ProviderIconSurface.fullBleedArt,
    backdropTone: ProviderBackdropTone.vibrant,
  ),
  'p-xai': ProviderBrandStyle(
    accent: Color(0xFF6B7280),
    lightBgStart: Color(0xFF21252E),
    lightBgEnd: Color(0xFF0B0C10),
    darkBgStart: Color(0xFF21252E),
    darkBgEnd: Color(0xFF0B0C10),
    surface: ProviderIconSurface.fullBleedArt,
    backdropTone: ProviderBackdropTone.dark,
  ),
};

/// Curated editorial jewel gradients for custom providers without a bundled asset.
const List<ProviderBrandStyle> customProviderPalettes = [
  // Caramel Bronze
  ProviderBrandStyle(
    accent: Color(0xFFB57644),
    lightBgStart: Color(0xFFC48653),
    lightBgEnd: Color(0xFF945A2D),
    darkBgStart: Color(0xFFA86F41),
    darkBgEnd: Color(0xFF744521),
    surface: ProviderIconSurface.monogram,
  ),
  // Jade Sage
  ProviderBrandStyle(
    accent: Color(0xFF3A9170),
    lightBgStart: Color(0xFF4AA582),
    lightBgEnd: Color(0xFF2B6F56),
    darkBgStart: Color(0xFF3E8F70),
    darkBgEnd: Color(0xFF225944),
    surface: ProviderIconSurface.monogram,
  ),
  // Cobalt Indigo
  ProviderBrandStyle(
    accent: Color(0xFF4A6CE0),
    lightBgStart: Color(0xFF6082EE),
    lightBgEnd: Color(0xFF3A54B8),
    darkBgStart: Color(0xFF4E6ED4),
    darkBgEnd: Color(0xFF2D4396),
    surface: ProviderIconSurface.monogram,
  ),
  // Terracotta Rose
  ProviderBrandStyle(
    accent: Color(0xFFC45C77),
    lightBgStart: Color(0xFFD6708A),
    lightBgEnd: Color(0xFF9E3F59),
    darkBgStart: Color(0xFFB85A72),
    darkBgEnd: Color(0xFF7D3146),
    surface: ProviderIconSurface.monogram,
  ),
  // Iris Violet
  ProviderBrandStyle(
    accent: Color(0xFF7B5CD6),
    lightBgStart: Color(0xFF8E72E6),
    lightBgEnd: Color(0xFF5E41B0),
    darkBgStart: Color(0xFF785CC9),
    darkBgEnd: Color(0xFF4A338F),
    surface: ProviderIconSurface.monogram,
  ),
  // Cerulean Ocean
  ProviderBrandStyle(
    accent: Color(0xFF2B8AA8),
    lightBgStart: Color(0xFF3FA0BF),
    lightBgEnd: Color(0xFF1E6A85),
    darkBgStart: Color(0xFF3389A6),
    darkBgEnd: Color(0xFF18546B),
    surface: ProviderIconSurface.monogram,
  ),
  // Warm Coral
  ProviderBrandStyle(
    accent: Color(0xFFD16847),
    lightBgStart: Color(0xFFE07D5C),
    lightBgEnd: Color(0xFFA84A2D),
    darkBgStart: Color(0xFFC26446),
    darkBgEnd: Color(0xFF853921),
    surface: ProviderIconSurface.monogram,
  ),
  // Slate Plum
  ProviderBrandStyle(
    accent: Color(0xFF646C96),
    lightBgStart: Color(0xFF7982AD),
    lightBgEnd: Color(0xFF4B5278),
    darkBgStart: Color(0xFF666F96),
    darkBgEnd: Color(0xFF3D4363),
    surface: ProviderIconSurface.monogram,
  ),
];

/// Deterministic FNV-1a-style hash selecting a consistent curated palette for custom providers.
ProviderBrandStyle customProviderBrandStyle(String seed) {
  var hash = 2166136261;
  for (final code in seed.codeUnits) {
    hash ^= code;
    hash = (hash * 16777619) & 0x7fffffff;
  }
  return customProviderPalettes[hash % customProviderPalettes.length];
}

/// Extracts a clean 1–2 glyph monogram for custom provider badges.
String providerMonogram(String name) {
  final trimmed = name.trim();
  if (trimmed.isEmpty) return 'P';
  final firstRune = trimmed.runes.first;
  // CJK or non-ASCII scripts read best as a single bold grapheme.
  if (firstRune > 0x7F) return trimmed.characters.first.toUpperCase();
  final words = trimmed.split(RegExp(r'[\s\-_/]+')).where((w) => w.isNotEmpty).toList();
  if (words.length >= 2) {
    final a = words[0].characters.first;
    final b = words[1].characters.first;
    return '$a$b'.toUpperCase();
  }
  // Check CamelCase (e.g. "OpenRouter" -> "OR", "DeepInfra" -> "DI").
  final uppers = RegExp(r'[A-Z]').allMatches(trimmed).map((m) => m.group(0)!).toList();
  if (uppers.length >= 2 && uppers.length < trimmed.length) {
    return '${uppers[0]}${uppers[1]}';
  }
  return trimmed.characters.first.toUpperCase();
}

extension ProviderBranding on ProviderConfig {
  bool get isZako => id == zakoProviderId;
  String? get iconAsset => builtIn ? providerIconAssets[id] : null;

  ProviderBrandStyle get brandStyle {
    if (builtIn) {
      final style = builtInProviderBrandStyles[id];
      if (style != null) return style;
    }
    final seed = name.trim().isNotEmpty ? name.trim().toLowerCase() : id;
    return customProviderBrandStyle(seed);
  }

  String get monogram => providerMonogram(name);
}
