import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/core/desktop_secret_vault.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/data/database.dart';
import 'package:mewhub/state/app_state.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/state/tts.dart';
import 'package:mewhub/ui/chat/sidebar_widgets.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/ui/work/work_composer.dart';
import 'package:mewhub/ui/work/work_page.dart';
import 'package:mewhub/ui/work/work_tool_cards.dart';
import 'package:mewhub/ui/work/workspace_shell.dart';
import 'package:mewhub/work/work.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _DirectHttpOverrides extends HttpOverrides {}

Future<void> _frames(WidgetTester tester, [int count = 15]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

Future<void> _waitFor(bool Function() predicate, {Duration timeout = const Duration(seconds: 5)}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    if (predicate()) return;
    await Future<void>.delayed(const Duration(milliseconds: 15));
  }
  fail('Timed out waiting for async condition');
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
    root = await Directory.systemTemp.createTemp('mewhub_work_v21_');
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
      builder: (context, appChild) =>
          MediaQuery(data: MediaQuery.of(context).copyWith(disableAnimations: true), child: appChild!),
      routes: {
        '/work/pair': (_) => const Scaffold(body: Center(child: Text('PAIR_ROUTE'))),
        '/work/nodes': (_) => const Scaffold(body: Center(child: Text('NODES_ROUTE'))),
        '/work/github': (_) => const Scaffold(body: Center(child: Text('GITHUB_ROUTE'))),
      },
      home: child,
    ),
  );

  group('Single-active-node & full cross-device history hydration', () {
    test('init connects only activeNodeId and selectNode disconnects the previous node', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final devKeys = await generateDeviceKeys(deviceId: 'dev-single');
        final wsConnections = <String, int>{'node-a': 0, 'node-b': 0};
        final openSockets = <WebSocket>[];

        Future<HttpServer> startMockNode(String nodeId) async {
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() async {
            await server.close(force: true);
          });
          server.listen((req) async {
            if (req.uri.path == '/api/v1/node/capabilities') {
              req.response.headers.contentType = ContentType.json;
              req.response.write(jsonEncode({'node_id': nodeId, 'node_name': nodeId}));
              await req.response.close();
              return;
            }
            if (req.uri.path == '/api/v1/sessions') {
              req.response.headers.contentType = ContentType.json;
              req.response.write(jsonEncode({'sessions': const <Object>[]}));
              await req.response.close();
              return;
            }
            if (req.uri.path == '/api/v1/skills') {
              req.response.headers.contentType = ContentType.json;
              req.response.write(jsonEncode({'skills': const <Object>[]}));
              await req.response.close();
              return;
            }
            if (req.uri.path == '/api/v1/ws') {
              wsConnections[nodeId] = (wsConnections[nodeId] ?? 0) + 1;
              final ws = await WebSocketTransformer.upgrade(req);
              openSockets.add(ws);
              ws.listen((_) {});
              return;
            }
            req.response.statusCode = 404;
            await req.response.close();
          });
          return server;
        }

        final serverA = await startMockNode('node-a');
        final serverB = await startMockNode('node-b');
        addTearDown(() async {
          for (final ws in openSockets) {
            await ws.close();
          }
        });

        final secrets = WorkNodeSecrets(
          deviceId: devKeys.deviceId,
          deviceEd25519PrivB64: devKeys.ed25519PrivB64,
          deviceEd25519PubB64: devKeys.ed25519PubB64,
          accessToken: 'mhb_single_token',
        );
        await db.saveWorkNode(
          WorkNode(
            id: 'node-a',
            name: 'Node A',
            address: '127.0.0.1',
            port: serverA.port,
            useTls: false,
            clientProxyId: 'direct',
          ),
        );
        await db.saveWorkNode(
          WorkNode(
            id: 'node-b',
            name: 'Node B',
            address: '127.0.0.1',
            port: serverB.port,
            useTls: false,
            clientProxyId: 'direct',
          ),
        );
        await store.saveWorkNodeSecrets('node-a', secrets);
        await store.saveWorkNodeSecrets('node-b', secrets);
        store.update((s) => s.copyWith(work: s.work.copyWith(activeNodeId: 'node-b')));
        await store.flush();

        final state = WorkAppState(store: store, db: db);
        addTearDown(state.dispose);
        await state.init(autoConnect: true);

        await _waitFor(() => state.connectionStateFor('node-b') == WorkConnectionState.connected);
        expect(state.activeNodeId, 'node-b');
        expect(state.connectionStateFor('node-a'), WorkConnectionState.disconnected);
        expect(wsConnections['node-a'], 0);
        expect(wsConnections['node-b'], 1);

        state.selectNode('node-a');
        await _waitFor(
          () =>
              state.connectionStateFor('node-a') == WorkConnectionState.connected &&
              state.connectionStateFor('node-b') == WorkConnectionState.disconnected,
        );
        expect(store.value.work.activeNodeId, 'node-a');
        expect(wsConnections['node-a'], 1);
      }, _DirectHttpOverrides());
    });

    test(
      'hydrates >20 remote sessions, preserves v2.1 fields, transitions isHydrating, and syncs togglePinSession',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          final devKeys = await generateDeviceKeys(deviceId: 'dev-hydrate');
          final fetchedEventSessions = <String>{};
          final pinPatches = <Map<String, dynamic>>[];
          final hydrateGate = Completer<void>();
          WebSocket? serverWs;

          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() async {
            await serverWs?.close();
            await server.close(force: true);
          });

          final remoteSessionList = List<Map<String, dynamic>>.generate(25, (i) {
            final id = 'ses-full-${i.toString().padLeft(2, '0')}';
            return {
              'session_id': id,
              'workspace_id': 'ws-main',
              'workspace_name': 'mewhub',
              'git_branch': 'feat/v21',
              'title': 'Task $i',
              'state': 'idle',
              'pinned': i == 24,
              'reasoning_effort': i == 24 ? 'xhigh' : 'high',
              'execution_tier': i == 24 ? 'ultra' : 'standard',
              'files_changed': i == 24 ? 3 : 0,
              'additions': i == 24 ? 42 : 0,
              'deletions': i == 24 ? 11 : 0,
              'last_preview': i == 24 ? 'Patched auth flow' : '',
              'last_seq': 1,
              'updated_at': 1766755000000 + i * 1000,
            };
          });

          server.listen((req) async {
            final path = req.uri.path;
            if (path == '/api/v1/node/capabilities') {
              req.response.headers.contentType = ContentType.json;
              req.response.write(jsonEncode({'node_id': 'node-full', 'node_name': 'Full Node'}));
              await req.response.close();
              return;
            }
            if (path == '/api/v1/sessions' && req.method == 'GET') {
              req.response.headers.contentType = ContentType.json;
              req.response.write(jsonEncode({'sessions': remoteSessionList}));
              await req.response.close();
              return;
            }
            if (path.endsWith('/events') && req.method == 'GET') {
              final sid = path.split('/')[4];
              fetchedEventSessions.add(sid);
              if (sid == 'ses-full-24' && !hydrateGate.isCompleted) {
                await hydrateGate.future;
              }
              req.response.headers.contentType = ContentType.json;
              req.response.write(
                jsonEncode({
                  'events': [
                    {
                      'proto': 1,
                      'event_id': 'ev-$sid-1',
                      'session_id': sid,
                      'seq': 1,
                      'ts_ms': 1766755999000,
                      'type': 'turn.started',
                      'payload': {'prompt': 'Prompt for $sid', 'reasoning_effort': 'xhigh'},
                    },
                  ],
                  'head_seq': 1,
                  'has_more': false,
                }),
              );
              await req.response.close();
              return;
            }
            if (path.startsWith('/api/v1/sessions/') && req.method == 'PATCH') {
              final body = jsonDecode(await utf8.decodeStream(req)) as Map<String, dynamic>;
              pinPatches.add({'path': path, ...body});
              req.response.headers.contentType = ContentType.json;
              req.response.write(jsonEncode({'session_id': path.split('/').last, ...body}));
              await req.response.close();
              return;
            }
            if (path == '/api/v1/skills') {
              req.response.headers.contentType = ContentType.json;
              req.response.write(jsonEncode({'skills': const <Object>[]}));
              await req.response.close();
              return;
            }
            if (path == '/api/v1/ws') {
              serverWs = await WebSocketTransformer.upgrade(req);
              serverWs!.listen((_) {});
              return;
            }
            req.response.statusCode = 404;
            await req.response.close();
          });

          final state = WorkAppState(store: store, db: db);
          addTearDown(state.dispose);
          await state.init(autoConnect: false);
          await state.saveNode(
            WorkNode(
              id: 'node-full',
              name: 'Full Node',
              address: '127.0.0.1',
              port: server.port,
              useTls: false,
              clientProxyId: 'direct',
            ),
            secrets: WorkNodeSecrets(
              deviceId: devKeys.deviceId,
              deviceEd25519PrivB64: devKeys.ed25519PrivB64,
              deviceEd25519PubB64: devKeys.ed25519PubB64,
              accessToken: 'mhb_full_token',
            ),
          );
          await state.connectNode('node-full');
          await _waitFor(() => fetchedEventSessions.contains('ses-full-24'));

          // While ses-full-24 /events request is blocked, isHydrating must be true
          // and remote metadata (including last_preview) must already be merged.
          final ctrl24 = state.controllerForSession('ses-full-24');
          expect(ctrl24, isNotNull);
          expect(ctrl24!.isHydrating, isTrue);
          expect(ctrl24.session.lastPreview, 'Patched auth flow');

          // Release hydration gate and wait for ALL 25 sessions (no 20-session cap).
          hydrateGate.complete();
          await _waitFor(() => fetchedEventSessions.length == 25 && !ctrl24.isHydrating);

          expect(state.sessions.length, 25);
          expect(fetchedEventSessions.length, 25);
          expect(ctrl24.session.pinned, isTrue);
          expect(ctrl24.session.reasoningEffort, WorkReasoningEffort.xhigh);
          expect(ctrl24.session.executionTier, WorkExecutionTier.ultra);
          expect(ctrl24.session.workspaceName, 'mewhub');
          expect(ctrl24.session.lastPreview, 'Prompt for ses-full-24');
          expect(ctrl24.totalFilesChanged, 3);
          expect(ctrl24.totalAdditions, 42);
          expect(ctrl24.totalDeletions, 11);

          await state.togglePinSession('ses-full-24');
          await _waitFor(() => pinPatches.isNotEmpty);
          expect(state.sessions.firstWhere((s) => s.id == 'ses-full-24').pinned, isFalse);
          expect(pinPatches.last['path'], '/api/v1/sessions/ses-full-24');
          expect(pinPatches.last['pinned'], isFalse);
        }, _DirectHttpOverrides());
      },
    );
  });

  group('GitHub PAT secure storage & E2EE secret-plane sync', () {
    test(
      'stores GitHub token strictly in mewhub.work.secrets.v1 and syncs github_auth:default only in secretPlane',
      () async {
        const token = 'ghp_super_secret_v21_token';
        store.update((s) => s.copyWith(work: s.work.copyWith(githubUsername: 'mizaawa', syncGithubTokenToNodes: true)));
        await store.saveGithubToken(token);
        await store.flush();

        final rawSettings = await File(AppPaths.settingsPath).readAsString();
        expect(rawSettings, isNot(contains(token)));

        const secure = FlutterSecureStorage();
        final useDesktopVault = !kIsWeb && (Platform.isLinux || Platform.isWindows);
        final desktopVault = useDesktopVault ? DesktopSecretVault(supportDir: AppPaths.support.path) : null;
        final chatSecrets =
            (useDesktopVault
                ? await desktopVault!.read('mewhub.secrets.v1')
                : await secure.read(key: 'mewhub.secrets.v1')) ??
            '';
        expect(chatSecrets, isNot(contains(token)));

        final workSecretsRaw = useDesktopVault
            ? await desktopVault!.read('mewhub.work.secrets.v1')
            : await secure.read(key: 'mewhub.work.secrets.v1');
        expect(workSecretsRaw, isNotNull);
        final workSecretsMap = jsonDecode(workSecretsRaw!) as Map<String, dynamic>;
        expect(workSecretsMap['githubToken'], token);
        if (useDesktopVault) {
          expect(await secure.read(key: 'mewhub.work.secrets.v1'), isNull);
          expect(await secure.read(key: DesktopSecretVault.masterKeyName), isNotNull);
          final rawVaultFile = await desktopVault!.vaultFile.readAsString();
          expect(rawVaultFile, isNot(contains(token)));
        }

        final syncService = WorkSyncService();
        final node = WorkNode(id: 'node-gh', name: 'GH Node', address: '127.0.0.1');
        final extraction = syncService.extractForNode(
          node: node,
          settings: store.value,
          deviceId: 'dev-gh',
          githubToken: token,
        );

        final configJson = jsonEncode(extraction.configPlane);
        expect(configJson, isNot(contains(token)));
        expect(configJson, isNot(contains('github_auth')));
        expect((extraction.secretPlane['github_auth'] as Map<String, dynamic>)['token'], token);
        expect((extraction.secretPlane['github_auth'] as Map<String, dynamic>)['username'], 'mizaawa');
        expect(extraction.entities.any((e) => e.entityId == 'github_auth:default' && e.kind == 'github_auth'), isTrue);

        // Disabling syncGithubTokenToNodes omits github_auth:default entirely.
        final disabled = store.value.copyWith(work: store.value.work.copyWith(syncGithubTokenToNodes: false));
        final omitted = syncService.extractForNode(
          node: node,
          settings: disabled,
          deviceId: 'dev-gh',
          githubToken: token,
        );
        expect(omitted.secretPlane.containsKey('github_auth'), isFalse);
        expect(omitted.entities.any((e) => e.entityId == 'github_auth:default'), isFalse);

        // clearAllWorkSecrets wipes the GitHub token cleanly.
        await store.clearAllWorkSecrets();
        expect(store.githubToken, isEmpty);
        expect(await store.getGithubToken(), isEmpty);
      },
    );
  });

  group('Work Mode sidebar, ChatHeader node picker & v2.1 Work stage UI', () {
    testWidgets(
      'Work sidebar hides SidebarTodayUsage, shows quick node switcher, + Project, No project, and active node sessions only',
      (tester) async {
        tester.view.physicalSize = const Size(360, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        await tester.runAsync(() async {
          await work.saveNode(WorkNode(id: 'node-1', name: 'Tokyo Primary', address: 'tokyo.example.com'));
          await work.saveNode(WorkNode(id: 'node-2', name: 'Osaka Secondary', address: 'osaka.example.com'));
          work.selectNode('node-1');
          await work.createSession(nodeId: 'node-1', workspacePath: '_none', title: 'Node 1 Task');
          await work.createSession(nodeId: 'node-2', workspacePath: '/srv/other', title: 'Node 2 Hidden Task');
          work.selectNode('node-1');
        });

        await tester.pumpWidget(wrapWithWork(const WorkspaceShell()));
        await _frames(tester);

        // Open drawer in Chat mode: SidebarTodayUsage is visible.
        await tester.tap(find.byKey(const ValueKey('chat-header-drawer')));
        await _frames(tester, 15);
        expect(find.byType(SidebarTodayUsage), findsOneWidget);
        expect(find.byKey(const ValueKey('sidebar-quick-node-switcher')), findsNothing);

        // Switch drawer to Work mode.
        await tester.tap(find.byKey(const ValueKey('sidebar-mode-work')));
        await _frames(tester, 10);

        expect(find.byType(SidebarTodayUsage), findsNothing);
        expect(find.byKey(const ValueKey('sidebar-quick-node-switcher')), findsOneWidget);
        expect(find.byKey(const ValueKey('work-drawer-new-project')), findsOneWidget);
        expect(find.byKey(const ValueKey('work-folder-_none')), findsNothing);
        expect(find.byKey(const ValueKey('work-sidebar-projects-header')), findsOneWidget);
        expect(find.byKey(const ValueKey('work-sidebar-conversations-header')), findsOneWidget);
        // Flat scratch conversations appear directly under Conversations without an enclosing folder.
        expect(find.text('Node 1 Task'), findsOneWidget);
        expect(find.text('Node 2 Hidden Task'), findsNothing);

        // Open quick cloud computer switcher popover and switch to Node 2.
        await tester.tap(find.byKey(const ValueKey('sidebar-quick-node-switcher')));
        await _frames(tester, 10);
        expect(find.byKey(const ValueKey('work-node-switcher-popover')), findsOneWidget);
        expect(find.byKey(const ValueKey('work-node-popover-item-node-1')), findsOneWidget);
        expect(find.byKey(const ValueKey('work-node-popover-item-node-2')), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('work-node-popover-item-node-2')));
        await _frames(tester, 10);

        expect(work.activeNodeId, 'node-2');
        // Flush before the 400ms save debounce timer fires inside FakeAsync.
        await tester.runAsync(store.flush);
        expect(find.byKey(const ValueKey('work-folder-/srv/other')), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('work-folder-/srv/other')));
        await _frames(tester, 10);
        expect(find.text('Node 2 Hidden Task'), findsOneWidget);
        expect(find.text('Node 1 Task'), findsNothing);
        await tester.pump(const Duration(milliseconds: 600));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('WorkHeader node picker opens node switcher popover while ChatHeader omits work switch at 360px', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.runAsync(() async {
        await work.saveNode(WorkNode(id: 'node-1', name: 'Tokyo Rig', address: 'tokyo.example.com'));
        await work.saveNode(WorkNode(id: 'node-2', name: 'EU Build', address: 'eu.example.com'));
        work.selectNode('node-1');
      });

      await tester.pumpWidget(wrapWithWork(const WorkspaceShell()));
      await _frames(tester);

      // ChatHeader no longer shows quick switch or split node picker.
      expect(find.byKey(const ValueKey('chat-header-work-switch')), findsNothing);
      expect(find.byKey(const ValueKey('chat-header-work-node-picker')), findsNothing);

      // Switch into Work Mode and open the WorkHeader cloud-computer picker.
      work.setMode(AppWorkspaceMode.work);
      await _frames(tester, 10);

      expect(find.byKey(const ValueKey('work-header-chat-switch')), findsNothing);
      expect(find.byKey(const ValueKey('work-header-node-picker')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('work-header-node-picker')));
      await _frames(tester, 10);
      expect(find.byKey(const ValueKey('work-node-switcher-popover')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('work-node-popover-item-node-2')));
      await _frames(tester, 10);
      expect(work.activeNodeId, 'node-2');
      expect(work.isWorkMode, isTrue);
      await tester.runAsync(store.flush);
      await tester.pump(const Duration(milliseconds: 600));
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'WorkComposer fits slash, 6-level reasoning/Ultra, and model picker cleanly at 360px with no duplicates',
      (tester) async {
        tester.view.physicalSize = const Size(360, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        var effort = WorkReasoningEffort.medium;
        var tier = WorkExecutionTier.standard;

        Widget buildComposer() => wrapWithWork(
          StatefulBuilder(
            builder: (context, setState) => Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: WorkComposer(
                  isRunning: false,
                  isOnline: true,
                  approvalPolicy: WorkApprovalPolicy.ask,
                  reasoningEffort: effort,
                  executionTier: tier,
                  modelLabel: 'gpt-5.3-codex',
                  onSend: (_) async {},
                  onSteer: (_) async {},
                  onKillSwitch: () {},
                  onReasoningChanged: (next) => setState(() => effort = next),
                  onExecutionTierChanged: (next) => setState(() => tier = next),
                  onPickModel: () {},
                ),
              ),
            ),
          ),
        );

        await tester.pumpWidget(buildComposer());
        await _frames(tester, 10);

        // Duplicated controls are removed from WorkComposer.
        expect(find.byKey(const ValueKey('work-composer-policy')), findsNothing);
        expect(find.byKey(const ValueKey('work-composer-skills')), findsNothing);
        expect(find.byKey(const ValueKey('work-composer-inspector')), findsNothing);
        expect(find.byKey(const ValueKey('work-composer-ultra')), findsNothing);

        // Single-row clean controls visible at 360px.
        expect(find.byKey(const ValueKey('work-composer-slash')), findsOneWidget);
        expect(find.byKey(const ValueKey('work-composer-reasoning')), findsOneWidget);
        expect(find.byKey(const ValueKey('work-composer-model')), findsOneWidget);

        // Open reasoning effort dropdown and verify all 6 unified levels, then pick xHigh.
        await tester.tap(find.byKey(const ValueKey('work-composer-reasoning')));
        await _frames(tester, 10);
        for (final label in ['Low', 'Medium', 'High', 'xHigh', 'Max', '✦ Ultra']) {
          expect(find.text(label), findsWidgets);
        }
        await tester.tap(find.text('xHigh').last);
        await _frames(tester, 10);
        expect(effort, WorkReasoningEffort.xhigh);
        expect(tier, WorkExecutionTier.standard);

        // Select ✦ Ultra from the unified dropdown to enable Ultra multi-agent tier.
        await tester.tap(find.byKey(const ValueKey('work-composer-reasoning')));
        await _frames(tester, 10);
        await tester.tap(find.text('✦ Ultra').last);
        await _frames(tester, 10);
        expect(effort, WorkReasoningEffort.ultra);
        expect(tier, WorkExecutionTier.ultra);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'WorkPage renders policy pill in telemetry bar (no duplicate reasoning), hides git pill for _none, shows WorkAgentActivityCard at 360px',
      (tester) async {
        tester.view.physicalSize = const Size(360, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        late WorkSessionController projCtrl;
        await tester.runAsync(() async {
          final node = WorkNode(
            id: 'node-stage',
            name: 'Stage VPS',
            address: 'stage.example.com',
            defaultWorkspace: 'ws-app',
            defaultExecutionTier: WorkExecutionTier.ultra,
          );
          await work.saveNode(node);
          projCtrl = await work.createSession(
            nodeId: node.id,
            workspacePath: 'ws-app',
            title: 'Ultra Refactor',
            executionTier: WorkExecutionTier.ultra,
            reasoningEffort: WorkReasoningEffort.xhigh,
          );
        });

        final sid = projCtrl.session.id;
        await tester.runAsync(() async {
          projCtrl.mergeRemoteMetadata(projCtrl.session.copyWith(gitBranch: 'main'));
          await projCtrl.applyBatchEvents([
            WorkEvent(
              eventId: 'ev-ag-spawn-1',
              sessionId: sid,
              seq: 1,
              tsMs: 1000,
              type: 'agent.spawned',
              payload: const {
                'agent_id': 'ag-1',
                'name': 'verifier-a',
                'role': 'verifier',
                'status': 'running',
                'reasoning_effort': 'xhigh',
                'task_summary': 'Running 360px overflow checks',
              },
            ),
            WorkEvent(
              eventId: 'ev-diff-1',
              sessionId: sid,
              seq: 2,
              tsMs: 1100,
              type: 'file.diff_updated',
              payload: const {'files_changed': 2, 'additions': 18, 'deletions': 5},
            ),
          ]);
        });
        work.setMode(AppWorkspaceMode.work);

        await tester.pumpWidget(wrapWithWork(const WorkPage(), dark: true));
        await _frames(tester, 12);

        expect(find.byKey(const ValueKey('work-telemetry-bar')), findsOneWidget);
        expect(find.byKey(const ValueKey('work-policy-pill')), findsOneWidget);
        expect(find.byKey(const ValueKey('work-agents-pill')), findsOneWidget);
        expect(find.byKey(const ValueKey('work-reasoning-pill')), findsNothing);
        expect(find.byKey(const ValueKey('work-skills-pill')), findsOneWidget);
        expect(find.byKey(const ValueKey('work-diff-stats-pill')), findsOneWidget);
        expect(find.byKey(const ValueKey('work-git-pill')), findsOneWidget);
        expect(find.textContaining('✦ 1 智能体'), findsOneWidget);
        expect(find.text('+18'), findsWidgets);
        expect(find.text('-5'), findsWidgets);
        expect(find.byType(WorkAgentGroupCard), findsOneWidget);
        // Collapsed by default; expanding reveals verifier-a.
        await tester.tap(find.byType(WorkAgentGroupCard));
        await _frames(tester, 8);
        expect(find.text('verifier-a'), findsOneWidget);

        // Policy dropdown moved up to telemetry bar preserves Full Bypass confirmation dialog.
        await tester.tap(find.byKey(const ValueKey('work-policy-pill')));
        await _frames(tester, 10);
        expect(find.text('仅规划'), findsOneWidget);
        expect(find.text('审批'), findsWidgets);
        expect(find.text('自动'), findsOneWidget);
        expect(find.text('完全放行'), findsOneWidget);
        await tester.tap(find.text('完全放行').last);
        await _frames(tester, 10);
        expect(find.text('启用「完全放行」模式？'), findsOneWidget);
        await tester.tap(find.text('取消'));
        await _frames(tester, 10);
        expect(projCtrl.session.approvalPolicy, WorkApprovalPolicy.ask);

        expect(tester.takeException(), isNull);

        // Switch to a No-Project (_none) session: git pill must hide.
        await tester.runAsync(
          () => work.createSession(nodeId: 'node-stage', workspacePath: '_none', title: 'Scratch task'),
        );
        await _frames(tester, 12);
        expect(find.byKey(const ValueKey('work-git-pill')), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  });
}
