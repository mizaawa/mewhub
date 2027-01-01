import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/data/database.dart';
import 'package:mewhub/state/app_state.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/state/tts.dart';
import 'package:mewhub/ui/chat/chat_header.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/ui/widgets/desktop_layout.dart';
import 'package:mewhub/ui/work/work_composer.dart';
import 'package:mewhub/ui/work/work_node_switcher_popover.dart';
import 'package:mewhub/ui/work/work_page.dart';
import 'package:mewhub/ui/work/work_tool_cards.dart';
import 'package:mewhub/work/work.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _DirectHttpOverrides extends HttpOverrides {}

Future<void> _frames(WidgetTester tester, [int count = 12]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late Directory root;
  late SettingsStore store;
  late AppDatabase db;
  late AppState app;
  late WorkAppState work;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('mewhub_slash_desktop_');
    AppPaths.support = root;
    AppPaths.cache = root;
    await AppPaths.files.create(recursive: true);
    FlutterSecureStorage.setMockInitialValues({});
    store = await SettingsStore.load();
    store.update((s) => s.copyWith(language: AppLang.zh, onboarded: true));
    await store.flush();
    I18n.apply(AppLang.zh);
    db = await AppDatabase.open(p.join(root.path, 'mewhub.db'));
    app = AppState(store: store, db: db);
    await app.init();
    work = WorkAppState(store: store, db: db);
    await work.init(autoConnect: false);
    work.setClientAppVersionForTest('2.2.0');
  });

  tearDown(() async {
    work.dispose();
    app.dispose();
    store.dispose();
    await store.flush();
    await db.close();
    for (var attempt = 0; attempt < 10; attempt++) {
      try {
        await root.delete(recursive: true);
        break;
      } on FileSystemException {
        if (attempt == 9) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }
    }
  });

  Widget wrapWithWork(Widget child, {bool dark = false}) => MultiProvider(
    providers: [
      ChangeNotifierProvider<SettingsStore>.value(value: store),
      ChangeNotifierProvider<AppState>.value(value: app),
      ChangeNotifierProvider<WorkAppState>.value(value: work),
      ChangeNotifierProvider(create: (_) => TtsService()),
    ],
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: dark ? MewTheme.dark(0) : MewTheme.light(0),
      routes: {
        '/settings': (_) => const Scaffold(body: Text('settings-route')),
        '/settings/mcp': (_) => const Scaffold(body: Text('mcp-route')),
        '/settings/storage': (_) => const Scaffold(body: Text('storage-route')),
        '/work/nodes': (_) => const Scaffold(body: Text('nodes-route')),
        '/work/pair': (_) => const Scaffold(body: Text('pair-route')),
        '/work/github': (_) => const Scaffold(body: Text('github-route')),
      },
      builder: (context, appChild) =>
          MediaQuery(data: MediaQuery.of(context).copyWith(disableAnimations: true), child: appChild!),
      home: child,
    ),
  );

  group('handleDesktopComposerKeyEvent', () {
    test('submits on bare Enter, ignores Shift+Enter and active IME composing', () {
      var submits = 0;
      final ctrl = TextEditingController(text: '你好');
      addTearDown(ctrl.dispose);

      const enterDown = KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.enter,
        logicalKey: LogicalKeyboardKey.enter,
        timeStamp: Duration.zero,
      );

      // Composing active must ignore Enter.
      ctrl.value = const TextEditingValue(
        text: 'nihao',
        selection: TextSelection.collapsed(offset: 5),
        composing: TextRange(start: 0, end: 5),
      );
      expect(handleDesktopComposerKeyEvent(ctrl, enterDown, () => submits++), KeyEventResult.ignored);
      expect(submits, 0);

      // Non-composing bare Enter submits.
      ctrl.value = const TextEditingValue(text: '你好', selection: TextSelection.collapsed(offset: 2));
      expect(handleDesktopComposerKeyEvent(ctrl, enterDown, () => submits++), KeyEventResult.handled);
      expect(submits, 1);

      // KeyUpEvent is ignored.
      const enterUp = KeyUpEvent(
        physicalKey: PhysicalKeyboardKey.enter,
        logicalKey: LogicalKeyboardKey.enter,
        timeStamp: Duration.zero,
      );
      expect(handleDesktopComposerKeyEvent(ctrl, enterUp, () => submits++), KeyEventResult.ignored);
      expect(submits, 1);
    });
  });

  group('WorkSlashPalette & Unified 6-Level Effort in WorkComposer', () {
    testWidgets('opens Actions palette on /, fuzzy filters /com, omits visual controls, handles keys & toggle', (
      tester,
    ) async {
      final sent = <String>[];
      final composerKey = GlobalKey<WorkComposerState>();
      var effort = WorkReasoningEffort.high;
      var tier = WorkExecutionTier.standard;

      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => Align(
                alignment: Alignment.bottomCenter,
                child: WorkComposer(
                  key: composerKey,
                  isRunning: false,
                  isOnline: true,
                  approvalPolicy: WorkApprovalPolicy.ask,
                  reasoningEffort: effort,
                  executionTier: tier,
                  modelLabel: 'gpt-5',
                  onSend: (text) async => sent.add(text),
                  onSteer: (_) async {},
                  onKillSwitch: () {},
                  onReasoningChanged: (next) => setState(() => effort = next),
                  onExecutionTierChanged: (next) => setState(() => tier = next),
                  onPickModel: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await _frames(tester, 6);

      // NO separate Ultra toggle chip, NO "思考强度" label text, default High.
      expect(find.byKey(const ValueKey('work-composer-ultra')), findsNothing);
      expect(find.textContaining('思考强度'), findsNothing);
      expect(find.text('High'), findsOneWidget);

      // Select ✦ Ultra inside the single 6-level dropdown.
      await tester.tap(find.byKey(const ValueKey('work-composer-reasoning')));
      await _frames(tester, 10);
      for (final label in ['Low', 'Medium', 'High', 'xHigh', 'Max', '✦ Ultra']) {
        expect(find.text(label), findsWidgets);
      }
      expect(find.textContaining('思考强度'), findsNothing);
      await tester.tap(find.text('✦ Ultra').last);
      await _frames(tester, 8);
      expect(effort, WorkReasoningEffort.ultra);
      expect(tier, WorkExecutionTier.ultra);

      // Tap / button to toggle Actions palette.
      await tester.tap(find.byKey(const ValueKey('work-composer-slash')));
      await _frames(tester, 6);
      expect(find.byKey(const ValueKey('work-slash-palette')), findsOneWidget);
      expect(find.text('Codex CLI 快捷指令'), findsOneWidget);

      // Visual controls must be omitted from the palette.
      for (final hidden in ['model', 'effort', 'approvals', 'skills', 'agents', 'diff']) {
        expect(find.byKey(ValueKey('work-slash-item-$hidden')), findsNothing);
      }

      // Fuzzy filter `/com` -> `/compact`.
      await tester.tap(find.byKey(const ValueKey('work-composer-input')));
      await tester.enterText(find.byKey(const ValueKey('work-composer-input')), '/com');
      await _frames(tester, 6);
      expect(find.byKey(const ValueKey('work-slash-item-compact')), findsOneWidget);
      expect(find.byKey(const ValueKey('work-slash-item-storage')), findsNothing);

      // Escape dismisses popup.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await _frames(tester, 4);
      expect(find.byKey(const ValueKey('work-slash-palette')), findsNothing);

      // Re-open with `/rev`, Tab accepts `/review `.
      await tester.enterText(find.byKey(const ValueKey('work-composer-input')), '/rev');
      await _frames(tester, 4);
      expect(find.byKey(const ValueKey('work-slash-item-review')), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await _frames(tester, 4);
      expect(find.byKey(const ValueKey('work-slash-palette')), findsNothing);
      final field = tester.widget<TextField>(find.byKey(const ValueKey('work-composer-input')));
      expect(field.controller?.text, '/review ');

      // Completing by typing also closes the palette and inserts the separator.
      await tester.enterText(find.byKey(const ValueKey('work-composer-input')), '/plan');
      await _frames(tester, 4);
      expect(field.controller?.text, '/plan ');
      expect(field.controller?.selection.baseOffset, 6);
      expect(find.byKey(const ValueKey('work-slash-palette')), findsNothing);
      expect(sent, isEmpty);

      // Typing `/compact` and pressing Enter executes immediately.
      await tester.enterText(find.byKey(const ValueKey('work-composer-input')), '/compact');
      await _frames(tester, 4);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await _frames(tester, 4);
      expect(sent, ['/compact']);

      // Visual control query `/model` shows no palette.
      await tester.enterText(find.byKey(const ValueKey('work-composer-input')), '/model');
      await _frames(tester, 4);
      expect(find.byKey(const ValueKey('work-slash-palette')), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('Node Name + Engine Badge (no legacy Remote Agent copy)', () {
    testWidgets('WorkAssistantMessageCard shows nodeName and Codex pill without 远端代理', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: const Scaffold(
            body: Padding(
              padding: EdgeInsets.all(16),
              child: WorkAssistantMessageCard(
                nodeName: 'Prod Seoul',
                engineId: 'codex-appserver',
                entry: AssistantMessageEntry(
                  id: 'entry-1',
                  seq: 1,
                  tsMs: 1000,
                  itemId: 'm1',
                  text: 'Done refactoring.',
                  completed: true,
                  modelId: 'gpt-5-codex',
                  reasoningEffort: 'ultra',
                ),
              ),
            ),
          ),
        ),
      );
      await _frames(tester, 4);

      expect(find.text('Prod Seoul'), findsOneWidget);
      expect(find.text('Codex CLI'), findsOneWidget);
      expect(find.text('gpt-5-codex'), findsOneWidget);
      expect(find.text('Ultra'), findsOneWidget);
      expect(find.text('✦ Ultra'), findsNothing);
      expect(find.byIcon(Icons.auto_awesome_rounded), findsWidgets);
      expect(find.textContaining('远端代理'), findsNothing);
      expect(find.textContaining('Remote Agent'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('ChatHeader renders clean new/more controls without top-bar work switch at 360px and 1440px', (
      tester,
    ) async {
      for (final size in [const Size(360, 800), const Size(1440, 900)]) {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          MaterialApp(
            theme: MewTheme.dark(0),
            home: Scaffold(
              appBar: ChatHeader(
                title: 'Long conversation header title check',
                assistant: 'MewBot',
                model: 'gpt-5',
                provider: 'OpenAI',
                inMap: false,
                hasMessages: true,
                onDrawer: size.width < 900 ? () {} : null,
                onToggleSidebar: size.width >= 900 ? () {} : null,
                onRename: () {},
                onModel: () {},
                onNew: () {},
                onMenu: (_) {},
                onCloseMap: () {},
              ),
            ),
          ),
        );
        await _frames(tester, 5);

        expect(find.byKey(const ValueKey('chat-header-new')), findsOneWidget);
        expect(find.byKey(const ValueKey('chat-header-more')), findsOneWidget);
        expect(find.byKey(const ValueKey('chat-header-work-switch')), findsNothing);
        expect(find.byKey(const ValueKey('chat-header-work-node-picker')), findsNothing);
        expect(find.textContaining('远端代理'), findsNothing);
        expect(tester.takeException(), isNull);
      }
    });

    testWidgets('WorkNodeSwitcherPopover omits redundant built-in engines pill strip', (tester) async {
      await tester.runAsync(() async {
        await work.saveNode(
          WorkNode(id: 'node-eng', name: 'Dev Box', address: '127.0.0.1', defaultEngineId: 'codex-appserver'),
        );
      });

      await tester.pumpWidget(
        wrapWithWork(
          Scaffold(
            body: Center(
              child: Builder(
                builder: (ctx) => ElevatedButton(
                  key: const ValueKey('open-switcher'),
                  onPressed: () => unawaited(
                    showWorkNodeSwitcherPopover(ctx, anchorRect: const Rect.fromLTWH(20, 80, 220, 40), work: work),
                  ),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        ),
      );
      await _frames(tester, 4);
      await tester.tap(find.byKey(const ValueKey('open-switcher')));
      await _frames(tester, 8);

      expect(find.byKey(const ValueKey('work-node-popover-engine-codex-appserver')), findsNothing);
      expect(find.byKey(const ValueKey('work-node-popover-engine-claude-code')), findsNothing);
      expect(find.byKey(const ValueKey('work-node-popover-engine-opencode')), findsNothing);
      expect(find.text('Codex CLI'), findsWidgets);
      expect(find.text('即将支持'), findsNothing);
      expect(find.text('Soon'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('WorkPage Version Banner, visualCompat & Responsive Layouts', () {
    testWidgets('renders server outdated banner, dismisses it, and handles visualCompat slash commands', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      late WorkSessionController ctrl;
      await tester.runAsync(() async {
        final node = WorkNode(
          id: 'node-old',
          name: 'Legacy Node',
          address: 'legacy.example.com',
          packVersion: '2.1.0',
          defaultWorkspace: 'ws-1',
        );
        await work.saveNode(node);
        ctrl = await work.createSession(nodeId: node.id, workspacePath: 'ws-1', title: 'Banner Test');
      });
      work.setMode(AppWorkspaceMode.work);

      await tester.pumpWidget(wrapWithWork(const WorkPage()));
      await _frames(tester, 10);

      // Version mismatch banner renders cleanly at 360px with zero overflow.
      expect(find.byKey(const ValueKey('work-version-mismatch-banner')), findsOneWidget);
      expect(find.byKey(const ValueKey('work-version-upgrade-btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('work-version-settings-btn')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Dismiss hides banner.
      await tester.tap(find.byKey(const ValueKey('work-version-dismiss-btn')));
      await _frames(tester, 6);
      expect(find.byKey(const ValueKey('work-version-mismatch-banner')), findsNothing);

      // visualCompat `/ultra` via submit updates reasoningEffort and executionTier.
      await tester.enterText(find.byKey(const ValueKey('work-composer-input')), '/ultra');
      await _frames(tester, 2);
      await tester.tap(find.byKey(const ValueKey('work-composer-send')));
      await tester.runAsync(() async {
        final deadline = DateTime.now().add(const Duration(seconds: 3));
        while (ctrl.session.executionTier != WorkExecutionTier.ultra && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 15));
        }
        // Let saveWorkSession complete so WorkComposerState._sending resets.
        await Future<void>.delayed(const Duration(milliseconds: 80));
      });
      await _frames(tester, 4);
      expect(ctrl.session.executionTier, WorkExecutionTier.ultra);
      expect(ctrl.session.reasoningEffort, WorkReasoningEffort.ultra);

      // visualCompat `/effort low` switches back to Low + standard.
      await tester.enterText(find.byKey(const ValueKey('work-composer-input')), '/effort low');
      await _frames(tester, 2);
      await tester.tap(find.byKey(const ValueKey('work-composer-send')));
      await tester.runAsync(() async {
        final deadline = DateTime.now().add(const Duration(seconds: 3));
        while (ctrl.session.reasoningEffort != WorkReasoningEffort.low && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 15));
        }
        await Future<void>.delayed(const Duration(milliseconds: 80));
      });
      await _frames(tester, 4);
      expect(ctrl.session.reasoningEffort, WorkReasoningEffort.low);
      expect(ctrl.session.executionTier, WorkExecutionTier.standard);
      expect(tester.takeException(), isNull);
    });

    testWidgets('renders 3-pane desktop layout at 1440x900 with collapsible sidebar & inspector toggles', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.runAsync(() async {
        final node = WorkNode(
          id: 'node-desk',
          name: 'Workstation',
          address: 'desk.example.com',
          packVersion: '2.2.0',
          defaultWorkspace: 'ws-desk',
        );
        await work.saveNode(node);
        await work.createSession(nodeId: node.id, workspacePath: 'ws-desk', title: 'Desktop Session');
      });
      work.setMode(AppWorkspaceMode.work);

      await tester.pumpWidget(wrapWithWork(const WorkPage(), dark: true));
      await _frames(tester, 12);

      // 3-pane layout visible: sidebar, timeline header with Codex badge, inspector.
      expect(find.byKey(const ValueKey('work-header-toggle-sidebar')), findsOneWidget);
      expect(find.byKey(const ValueKey('work-header-toggle-inspector')), findsOneWidget);
      expect(find.byKey(const ValueKey('work-header-metrics')), findsOneWidget);
      expect(find.byKey(const ValueKey('work-header-storage')), findsOneWidget);
      expect(find.byKey(const ValueKey('work-inspector-pane')), findsOneWidget);
      expect(find.textContaining('Workstation · Codex CLI'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Toggle right inspector closed, then open.
      await tester.tap(find.byKey(const ValueKey('work-header-toggle-inspector')));
      await _frames(tester, 6);
      expect(find.byKey(const ValueKey('work-inspector-pane')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('work-header-toggle-inspector')));
      await _frames(tester, 6);
      expect(find.byKey(const ValueKey('work-inspector-pane')), findsOneWidget);

      // Toggle left sidebar closed, then open.
      await tester.tap(find.byKey(const ValueKey('work-header-toggle-sidebar')));
      await _frames(tester, 6);
      expect(find.byKey(const ValueKey('work-drawer-new-session')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('work-header-toggle-sidebar')));
      await _frames(tester, 6);
      expect(find.byKey(const ValueKey('work-drawer-new-session')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('WorkTransportClient.createCheckpoint', () {
    test('posts sanitized turn_id to /api/v1/workspaces/{wid}/git/checkpoint', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        Map<String, dynamic>? capturedBody;
        String? capturedPath;
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(server.close);
        unawaited(() async {
          await for (final req in server) {
            capturedPath = req.uri.path;
            final raw = await utf8.decoder.bind(req).join();
            capturedBody = jsonDecode(raw) as Map<String, dynamic>;
            req.response.statusCode = HttpStatus.created;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({'turn_id': capturedBody!['turn_id'], 'ref_name': 'refs/mewhub/cp-1', 'tree_oid': 'abc123'}),
            );
            await req.response.close();
          }
        }());

        final client = WorkTransportClient(
          node: WorkNode(id: 'n1', name: 'Loopback', address: '127.0.0.1', port: server.port, useTls: false),
          secrets: const WorkNodeSecrets(accessToken: 'tok-test'),
          direct: true,
        );
        addTearDown(client.close);

        final cp = await client.createCheckpoint('ws/main', label: 'before refactor..v2');
        expect(capturedPath, '/api/v1/workspaces/ws%2Fmain/git/checkpoint');
        expect(capturedBody?['turn_id'], 'before-refactor.v2');
        expect(cp.checkpointId, 'before-refactor.v2');
        expect(cp.gitRef, 'refs/mewhub/cp-1');
      }, _DirectHttpOverrides());
    });
  });
}
