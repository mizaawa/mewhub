import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/ai/message.dart';
import 'package:mewhub/data/assistant.dart';
import 'package:mewhub/data/conversation.dart';
import 'package:mewhub/data/settings.dart';
import 'package:mewhub/ui/chat/message_bubble.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/ui/widgets/common.dart';
import 'package:mewhub/ui/widgets/markdown_view.dart';
import 'package:mewhub/ui/widgets/motion.dart';
import 'package:mewhub/ui/widgets/streaming_reveal.dart';

void main() {
  group('MewPerf adaptive visual-effects policy', () {
    testWidgets('disables BackdropFilter blur on Linux & desktop, enables on mobile', (tester) async {
      late bool linuxBlur;
      late bool windowsBlur;
      late bool macBlur;
      late bool androidBlur;
      late bool androidReducedBlur;

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) {
              linuxBlur = MewPerf.shouldUseBackdropBlur(context, platform: TargetPlatform.linux);
              windowsBlur = MewPerf.shouldUseBackdropBlur(context, platform: TargetPlatform.windows);
              macBlur = MewPerf.shouldUseBackdropBlur(context, platform: TargetPlatform.macOS);
              androidBlur = MewPerf.shouldUseBackdropBlur(context, platform: TargetPlatform.android);
              return const SizedBox.shrink();
            },
          ),
        ),
      );

      expect(linuxBlur, isFalse);
      expect(windowsBlur, isFalse);
      expect(macBlur, isFalse);
      expect(androidBlur, isTrue);

      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(disableAnimations: true),
            child: Builder(
              builder: (context) {
                androidReducedBlur = MewPerf.shouldUseBackdropBlur(context, platform: TargetPlatform.android);
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      );
      expect(androidReducedBlur, isFalse);
    });

    test('uses calmer streaming tick interval on Linux', () {
      expect(MewPerf.streamingTickInterval(TargetPlatform.linux), const Duration(milliseconds: 40));
      expect(MewPerf.streamingTickInterval(TargetPlatform.android), const Duration(milliseconds: 24));
    });

    test('configureDesktopImageCache tunes limits for Linux and desktop without touching mobile', () {
      final linuxCache = ImageCache();
      MewPerf.configureDesktopImageCache(cache: linuxCache, platform: TargetPlatform.linux);
      expect(linuxCache.maximumSize, 250);
      expect(linuxCache.maximumSizeBytes, 96 << 20);

      final winCache = ImageCache();
      MewPerf.configureDesktopImageCache(cache: winCache, platform: TargetPlatform.windows);
      expect(winCache.maximumSize, 400);
      expect(winCache.maximumSizeBytes, 128 << 20);

      final androidCache = ImageCache();
      final defaultMax = androidCache.maximumSize;
      final defaultBytes = androidCache.maximumSizeBytes;
      MewPerf.configureDesktopImageCache(cache: androidCache, platform: TargetPlatform.android);
      expect(androidCache.maximumSize, defaultMax);
      expect(androidCache.maximumSizeBytes, defaultBytes);
    });
  });

  group('Linux theme, shadow, and blur degradation optimizations', () {
    test('MewTheme uses InkRipple on Linux, InkSparkle on Android, and caches identical themes', () {
      try {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;

        final lightA = MewTheme.light(0);
        final lightB = MewTheme.light(0);
        final darkA = MewTheme.dark(2);
        final darkB = MewTheme.dark(2);

        expect(identical(lightA, lightB), isTrue);
        expect(lightA, lightB);
        expect(identical(darkA, darkB), isTrue);
        expect(lightA.splashFactory, same(InkRipple.splashFactory));
        expect(darkA.splashFactory, same(InkRipple.splashFactory));

        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        final androidLight = MewTheme.light(0);
        expect(androidLight.splashFactory, same(InkSparkle.splashFactory));
        expect(identical(lightA, androidLight), isFalse);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('MewShadows omits soft blurs and keeps tight single-pass shadows on Linux and reduced motion', (
      tester,
    ) async {
      try {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;

        late List<BoxShadow> lightSoft;
        late List<BoxShadow> lightPopover;
        late List<BoxShadow> lightFloating;
        late List<BoxShadow> darkSoft;
        late List<BoxShadow> darkPopover;
        late List<BoxShadow> darkFloating;

        await tester.pumpWidget(
          MaterialApp(
            theme: MewTheme.light(0),
            home: Builder(
              builder: (context) {
                lightSoft = MewShadows.soft(context);
                lightPopover = MewShadows.popover(context);
                lightFloating = MewShadows.floating(context);
                return const SizedBox.shrink();
              },
            ),
          ),
        );

        expect(lightSoft, isEmpty);
        expect(lightPopover, hasLength(1));
        expect(lightPopover.first.blurRadius, lessThanOrEqualTo(10));
        expect(lightFloating, hasLength(1));
        expect(lightFloating.first.blurRadius, lessThanOrEqualTo(8));

        await tester.pumpWidget(
          MaterialApp(
            theme: MewTheme.dark(0),
            home: Builder(
              builder: (context) {
                darkSoft = MewShadows.soft(context);
                darkPopover = MewShadows.popover(context);
                darkFloating = MewShadows.floating(context);
                return const SizedBox.shrink();
              },
            ),
          ),
        );

        expect(darkSoft, isEmpty);
        expect(darkPopover, hasLength(1));
        expect(darkPopover.first.blurRadius, lessThanOrEqualTo(10));
        expect(darkFloating, hasLength(1));
        expect(darkFloating.first.blurRadius, lessThanOrEqualTo(8));

        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        late List<BoxShadow> androidLightSoft;
        late List<BoxShadow> androidReducedSoft;
        await tester.pumpWidget(
          MaterialApp(
            theme: MewTheme.light(0),
            home: Builder(
              builder: (context) {
                androidLightSoft = MewShadows.soft(context);
                return const SizedBox.shrink();
              },
            ),
          ),
        );
        expect(androidLightSoft, hasLength(2));

        await tester.pumpWidget(
          MaterialApp(
            theme: MewTheme.light(0),
            home: MediaQuery(
              data: const MediaQueryData(disableAnimations: true),
              child: Builder(
                builder: (context) {
                  androidReducedSoft = MewShadows.soft(context);
                  return const SizedBox.shrink();
                },
              ),
            ),
          ),
        );
        expect(androidReducedSoft, isEmpty);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('MewFrostedSurface omits BackdropFilter on Linux and enables it on Android', (tester) async {
      try {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;

        await tester.pumpWidget(
          MaterialApp(
            theme: MewTheme.light(0),
            home: const Scaffold(body: MewFrostedSurface(child: Text('Frosted Linux'))),
          ),
        );

        expect(find.byType(BackdropFilter), findsNothing);
        expect(
          find.descendant(of: find.byType(MewFrostedSurface), matching: find.byType(RepaintBoundary)),
          findsOneWidget,
        );

        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        await tester.pumpWidget(
          MaterialApp(
            theme: MewTheme.light(0),
            home: const Scaffold(body: MewFrostedSurface(child: Text('Frosted Mobile'))),
          ),
        );

        expect(find.byType(BackdropFilter), findsOneWidget);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('Linux page transition pushes and pops cleanly without errors', (tester) async {
      try {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;

        await tester.pumpWidget(
          MaterialApp(
            theme: MewTheme.light(0),
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () {
                    Navigator.of(context)
                        .push<void>(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('Second page'))));
                  },
                  child: const Text('Go'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Go'));
        await tester.pumpAndSettle();
        expect(find.text('Second page'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });

  group('Widget repaint isolation & zero idle animation overhead', () {
    testWidgets('Pressable allocates zero AnimatedBuilder/Opacity layers while idle', (tester) async {
      var tapped = false;
      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: Scaffold(
            body: MewPressScale(onTap: () => tapped = true, child: const Text('Tap me')),
          ),
        ),
      );

      expect(find.descendant(of: find.byType(Pressable), matching: find.byType(AnimatedBuilder)), findsNothing);
      expect(find.descendant(of: find.byType(Pressable), matching: find.byType(Opacity)), findsNothing);

      await tester.tap(find.text('Tap me'));
      await tester.pumpAndSettle();
      expect(tapped, isTrue);
    });

    testWidgets('TypingDots paints via CustomPaint inside RepaintBoundary with zero AnimatedBuilder', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: const Scaffold(body: TypingDots()),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.descendant(of: find.byType(TypingDots), matching: find.byType(RepaintBoundary)), findsOneWidget);
      expect(find.descendant(of: find.byType(TypingDots), matching: find.byType(CustomPaint)), findsOneWidget);
      expect(find.descendant(of: find.byType(TypingDots), matching: find.byType(AnimatedBuilder)), findsNothing);
    });

    testWidgets('MessageBubble isolates painting in RepaintBoundary and avoids idle Opacity in history footer', (
      tester,
    ) async {
      final node = MessageNode(
        id: 'n-1',
        messages: [
          ChatMessage(role: Role.assistant, parts: const [TextPart('Hello from MewHub Linux perf test.')]),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: Scaffold(
            body: SingleChildScrollView(
              child: MessageBubble(
                node: node,
                index: 0,
                assistant: Assistant(id: 'a1', name: 'MewBot'),
                display: const DisplaySettings(),
                streaming: false,
                isLast: true,
                favorite: false,
                onAction: (_) {},
                onApprove: (_, _) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.descendant(of: find.byType(MessageBubble), matching: find.byType(RepaintBoundary)), findsWidgets);
      expect(find.descendant(of: find.byType(MessageBubble), matching: find.byType(Opacity)), findsNothing);
    });

    testWidgets('MarkdownView fast-paths normalizeMath and wraps content in RepaintBoundary', (tester) async {
      const plain = 'No math delimiters in this ordinary paragraph.';
      expect(identical(MarkdownView.normalizeMath(plain), plain), isTrue);
      expect(MarkdownView.normalizeMath(r'Inline \(x+1\) and \[y^2\]'), 'Inline \$x+1\$ and \n\$\$y^2\$\$\n');

      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: const Scaffold(body: MarkdownView(data: plain)),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.descendant(of: find.byType(MarkdownView), matching: find.byType(RepaintBoundary)), findsOneWidget);
    });

    testWidgets('StreamingReveal isolates tail and caret in RepaintBoundary with FadeTransition', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: const Scaffold(
            body: StreamingReveal(
              text: 'Streaming chunk one two three four five six seven eight nine ten.',
              streaming: true,
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byKey(const ValueKey('tail-boundary')), findsOneWidget);
      expect(find.descendant(of: find.byType(StreamingReveal), matching: find.byType(FadeTransition)), findsOneWidget);
      expect(find.descendant(of: find.byType(StreamingReveal), matching: find.byType(AnimatedBuilder)), findsNothing);
    });
  });

  group('Linux runner and packaging configuration', () {
    test(
      'my_application.cc configures SSD, app-paintable, opaque region, scale-factor/map hints, and vsync policy',
      () {
        final runnerSource = File('linux/runner/my_application.cc').readAsStringSync();
        expect(runnerSource, contains('gtk_window_set_decorated(window, TRUE)'));
        expect(runnerSource, isNot(contains('gtk_window_set_titlebar(')));
        expect(runnerSource, contains('fl_dart_project_set_enable_impeller'));
        expect(runnerSource, contains('gtk_widget_set_app_paintable'));
        expect(runnerSource, contains('gdk_window_set_opaque_region'));
        expect(runnerSource, contains('GTK_CSD'));
        expect(runnerSource, contains('window_scale_factor_cb'));
        expect(runnerSource, contains('notify::scale-factor'));
        expect(runnerSource, contains('window_map_event_cb'));
        expect(runnerSource, contains('map-event'));
        expect(runnerSource, contains('vblank_mode'));
        expect(runnerSource, contains('__GL_SYNC_TO_VBLANK'));
        expect(runnerSource, contains('MEWHUB_LINUX_VSYNC'));
      },
    );

    testWidgets('MewCard skips AnimatedScale on Linux and keeps it on Android', (tester) async {
      try {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        await tester.pumpWidget(
          MaterialApp(
            theme: MewTheme.light(0),
            home: Scaffold(
              body: MewCard(onTap: () {}, child: const Text('Card Linux')),
            ),
          ),
        );
        expect(find.descendant(of: find.byType(MewCard), matching: find.byType(AnimatedScale)), findsNothing);

        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        await tester.pumpWidget(
          MaterialApp(
            theme: MewTheme.light(0),
            home: Scaffold(
              body: MewCard(onTap: () {}, child: const Text('Card Android')),
            ),
          ),
        );
        expect(find.descendant(of: find.byType(MewCard), matching: find.byType(AnimatedScale)), findsOneWidget);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('AmbientBackground on Linux desktop uses static gradient inside RepaintBoundary', (tester) async {
      try {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        await tester.pumpWidget(
          MaterialApp(
            theme: MewTheme.light(0),
            home: const AmbientBackground(child: Text('Body')),
          ),
        );
        expect(
          find.descendant(of: find.byType(AmbientBackground), matching: find.byType(RepaintBoundary)),
          findsOneWidget,
        );
        expect(find.descendant(of: find.byType(AmbientBackground), matching: find.byType(CustomPaint)), findsNothing);
        expect(
          find.descendant(of: find.byType(AmbientBackground), matching: find.byType(AnimatedBuilder)),
          findsNothing,
        );
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    test('mewhub.desktop matches Wayland app_id and provides X11 compatibility action', () {
      final desktop = File('linux/packaging/mewhub.desktop').readAsStringSync();
      expect(desktop, contains('StartupWMClass=com.mizaawa.mewhub'));
      expect(desktop, contains('[Desktop Action x11-mode]'));
      expect(desktop, contains('Exec=mewhub --x11 %U'));
    });

    test(
      'mewhub-launch.sh configures KDE Plasma CSD, Wayland vsync, backend/renderer overrides, and safe fallback',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('mewhub_launch_test_');
        addTearDown(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        final launcherSrc = File('linux/packaging/mewhub-launch.sh');
        final launcherCopy = File('${tempDir.path}/mewhub');
        await launcherSrc.copy(launcherCopy.path);
        await Process.run('chmod', ['0755', launcherCopy.path]);

        final bundleDir = Directory('${tempDir.path}/bundle');
        await bundleDir.create(recursive: true);
        final mockBin = File('${bundleDir.path}/mewhub');
        await mockBin.writeAsString('''#!/usr/bin/env bash
echo "GDK_BACKEND=\${GDK_BACKEND:-}"
echo "GTK_CSD=\${GTK_CSD:-}"
echo "MEWHUB_LINUX_IMPELLER=\${MEWHUB_LINUX_IMPELLER:-}"
echo "vblank_mode=\${vblank_mode:-}"
echo "__GL_SYNC_TO_VBLANK=\${__GL_SYNC_TO_VBLANK:-}"
echo "ARGS=\$*"
if [ "\${MOCK_CRASH_WAYLAND:-0}" = "1" ] && [ -z "\${GDK_BACKEND:-}" ]; then
  exit 139
fi
exit 0
''');
        await Process.run('chmod', ['0755', mockBin.path]);

        // 1. KDE Plasma Wayland default: sets GTK_CSD=0, disables driver double-vsync, keeps native Wayland.
        final kdeWayland = await Process.run(
          launcherCopy.path,
          ['--foo'],
          environment: {'WAYLAND_DISPLAY': 'wayland-0', 'DISPLAY': ':0', 'XDG_CURRENT_DESKTOP': 'KDE'},
          includeParentEnvironment: false,
        );
        expect(kdeWayland.exitCode, 0, reason: kdeWayland.stderr.toString());
        expect(kdeWayland.stdout.toString(), contains('GDK_BACKEND=\n'));
        expect(kdeWayland.stdout.toString(), contains('GTK_CSD=0\n'));
        expect(kdeWayland.stdout.toString(), contains('vblank_mode=0\n'));
        expect(kdeWayland.stdout.toString(), contains('__GL_SYNC_TO_VBLANK=0\n'));
        expect(kdeWayland.stdout.toString(), contains('ARGS=--foo\n'));

        // 2. Explicit user overrides win (--x11 skips Wayland vsync overrides, --impeller, explicit GTK_CSD=1).
        final explicitOverride = await Process.run(
          launcherCopy.path,
          ['--x11', '--impeller', 'hello'],
          environment: {'WAYLAND_DISPLAY': 'wayland-0', 'DISPLAY': ':0', 'XDG_CURRENT_DESKTOP': 'KDE', 'GTK_CSD': '1'},
          includeParentEnvironment: false,
        );
        expect(explicitOverride.exitCode, 0);
        expect(explicitOverride.stdout.toString(), contains('GDK_BACKEND=x11\n'));
        expect(explicitOverride.stdout.toString(), contains('GTK_CSD=1\n'));
        expect(explicitOverride.stdout.toString(), contains('MEWHUB_LINUX_IMPELLER=1\n'));
        expect(explicitOverride.stdout.toString(), contains('vblank_mode=\n'));
        expect(explicitOverride.stdout.toString(), contains('__GL_SYNC_TO_VBLANK=\n'));
        expect(explicitOverride.stdout.toString(), contains('ARGS=hello\n'));

        // 3. Pure X11 session does NOT set Wayland driver vsync overrides.
        final pureX11 = await Process.run(
          launcherCopy.path,
          const [],
          environment: {'DISPLAY': ':0', 'XDG_SESSION_TYPE': 'x11', 'XDG_CURRENT_DESKTOP': 'KDE'},
          includeParentEnvironment: false,
        );
        expect(pureX11.exitCode, 0);
        expect(pureX11.stdout.toString(), contains('vblank_mode=\n'));
        expect(pureX11.stdout.toString(), contains('__GL_SYNC_TO_VBLANK=\n'));

        // 4. MEWHUB_LINUX_VSYNC=1 and user-supplied driver env vars are preserved on Wayland.
        final vsyncOptIn = await Process.run(
          launcherCopy.path,
          const [],
          environment: {'WAYLAND_DISPLAY': 'wayland-0', 'MEWHUB_LINUX_VSYNC': '1'},
          includeParentEnvironment: false,
        );
        expect(vsyncOptIn.exitCode, 0);
        expect(vsyncOptIn.stdout.toString(), contains('vblank_mode=\n'));
        expect(vsyncOptIn.stdout.toString(), contains('__GL_SYNC_TO_VBLANK=\n'));

        final userDriverVars = await Process.run(
          launcherCopy.path,
          const [],
          environment: {'WAYLAND_DISPLAY': 'wayland-0', 'vblank_mode': '2', '__GL_SYNC_TO_VBLANK': '1'},
          includeParentEnvironment: false,
        );
        expect(userDriverVars.exitCode, 0);
        expect(userDriverVars.stdout.toString(), contains('vblank_mode=2\n'));
        expect(userDriverVars.stdout.toString(), contains('__GL_SYNC_TO_VBLANK=1\n'));

        // 5. MEWHUB_LINUX_BACKEND=auto preserves native Wayland; explicit value overrides.
        final autoBackend = await Process.run(
          launcherCopy.path,
          const [],
          environment: {'WAYLAND_DISPLAY': 'wayland-0', 'XDG_CURRENT_DESKTOP': 'GNOME', 'MEWHUB_LINUX_BACKEND': 'auto'},
          includeParentEnvironment: false,
        );
        expect(autoBackend.exitCode, 0);
        expect(autoBackend.stdout.toString(), contains('GDK_BACKEND=\n'));
        expect(autoBackend.stdout.toString(), contains('GTK_CSD=\n'));
        expect(autoBackend.stdout.toString(), contains('vblank_mode=0\n'));
        expect(autoBackend.stdout.toString(), contains('__GL_SYNC_TO_VBLANK=0\n'));

        // 6. Wayland immediate crash (139) falls back once to XWayland and clears launcher-added vsync vars.
        final fallback = await Process.run(
          launcherCopy.path,
          const [],
          environment: {
            'WAYLAND_DISPLAY': 'wayland-0',
            'DISPLAY': ':0',
            'XDG_CURRENT_DESKTOP': 'KDE',
            'MOCK_CRASH_WAYLAND': '1',
          },
          includeParentEnvironment: false,
        );
        expect(fallback.exitCode, 0);
        expect(fallback.stdout.toString(), contains('GDK_BACKEND=x11\n'));
        expect(fallback.stdout.toString(), endsWith('ARGS=\n'));
        final fallbackLines = fallback.stdout.toString().split('\n');
        final x11Idx = fallbackLines.indexOf('GDK_BACKEND=x11');
        expect(x11Idx, greaterThanOrEqualTo(0));
        expect(fallbackLines.sublist(x11Idx), contains('vblank_mode='));
        expect(fallbackLines.sublist(x11Idx), contains('__GL_SYNC_TO_VBLANK='));

        // 7. Pure Wayland (no DISPLAY) does NOT blindly retry with GDK_BACKEND=x11.
        final pureWaylandCrash = await Process.run(
          launcherCopy.path,
          const [],
          environment: {'WAYLAND_DISPLAY': 'wayland-0', 'MOCK_CRASH_WAYLAND': '1'},
          includeParentEnvironment: false,
        );
        expect(pureWaylandCrash.exitCode, 139);
      },
      skip: !Platform.isLinux,
    );
  });
}
