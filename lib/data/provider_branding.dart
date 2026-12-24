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

/// How a bundled provider icon asset should be framed inside its squircle tile.
enum ProviderIconSurface {
  /// Transparent brand glyph floating on a soft brand-tinted gradient backdrop.
  tintedGlyph,

  /// Edge-to-edge illustrated artwork filling the squircle cleanly.
  fullBleedArt,

  /// Baked dark-background badge framed with a matching obsidian surface and luminous rim.
  darkBadge,

  /// Baked light-background monochrome badge that inverts cleanly in dark mode.
  lightMonochromeBadge,

  /// Curated deterministic gradient monogram badge for custom providers without an asset.
  monogram,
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
    this.paddingFraction = 0.14,
    this.assetScale = 1.0,
    this.darkColorMatrix,
  });

  final Color accent;
  final Color lightBgStart;
  final Color lightBgEnd;
  final Color darkBgStart;
  final Color darkBgEnd;
  final ProviderIconSurface surface;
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

/// Warm clay inversion for Anthropic's off-white card in dark mode:
/// #FAFAF7 background -> #2C2118 espresso clay; #191919 glyph -> #E0DAD3 warm ivory.
const _anthropicDarkMatrix = <double>[
  -0.80, 0, 0, 0, 244, //
  0, -0.82, 0, 0, 238, //
  0, 0, -0.84, 0, 232, //
  0, 0, 0, 1, 0, //
];

/// Crisp obsidian inversion for xAI's white card in dark mode:
/// #FFFFFF background -> #16161D obsidian; #010101 glyph -> #F5F5F7 platinum white.
const _xaiDarkMatrix = <double>[
  -0.88, 0, 0, 0, 246, //
  0, -0.88, 0, 0, 246, //
  0, 0, -0.86, 0, 248, //
  0, 0, 0, 1, 0, //
];

/// Tuned per-provider styling matching each bundled asset's exact geometry and contrast.
const Map<String, ProviderBrandStyle> builtInProviderBrandStyles = {
  zakoProviderId: ProviderBrandStyle(
    accent: Color(0xFFB87B5A),
    lightBgStart: Color(0xFFF6E7DC),
    lightBgEnd: Color(0xFFEBD2C2),
    darkBgStart: Color(0xFF33251D),
    darkBgEnd: Color(0xFF261B15),
    surface: ProviderIconSurface.fullBleedArt,
    paddingFraction: 0.0,
  ),
  'p-openai': ProviderBrandStyle(
    accent: Color(0xFF1A8CFF),
    lightBgStart: Color(0xFFECF6FF),
    lightBgEnd: Color(0xFFD8ECFF),
    darkBgStart: Color(0xFF13273E),
    darkBgEnd: Color(0xFF0E1D2F),
    surface: ProviderIconSurface.tintedGlyph,
    paddingFraction: 0.13,
  ),
  'p-anthropic': ProviderBrandStyle(
    accent: Color(0xFFD97757),
    lightBgStart: Color(0xFFFAFAF7),
    lightBgEnd: Color(0xFFF5F1EA),
    darkBgStart: Color(0xFF2C2118),
    darkBgEnd: Color(0xFF221912),
    surface: ProviderIconSurface.lightMonochromeBadge,
    paddingFraction: 0.0,
    assetScale: 1.04,
    darkColorMatrix: _anthropicDarkMatrix,
  ),
  'p-gemini': ProviderBrandStyle(
    accent: Color(0xFF4F8DF5),
    lightBgStart: Color(0xFFEEF5FF),
    lightBgEnd: Color(0xFFF3ECFF),
    darkBgStart: Color(0xFF19223B),
    darkBgEnd: Color(0xFF231B3B),
    surface: ProviderIconSurface.tintedGlyph,
    paddingFraction: 0.15,
  ),
  'p-deepseek': ProviderBrandStyle(
    accent: Color(0xFF4D6BFD),
    lightBgStart: Color(0xFFEEF2FF),
    lightBgEnd: Color(0xFFDCE5FF),
    darkBgStart: Color(0xFF172040),
    darkBgEnd: Color(0xFF111831),
    surface: ProviderIconSurface.tintedGlyph,
    paddingFraction: 0.14,
  ),
  'p-openrouter': ProviderBrandStyle(
    accent: Color(0xFF6B7CFF),
    lightBgStart: Color(0xFF141820),
    lightBgEnd: Color(0xFF090C10),
    darkBgStart: Color(0xFF181D27),
    darkBgEnd: Color(0xFF0E1117),
    surface: ProviderIconSurface.darkBadge,
    paddingFraction: 0.0,
    assetScale: 1.06,
  ),
  'p-siliconflow': ProviderBrandStyle(
    accent: Color(0xFF7B3FF2),
    lightBgStart: Color(0xFFF4EEFF),
    lightBgEnd: Color(0xFFE6DAFF),
    darkBgStart: Color(0xFF261942),
    darkBgEnd: Color(0xFF1B1230),
    surface: ProviderIconSurface.tintedGlyph,
    paddingFraction: 0.14,
  ),
  'p-moonshot': ProviderBrandStyle(
    accent: Color(0xFF7B93B2),
    lightBgStart: Color(0xFF1A1F26),
    lightBgEnd: Color(0xFF0F1217),
    darkBgStart: Color(0xFF212730),
    darkBgEnd: Color(0xFF14181E),
    surface: ProviderIconSurface.darkBadge,
    paddingFraction: 0.0,
    assetScale: 1.06,
  ),
  'p-dashscope': ProviderBrandStyle(
    accent: Color(0xFFFF6A00),
    lightBgStart: Color(0xFFFFF3E8),
    lightBgEnd: Color(0xFFFFE3C7),
    darkBgStart: Color(0xFF362011),
    darkBgEnd: Color(0xFF26160B),
    surface: ProviderIconSurface.tintedGlyph,
    paddingFraction: 0.15,
  ),
  'p-volc': ProviderBrandStyle(
    accent: Color(0xFF009AFF),
    lightBgStart: Color(0xFFEAF7FF),
    lightBgEnd: Color(0xFFD5EEFF),
    darkBgStart: Color(0xFF11263B),
    darkBgEnd: Color(0xFF0C1B2B),
    surface: ProviderIconSurface.tintedGlyph,
    paddingFraction: 0.14,
  ),
  'p-zhipu': ProviderBrandStyle(
    accent: Color(0xFF5D76F7),
    lightBgStart: Color(0xFF2A2D36),
    lightBgEnd: Color(0xFF1C1F26),
    darkBgStart: Color(0xFF2E323D),
    darkBgEnd: Color(0xFF1E2129),
    surface: ProviderIconSurface.darkBadge,
    paddingFraction: 0.03,
    assetScale: 1.02,
  ),
  'p-xai': ProviderBrandStyle(
    accent: Color(0xFF6B7280),
    lightBgStart: Color(0xFFFFFFFF),
    lightBgEnd: Color(0xFFF3F4F6),
    darkBgStart: Color(0xFF1B1B22),
    darkBgEnd: Color(0xFF131318),
    surface: ProviderIconSurface.lightMonochromeBadge,
    paddingFraction: 0.04,
    darkColorMatrix: _xaiDarkMatrix,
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
