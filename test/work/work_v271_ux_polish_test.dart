import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/core/net.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/data/database.dart';
import 'package:mewhub/state/app_state.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/state/tts.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/ui/work/work_drawer_panel.dart';
import 'package:mewhub/ui/work/work_node_detail_page.dart';
import 'package:mewhub/ui/work/work_node_switcher_popover.dart';
import 'package:mewhub/ui/work/work_page.dart';
import 'package:mewhub/ui/work/work_preferences_page.dart';
import 'package:mewhub/ui/work/work_project_sheets.dart';
import 'package:mewhub/ui/work/work_tool_cards.dart';
import 'package:mewhub/work/work.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _DirectHttpOverrides extends HttpOverrides {}

class _TestHarness {
  _TestHarness({required this.root, required this.store, required this.db, required this.app});

  final Directory root;
  final SettingsStore store;
  final AppDatabase db;
  final AppState app;

  Future<void> dispose() async {
    app.dispose();
    store.dispose();
    await store.flush();
    await db.close();
    for (var attempt = 0; attempt < 10; attempt++) {
      try {
        if (await root.exists()) {
          await root.delete(recursive: true);
        }
        break;
      } on FileSystemException {
        if (attempt == 9) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }
    }
  }
}

Future<_TestHarness> _createHarness() async {
  final root = await Directory.systemTemp.createTemp('mewhub_v271_test_');
  AppPaths.support = root;
  AppPaths.cache = root;
  await AppPaths.files.create(recursive: true);
  FlutterSecureStorage.setMockInitialValues({});
  final store = await SettingsStore.load();
  store.update((s) => s.copyWith(language: AppLang.zh, onboarded: true));
  await store.flush();
  I18n.apply(AppLang.zh);
  final db = await AppDatabase.open(p.join(root.path, 'mewhub.db'));
  final app = AppState(store: store, db: db);
  await app.init();
  return _TestHarness(root: root, store: store, db: db, app: app);
}

Widget _wrap({required _TestHarness h, required WorkAppState work, required Widget child, bool dark = false}) =>
    MultiProvider(
      providers: [
        ChangeNotifierProvider<SettingsStore>.value(value: h.store),
        ChangeNotifierProvider<AppState>.value(value: h.app),
        ChangeNotifierProvider<WorkAppState>.value(value: work),
        ChangeNotifierProvider(create: (_) => TtsService()),
      ],
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: dark ? MewTheme.dark(0) : MewTheme.light(0),
        builder: (context, inner) =>
            MediaQuery(data: MediaQuery.of(context).copyWith(disableAnimations: true), child: inner!),
        home: child,
      ),
    );

Future<void> _frames(WidgetTester tester, [int count = 12]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 24));
  }
}

class _FakeV271Transport extends Fake implements WorkTransportClient {
  _FakeV271Transport({required this.node, this.onStateChanged});

  @override
  final WorkNode node;
  final void Function(WorkConnectionState state, String? error)? onStateChanged;

  bool connected = true;
  bool failMarkRead = false;
  final StreamController<WorkEvent> _eventsCtrl = StreamController<WorkEvent>.broadcast();

  List<WorkWorkspaceInfo> remoteWorkspaces = [];
  List<WorkSession> remoteSessions = [];
  List<WorkEvent> remoteEvents = [];
  final List<String> createdWorkspaceIds = [];
  final List<({String sessionId, int? lastReadSeq})> markReadCalls = [];
  final List<bool> sandboxNetworkUpdates = [];

  @override
  bool get isConnected => connected;

  @override
  Stream<WorkEvent> get events => _eventsCtrl.stream;

  void emitEvent(WorkEvent event) {
    remoteEvents = [...remoteEvents, event];
    _eventsCtrl.add(event);
  }

  @override
  Future<void> connect() async {
    connected = true;
    onStateChanged?.call(WorkConnectionState.connected, null);
  }

  @override
  Future<void> close() async {
    connected = false;
    onStateChanged?.call(WorkConnectionState.disconnected, null);
    await _eventsCtrl.close();
  }

  @override
  Future<void> sendAck(String sessionId, int seq) async {}

  @override
  Future<WorkNodeCapabilities> fetchCapabilities() async => WorkNodeCapabilities(
    nodeId: node.id,
    nodeName: node.name,
    packVersion: '2.7.1',
    sandboxNetwork: node.sandboxNetwork,
    workspaces: remoteWorkspaces,
  );

  @override
  Future<bool?> updateNodeSandboxNetwork(bool enabled) async {
    sandboxNetworkUpdates.add(enabled);
    return enabled;
  }

  @override
  Future<List<WorkWorkspaceInfo>> listWorkspaces() async => List<WorkWorkspaceInfo>.from(remoteWorkspaces);

  @override
  Future<List<WorkSession>> listRemoteSessions({String? workspaceId, bool includeArchived = false}) async =>
      List<WorkSession>.from(remoteSessions);

  @override
  Future<WorkSession> createRemoteSession({
    required String workspaceId,
    String? title,
    String? modelRef,
    WorkApprovalPolicy? approvalPolicy,
    WorkReasoningEffort? reasoningEffort,
    WorkExecutionTier? executionTier,
    bool? pinned,
    String? engineId,
  }) async {
    createdWorkspaceIds.add(workspaceId);
    final created = WorkSession(
      id: 'sess-new-${createdWorkspaceIds.length}',
      nodeId: node.id,
      workspacePath: workspaceId,
      title: title ?? '',
      modelRef: modelRef ?? '',
      approvalPolicy: approvalPolicy ?? WorkApprovalPolicy.ask,
      reasoningEffort: reasoningEffort ?? WorkReasoningEffort.high,
      executionTier: executionTier ?? WorkExecutionTier.standard,
      engineId: engineId ?? node.codingEngine.id,
    );
    remoteSessions = [created, ...remoteSessions];
    return created;
  }

  @override
  Future<({List<WorkEvent> events, int headSeq, bool hasMore})> fetchSessionEvents(
    String sessionId, {
    int afterSeq = 0,
    int limit = 500,
  }) async {
    final matching = remoteEvents.where((e) => e.sessionId == sessionId && e.seq > afterSeq).take(limit).toList();
    final head = matching.isEmpty ? afterSeq : matching.map((e) => e.seq).reduce((a, b) => a > b ? a : b);
    return (events: matching, headSeq: head, hasMore: false);
  }

  @override
  Future<List<WorkQueuedMessage>> fetchSessionQueue(String sessionId) async => const [];

  @override
  Future<List<WorkSkillInfo>> listSkills({String? workspaceId}) async => const [];

  @override
  Future<List<WorkGitBranch>> gitBranches(String workspaceId) async => const [];

  @override
  Future<void> subscribeSession(String sessionId, {int lastSeq = 0}) async {}

  @override
  Future<void> unsubscribeSession(String sessionId) async {}

  @override
  Future<void> markSessionRead(String sessionId, {int? lastReadSeq}) async {
    markReadCalls.add((sessionId: sessionId, lastReadSeq: lastReadSeq));
    if (failMarkRead) {
      throw ApiException('offline', status: 503);
    }
    remoteSessions = [
      for (final s in remoteSessions)
        if (s.id == sessionId)
          s.copyWith(lastReadSeq: (lastReadSeq ?? s.lastCompletedSeq).clamp(s.lastReadSeq, 1 << 30))
        else
          s,
    ];
  }

  @override
  Future<WorkVaultSyncStatus> fetchSyncStatus() async => const WorkVaultSyncStatus();

  @override
  Future<WorkNodeMetrics> fetchNodeMetrics() async => const WorkNodeMetrics();
}

class _LoopbackConfigTransport extends _FakeV271Transport {
  _LoopbackConfigTransport({required super.node, required this.realClient, super.onStateChanged});

  final WorkTransportClient realClient;

  @override
  Future<bool?> updateNodeSandboxNetwork(bool enabled) => realClient.updateNodeSandboxNetwork(enabled);
}

Future<WorkAppState> _connectFakeNode(
  _TestHarness h, {
  required WorkNode node,
  required void Function(_FakeV271Transport t) configure,
  required void Function(_FakeV271Transport t) onCreated,
}) async {
  final work = WorkAppState(
    store: h.store,
    db: h.db,
    transportFactory:
        ({
          required node,
          required secrets,
          proxy,
          direct = false,
          onTokenRefreshed,
          onLatencyMeasured,
          onConnectionStateChanged,
        }) {
          final t = _FakeV271Transport(node: node, onStateChanged: onConnectionStateChanged);
          configure(t);
          onCreated(t);
          return t;
        },
  );
  await work.init(autoConnect: false);
  await work.saveNode(
    node,
    secrets: const WorkNodeSecrets(
      accessSecret: 'secret',
      deviceId: 'dev-v271',
      deviceEd25519PrivB64: 'priv-key',
      accessToken: 'tok-v271',
    ),
  );
  work.selectNode(node.id);
  await work.connectNode(node.id);
  await work.refreshActiveWorkspaces();
  await work.refreshAllConnectedSessions();
  return work;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() {
    I18n.apply(AppLang.zh);
    WorkDrawerPanel.resetPersistedStateForTest();
  });

  tearDown(() {
    WorkDrawerPanel.resetPersistedStateForTest();
  });

  group('Node-level sandboxNetwork default & PUT /api/v1/node/config', () {
    test('WorkNode, WorkWorkspaceInfo, and WorkNodeCapabilities parse sandboxNetwork defaults cleanly', () {
      expect(WorkNode.fromJson({}).sandboxNetwork, isTrue);
      expect(WorkNode.fromJson({'sandbox_network': false}).sandboxNetwork, isFalse);
      expect(WorkNode.fromJson({'sandboxNetwork': false}).sandboxNetwork, isFalse);
      expect(WorkWorkspaceInfo.fromJson({}).sandboxNetwork, isTrue);
      expect(WorkWorkspaceInfo.fromJson({'sandbox_network': false}).sandboxNetwork, isFalse);
      expect(WorkNodeCapabilities.fromJson({}).sandboxNetwork, isNull);
      expect(WorkNodeCapabilities.fromJson({'sandbox_network': true}).sandboxNetwork, isTrue);
      expect(WorkNodeCapabilities.fromJson({'sandbox_network': false}).sandboxNetwork, isFalse);
    });

    test('WorkTransportClient.updateNodeSandboxNetwork calls PUT /api/v1/node/config and tolerates 404', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        String? capturedMethod;
        String? capturedPath;
        Map<String, dynamic>? capturedBody;
        var return404 = false;

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(server.close);
        unawaited(() async {
          await for (final req in server) {
            capturedMethod = req.method;
            capturedPath = req.uri.path;
            final raw = await utf8.decoder.bind(req).join();
            capturedBody = jsonDecode(raw) as Map<String, dynamic>;
            if (return404) {
              req.response.statusCode = HttpStatus.notFound;
              req.response.write('not found');
            } else {
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.contentType = ContentType.json;
              req.response.write(jsonEncode({'sandbox_network': capturedBody!['sandbox_network']}));
            }
            await req.response.close();
          }
        }());

        final client = WorkTransportClient(
          node: WorkNode(id: 'n-cfg', name: 'Loopback', address: '127.0.0.1', port: server.port, useTls: false),
          secrets: const WorkNodeSecrets(accessToken: 'tok-test'),
          direct: true,
        );
        addTearDown(client.close);

        final res = await client.updateNodeSandboxNetwork(false);
        expect(res, isFalse);
        expect(capturedMethod, 'PUT');
        expect(capturedPath, '/api/v1/node/config');
        expect(capturedBody, {'sandbox_network': false});

        return404 = true;
        final legacyRes = await client.updateNodeSandboxNetwork(true);
        expect(legacyRes, isNull);
      }, _DirectHttpOverrides());
    });

    testWidgets('toggling node-detail-sandbox-network-switch persists via PUT /api/v1/node/config', (tester) async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final requests = <({String method, String path, Map<String, dynamic> body})>[];
        final server = (await tester.runAsync(() async {
          final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          s.idleTimeout = null;
          unawaited(() async {
            await for (final req in s) {
              req.response.persistentConnection = false;
              if (req.uri.path == '/api/v1/node/config') {
                final raw = await utf8.decoder.bind(req).join();
                final body = jsonDecode(raw) as Map<String, dynamic>;
                requests.add((method: req.method, path: req.uri.path, body: body));
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response.write(jsonEncode({'sandbox_network': body['sandbox_network']}));
              } else {
                req.response.statusCode = HttpStatus.ok;
                req.response.headers.contentType = ContentType.json;
                req.response.write(jsonEncode({}));
              }
              await req.response.close();
            }
          }());
          return s;
        }))!;

        WorkTransportClient? realHttpClient;
        try {
          final h = await tester.runAsync(_createHarness);
          final node = WorkNode(
            id: 'node-cfg-ui',
            name: 'Loopback Box',
            address: '127.0.0.1',
            port: server.port,
            useTls: false,
            packVersion: '2.7.1',
          );
          final keys = await tester.runAsync(() => generateDeviceKeys(deviceId: 'dev-cfg'));
          final secrets = WorkNodeSecrets(
            deviceId: keys!.deviceId,
            deviceEd25519PrivB64: keys.ed25519PrivB64,
            deviceEd25519PubB64: keys.ed25519PubB64,
            accessToken: 'tok-cfg',
          );
          realHttpClient = WorkTransportClient(node: node, secrets: secrets, direct: true);

          final bridgeWork = WorkAppState(
            store: h!.store,
            db: h.db,
            transportFactory:
                ({
                  required node,
                  required secrets,
                  proxy,
                  direct = false,
                  onTokenRefreshed,
                  onLatencyMeasured,
                  onConnectionStateChanged,
                }) => _LoopbackConfigTransport(
                  node: node,
                  realClient: realHttpClient!,
                  onStateChanged: onConnectionStateChanged,
                ),
          );
          await tester.runAsync(() async {
            await bridgeWork.init(autoConnect: false);
            await bridgeWork.saveNode(node, secrets: secrets);
            bridgeWork.selectNode(node.id);
            await bridgeWork.connectNode(node.id);
            expect(bridgeWork.connectionStateFor(node.id), WorkConnectionState.connected);
          });
          addTearDown(() async {
            bridgeWork.dispose();
            await tester.runAsync(h.dispose);
          });

          tester.view.physicalSize = const Size(1280, 1400);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);

          await tester.pumpWidget(
            _wrap(
              h: h,
              work: bridgeWork,
              child: WorkNodeDetailPage(nodeId: node.id),
            ),
          );
          await _frames(tester);

          final engineNav = find.byKey(const ValueKey('node-settings-nav-engine'));
          await tester.scrollUntilVisible(engineNav, 300, scrollable: find.byType(Scrollable).first);
          await _frames(tester);
          await tester.tap(engineNav);
          await _frames(tester);

          final sw = find.byKey(const ValueKey('node-detail-sandbox-network-switch'));
          await tester.scrollUntilVisible(sw, 300, scrollable: find.byType(Scrollable).last);
          await _frames(tester);
          expect(tester.widget<SwitchListTile>(sw).value, isTrue);

          await tester.tap(sw);
          final deadline = DateTime.now().add(const Duration(seconds: 4));
          while ((requests.isEmpty || tester.widget<SwitchListTile>(sw).onChanged == null) &&
              DateTime.now().isBefore(deadline)) {
            await tester.pump(const Duration(milliseconds: 20));
            await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
          }
          await _frames(tester);

          expect(
            requests,
            hasLength(1),
            reason:
                'activeNode.sandboxNetwork=${bridgeWork.activeNode?.sandboxNetwork}, '
                'conn=${bridgeWork.connectionStateFor(node.id)}, '
                'switchValue=${tester.widget<SwitchListTile>(sw).value}',
          );
          expect(requests.single.method, 'PUT');
          expect(requests.single.path, '/api/v1/node/config');
          expect(requests.single.body, {'sandbox_network': false});
          expect(bridgeWork.activeNode?.sandboxNetwork, isFalse);
          expect(tester.widget<SwitchListTile>(sw).value, isFalse);
          // Drain ProviderLogo's 6s site-icon fetch timeout timer created by WorkNodeDetailPage.
          await tester.pump(const Duration(seconds: 7));
          expect(tester.takeException(), isNull);
        } finally {
          await tester.runAsync(() async {
            await realHttpClient?.close();
            await server.close(force: true);
          });
        }
      }, _DirectHttpOverrides());
    });
  });

  group('Removed redundant project fields & coding engine strips', () {
    testWidgets('project edit sheet drops engine/sandbox toggles and all 3 redundant engine strips are absent', (
      tester,
    ) async {
      final h = await tester.runAsync(_createHarness);
      late _FakeV271Transport transport;
      final node = WorkNode(id: 'node-clean', name: 'Clean Box', address: 'clean.example.com', packVersion: '2.7.1');
      const ws = WorkWorkspaceInfo(id: 'ws-clean', name: 'CleanProj', path: '/srv/clean');
      final work = await tester.runAsync(
        () => _connectFakeNode(
          h!,
          node: node,
          configure: (t) => t.remoteWorkspaces = const [ws],
          onCreated: (t) => transport = t,
        ),
      );
      addTearDown(() async {
        work!.dispose();
        await tester.runAsync(h!.dispose);
      });
      expect(transport.isConnected, isTrue);

      tester.view.physicalSize = const Size(1280, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      // 1. Project edit sheet has neither edit-project-engine nor edit-project-sandbox-network.
      await tester.pumpWidget(
        _wrap(
          h: h!,
          work: work!,
          child: Builder(
            builder: (ctx) => Scaffold(
              body: Center(
                child: FilledButton(onPressed: () => showEditProjectSheet(ctx, work, ws), child: const Text('EDIT')),
              ),
            ),
          ),
        ),
      );
      await _frames(tester);
      await tester.tap(find.text('EDIT'));
      await _frames(tester);
      expect(find.byKey(const ValueKey('edit-project-engine')), findsNothing);
      expect(find.byKey(const ValueKey('edit-project-sandbox-network')), findsNothing);
      expect(find.byKey(const ValueKey('edit-project-policy')), findsOneWidget);
      await tester.tapAt(const Offset(10, 10));
      await _frames(tester);

      // 2. WorkNodeSwitcherPopover omits work-node-popover-engine-* pills & 引擎 header.
      await tester.pumpWidget(
        _wrap(
          h: h,
          work: work,
          child: Builder(
            builder: (ctx) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  key: const ValueKey('open-pop'),
                  onPressed: () => unawaited(
                    showWorkNodeSwitcherPopover(ctx, anchorRect: const Rect.fromLTWH(20, 80, 220, 40), work: work),
                  ),
                  child: const Text('POP'),
                ),
              ),
            ),
          ),
        ),
      );
      await _frames(tester);
      await tester.tap(find.byKey(const ValueKey('open-pop')));
      await _frames(tester);
      expect(find.byKey(const ValueKey('work-node-popover-engine-codex-appserver')), findsNothing);
      expect(find.byKey(const ValueKey('work-node-popover-engine-claude-code')), findsNothing);
      expect(find.byKey(const ValueKey('work-node-popover-engine-opencode')), findsNothing);
      expect(find.text('引擎'), findsNothing);
      await tester.tapAt(const Offset(900, 100));
      await _frames(tester);

      // 3. WorkNodeDetailPage omits node-detail-coding-engines-tile.
      await tester.pumpWidget(
        _wrap(
          h: h,
          work: work,
          child: WorkNodeDetailPage(nodeId: node.id),
        ),
      );
      await _frames(tester);
      expect(find.byKey(const ValueKey('node-detail-coding-engines-tile')), findsNothing);
      final engineNav = find.byKey(const ValueKey('node-settings-nav-engine'));
      await tester.scrollUntilVisible(engineNav, 300, scrollable: find.byType(Scrollable).first);
      await _frames(tester);
      await tester.tap(engineNav);
      await _frames(tester);
      expect(find.byKey(const ValueKey('node-detail-coding-engines-tile')), findsNothing);
      final sandboxSwitch = find.byKey(const ValueKey('node-detail-sandbox-network-switch'));
      await tester.scrollUntilVisible(sandboxSwitch, 300, scrollable: find.byType(Scrollable).last);
      expect(sandboxSwitch, findsOneWidget);

      // 4. WorkPreferencesPage omits work-pref-coding-engines-tile.
      await tester.pumpWidget(_wrap(h: h, work: work, child: const WorkPreferencesPage()));
      await _frames(tester);
      expect(find.byKey(const ValueKey('work-pref-coding-engines-tile')), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('Sidebar _none new session, dirty dot removal & resilient unread sync', () {
    testWidgets(
      'work-drawer-new-session creates _none session when a project is active and folder omits orange dirty dot',
      (tester) async {
        final h = await tester.runAsync(_createHarness);
        late _FakeV271Transport transport;
        final node = WorkNode(id: 'node-sb', name: 'Sidebar Box', address: 'sb.example.com', packVersion: '2.7.1');
        final work = await tester.runAsync(
          () => _connectFakeNode(
            h!,
            node: node,
            configure: (t) {
              t.remoteWorkspaces = const [
                WorkWorkspaceInfo(
                  id: 'ws-dirty',
                  name: 'DirtyRepo',
                  path: '/srv/dirty',
                  isGitRepo: true,
                  gitBranch: 'main',
                  dirtyCount: 5,
                ),
              ];
              t.remoteSessions = [
                WorkSession(
                  id: 'proj-sess-1',
                  nodeId: node.id,
                  workspacePath: 'ws-dirty',
                  workspaceName: 'DirtyRepo',
                  title: 'Inside Project',
                  state: WorkSessionState.idle,
                ),
              ];
            },
            onCreated: (t) => transport = t,
          ),
        );
        await tester.runAsync(() => work!.openSession('proj-sess-1'));
        addTearDown(() async {
          work!.dispose();
          await tester.runAsync(h!.dispose);
        });

        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          _wrap(
            h: h!,
            work: work!,
            child: Scaffold(
              body: SizedBox(width: 320, child: WorkDrawerPanel(embedded: true, onClose: () {})),
            ),
          ),
        );
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
        await _frames(tester);

        // No unlabeled 6x6 orange dirtyCount dot inside folder row.
        final mewWarning = MewTheme.light(0).extension<MewThemeColors>()!.warning;
        final folderFinder = find.byKey(const ValueKey('work-folder-ws-dirty'));
        expect(folderFinder, findsOneWidget);
        final orangeDots = find.descendant(
          of: folderFinder,
          matching: find.byWidgetPredicate((w) {
            if (w is! Container) return false;
            final dec = w.decoration;
            if (dec is! BoxDecoration) return false;
            return dec.shape == BoxShape.circle &&
                dec.color == mewWarning &&
                w.constraints?.maxWidth == 6 &&
                w.constraints?.maxHeight == 6;
          }),
        );
        expect(orangeDots, findsNothing);

        // Tapping work-drawer-new-session always passes workspaceId: '_none'.
        await tester.tap(find.byKey(const ValueKey('work-drawer-new-session')));
        await tester.runAsync(() async {
          final deadline = DateTime.now().add(const Duration(seconds: 3));
          while (transport.createdWorkspaceIds.isEmpty && DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
          // Let createSession finish saveWorkSession/loadFromDb so sqflite timers clear cleanly.
          await Future<void>.delayed(const Duration(milliseconds: 180));
        });
        await _frames(tester);
        expect(transport.createdWorkspaceIds, ['_none']);
        expect(tester.takeException(), isNull);
      },
    );

    test('unread auto-clears for active foreground session and pending reads survive stale remote sync', () async {
      final h = await _createHarness();
      late _FakeV271Transport transport;
      final node = WorkNode(id: 'node-read', name: 'Read Box', address: 'read.example.com', packVersion: '2.7.1');
      final work = await _connectFakeNode(
        h,
        node: node,
        configure: (t) {
          t.remoteSessions = [
            WorkSession(
              id: 's-active',
              nodeId: node.id,
              workspacePath: '_none',
              title: 'Active FG',
              state: WorkSessionState.idle,
              lastCompletedSeq: 12,
              lastReadSeq: 4,
            ),
            WorkSession(
              id: 's-bg',
              nodeId: node.id,
              workspacePath: '_none',
              title: 'Background Session',
              state: WorkSessionState.idle,
              lastCompletedSeq: 15,
              lastReadSeq: 3,
            ),
          ];
        },
        onCreated: (t) => transport = t,
      );
      addTearDown(() async {
        work.dispose();
        await h.dispose();
      });

      // Switch to work mode and open s-active: active foreground session auto-clears unread.
      work.setMode(AppWorkspaceMode.work);
      await work.openSession('s-active');
      await Future<void>.delayed(const Duration(milliseconds: 40));
      final active = work.sessionsForNode(node.id).firstWhere((s) => s.id == 's-active');
      expect(work.isSessionUnread(active), isFalse);
      expect(work.isSessionUnread(active, excludeActiveForeground: false), isFalse);

      // Fail remote markSessionRead for s-bg; local mark stays sticky even if remote returns stale lastReadSeq=3.
      transport.failMarkRead = true;
      await work.markSessionRead('s-bg', seq: 15);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(work.isSessionUnread(work.sessionsForNode(node.id).firstWhere((s) => s.id == 's-bg')), isFalse);

      // Simulate stale server list response during refreshNodeSessions (still has lastReadSeq: 3).
      transport.remoteSessions = [
        for (final s in transport.remoteSessions)
          if (s.id == 's-bg') s.copyWith(lastReadSeq: 3) else s,
      ];
      await work.refreshNodeSessions(node.id);
      final bgAfterStaleSync = work.sessionsForNode(node.id).firstWhere((s) => s.id == 's-bg');
      expect(bgAfterStaleSync.lastReadSeq, 15);
      expect(work.isSessionUnread(bgAfterStaleSync), isFalse);

      // Once remote recovers, next refresh retries queued markSessionRead and succeeds.
      transport.failMarkRead = false;
      final callsBefore = transport.markReadCalls.length;
      await work.refreshNodeSessions(node.id);
      expect(transport.markReadCalls.length, greaterThan(callsBefore));
      expect(transport.markReadCalls.last, (sessionId: 's-bg', lastReadSeq: 15));
    });

    testWidgets('work-scratch-action-mark-read appears when scratch sessions exist even if already read', (
      tester,
    ) async {
      final h = await tester.runAsync(_createHarness);
      final node = WorkNode(id: 'node-sc', name: 'Scratch Box', address: 'sc.example.com', packVersion: '2.7.1');
      final work = await tester.runAsync(
        () => _connectFakeNode(
          h!,
          node: node,
          configure: (t) {
            t.remoteSessions = [
              WorkSession(
                id: 'sc-1',
                nodeId: node.id,
                workspacePath: '_none',
                title: 'Already Read Scratch',
                state: WorkSessionState.idle,
                lastCompletedSeq: 5,
                lastReadSeq: 5,
              ),
            ];
          },
          onCreated: (_) {},
        ),
      );
      addTearDown(() async {
        work!.dispose();
        await tester.runAsync(h!.dispose);
      });

      await tester.pumpWidget(
        _wrap(
          h: h!,
          work: work!,
          child: Scaffold(
            body: SizedBox(width: 320, child: WorkDrawerPanel(embedded: true, onClose: () {})),
          ),
        ),
      );
      await _frames(tester);

      await tester.tap(find.byKey(const ValueKey('work-scratch-menu')));
      await _frames(tester);
      expect(find.byKey(const ValueKey('work-scratch-action-mark-read')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('WorkLiveStatusIndicator inline status progression', () {
    testWidgets('shows 思考中… beneath user hi prompt when running and disappears when idle', (tester) async {
      final h = await tester.runAsync(_createHarness);
      late _FakeV271Transport transport;
      final node = WorkNode(id: 'node-live', name: 'Live Box', address: 'live.example.com', packVersion: '2.7.1');
      final work = await tester.runAsync(
        () => _connectFakeNode(
          h!,
          node: node,
          configure: (t) {
            t.remoteSessions = [
              WorkSession(
                id: 'sess-live',
                nodeId: node.id,
                workspacePath: '_none',
                title: 'Hi Test',
                state: WorkSessionState.running,
              ),
            ];
            t.remoteEvents = [
              WorkEvent(
                eventId: 'ev-hi',
                nodeId: node.id,
                sessionId: 'sess-live',
                turnId: 'turn-hi',
                seq: 1,
                tsMs: 1000,
                type: 'turn.started',
                payload: const {'prompt': 'hi'},
              ),
            ];
          },
          onCreated: (t) => transport = t,
        ),
      );
      await tester.runAsync(() async {
        work!.setMode(AppWorkspaceMode.work);
        await work.openSession('sess-live');
        await Future<void>.delayed(const Duration(milliseconds: 120));
      });
      addTearDown(() async {
        work!.dispose();
        await tester.runAsync(h!.dispose);
      });

      await tester.pumpWidget(_wrap(h: h!, work: work!, child: const WorkPage()));
      await _frames(tester, 20);

      final promptFinder = find.text('hi', findRichText: true);
      final indicatorFinder = find.byKey(const ValueKey('work-live-status-indicator'));
      expect(promptFinder, findsOneWidget);
      expect(indicatorFinder, findsOneWidget);
      expect(find.descendant(of: indicatorFinder, matching: find.text('思考中…')), findsOneWidget);
      expect(tester.getTopLeft(indicatorFinder).dy, greaterThan(tester.getTopLeft(promptFinder).dy));

      // Turn completes -> indicator disappears.
      transport.emitEvent(
        WorkEvent(
          eventId: 'ev-done',
          nodeId: node.id,
          sessionId: 'sess-live',
          turnId: 'turn-hi',
          seq: 2,
          tsMs: 1200,
          type: 'turn.completed',
          payload: const {},
        ),
      );
      await tester.runAsync(() async {
        final deadline = DateTime.now().add(const Duration(seconds: 3));
        while (work.controllerForSession('sess-live')?.sessionState != WorkSessionState.idle &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        await Future<void>.delayed(const Duration(milliseconds: 40));
      });
      await _frames(tester, 24);
      expect(find.byKey(const ValueKey('work-live-status-indicator')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('transitions across reasoning line, running tool, and waiting approval labels', (tester) async {
      Widget buildIndicator({
        required WorkSessionState state,
        required List<WorkTimelineEntry> entries,
        List<WorkAgentInfo> agents = const [],
      }) => MaterialApp(
        theme: MewTheme.light(0),
        builder: (context, inner) =>
            MediaQuery(data: MediaQuery.of(context).copyWith(disableAnimations: true), child: inner!),
        home: Scaffold(
          body: WorkLiveStatusIndicator(
            key: const ValueKey('work-live-status-indicator'),
            sessionState: state,
            entries: entries,
            agents: agents,
          ),
        ),
      );

      // 1. Live reasoning line preview (markdown stripped).
      await tester.pumpWidget(
        buildIndicator(
          state: WorkSessionState.running,
          entries: const [
            UserPromptEntry(id: 'u1', seq: 1, tsMs: 1000, text: 'hi'),
            ReasoningEntry(
              id: 'r1',
              seq: 2,
              tsMs: 1010,
              text: 'First thought\n**Checking workspace files**',
              completed: false,
            ),
          ],
        ),
      );
      await _frames(tester, 4);
      expect(find.text('Checking workspace files'), findsOneWidget);

      // 2. Running tool call -> 正在执行 · Bash.
      await tester.pumpWidget(
        buildIndicator(
          state: WorkSessionState.running,
          entries: const [
            UserPromptEntry(id: 'u1', seq: 1, tsMs: 1000, text: 'hi'),
            ToolCallEntry(
              id: 't1',
              seq: 3,
              tsMs: 1020,
              call: WorkToolCall(
                callId: 'tc-1',
                kind: 'shell',
                title: 'Bash',
                status: 'running',
                seq: 3,
                startedAtMs: 1020,
              ),
            ),
          ],
        ),
      );
      await _frames(tester, 4);
      expect(find.text('正在执行 · Bash'), findsOneWidget);

      // 3. Waiting approval -> 等待审批确认….
      await tester.pumpWidget(buildIndicator(state: WorkSessionState.waitingApproval, entries: const []));
      await _frames(tester, 4);
      expect(find.text('等待审批确认…'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('项目变更 copy, empty card hiding & WorkEventReducer diff clearing', () {
    testWidgets('WorkDiffSummaryCard renders 项目变更 when non-empty and shrinks away when empty', (tester) async {
      const file = WorkDiffFile(
        path: 'lib/app.dart',
        status: 'M',
        additions: 3,
        deletions: 1,
        hunks: [
          WorkDiffHunk(id: 'h1', header: '@@ -1,1 +1,3 @@', lines: ['+ok']),
        ],
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: Scaffold(
            body: WorkDiffSummaryCard(
              entry: const DiffSummaryEntry(id: 'd1', turnId: 't1', seq: 1, tsMs: 1000, files: [file]),
              isRunning: true,
              onReviewDiff: (_, _) {},
            ),
          ),
        ),
      );
      await _frames(tester, 4);
      expect(find.text('项目变更 · 1 个文件'), findsOneWidget);

      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: Scaffold(
            body: WorkDiffSummaryCard(
              entry: const DiffSummaryEntry(id: 'd1', turnId: 't1', seq: 2, tsMs: 1010, files: [file]),
              isRunning: false,
              onReviewDiff: (_, _) {},
            ),
          ),
        ),
      );
      await _frames(tester, 12);
      expect(find.text('项目变更'), findsOneWidget);
      expect(find.text('代码变更'), findsNothing);

      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: Scaffold(
            body: WorkDiffSummaryCard(
              entry: const DiffSummaryEntry(id: 'd2', turnId: 't2', seq: 3, tsMs: 1020, files: []),
              isRunning: false,
              onReviewDiff: (_, _) {},
            ),
          ),
        ),
      );
      await _frames(tester, 4);
      expect(find.text('项目变更'), findsNothing);
      expect(find.byKey(const ValueKey('work-diff-summary-d2')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    test('WorkEventReducer clears diffs and zeros explicit counts on _replace_all and empty _auto_refreshed', () {
      const seedDiff = WorkEvent(
        eventId: 'diff-1',
        sessionId: 's1',
        seq: 1,
        tsMs: 1000,
        type: 'file.diff_updated',
        payload: {
          'files': [
            {'path': 'lib/foo.dart', 'status': 'M', 'additions': 5, 'deletions': 2},
          ],
          'files_changed': 1,
          'total_additions': 5,
          'total_deletions': 2,
        },
      );

      final clearedReplaceAll = WorkEventReducer.reduce(const [
        seedDiff,
        WorkEvent(
          eventId: 'diff-2',
          sessionId: 's1',
          seq: 2,
          tsMs: 1100,
          type: 'file.diff_updated',
          payload: {
            'files': <Map<String, dynamic>>[],
            'files_changed': 0,
            'total_additions': 0,
            'total_deletions': 0,
            '_replace_all': true,
          },
        ),
      ]);
      expect(clearedReplaceAll.diffs, isEmpty);
      expect(clearedReplaceAll.totalFilesChanged, 0);
      expect(clearedReplaceAll.totalAdditions, 0);
      expect(clearedReplaceAll.totalDeletions, 0);

      final clearedAutoRefresh = WorkEventReducer.reduce(const [
        seedDiff,
        WorkEvent(
          eventId: 'diff-3',
          sessionId: 's1',
          seq: 2,
          tsMs: 1200,
          type: 'file.diff_updated',
          payload: {'files': <Map<String, dynamic>>[], '_auto_refreshed': true},
        ),
      ]);
      expect(clearedAutoRefresh.diffs, isEmpty);
      expect(clearedAutoRefresh.totalFilesChanged, 0);
      expect(clearedAutoRefresh.totalAdditions, 0);
      expect(clearedAutoRefresh.totalDeletions, 0);
    });
  });
}
