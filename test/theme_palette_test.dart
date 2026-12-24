import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/core/accent_colors.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/ui/widgets/code_block.dart';
import 'package:mewhub/ui/widgets/common.dart';
import 'package:mewhub/ui/widgets/markdown_view.dart';

double _contrast(Color a, Color b) {
  final x = a.computeLuminance();
  final y = b.computeLuminance();
  return (math.max(x, y) + 0.05) / (math.min(x, y) + 0.05);
}

double _hueGap(Color a, Color b) {
  final d = (HSLColor.fromColor(a).hue - HSLColor.fromColor(b).hue).abs() % 360;
  return math.min(d, 360 - d);
}

void main() {
  test('Caramel keeps the designed milk palette exactly', () {
    final light = MewTheme.light(0);
    expect(light.colorScheme.surface, MewColors.cream);
    expect(light.colorScheme.surfaceContainerLow, MewColors.milk);
    expect(light.colorScheme.surfaceContainer, MewColors.porcelain);
    expect(light.colorScheme.surfaceContainerHighest, MewColors.oat);
    expect(light.colorScheme.onSurface, MewColors.ink);
    expect(light.colorScheme.onSurfaceVariant, MewColors.mute);
    expect(light.colorScheme.onSecondaryContainer, MewColors.cocoa);
    expect(light.snackBarTheme.backgroundColor, MewColors.cocoa);
    final dark = MewTheme.dark(0);
    expect(dark.colorScheme.surface, MewColors.nightBase);
    expect(dark.colorScheme.surfaceContainerLow, MewColors.nightSurface);
    expect(dark.colorScheme.surfaceContainerHigh, MewColors.nightRaised);
    expect(dark.colorScheme.outlineVariant, MewColors.nightLine);
    final extra = light.extension<MewThemeColors>()!;
    expect(extra.accentGlow, const Color(0xFFE7B98F));
    expect(extra.codeSurface, const Color(0xFFF7F2EB));
    expect(extra.inlineCode, const Color(0xFF8B4F28));
    expect(extra.toastSurface, MewColors.cocoa);
    expect(extra.cardSurface, MewColors.milk);
    expect(dark.extension<MewThemeColors>()!.codeSurface, const Color(0xFF1C1915));
    expect(dark.extension<MewThemeColors>()!.cardBorder, MewColors.nightLine);
  });

  test('other accents re-tint every neutral and extra colour of the theme', () {
    for (var i = 1; i < accentColors.length; i++) {
      final accent = accentColors[i];
      for (final dark in [false, true]) {
        final theme = dark ? MewTheme.dark(i) : MewTheme.light(i);
        final s = theme.colorScheme;
        final reason = 'accent $i dark=$dark';
        expect(s.surface, mewRetint(dark ? MewColors.nightBase : MewColors.cream, accent), reason: reason);
        expect(s.onSurface, mewRetint(dark ? const Color(0xFFF1EAE1) : MewColors.ink, accent), reason: reason);
        expect(s.surfaceContainerLow, mewRetint(dark ? MewColors.nightSurface : MewColors.milk, accent));
        expect(s.outlineVariant, mewRetint(dark ? MewColors.nightLine : const Color(0xFFEAE0D3), accent));
        expect(theme.extension<MewThemeColors>(), MewThemeColors.forAccent(accent, theme.brightness), reason: reason);
        // Text stays as readable as the designed palette.
        expect(_contrast(s.onSurface, s.surface), greaterThan(12), reason: reason);
        expect(_contrast(s.onSurfaceVariant, s.surface), greaterThan(3.2), reason: reason);
        expect(_contrast(Colors.white, theme.snackBarTheme.backgroundColor!), greaterThan(7), reason: reason);
      }
      // Hues far from Caramel visibly move the cream and the gradient glow with them.
      if (_hueGap(accent, MewColors.caramel) > 30) {
        expect(MewTheme.light(i).colorScheme.surface, isNot(MewColors.cream));
        final glow = MewTheme.light(i).extension<MewThemeColors>()!.accentGlow;
        expect(_hueGap(glow, accent), lessThan(_hueGap(glow, MewColors.caramel)));
      }
    }
  });

  test('retinting keeps lightness and turns hue with the accent', () {
    const designed = Color(0xFFE7B98F);
    for (final accent in accentColors) {
      final out = HSLColor.fromColor(mewRetint(designed, accent));
      final source = HSLColor.fromColor(designed);
      expect(out.lightness, closeTo(source.lightness, 0.01));
      final expected = (source.hue + HSLColor.fromColor(accent).hue - HSLColor.fromColor(MewColors.caramel).hue) % 360;
      final gap = (out.hue - expected).abs() % 360;
      expect(math.min(gap, 360 - gap), lessThan(2));
    }
    expect(mewRetint(Colors.white, accentColors[4]), Colors.white);
  });

  test('themes compare equal for the same accent and lerp their extras', () {
    expect(MewTheme.light(3), MewTheme.light(3));
    expect(MewTheme.dark(3), MewTheme.dark(3));
    expect(MewTheme.light(3) == MewTheme.light(4), isFalse);
    final mid = ThemeData.lerp(MewTheme.light(0), MewTheme.light(4), 0.5).extension<MewThemeColors>()!;
    final a = MewTheme.light(0).extension<MewThemeColors>()!;
    final b = MewTheme.light(4).extension<MewThemeColors>()!;
    expect(mid.codeSurface, Color.lerp(a.codeSurface, b.codeSurface, 0.5));
    expect(mid.cardSurface, Color.lerp(a.cardSurface, b.cardSurface, 0.5));
    expect(mid.elevatedSurface, Color.lerp(a.elevatedSurface, b.elevatedSurface, 0.5));
    expect(mid.accentSoft, Color.lerp(a.accentSoft, b.accentSoft, 0.5));
  });

  test('all 18 curated accent presets preserve legacy indices 0..5 and wrap safely', () {
    expect(accentColors, hasLength(18));
    expect(accentPresets, hasLength(18));
    expect(accentColorNamesZh, hasLength(18));
    expect(accentColorNamesEn, hasLength(18));
    expect(accentColorNames, hasLength(18));
    expect(MewColors.accents, hasLength(18));
    expect(MewColors.presets, hasLength(18));
    expect(MewColors.accentNames, hasLength(18));

    // Legacy indices 0..5 stay identical for saved settings compatibility.
    expect(accentColors.sublist(0, 6), const <Color>[
      Color(0xFFB07D52),
      Color(0xFFC48A9A),
      Color(0xFF7E9C8B),
      Color(0xFF8A93B8),
      Color(0xFF6F98AD),
      Color(0xFFB8956A),
    ]);

    expect(accentColors.toSet(), hasLength(18));
    for (var i = 0; i < accentColors.length; i++) {
      final preset = accentPresetAt(i);
      expect(preset.color, accentColors[i]);
      expect(preset.nameZh, accentColorNamesZh[i]);
      expect(preset.nameEn, accentColorNamesEn[i]);
      expect(preset.label(isZh: true), accentColorNamesZh[i]);
      expect(preset.label(isZh: false), accentColorNamesEn[i]);
      expect(preset.displayName, accentColorNames[i]);
      expect(MewColors.presetAt(i).color, accentColors[i]);
      expect(MewTheme.light(i), MewTheme.light(i));
      expect(MewTheme.dark(i), MewTheme.dark(i));
    }

    expect(accentColorAt(18), accentColors[0]);
    expect(accentPresetAt(19).color, accentColors[1]);
    expect(accentColorAt(-1), accentColors[17]);
  });

  test('large-R MewRadius tokens and Material themes enforce rounded pill geometry', () {
    expect(MewRadius.xs, 14.0);
    expect(MewRadius.sm, 18.0);
    expect(MewRadius.md, 24.0);
    expect(MewRadius.lg, 28.0);
    expect(MewRadius.xl, 32.0);
    expect(MewRadius.sheet, 34.0);
    expect(MewRadius.pill, 999.0);
    expect(MewRadius.rSheet, const BorderRadius.all(Radius.circular(34.0)));

    for (final theme in [MewTheme.light(0), MewTheme.dark(10)]) {
      final cardShape = theme.cardTheme.shape! as RoundedRectangleBorder;
      expect(cardShape.borderRadius, BorderRadius.circular(24));

      final dialogShape = theme.dialogTheme.shape! as RoundedRectangleBorder;
      expect(dialogShape.borderRadius, BorderRadius.circular(30));

      final sheetShape = theme.bottomSheetTheme.shape! as RoundedRectangleBorder;
      expect(sheetShape.borderRadius, const BorderRadius.vertical(top: Radius.circular(34)));

      final popupShape = theme.popupMenuTheme.shape! as RoundedRectangleBorder;
      expect(popupShape.borderRadius, BorderRadius.circular(24));

      final tileShape = theme.listTileTheme.shape! as RoundedRectangleBorder;
      expect(tileShape.borderRadius, BorderRadius.circular(20));

      expect(theme.filledButtonTheme.style!.shape!.resolve(const {}), isA<StadiumBorder>());
      expect(theme.outlinedButtonTheme.style!.shape!.resolve(const {}), isA<StadiumBorder>());
      expect(theme.textButtonTheme.style!.shape!.resolve(const {}), isA<StadiumBorder>());
      expect(theme.iconButtonTheme.style!.shape!.resolve(const {}), isA<StadiumBorder>());
      expect(theme.chipTheme.shape, isA<StadiumBorder>());

      final inputBorder = theme.inputDecorationTheme.border! as OutlineInputBorder;
      expect(inputBorder.borderRadius, BorderRadius.circular(24));

      final tooltipDeco = theme.tooltipTheme.decoration! as BoxDecoration;
      expect(tooltipDeco.borderRadius, BorderRadius.circular(18));
    }
  });

  test('MewL10n provides bilingual strings and clean transfer formatters', () {
    final prev = I18n.isZh;
    addTearDown(() => I18n.isZh = prev);

    I18n.isZh = true;
    expect(MewL10n.branchAction, '创建分支');
    expect(MewL10n.branchedTitle('聊天记录'), '聊天记录（分支）');
    expect(MewL10n.branchedTitle('   '), '新对话（分支）');
    expect(MewL10n.modelsCount(3), '3 个模型');
    expect(MewL10n.backupPhaseUploading, contains('上传'));
    expect(MewL10n.expandColors, isNotEmpty);
    expect(MewL10n.collapseColors, isNotEmpty);
    expect(MewL10n.accentCountLabel(18), '18 种主题色');
    expect(MewL10n.moreColors, isNotEmpty);
    expect(MewL10n.branchFromHere, '从此处分支');
    expect(MewL10n.branchFromHereSubtitle, isNotEmpty);
    expect(MewL10n.branchedFromMessage, isNotEmpty);
    expect(MewL10n.bookmarkAction, isNotEmpty);
    expect(MewL10n.unbookmarkAction, isNotEmpty);
    expect(MewL10n.bookmarksTitle, isNotEmpty);
    expect(MewL10n.bookmarksEmpty, isNotEmpty);
    expect(MewL10n.bookmarksEmptyHint, isNotEmpty);
    expect(MewL10n.bookmarkedToast, isNotEmpty);
    expect(MewL10n.unbookmarkedToast, isNotEmpty);
    expect(MewL10n.jumpToMessage, isNotEmpty);
    expect(MewL10n.bookmarksCount(3), '3 条收藏');
    expect(MewL10n.quickPromptsTitle, '快捷指令');
    expect(MewL10n.quickPromptsHint, isNotEmpty);
    expect(MewL10n.addPromptTemplate, isNotEmpty);
    expect(MewL10n.editPromptTemplate, isNotEmpty);
    expect(MewL10n.promptTitleLabel, isNotEmpty);
    expect(MewL10n.promptContentLabel, isNotEmpty);
    expect(MewL10n.promptSaved, isNotEmpty);
    expect(MewL10n.promptDeleted, isNotEmpty);
    expect(MewL10n.noPromptTemplates, isNotEmpty);
    expect(MewL10n.builtInPrompts, isNotEmpty);
    expect(MewL10n.customPrompts, isNotEmpty);
    expect(MewL10n.managePrompts, isNotEmpty);
    expect(MewL10n.focusReadingMode, isNotEmpty);
    expect(MewL10n.exitFocusMode, isNotEmpty);
    expect(MewL10n.responseStyleTitle, isNotEmpty);
    expect(MewL10n.stylePrecise, isNotEmpty);
    expect(MewL10n.styleBalanced, isNotEmpty);
    expect(MewL10n.styleCreative, isNotEmpty);
    expect(MewL10n.copyPlainText, isNotEmpty);
    expect(MewL10n.copyMarkdown, isNotEmpty);

    I18n.isZh = false;
    expect(MewL10n.branchAction, 'Branch');
    expect(MewL10n.branchedTitle('Planning'), 'Planning (Branch)');
    expect(MewL10n.branchedTitle(''), 'New chat (Branch)');
    expect(MewL10n.modelsCount(1), '1 model');
    expect(MewL10n.modelsCount(4), '4 models');
    expect(MewL10n.backupPhaseUploading, contains('Uploading'));
    expect(MewL10n.accentCountLabel(1), '1 color');
    expect(MewL10n.accentCountLabel(18), '18 colors');
    expect(MewL10n.branchFromHere, 'Branch from here');
    expect(MewL10n.bookmarksCount(1), '1 bookmark');
    expect(MewL10n.bookmarksCount(5), '5 bookmarks');
    expect(MewL10n.quickPromptsTitle, 'Quick prompts');
    expect(MewL10n.focusReadingMode, 'Focus reading');
    expect(MewL10n.exitFocusMode, 'Exit focus');
    expect(MewL10n.stylePrecise, 'Precise');
    expect(MewL10n.styleBalanced, 'Balanced');
    expect(MewL10n.styleCreative, 'Creative');
    expect(MewL10n.copyPlainText, 'Copy plain text');
    expect(MewL10n.copyMarkdown, 'Copy Markdown');

    expect(MewL10n.formatBytes(0), '0 B');
    expect(MewL10n.formatBytes(512), '512 B');
    expect(MewL10n.formatBytes(1536), '1.50 KB');
    expect(MewL10n.formatBytes(12 * 1024 * 1024), '12.0 MB');
    expect(MewL10n.formatTransferSpeed(0), '—');
    expect(MewL10n.formatTransferSpeed(2 * 1024 * 1024), '2.00 MB/s');
    expect(MewL10n.formatElapsed(const Duration(seconds: 65)), '1:05');
  });

  testWidgets('code blocks, inline code and toasts use the accent palette', (tester) async {
    final theme = MewTheme.light(4);
    final extra = theme.extension<MewThemeColors>()!;
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: Scaffold(
          body: Builder(
            builder: (c) {
              context = c;
              return const SingleChildScrollView(
                child: Column(
                  children: [
                    CodeBlock(code: 'print(1);', language: 'dart'),
                    MarkdownView(data: 'Run `flutter test` now'),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    bool painted(Color color) => find
        .byWidgetPredicate(
          (w) => w is Container && w.decoration is BoxDecoration && (w.decoration! as BoxDecoration).color == color,
        )
        .evaluate()
        .isNotEmpty;
    expect(painted(extra.codeSurface), isTrue);
    final spans = <TextSpan>[];
    for (final rich in tester.widgetList<RichText>(find.byType(RichText))) {
      rich.text.visitChildren((span) {
        if (span is TextSpan) spans.add(span);
        return true;
      });
    }
    expect(spans.firstWhere((span) => span.text == 'flutter test').style?.color, extra.inlineCode);

    toast(context, 'Saved');
    await tester.pump(const Duration(milliseconds: 300));
    expect(painted(extra.toastSurface), isTrue);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
  });
}
