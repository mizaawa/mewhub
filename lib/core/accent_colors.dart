import 'dart:ui';

/// Named theme accent preset with bilingual labels for the accent picker.
class AccentPreset {
  const AccentPreset({required this.color, required this.nameZh, required this.nameEn});

  final Color color;
  final String nameZh;
  final String nameEn;

  String label({required bool isZh}) => isZh ? nameZh : nameEn;

  String get displayName => '$nameZh $nameEn';
}

/// Curated theme accents offered in Settings & Display, in stored-index order.
/// Indices 0..5 preserve the original six accents for backward compatibility.
const accentPresets = <AccentPreset>[
  AccentPreset(color: Color(0xFFB07D52), nameZh: '焦糖拿铁', nameEn: 'Caramel'),
  AccentPreset(color: Color(0xFFC48A9A), nameZh: '玫瑰雾粉', nameEn: 'Dusty Rose'),
  AccentPreset(color: Color(0xFF7E9C8B), nameZh: '鼠尾草绿', nameEn: 'Sage'),
  AccentPreset(color: Color(0xFF8A93B8), nameZh: '暮光薰衣', nameEn: 'Periwinkle'),
  AccentPreset(color: Color(0xFF6F98AD), nameZh: '雾霭海蓝', nameEn: 'Ocean Mist'),
  AccentPreset(color: Color(0xFFB8956A), nameZh: '暖沙琥珀', nameEn: 'Warm Sand'),
  AccentPreset(color: Color(0xFFD97762), nameZh: '珊瑚蜜桃', nameEn: 'Coral Peach'),
  AccentPreset(color: Color(0xFFC85A5A), nameZh: '绯红陶土', nameEn: 'Terracotta'),
  AccentPreset(color: Color(0xFFA8648B), nameZh: '梅子莓果', nameEn: 'Berry Plum'),
  AccentPreset(color: Color(0xFF9B7EC8), nameZh: '紫藤丁香', nameEn: 'Wisteria'),
  AccentPreset(color: Color(0xFF5678C2), nameZh: '钴蓝墨影', nameEn: 'Cobalt'),
  AccentPreset(color: Color(0xFF4F93C9), nameZh: '晴空蔚蓝', nameEn: 'Sky Azure'),
  AccentPreset(color: Color(0xFF4E9E9A), nameZh: '冰川青瓷', nameEn: 'Glacier Teal'),
  AccentPreset(color: Color(0xFF6B9E6E), nameZh: '抹茶青苔', nameEn: 'Matcha'),
  AccentPreset(color: Color(0xFF4F8468), nameZh: '松针森绿', nameEn: 'Forest Pine'),
  AccentPreset(color: Color(0xFFD4884A), nameZh: '落日杏橙', nameEn: 'Sunset Apricot'),
  AccentPreset(color: Color(0xFFC59B43), nameZh: '蜂蜜姜黄', nameEn: 'Honey Ochre'),
  AccentPreset(color: Color(0xFF7A808A), nameZh: '雅致石墨', nameEn: 'Graphite'),
];

/// Theme accents offered in Display settings, in the order their index is stored.
/// Kept outside the UI layer so system surfaces such as notifications can use them.
const accentColors = <Color>[
  Color(0xFFB07D52),
  Color(0xFFC48A9A),
  Color(0xFF7E9C8B),
  Color(0xFF8A93B8),
  Color(0xFF6F98AD),
  Color(0xFFB8956A),
  Color(0xFFD97762),
  Color(0xFFC85A5A),
  Color(0xFFA8648B),
  Color(0xFF9B7EC8),
  Color(0xFF5678C2),
  Color(0xFF4F93C9),
  Color(0xFF4E9E9A),
  Color(0xFF6B9E6E),
  Color(0xFF4F8468),
  Color(0xFFD4884A),
  Color(0xFFC59B43),
  Color(0xFF7A808A),
];

/// Chinese names aligned 1:1 with [accentColors].
const accentColorNamesZh = <String>[
  '焦糖拿铁',
  '玫瑰雾粉',
  '鼠尾草绿',
  '暮光薰衣',
  '雾霭海蓝',
  '暖沙琥珀',
  '珊瑚蜜桃',
  '绯红陶土',
  '梅子莓果',
  '紫藤丁香',
  '钴蓝墨影',
  '晴空蔚蓝',
  '冰川青瓷',
  '抹茶青苔',
  '松针森绿',
  '落日杏橙',
  '蜂蜜姜黄',
  '雅致石墨',
];

/// English names aligned 1:1 with [accentColors].
const accentColorNamesEn = <String>[
  'Caramel',
  'Dusty Rose',
  'Sage',
  'Periwinkle',
  'Ocean Mist',
  'Warm Sand',
  'Coral Peach',
  'Terracotta',
  'Berry Plum',
  'Wisteria',
  'Cobalt',
  'Sky Azure',
  'Glacier Teal',
  'Matcha',
  'Forest Pine',
  'Sunset Apricot',
  'Honey Ochre',
  'Graphite',
];

/// Bilingual display labels aligned 1:1 with [accentColors].
const accentColorNames = <String>[
  '焦糖拿铁 Caramel',
  '玫瑰雾粉 Dusty Rose',
  '鼠尾草绿 Sage',
  '暮光薰衣 Periwinkle',
  '雾霭海蓝 Ocean Mist',
  '暖沙琥珀 Warm Sand',
  '珊瑚蜜桃 Coral Peach',
  '绯红陶土 Terracotta',
  '梅子莓果 Berry Plum',
  '紫藤丁香 Wisteria',
  '钴蓝墨影 Cobalt',
  '晴空蔚蓝 Sky Azure',
  '冰川青瓷 Glacier Teal',
  '抹茶青苔 Matcha',
  '松针森绿 Forest Pine',
  '落日杏橙 Sunset Apricot',
  '蜂蜜姜黄 Honey Ochre',
  '雅致石墨 Graphite',
];

/// The accent stored as [index], wrapping the same way the theme does.
Color accentColorAt(int index) => accentColors[index % accentColors.length];

/// The full accent preset metadata stored as [index], wrapping cleanly.
AccentPreset accentPresetAt(int index) => accentPresets[index % accentPresets.length];
