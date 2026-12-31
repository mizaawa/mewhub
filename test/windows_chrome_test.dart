import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/app.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/data/settings.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/ui/widgets/common.dart';
import 'package:mewhub/ui/widgets/desktop_window_chrome.dart';
import 'package:provider/provider.dart';

class _TestSettingsStore extends ChangeNotifier implements SettingsStore {
  _TestSettingsStore(AppSettings initial) : _value = initial;

  AppSettings _value;

  @override
  AppSettings get value => _value;

  @override
  void update(AppSettings Function(AppSettings current) transform) {
    _value = transform(_value);
    notifyListeners();
  }

  @override
  Future<void> flush() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RecordedChannelCall {
  const _RecordedChannelCall(this.method, this.arguments);
  final String method;
  final Object? arguments;
}

class _MockWindowsChromeHost {
  _MockWindowsChromeHost({this.maximized = false});

  bool maximized;
  final List<_RecordedChannelCall> calls = <_RecordedChannelCall>[];
  static const MethodChannel _channel = MethodChannel(kMewWindowChromeChannelName);

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(_RecordedChannelCall(call.method, call.arguments));
      switch (call.method) {
        case 'isMaximized':
          return maximized;
        case 'toggleMaximize':
          maximized = !maximized;
          return maximized;
        case 'startDrag':
        case 'minimize':
        case 'close':
        case 'setDarkMode':
          return null;
      }
      return null;
    });
  }

  void uninstall() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null);
  }

  Future<void> pushNativeState({required bool isMaximized}) async {
    maximized = isMaximized;
    final encoded = const StandardMethodCodec().encodeMethodCall(
      MethodCall('onWindowStateChanged', <String, Object>{'maximized': isMaximized}),
    );
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
      kMewWindowChromeChannelName,
      encoded,
      (_) {},
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    I18n.isZh = false;
  });

  group('MewWindowChromeController', () {
    test('hydrates maximized state, invokes native commands, and deduplicates setDarkMode', () async {
      final host = _MockWindowsChromeHost(maximized: true)..install();
      addTearDown(host.uninstall);

      final controller = MewWindowChromeController();
      addTearDown(controller.dispose);

      await Future<void>.delayed(Duration.zero);
      expect(controller.isMaximized, isTrue);
      expect(host.calls.map((c) => c.method), contains('isMaximized'));

      await controller.toggleMaximize();
      expect(controller.isMaximized, isFalse);

      await controller.startDrag();
      await controller.minimize();
      await controller.close();

      await controller.syncTheme(isDark: true, backgroundColor: MewColors.nightBase);
      await controller.syncTheme(isDark: true, backgroundColor: MewColors.nightBase);
      await controller.syncTheme(isDark: false, backgroundColor: MewColors.cream);

      final darkCalls = host.calls.where((c) => c.method == 'setDarkMode').toList();
      expect(darkCalls, hasLength(2));
      expect(darkCalls[0].arguments, <String, Object>{'dark': true, 'backgroundColor': MewColors.nightBase.toARGB32()});
      expect(darkCalls[1].arguments, <String, Object>{'dark': false, 'backgroundColor': MewColors.cream.toARGB32()});

      await host.pushNativeState(isMaximized: true);
      expect(controller.isMaximized, isTrue);

      await host.pushNativeState(isMaximized: false);
      expect(controller.isMaximized, isFalse);
    });

    test('handles MissingPluginException gracefully without throwing', () async {
      final controller = MewWindowChromeController();
      addTearDown(controller.dispose);

      await expectLater(controller.syncMaximizedState(), completes);
      await expectLater(controller.startDrag(), completes);
      await expectLater(controller.minimize(), completes);
      await expectLater(controller.toggleMaximize(), completes);
      await expectLater(controller.close(), completes);
      await expectLater(controller.syncTheme(isDark: true), completes);
      expect(controller.isMaximized, isFalse);
    });

    test('disposing an older controller does not clear a newer controller handler', () async {
      final host = _MockWindowsChromeHost()..install();
      addTearDown(host.uninstall);

      final first = MewWindowChromeController();
      final second = MewWindowChromeController();
      addTearDown(second.dispose);

      // Simulate Flutter remounting a keyed MaterialApp: new attaches before old disposes.
      first.dispose();

      await host.pushNativeState(isMaximized: true);
      expect(second.isMaximized, isTrue);
    });
  });

  group('MewWindowChromeFrame & MewWindowTitleBar', () {
    testWidgets('matches light, dark, and accent-retinted theme surfaces and syncs DWM dark mode', (tester) async {
      final host = _MockWindowsChromeHost()..install();
      addTearDown(host.uninstall);

      Future<void> pumpWithTheme(ThemeData theme) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            themeAnimationDuration: Duration.zero,
            builder: (context, child) => MewWindowChromeFrame(
              forceEnableForTesting: true,
              nativeBackgroundColor: theme.scaffoldBackgroundColor,
              child: child!,
            ),
            home: const Scaffold(body: Center(child: Text('Body'))),
          ),
        );
        await tester.pumpAndSettle();
      }

      // Light Caramel theme
      final lightTheme = MewTheme.light(0);
      await pumpWithTheme(lightTheme);
      var barMaterial = tester.widget<Material>(find.byKey(const ValueKey('mew-window-title-bar')));
      expect(barMaterial.color, lightTheme.scaffoldBackgroundColor);
      expect(find.text('MewHub'), findsOneWidget);

      // Dark Espresso theme
      final darkTheme = MewTheme.dark(0);
      await pumpWithTheme(darkTheme);
      barMaterial = tester.widget<Material>(find.byKey(const ValueKey('mew-window-title-bar')));
      expect(barMaterial.color, darkTheme.scaffoldBackgroundColor);

      // Accent-retinted Rose light theme
      final accentTheme = MewTheme.light(1);
      await pumpWithTheme(accentTheme);
      barMaterial = tester.widget<Material>(find.byKey(const ValueKey('mew-window-title-bar')));
      expect(barMaterial.color, accentTheme.scaffoldBackgroundColor);

      final darkCalls = host.calls.where((c) => c.method == 'setDarkMode').toList();
      expect(darkCalls, hasLength(3));
      expect((darkCalls[0].arguments! as Map)['dark'], isFalse);
      expect((darkCalls[0].arguments! as Map)['backgroundColor'], lightTheme.scaffoldBackgroundColor.toARGB32());
      expect((darkCalls[1].arguments! as Map)['dark'], isTrue);
      expect((darkCalls[1].arguments! as Map)['backgroundColor'], darkTheme.scaffoldBackgroundColor.toARGB32());
      expect((darkCalls[2].arguments! as Map)['dark'], isFalse);
      expect((darkCalls[2].arguments! as Map)['backgroundColor'], accentTheme.scaffoldBackgroundColor.toARGB32());
    });

    testWidgets('button clicks, drag, double-click maximize, hover crimson close, and live native state sync', (
      tester,
    ) async {
      final host = _MockWindowsChromeHost()..install();
      addTearDown(host.uninstall);
      final controller = MewWindowChromeController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          builder: (context, child) =>
              MewWindowChromeFrame(forceEnableForTesting: true, controller: controller, child: child!),
          home: const Scaffold(body: Center(child: Text('Workspace'))),
        ),
      );
      await tester.pumpAndSettle();

      // Verify Windows-standard 46x36 caption button hit targets.
      final minFinder = find.byKey(const ValueKey('window-chrome-minimize'));
      final maxFinder = find.byKey(const ValueKey('window-chrome-maximize'));
      final closeFinder = find.byKey(const ValueKey('window-chrome-close'));
      final dragFinder = find.byKey(const ValueKey('window-chrome-drag-region'));

      expect(tester.getSize(minFinder), const Size(kMewWindowCaptionButtonWidth, kMewWindowTitleBarHeight));
      expect(tester.getSize(maxFinder), const Size(kMewWindowCaptionButtonWidth, kMewWindowTitleBarHeight));
      expect(tester.getSize(closeFinder), const Size(kMewWindowCaptionButtonWidth, kMewWindowTitleBarHeight));

      // Minimize click
      await tester.tap(minFinder);
      await tester.pump();
      expect(host.calls.any((c) => c.method == 'minimize'), isTrue);

      // Maximize click toggles to Restore
      expect(find.byTooltip('Maximize'), findsOneWidget);
      await tester.tap(maxFinder);
      await tester.pumpAndSettle();
      expect(controller.isMaximized, isTrue);
      expect(find.byTooltip('Restore'), findsOneWidget);

      // Double-click drag region restores back to Maximize
      final dragCenter = tester.getCenter(dragFinder);
      await tester.tapAt(dragCenter);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(dragCenter);
      await tester.pumpAndSettle();
      expect(controller.isMaximized, isFalse);
      expect(find.byTooltip('Maximize'), findsOneWidget);

      // Panning the drag region triggers native startDrag
      await tester.drag(dragFinder, const Offset(28, 0));
      await tester.pump();
      expect(host.calls.any((c) => c.method == 'startDrag'), isTrue);

      // Native WM_SIZE push updates maximize/restore glyph immediately
      await host.pushNativeState(isMaximized: true);
      await tester.pumpAndSettle();
      expect(find.byTooltip('Restore'), findsOneWidget);

      // Hovering Close button activates crimson hover fill and renders tooltip without Overlay errors.
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);

      await mouse.moveTo(tester.getCenter(closeFinder));
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pumpAndSettle();

      final closeBox = tester.widget<AnimatedContainer>(
        find.descendant(of: closeFinder, matching: find.byType(AnimatedContainer)),
      );
      expect((closeBox.decoration! as BoxDecoration).color, kMewWindowCloseHoverColor);
      expect(find.text('Close'), findsOneWidget);

      // Hovering Minimize button applies soft tint and removes Close hover fill.
      await mouse.moveTo(tester.getCenter(minFinder));
      await tester.pumpAndSettle();
      final closeBoxAfterExit = tester.widget<AnimatedContainer>(
        find.descendant(of: closeFinder, matching: find.byType(AnimatedContainer)),
      );
      expect((closeBoxAfterExit.decoration! as BoxDecoration).color, Colors.transparent);

      // Close click
      await tester.tap(closeFinder);
      await tester.pump();
      expect(host.calls.any((c) => c.method == 'close'), isTrue);
    });

    testWidgets('adjusts child MediaQuery, passes hits to body, and keeps dialogs & toasts clear of caption bar', (
      tester,
    ) async {
      final host = _MockWindowsChromeHost()..install();
      addTearDown(host.uninstall);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(960, 640);
      addTearDown(tester.view.reset);

      var bodyTapped = false;
      var dialogConfirmed = false;
      double? childMediaHeight;

      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          builder: (context, child) => MewWindowChromeFrame(forceEnableForTesting: true, child: child!),
          home: Scaffold(
            body: Builder(
              builder: (context) {
                childMediaHeight = MediaQuery.sizeOf(context).height;
                return Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      FilledButton(
                        onPressed: () {
                          bodyTapped = true;
                          toast(context, 'Chrome toast ok');
                        },
                        child: const Text('Tap Body'),
                      ),
                      const SizedBox(height: 12),
                      FilledButton(
                        onPressed: () {
                          unawaited(
                            showDialog<void>(
                              context: context,
                              builder: (dialogCtx) => AlertDialog(
                                title: const Text('Modal Check'),
                                actions: [
                                  TextButton(
                                    onPressed: () {
                                      dialogConfirmed = true;
                                      Navigator.of(dialogCtx).pop();
                                    },
                                    child: const Text('OK'),
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                        child: const Text('Open Modal'),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // MediaQuery height below title bar equals window height minus 36px chrome bar.
      expect(childMediaHeight, closeTo(640.0 - kMewWindowTitleBarHeight, 0.01));

      // Body button receives pointer hits cleanly through the sibling chrome Overlay.
      await tester.tap(find.text('Tap Body'));
      await tester.pumpAndSettle();
      expect(bodyTapped, isTrue);
      expect(find.text('Chrome toast ok'), findsOneWidget);

      // Dismiss toast timer cleanly by tapping its close button.
      await tester.tap(find.byIcon(Icons.close_rounded));
      await tester.pumpAndSettle();

      // Open modal dialog: dialog renders below titlebar, AND caption buttons remain interactive!
      await tester.tap(find.text('Open Modal'));
      await tester.pumpAndSettle();
      expect(find.text('Modal Check'), findsOneWidget);
      expect(tester.getTopLeft(find.byType(AlertDialog)).dy, greaterThanOrEqualTo(kMewWindowTitleBarHeight));

      await tester.tap(find.byKey(const ValueKey('window-chrome-minimize')));
      await tester.pump();
      expect(host.calls.any((c) => c.method == 'minimize'), isTrue);

      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      expect(dialogConfirmed, isTrue);
    });

    testWidgets('integrates seamlessly into MewHubApp with zero overflow at compact widths & large text scaling', (
      tester,
    ) async {
      final host = _MockWindowsChromeHost()..install();
      addTearDown(host.uninstall);

      final store = _TestSettingsStore(
        AppSettings.fromJson(const {}).copyWith(themeMode: ThemeModePref.dark, language: AppLang.en),
      );
      addTearDown(store.dispose);

      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(480, 640);
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(480, 640),
            textScaler: TextScaler.linear(1.25),
            disableAnimations: true,
          ),
          child: ChangeNotifierProvider<SettingsStore>.value(
            value: store,
            child: const MewHubApp(enableWindowsChromeForTesting: true),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('mew-window-title-bar')), findsOneWidget);
      expect(find.byKey(const ValueKey('window-chrome-minimize')), findsOneWidget);
      expect(find.byKey(const ValueKey('window-chrome-maximize')), findsOneWidget);
      expect(find.byKey(const ValueKey('window-chrome-close')), findsOneWidget);

      // Extremely narrow 180px titlebar with 2.0x text scaling still renders with zero overflow.
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(size: Size(180, 320), textScaler: TextScaler.linear(2.0)),
          child: MaterialApp(
            theme: MewTheme.light(0),
            home: SizedBox(
              width: 180,
              child: MewWindowChromeFrame(forceEnableForTesting: true, child: const Scaffold(body: SizedBox.shrink())),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('renders child directly without title bar when disabled', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          builder: (context, child) => MewWindowChromeFrame(forceEnableForTesting: false, child: child!),
          home: const Scaffold(body: Text('Plain Host')),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Plain Host'), findsOneWidget);
      expect(find.byKey(const ValueKey('mew-window-title-bar')), findsNothing);
    });
  });
}
