import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/ai/provider_config.dart';
import 'package:mewhub/app.dart';
import 'package:mewhub/data/settings.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/ui/chat/composer.dart';
import 'package:mewhub/ui/onboarding.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/ui/widgets/common.dart';
import 'package:mewhub/ui/widgets/motion.dart';
import 'package:provider/provider.dart';

class _OnboardingSettings extends ChangeNotifier implements SettingsStore {
  _OnboardingSettings() : _value = AppSettings.fromJson(const {});
  AppSettings _value;

  @override
  AppSettings get value => _value;

  @override
  void update(AppSettings Function(AppSettings current) transform) {
    _value = transform(_value);
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Widget _composer({required Future<void> Function(String) onSend}) => Composer(
  settings: AppSettings.fromJson(const {}),
  generating: false,
  onSend: (parts) => onSend(parts.map((p) => (p as dynamic).text as String).join()),
  onStop: () {},
  modelLabel: 'gpt-5.6',
  onPickModel: () {},
  searchEnabled: false,
  onToggleSearch: () {},
  reasoning: ReasoningLevel.auto,
  onReasoning: (_) {},
  supportsReasoning: true,
  supportsVision: true,
  onCompress: () {},
);

void main() {
  test('the light and dark themes keep the Android navigation area seamless', () {
    for (final theme in [MewTheme.light(0), MewTheme.dark(0)]) {
      final style = theme.appBarTheme.systemOverlayStyle!;
      expect(style.systemNavigationBarColor, Colors.transparent);
      expect(style.systemNavigationBarDividerColor, Colors.transparent);
      expect(style.systemNavigationBarContrastEnforced, isFalse);
      expect(style.statusBarColor, Colors.transparent);
      expect(style.systemStatusBarContrastEnforced, isFalse);
    }
  });

  testWidgets('toast sits above the composer and closes from its button', (tester) async {
    late BuildContext ctx;
    await tester.pumpWidget(
      MaterialApp(
        theme: MewTheme.light(0),
        home: Scaffold(
          body: Builder(
            builder: (c) {
              ctx = c;
              return Align(
                alignment: Alignment.bottomCenter,
                child: _composer(onSend: (_) async {}),
              );
            },
          ),
        ),
      ),
    );
    toast(ctx, 'Web search on');
    await tester.pumpAndSettle();
    expect(find.text('Web search on'), findsOneWidget);

    final toastBox = tester.getRect(find.text('Web search on'));
    final inputBox = tester.getRect(find.byType(TextField));
    expect(toastBox.bottom, lessThan(inputBox.top), reason: 'toast must not cover the input');

    // A second toast replaces the first instead of stacking.
    toast(ctx, 'Web search off');
    await tester.pumpAndSettle();
    expect(find.text('Web search on'), findsNothing);
    expect(find.text('Web search off'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.close_rounded).last);
    await tester.pumpAndSettle();
    expect(find.text('Web search off'), findsNothing);

    // Auto-dismiss also cleans up its timer.
    toast(ctx, 'bye');
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(find.text('bye'), findsNothing);
  });

  testWidgets('full-screen editor shares the draft and can send it', (tester) async {
    final sent = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: MewTheme.light(0),
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: _composer(onSend: (v) async => sent.add(v)),
          ),
        ),
      ),
    );
    await tester.enterText(find.byType(TextField), 'draft');
    await tester.tap(find.byIcon(Icons.open_in_full_rounded));
    await tester.pumpAndSettle();
    expect(find.byType(FullScreenEditor), findsOneWidget);

    final editor = find.descendant(of: find.byType(FullScreenEditor), matching: find.byType(TextField));
    expect(tester.widget<TextField>(editor).controller!.text, 'draft');
    await tester.enterText(editor, 'draft\nline two');
    await tester.pump();
    expect(find.textContaining('2'), findsWidgets);

    // Collapse keeps the text in the composer.
    await tester.tap(find.byIcon(Icons.close_fullscreen_rounded));
    await tester.pumpAndSettle();
    expect(find.byType(FullScreenEditor), findsNothing);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, 'draft\nline two');

    await tester.tap(find.byIcon(Icons.open_in_full_rounded));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(of: find.byType(FullScreenEditor), matching: find.byIcon(Icons.arrow_upward_rounded)),
    );
    await tester.pumpAndSettle();
    expect(sent, ['draft\nline two']);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, isEmpty);
  });

  testWidgets('full-screen editor button aligns with the send button', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: _composer(onSend: (_) async {}),
          ),
        ),
      ),
    );
    final expandX = tester.getCenter(find.byIcon(Icons.open_in_full_rounded)).dx;
    final sendX = tester.getCenter(find.byIcon(Icons.arrow_upward_rounded)).dx;
    expect((expandX - sendX).abs(), lessThanOrEqualTo(1));
  });

  testWidgets('model and reasoning sit in the input row, with no voice button', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: MewTheme.light(0),
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: _composer(onSend: (_) async {}),
          ),
        ),
      ),
    );
    final input = find.byKey(const ValueKey('composer-input'));
    final model = find.byKey(const ValueKey('composer-model-chip'));
    final reasoning = find.byWidgetPredicate((w) => w is Tooltip && w.message == '思考强度');
    expect(find.descendant(of: input, matching: model), findsOneWidget);
    expect(find.descendant(of: input, matching: reasoning), findsOneWidget);
    // One action row: model, reasoning and send share a line under the text.
    final send = tester.getCenter(find.byIcon(Icons.arrow_upward_rounded));
    expect((tester.getCenter(model).dy - send.dy).abs(), lessThan(1));
    expect((tester.getCenter(reasoning).dy - send.dy).abs(), lessThan(1));
    expect(tester.getRect(model).top, greaterThan(tester.getRect(find.byType(TextField)).bottom - 1));
    for (final icon in [Icons.mic_none_rounded, Icons.mic_rounded, Icons.graphic_eq_rounded]) {
      expect(find.byIcon(icon), findsNothing);
    }
    expect(find.byTooltip('语音输入'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('showMewPopoverMenu clamps within viewport and returns tapped action', (tester) async {
    late BuildContext ctx;
    String? chosen;
    var dismissed = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: MewTheme.dark(2),
        home: Scaffold(
          body: Builder(
            builder: (c) {
              ctx = c;
              return const SizedBox.expand();
            },
          ),
        ),
      ),
    );

    final future = showMewPopoverMenu<String>(
      context: ctx,
      anchorRect: const Rect.fromLTWH(20, 560, 260, 48),
      onDismiss: () => dismissed = true,
      actions: const [
        MewPopoverAction(value: 'branch', icon: Icons.call_split_rounded, label: 'Branch'),
        MewPopoverAction(value: 'rename', icon: Icons.edit_outlined, label: 'Rename'),
        MewPopoverAction(value: 'delete', icon: Icons.delete_outline_rounded, label: 'Delete', destructive: true),
      ],
    ).then((v) => chosen = v);

    await tester.pumpAndSettle();
    expect(find.text('Branch'), findsOneWidget);
    expect(find.text('Delete'), findsOneWidget);

    final deleteRect = tester.getRect(find.text('Delete'));
    final screen = tester.getSize(find.byType(Scaffold));
    expect(deleteRect.bottom, lessThanOrEqualTo(screen.height - 12));
    expect(deleteRect.top, greaterThanOrEqualTo(12));

    await tester.tap(find.text('Branch'));
    await tester.pumpAndSettle();
    await future;
    expect(chosen, 'branch');
    expect(dismissed, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('MewAnimatedProgressBar and motion helpers settle cleanly and respect reduced motion', (tester) async {
    double? progress;
    var tappedCard = false;
    var tappedIcon = false;
    late StateSetter rebuild;
    await tester.pumpWidget(
      MaterialApp(
        theme: MewTheme.light(0),
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              rebuild = setState;
              return Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  children: [
                    MewAnimatedProgressBar(value: progress),
                    const SizedBox(height: 12),
                    MewCard(
                      padding: const EdgeInsets.all(12),
                      onTap: () => tappedCard = true,
                      child: Row(
                        children: [
                          const MewPillBadge(label: 'Ready', dot: true),
                          const Spacer(),
                          MewIconButton(
                            icon: Icons.add_rounded,
                            onTap: () => tappedIcon = true,
                            tooltip: 'Add',
                            active: true,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
    // Indeterminate renders cleanly without throwing.
    await tester.pump(const Duration(milliseconds: 200));
    // Transitioning to determinate stops the repeating ticker so pumpAndSettle finishes cleanly.
    rebuild(() => progress = 0.65);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Ready'));
    await tester.pumpAndSettle();
    expect(tappedCard, isTrue);

    await tester.tap(find.byIcon(Icons.add_rounded));
    await tester.pumpAndSettle();
    expect(tappedIcon, isTrue);

    // Reduced-motion mode settles even with indeterminate progress + AmbientBackground + TypingDots,
    // and non-interactive MewCard hosts ListTile without ink-visibility assertions.
    var tappedListTile = false;
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: MaterialApp(
          theme: MewTheme.dark(1),
          home: Scaffold(
            body: AmbientBackground(
              child: Center(
                child: EntranceFx(
                  index: 2,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const MewAnimatedProgressBar(value: null),
                      const SizedBox(height: 8),
                      const TypingDots(),
                      const SizedBox(height: 8),
                      MewCard(
                        child: ListTile(title: const Text('Nested tile'), onTap: () => tappedListTile = true),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Nested tile'));
    await tester.pumpAndSettle();
    expect(tappedListTile, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('OnboardingPage steps forward, toggles API key visibility, steps back, and skips cleanly', (
    tester,
  ) async {
    final store = _OnboardingSettings();
    addTearDown(store.dispose);
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: ChangeNotifierProvider<SettingsStore>.value(
          value: store,
          child: MaterialApp(theme: MewTheme.dark(0), home: const OnboardingPage()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('MewHub'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.arrow_forward_rounded));
    await tester.pumpAndSettle();
    expect(find.text('API Key'), findsOneWidget);

    // Toggle API key visibility.
    await tester.tap(find.byIcon(Icons.visibility_outlined));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.visibility_off_outlined), findsOneWidget);

    // Step back to welcome.
    await tester.tap(find.byIcon(Icons.arrow_back_rounded));
    await tester.pumpAndSettle();
    expect(find.text('MewHub'), findsOneWidget);

    // Skip marks onboarded true.
    await tester.tap(find.byType(TextButton).first);
    await tester.pumpAndSettle();
    expect(store.value.onboarded, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('MewUnfocusNavigatorObserver unfocuses TextFields on route push, pop, and replace', (tester) async {
    final firstFocus = FocusNode();
    final secondFocus = FocusNode();
    addTearDown(firstFocus.dispose);
    addTearDown(secondFocus.dispose);

    late NavigatorState nav;
    await tester.pumpWidget(
      MaterialApp(
        theme: MewTheme.light(0),
        navigatorObservers: [MewUnfocusNavigatorObserver()],
        home: Scaffold(
          body: Builder(
            builder: (context) {
              nav = Navigator.of(context);
              return TextField(key: const ValueKey('first-field'), focusNode: firstFocus);
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(firstFocus.hasFocus, isFalse);

    // Explicitly tap the first TextField to acquire focus.
    await tester.tap(find.byKey(const ValueKey('first-field')));
    await tester.pump();
    expect(firstFocus.hasFocus, isTrue);

    // Pushing a new route must release focus immediately.
    unawaited(
      nav.push(
        MaterialPageRoute<void>(
          builder: (_) => Scaffold(
            body: TextField(key: const ValueKey('second-field'), focusNode: secondFocus),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(firstFocus.hasFocus, isFalse);
    expect(secondFocus.hasFocus, isFalse);

    // Explicitly focus the second route's field, then pop back.
    await tester.tap(find.byKey(const ValueKey('second-field')));
    await tester.pump();
    expect(secondFocus.hasFocus, isTrue);

    nav.pop();
    await tester.pumpAndSettle();
    expect(secondFocus.hasFocus, isFalse);
    expect(firstFocus.hasFocus, isFalse);

    // Focus again and push a modal dialog, then dismiss: focus must not pop back up.
    await tester.tap(find.byKey(const ValueKey('first-field')));
    await tester.pump();
    expect(firstFocus.hasFocus, isTrue);

    unawaited(
      showDialog<void>(
        context: nav.context,
        builder: (ctx) => AlertDialog(
          content: const Text('Modal'),
          actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close'))],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(firstFocus.hasFocus, isFalse);

    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(firstFocus.hasFocus, isFalse);

    // Focus again and replace route: focus must clear cleanly.
    await tester.tap(find.byKey(const ValueKey('first-field')));
    await tester.pump();
    expect(firstFocus.hasFocus, isTrue);

    unawaited(nav.pushReplacement(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('Replaced')))));
    await tester.pumpAndSettle();
    expect(firstFocus.hasFocus, isFalse);
    expect(find.text('Replaced'), findsOneWidget);
  });

  testWidgets('promptText does not autofocus and owned widget files contain zero autofocus: true', (tester) async {
    late BuildContext ctx;
    await tester.pumpWidget(
      MaterialApp(
        theme: MewTheme.light(0),
        home: Scaffold(
          body: Builder(
            builder: (c) {
              ctx = c;
              return const SizedBox.expand();
            },
          ),
        ),
      ),
    );

    final resultFuture = promptText(ctx, 'Rename', initial: 'Hello');
    await tester.pumpAndSettle();

    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.autofocus, isFalse);
    expect(FocusManager.instance.primaryFocus is EditableTextState, isFalse);
    final editable = tester.state<EditableTextState>(find.byType(EditableText));
    expect(editable.widget.focusNode.hasFocus, isFalse);

    await tester.tap(find.byType(TextButton));
    await tester.pumpAndSettle();
    expect(await resultFuture, isNull);

    // Guard against regressions in common.dart and onboarding.dart.
    final commonSource = File('lib/ui/widgets/common.dart').readAsStringSync();
    final onboardingSource = File('lib/ui/onboarding.dart').readAsStringSync();
    expect(commonSource.contains('autofocus: true'), isFalse);
    expect(onboardingSource.contains('autofocus: true'), isFalse);
  });

  testWidgets('MewIconButton, IconBadge, MewCard, and SettingsGroup use large-R / circular defaults', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: MewTheme.light(0),
        home: Scaffold(
          body: ListView(
            children: [
              MewIconButton(icon: Icons.star_rounded, onTap: () {}),
              const IconBadge(Icons.palette_outlined),
              const MewCard(child: Text('Card body')),
              const SettingsGroup(children: [ListTile(title: Text('Row'))]),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.widget<MewIconButton>(find.byType(MewIconButton)).radius, MewRadius.pill);
    expect(tester.widget<IconBadge>(find.byType(IconBadge)).radius, MewRadius.pill);

    final cardContainer = tester.widget<Container>(
      find.descendant(of: find.byType(MewCard), matching: find.byType(Container)).first,
    );
    expect((cardContainer.decoration! as BoxDecoration).borderRadius, MewRadius.rMd);

    final settingsCard = tester.widget<Card>(
      find.descendant(of: find.byType(SettingsGroup), matching: find.byType(Card)),
    );
    expect((settingsCard.shape! as RoundedRectangleBorder).borderRadius, MewRadius.rLg);
  });
}
