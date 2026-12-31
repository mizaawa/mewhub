import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/data/database.dart';
import 'package:mewhub/state/app_state.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/state/tts.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/ui/work/work_drawer_panel.dart';
import 'package:mewhub/ui/work/work_page.dart';
import 'package:mewhub/work/work.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _engines = <String>['codex-appserver', 'claude-code', 'opencode'];

class _V294FakeTransport extends Fake implements WorkTransportClient {
  _V294FakeTransport({required this.node, this.onStateChanged});

  @override
  final WorkNode node;
  final void Function(WorkConnectionState state, String? error)? onStateChanged;

  bool connected = true;
  int listRemoteSessionsCalls = 0;
  List<WorkWorkspaceInfo> remoteWorkspaces = [];
  List<WorkSession> remoteSessions = [];
  List<WorkEvent> remoteEvents = [];
  Completer<void>? fetchEventsGate;
  final StreamController<WorkEvent> _eventsCtrl = StreamController<WorkEvent>.broadcast();

  void emitEvent(WorkEvent event) {
    if (event.sessionId != '_node' && event.seq > 0) {
      remoteEvents = [...remoteEvents, event];
    }
    _eventsCtrl.add(event);
  }

  @override
  bool get isConnected => connected;

  @override
  Stream<WorkEvent> get events => _eventsCtrl.stream;

  @override
  Future<void> connect() async {
    connected = true;
    onStateChanged?.call(WorkConnectionState.connected, null);
  }

  @override
  Future<void> close() async {
    connected = false;
    onStateChanged?.call(WorkConnectionState.disconnected, null);
    if (!_eventsCtrl.isClosed) {
      await _eventsCtrl.close();
    }
  }

  @override
  Future<void> sendAck(String sessionId, int seq) async {}

  @override
  Future<void> markSessionRead(String sessionId, {int? lastReadSeq}) async {}

  @override
  Future<WorkNodeCapabilities> fetchCapabilities() async => WorkNodeCapabilities(
    nodeId: node.id,
    nodeName: node.name,
    packVersion: '2.9.4',
    defaultEngineId: node.defaultEngineId,
    workspaces: remoteWorkspaces,
  );

  @override
  Future<List<WorkWorkspaceInfo>> listWorkspaces() async => List<WorkWorkspaceInfo>.from(remoteWorkspaces);

  @override
  Future<List<WorkSession>> listRemoteSessions({String? workspaceId, bool includeArchived = false}) async {
    listRemoteSessionsCalls++;
    if (workspaceId == null || workspaceId.isEmpty) {
      return List<WorkSession>.from(remoteSessions);
    }
    return remoteSessions.where((s) => s.workspacePath == workspaceId).toList();
  }

  @override
  Future<({List<WorkEvent> events, int headSeq, bool hasMore})> fetchSessionEvents(
    String sessionId, {
    int afterSeq = 0,
    int limit = 500,
  }) async {
    final gate = fetchEventsGate;
    if (gate != null) {
      await gate.future;
    }
    final matching = remoteEvents.where((e) => e.sessionId == sessionId && e.seq > afterSeq).take(limit).toList();
    final head = matching.isEmpty ? afterSeq : matching.map((e) => e.seq).reduce(math.max);
    return (events: matching, headSeq: head, hasMore: false);
  }

  @override
  Future<List<WorkQueuedMessage>> fetchSessionQueue(String sessionId) async => const [];

  @override
  Future<List<WorkSkillInfo>> listSkills({String? workspaceId}) async => const [];

  @override
  Future<void> subscribeSession(String sessionId, {int lastSeq = 0}) async {}

  @override
  Future<void> unsubscribeSession(String sessionId) async {}

  @override
  Future<WorkVaultSyncStatus> fetchSyncStatus() async => const WorkVaultSyncStatus();

  @override
  Future<List<WorkGitBranch>> gitBranches(String workspaceId) async => const [];

  @override
  Future<WorkGitStatus> gitStatus(String workspaceId) async => const WorkGitStatus(branch: 'main');

  @override
  Future<({List<WorkDiffFile> files, WorkDiffSummary summary})> gitDiffSummary(
    String workspaceId, {
    String? path,
  }) async => (summary: const WorkDiffSummary(), files: const <WorkDiffFile>[]);
}

class _V294WorkAppState extends WorkAppState {
  _V294WorkAppState({required super.store, required super.db, required super.transportFactory});

  int refreshAllCalls = 0;

  @override
  Future<void> refreshAllConnectedSessions() {
    refreshAllCalls++;
    return Zone.root.run(super.refreshAllConnectedSessions);
  }

  @override
  Future<WorkSessionController> openSession(String sessionId) {
    return Zone.root.run(() => super.openSession(sessionId));
  }

  @override
  Future<void> syncRemoteSessions(String nodeId, {bool hydrateHistory = true}) {
    return Zone.root.run(() => super.syncRemoteSessions(nodeId, hydrateHistory: hydrateHistory));
  }
}

class _V294Harness {
  _V294Harness({
    required this.tmpDir,
    required this.db,
    required this.store,
    required this.app,
    required this.work,
    required this.transport,
    required this.node,
    required this.workspace,
  });

  final Directory tmpDir;
  final AppDatabase db;
  final SettingsStore store;
  final AppState app;
  final _V294WorkAppState work;
  final _V294FakeTransport transport;
  final WorkNode node;
  final WorkWorkspaceInfo workspace;

  Future<void> dispose() async {
    work.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 120));
    await db.close();
    for (var attempt = 0; attempt < 10; attempt++) {
      try {
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
        break;
      } on FileSystemException {
        if (attempt == 9) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  }
}

void _setViewport(WidgetTester tester, {required bool isDesktop}) {
  tester.view.physicalSize = isDesktop ? const Size(1280, 820) : const Size(412, 915);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _ensureFolderExpanded(WidgetTester tester, String folderId, String sessionId) async {
  final sessionFinder = find.byKey(ValueKey('work-session-$sessionId'));
  if (sessionFinder.evaluate().isEmpty) {
    final folderFinder = find.byKey(ValueKey('work-folder-$folderId'));
    if (folderFinder.evaluate().isNotEmpty) {
      await tester.tap(folderFinder.first);
      await _frames(tester, 12);
    }
  }
}

Future<_V294Harness> _createConnectedHarness({
  required String engineId,
  required List<WorkSession> initialSessions,
  required List<WorkEvent> initialEvents,
  String workspaceId = 'ws-proj',
  String workspaceName = 'mewhub-proj',
}) async {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  FlutterSecureStorage.setMockInitialValues({});
  final tmpDir = await Directory.systemTemp.createTemp('mewhub_v294_${engineId}_');
  AppPaths.support = tmpDir;
  AppPaths.cache = tmpDir;
  await AppPaths.files.create(recursive: true);
  final db = await AppDatabase.open(p.join(tmpDir.path, 'v294.db'));
  final store = await SettingsStore.load();
  store.update((s) => s.copyWith(language: AppLang.zh, onboarded: true));
  await store.flush();
  I18n.apply(AppLang.zh);
  final app = AppState(store: store, db: db);
  await app.init();

  final node = WorkNode(
    id: 'node-$engineId',
    name: 'Cloud PC ($engineId)',
    address: '$engineId.example.com',
    defaultEngineId: engineId,
    agentKind: engineId == 'claude-code' ? 'claude' : (engineId == 'opencode' ? 'opencode' : 'codex'),
  );
  final workspace = WorkWorkspaceInfo(id: workspaceId, name: workspaceName, path: '/srv/$workspaceName');

  late _V294FakeTransport createdTransport;
  final work = _V294WorkAppState(
    store: store,
    db: db,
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
          createdTransport = _V294FakeTransport(node: node, onStateChanged: onConnectionStateChanged)
            ..remoteWorkspaces = [workspace]
            ..remoteSessions = List<WorkSession>.from(initialSessions)
            ..remoteEvents = List<WorkEvent>.from(initialEvents);
          return createdTransport;
        },
  );
  await work.init(autoConnect: false);
  await work.saveNode(
    node,
    secrets: const WorkNodeSecrets(
      accessSecret: 'secret',
      deviceId: 'dev-v294',
      deviceEd25519PrivB64: 'priv-key',
      accessToken: 'tok-v294',
    ),
  );
  work.selectNode(node.id);
  await work.connectNode(node.id);
  await work.refreshActiveWorkspaces();
  await work.refreshAllConnectedSessions();
  work.setMode(AppWorkspaceMode.work);
  return _V294Harness(
    tmpDir: tmpDir,
    db: db,
    store: store,
    app: app,
    work: work,
    transport: createdTransport,
    node: node,
    workspace: workspace,
  );
}

Widget _wrap({required _V294Harness h, required Widget child}) {
  return MultiProvider(
    providers: [
      ChangeNotifierProvider<SettingsStore>.value(value: h.store),
      ChangeNotifierProvider<AppState>.value(value: h.app),
      ChangeNotifierProvider<WorkAppState>.value(value: h.work),
      ChangeNotifierProvider(create: (_) => TtsService()),
    ],
    child: MaterialApp(
      theme: MewTheme.light(0),
      builder: (ctx, c) => MediaQuery(data: MediaQuery.of(ctx).copyWith(disableAnimations: true), child: c!),
      routes: {
        '/work/pair': (_) => const Scaffold(body: Center(child: Text('PAIR_ROUTE'))),
        '/work/nodes': (_) => const Scaffold(body: Center(child: Text('NODES_ROUTE'))),
      },
      home: child,
    ),
  );
}

Future<void> _frames(WidgetTester tester, [int count = 16]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
}

List<WorkEvent> _buildLongMultiTurnEvents({
  required String sessionId,
  required int turnCount,
  bool activeLastTurn = false,
  bool waitingApprovalLastTurn = false,
  int startSeq = 1,
  int startTurn = 1,
}) {
  final events = <WorkEvent>[];
  var seq = startSeq;
  var ts = 10000 + (startTurn - 1) * 1000;
  for (var t = 1; t <= turnCount; t++) {
    final turnNum = startTurn + t - 1;
    final turnId = 'turn-$turnNum';
    events.add(
      WorkEvent(
        eventId: '$sessionId-ev-$seq',
        sessionId: sessionId,
        turnId: turnId,
        seq: seq++,
        tsMs: ts,
        type: 'turn.started',
        payload: {'prompt': 'User turn #$turnNum request with details'},
      ),
    );
    ts += 100;
    final isLast = t == turnCount;
    final text = 'Assistant turn #$turnNum reply paragraph.\n\n' * 6 + 'END_MARKER_TURN_$turnNum';
    if (isLast && waitingApprovalLastTurn) {
      events.add(
        WorkEvent(
          eventId: '$sessionId-ev-$seq',
          sessionId: sessionId,
          turnId: turnId,
          seq: seq++,
          tsMs: ts,
          type: 'message.delta',
          payload: {
            'item_id': 'msg-$turnNum',
            'delta': 'Streaming partial response #$turnNum\nWAITING_MARKER_$turnNum',
          },
        ),
      );
      ts += 50;
      events.add(
        WorkEvent(
          eventId: '$sessionId-ev-$seq',
          sessionId: sessionId,
          turnId: turnId,
          seq: seq++,
          tsMs: ts,
          type: 'approval.requested',
          payload: {
            'approval_id': 'ap-$sessionId-$turnNum',
            'kind': 'command',
            'title': 'Run approval check',
            'command': 'echo approve',
          },
        ),
      );
      continue;
    }
    if (isLast && activeLastTurn) {
      events.add(
        WorkEvent(
          eventId: '$sessionId-ev-$seq',
          sessionId: sessionId,
          turnId: turnId,
          seq: seq++,
          tsMs: ts,
          type: 'message.delta',
          payload: {'item_id': 'msg-$turnNum', 'delta': 'Streaming partial response #$turnNum\nLIVE_MARKER_$turnNum'},
        ),
      );
      continue;
    }
    events.add(
      WorkEvent(
        eventId: '$sessionId-ev-$seq',
        sessionId: sessionId,
        turnId: turnId,
        seq: seq++,
        tsMs: ts,
        type: 'message.completed',
        payload: {'item_id': 'msg-$turnNum', 'text': text},
      ),
    );
    ts += 100;
    events.add(
      WorkEvent(
        eventId: '$sessionId-ev-$seq',
        sessionId: sessionId,
        turnId: turnId,
        seq: seq++,
        tsMs: ts,
        type: 'turn.completed',
        payload: const {},
      ),
    );
    ts += 100;
  }
  return events;
}

Finder _timelineScrollableFinder(String sessionId) =>
    find.descendant(of: find.byKey(ValueKey('work-timeline-$sessionId')), matching: find.byType(Scrollable)).first;

ScrollPosition _timelinePosition(WidgetTester tester, String sessionId) {
  final finder = find.byKey(ValueKey('work-timeline-$sessionId'));
  final csv = tester.widget<CustomScrollView>(finder);
  final controller = csv.controller;
  expect(controller, isNotNull);
  expect(controller!.hasClients, isTrue);
  return controller.position;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(WorkDrawerPanel.resetPersistedStateForTest);

  group('v2.9.4 sidebar task status sync', () {
    for (final engineId in _engines) {
      for (final isDesktop in const [false, true]) {
        final layoutLabel = isDesktop ? 'desktop embedded sidebar' : 'mobile drawer';

        testWidgets(
          '$engineId ($layoutLabel): foreground completion with missing agent.completed clears running badges',
          (tester) async {
            _setViewport(tester, isDesktop: isDesktop);

            final sessId = 'fg-$engineId-${isDesktop ? "d" : "m"}';
            final subRole = engineId == 'opencode' ? 'task' : (engineId == 'claude-code' ? 'Task' : 'UltraCode');
            final baseSession = WorkSession(
              id: sessId,
              nodeId: 'node-$engineId',
              workspacePath: 'ws-proj',
              workspaceName: 'mewhub-proj',
              title: 'Foreground Task $engineId',
              engineId: engineId,
              state: WorkSessionState.running,
              activeAgentCount: 1,
              hasHistory: true,
              lastAckedSeq: 2,
            );
            final initialEvents = [
              WorkEvent(
                eventId: '$sessId-1',
                sessionId: sessId,
                turnId: 't1',
                seq: 1,
                tsMs: 1000,
                type: 'turn.started',
                payload: const {'prompt': 'Run subagent work'},
              ),
              WorkEvent(
                eventId: '$sessId-2',
                sessionId: sessId,
                turnId: 't1',
                seq: 2,
                tsMs: 1050,
                type: 'agent.spawned',
                payload: {'agent_id': 'ag-1', 'name': subRole, 'role': subRole, 'status': 'running'},
              ),
            ];

            final h = await tester.runAsync(
              () => _createConnectedHarness(
                engineId: engineId,
                initialSessions: [baseSession],
                initialEvents: initialEvents,
              ),
            );
            addTearDown(() => tester.runAsync(h!.dispose));
            await tester.runAsync(() => h!.work.openSession(sessId));

            await tester.pumpWidget(
              _wrap(
                h: h!,
                child: isDesktop ? const WorkPage() : Scaffold(body: WorkDrawerPanel(embedded: false, onClose: () {})),
              ),
            );
            await _frames(tester, 20);
            await _ensureFolderExpanded(tester, 'ws-proj', sessId);

            expect(find.byKey(const ValueKey('work-folder-running-ws-proj')), findsOneWidget);
            expect(
              find.descendant(of: find.byKey(ValueKey('work-session-$sessId')), matching: find.text('运行中')),
              findsOneWidget,
            );

            // Complete the turn WITHOUT emitting agent.completed.
            await tester.runAsync(() async {
              final ctrl = h.work.controllerForSession(sessId)!;
              await ctrl.applyBatchEvents([
                WorkEvent(
                  eventId: '$sessId-3',
                  sessionId: sessId,
                  turnId: 't1',
                  seq: 3,
                  tsMs: 1500,
                  type: 'turn.completed',
                  payload: const {},
                ),
              ]);
            });
            await _frames(tester, 16);

            final ctrl = h.work.controllerForSession(sessId)!;
            expect(ctrl.sessionState, WorkSessionState.idle);
            expect(ctrl.activeAgentCount, 0);
            expect(find.byKey(const ValueKey('work-folder-running-ws-proj')), findsNothing);
            expect(
              find.descendant(of: find.byKey(ValueKey('work-session-$sessId')), matching: find.text('运行中')),
              findsNothing,
            );
            // Foreground work mode auto-marks active session read; excludeActiveForeground reports unread.
            expect(h.work.isSessionUnread(ctrl.session, excludeActiveForeground: false), isTrue);

            // When no longer foreground-active (e.g. switched to chat mode), the drawer shows the unread badge.
            if (isDesktop) {
              // WorkPage's ChatDrawer switches to chat history in chat mode (triggering SidebarTodayUsage DB query),
              // so mount WorkDrawerPanel(embedded: true) directly before switching modes to verify the embedded badge.
              await tester.pumpWidget(
                _wrap(
                  h: h,
                  child: Scaffold(
                    body: SizedBox(width: 320, child: WorkDrawerPanel(embedded: true, onClose: () {})),
                  ),
                ),
              );
              await _frames(tester, 12);
            }
            h.work.setMode(AppWorkspaceMode.chat);
            await _frames(tester, 12);
            if (isDesktop) {
              await _ensureFolderExpanded(tester, 'ws-proj', sessId);
            }
            expect(h.work.isSessionUnread(ctrl.session), isTrue);
            expect(find.byKey(ValueKey('work-session-unread-$sessId')), findsOneWidget);
            expect(tester.takeException(), isNull);
          },
        );

        testWidgets(
          '$engineId ($layoutLabel): background completion via session.updated and syncRemoteSessions before hydration finishes',
          (tester) async {
            _setViewport(tester, isDesktop: isDesktop);

            final sessAId = 'bg-a-$engineId-${isDesktop ? "d" : "m"}';
            final sessBId = 'bg-b-$engineId-${isDesktop ? "d" : "m"}';
            final sessA = WorkSession(
              id: sessAId,
              nodeId: 'node-$engineId',
              workspacePath: 'ws-proj',
              workspaceName: 'mewhub-proj',
              title: 'Background Task A',
              engineId: engineId,
              state: WorkSessionState.running,
              activeAgentCount: 1,
              hasHistory: true,
              lastAckedSeq: 2,
            );
            final sessB = WorkSession(
              id: sessBId,
              nodeId: 'node-$engineId',
              workspacePath: 'ws-proj',
              workspaceName: 'mewhub-proj',
              title: 'Foreground Task B',
              engineId: engineId,
              state: WorkSessionState.idle,
              hasHistory: true,
              lastAckedSeq: 1,
            );
            final initialEvents = [
              WorkEvent(
                eventId: '$sessAId-1',
                sessionId: sessAId,
                turnId: 't1',
                seq: 1,
                tsMs: 1000,
                type: 'turn.started',
                payload: const {'prompt': 'Long background run'},
              ),
              WorkEvent(
                eventId: '$sessAId-2',
                sessionId: sessAId,
                turnId: 't1',
                seq: 2,
                tsMs: 1100,
                type: 'agent.spawned',
                payload: const {'agent_id': 'ag-bg', 'name': 'helper', 'role': 'Task', 'status': 'running'},
              ),
              WorkEvent(
                eventId: '$sessBId-1',
                sessionId: sessBId,
                turnId: 'tb1',
                seq: 1,
                tsMs: 1200,
                type: 'message.completed',
                payload: const {'text': 'Session B active'},
              ),
            ];

            final h = await tester.runAsync(
              () => _createConnectedHarness(
                engineId: engineId,
                initialSessions: [sessA, sessB],
                initialEvents: initialEvents,
              ),
            );
            addTearDown(() => tester.runAsync(h!.dispose));

            // Load Session A controller with local running events, then switch user to Session B.
            await tester.runAsync(() async {
              await h!.work.openSession(sessAId);
              await h.work.openSession(sessBId);
              await Future<void>.delayed(const Duration(milliseconds: 50));
            });
            // Gate fetchSessionEvents so hydration CANNOT finish yet.
            final gate = Completer<void>();
            addTearDown(() {
              if (!gate.isCompleted) gate.complete();
            });
            h!.transport.fetchEventsGate = gate;

            // Remote reports Session A finished via session.updated broadcast event.
            final completedA = sessA.copyWith(
              state: WorkSessionState.idle,
              activeAgentCount: 0,
              lastAckedSeq: 5,
              lastCompletedSeq: 5,
              lastCompletedAtMs: 5000,
              updatedAt: DateTime.fromMillisecondsSinceEpoch(5000),
            );
            h.transport.remoteSessions = [completedA, sessB];
            await tester.runAsync(() async {
              h.transport.emitEvent(
                WorkEvent(
                  eventId: 'node-upd-1',
                  sessionId: '_node',
                  seq: 1,
                  tsMs: 5000,
                  type: 'session.updated',
                  payload: {'session': completedA.toJson()},
                ),
              );
              await Future<void>.delayed(const Duration(milliseconds: 60));
            });

            await tester.pumpWidget(
              _wrap(
                h: h,
                child: isDesktop ? const WorkPage() : Scaffold(body: WorkDrawerPanel(embedded: false, onClose: () {})),
              ),
            );
            await _frames(tester, 20);
            await _ensureFolderExpanded(tester, 'ws-proj', sessAId);

            expect(find.byKey(const ValueKey('work-folder-running-ws-proj')), findsNothing);
            expect(
              find.descendant(of: find.byKey(ValueKey('work-session-$sessAId')), matching: find.text('运行中')),
              findsNothing,
            );
            expect(find.byKey(ValueKey('work-session-unread-$sessAId')), findsOneWidget);

            // Also verify syncRemoteSessions path works before hydration completes.
            final completedA2 = completedA.copyWith(
              lastAckedSeq: 8,
              lastCompletedSeq: 8,
              lastCompletedAtMs: 8000,
              updatedAt: DateTime.fromMillisecondsSinceEpoch(8000),
            );
            h.transport.remoteSessions = [completedA2, sessB];
            final gate2 = Completer<void>();
            addTearDown(() {
              if (!gate2.isCompleted) gate2.complete();
            });
            h.transport.fetchEventsGate = gate2;
            await tester.runAsync(() async {
              gate.complete();
              await Future<void>.delayed(const Duration(milliseconds: 50));
            });
            await tester.runAsync(() async {
              final syncFuture = h.work.syncRemoteSessions(h.node.id);
              await Future<void>.delayed(const Duration(milliseconds: 50));
              expect(h.work.isSessionRunning(completedA2), isFalse);
              h.transport.fetchEventsGate = null;
              gate2.complete();
              for (var i = 0; i < 40; i++) {
                final done = await syncFuture
                    .then((_) => true)
                    .timeout(const Duration(milliseconds: 50), onTimeout: () => false);
                if (done) break;
              }
            });
            await _frames(tester, 12);

            expect(find.byKey(const ValueKey('work-folder-running-ws-proj')), findsNothing);
            expect(find.byKey(ValueKey('work-session-unread-$sessAId')), findsOneWidget);
            expect(tester.takeException(), isNull);
          },
        );
      }
    }

    testWidgets('mobile WorkPage opening drawer calls refreshAllConnectedSessions()', (tester) async {
      _setViewport(tester, isDesktop: false);

      final sess = WorkSession(
        id: 'mob-refresh-1',
        nodeId: 'node-codex-appserver',
        workspacePath: 'ws-proj',
        workspaceName: 'mewhub-proj',
        title: 'Mobile Refresh',
        engineId: 'codex-appserver',
        state: WorkSessionState.idle,
        hasHistory: true,
        lastAckedSeq: 1,
      );
      final h = await tester.runAsync(
        () => _createConnectedHarness(
          engineId: 'codex-appserver',
          initialSessions: [sess],
          initialEvents: _buildLongMultiTurnEvents(sessionId: sess.id, turnCount: 1),
        ),
      );
      addTearDown(() => tester.runAsync(h!.dispose));
      await tester.runAsync(() => h!.work.openSession(sess.id));

      await tester.pumpWidget(_wrap(h: h!, child: const WorkPage()));
      await _frames(tester, 16);

      final beforeCalls = h.work.refreshAllCalls;
      final beforeList = h.transport.listRemoteSessionsCalls;
      tester.state<ScaffoldState>(find.byType(Scaffold).first).openDrawer();
      await _frames(tester, 20);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await _frames(tester, 8);
      expect(h.work.refreshAllCalls, greaterThan(beforeCalls));
      expect(h.transport.listRemoteSessionsCalls, greaterThan(beforeList));

      Navigator.of(tester.element(find.byType(WorkDrawerPanel))).pop();
      await _frames(tester, 20);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));

      final beforeSecondCalls = h.work.refreshAllCalls;
      final beforeSecondList = h.transport.listRemoteSessionsCalls;
      tester.state<ScaffoldState>(find.byType(Scaffold).first).openDrawer();
      await _frames(tester, 20);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await _frames(tester, 8);
      expect(h.work.refreshAllCalls, greaterThan(beforeSecondCalls));
      expect(h.transport.listRemoteSessionsCalls, greaterThan(beforeSecondList));
      expect(tester.takeException(), isNull);
    });
  });

  group('v2.9.4 timeline auto-scroll to bottom', () {
    for (final engineId in _engines) {
      for (final isDesktop in const [false, true]) {
        final layoutLabel = isDesktop ? 'desktop' : 'mobile';

        testWidgets('$engineId ($layoutLabel): opening completed (idle) conversation pins to maxScrollExtent', (
          tester,
        ) async {
          _setViewport(tester, isDesktop: isDesktop);

          final sessId = 'idle-scroll-$engineId-${isDesktop ? "d" : "m"}';
          final events = _buildLongMultiTurnEvents(sessionId: sessId, turnCount: 8);
          final session = WorkSession(
            id: sessId,
            nodeId: 'node-$engineId',
            workspacePath: 'ws-proj',
            workspaceName: 'mewhub-proj',
            title: 'Long Idle $engineId',
            engineId: engineId,
            state: WorkSessionState.idle,
            hasHistory: true,
            lastAckedSeq: events.last.seq,
          );
          final h = await tester.runAsync(
            () => _createConnectedHarness(engineId: engineId, initialSessions: [session], initialEvents: events),
          );
          addTearDown(() => tester.runAsync(h!.dispose));
          await tester.runAsync(() => h!.work.openSession(sessId));

          await tester.pumpWidget(_wrap(h: h!, child: const WorkPage()));
          await _frames(tester, 24);

          final pos = _timelinePosition(tester, sessId);
          expect(pos.maxScrollExtent, greaterThan(200));
          expect(pos.extentAfter, lessThan(1.0));
          expect(find.textContaining('END_MARKER_TURN_8'), findsOneWidget);
          expect(tester.takeException(), isNull);
        });

        testWidgets(
          '$engineId ($layoutLabel): opening running and waitingApproval conversations pins and follows streaming deltas',
          (tester) async {
            _setViewport(tester, isDesktop: isDesktop);

            for (final mode in const ['running', 'waitingApproval']) {
              final sessId = '$mode-scroll-$engineId-${isDesktop ? "d" : "m"}';
              final waiting = mode == 'waitingApproval';
              final events = _buildLongMultiTurnEvents(
                sessionId: sessId,
                turnCount: 8,
                activeLastTurn: !waiting,
                waitingApprovalLastTurn: waiting,
              );
              final session = WorkSession(
                id: sessId,
                nodeId: 'node-$engineId',
                workspacePath: 'ws-proj',
                workspaceName: 'mewhub-proj',
                title: 'Active $mode $engineId',
                engineId: engineId,
                state: waiting ? WorkSessionState.waitingApproval : WorkSessionState.running,
                hasHistory: true,
                lastAckedSeq: events.last.seq,
              );
              final h = await tester.runAsync(
                () => _createConnectedHarness(engineId: engineId, initialSessions: [session], initialEvents: events),
              );
              await tester.runAsync(() => h!.work.openSession(sessId));

              await tester.pumpWidget(_wrap(h: h!, child: const WorkPage()));
              await _frames(tester, 24);

              final pos = _timelinePosition(tester, sessId);
              expect(pos.maxScrollExtent, greaterThan(200));
              expect(pos.extentAfter, lessThan(1.0));
              expect(find.byKey(const ValueKey('work-live-status-indicator')), findsOneWidget);
              expect(
                find.descendant(
                  of: find.byKey(ValueKey('work-timeline-$sessId')),
                  matching: find.textContaining(waiting ? 'WAITING_MARKER_8' : 'LIVE_MARKER_8'),
                ),
                findsAtLeastNWidgets(1),
              );

              // Append streaming delta and confirm auto-follow stays pinned at bottom.
              final nextSeq = events.last.seq + 1;
              await tester.runAsync(() async {
                final ctrl = h.work.controllerForSession(sessId)!;
                await ctrl.applyBatchEvents([
                  WorkEvent(
                    eventId: '$sessId-delta-$nextSeq',
                    sessionId: sessId,
                    turnId: 'turn-8',
                    seq: nextSeq,
                    tsMs: 20000,
                    type: 'message.delta',
                    payload: {
                      'item_id': 'msg-8',
                      'delta': '\n\nMore streamed output line.\n' * 12 + 'STREAM_TAIL_$nextSeq',
                    },
                  ),
                ]);
              });
              await _frames(tester, 24);

              final afterPos = _timelinePosition(tester, sessId);
              expect(afterPos.extentAfter, lessThan(1.0));
              expect(
                find.descendant(
                  of: find.byKey(ValueKey('work-timeline-$sessId')),
                  matching: find.textContaining('STREAM_TAIL_$nextSeq'),
                ),
                findsAtLeastNWidgets(1),
              );
              expect(tester.takeException(), isNull);

              await tester.pumpWidget(const SizedBox.shrink());
              await _frames(tester, 4);
              await tester.runAsync(h.dispose);
            }
          },
        );
      }
    }

    testWidgets('async hydrateFromRemote() converges scroll to bottom for empty-SQLite and cached-append cases', (
      tester,
    ) async {
      _setViewport(tester, isDesktop: false);

      // Case 1: Empty SQLite (showHydrating: true -> false).
      const emptySessId = 'hyd-empty-sess';
      final emptyEvents = _buildLongMultiTurnEvents(sessionId: emptySessId, turnCount: 8);
      final emptySession = WorkSession(
        id: emptySessId,
        nodeId: 'node-codex-appserver',
        workspacePath: 'ws-proj',
        workspaceName: 'mewhub-proj',
        title: 'Hydrate Empty',
        engineId: 'codex-appserver',
        state: WorkSessionState.idle,
        hasHistory: true,
        lastAckedSeq: emptyEvents.last.seq,
      );
      final h1 = await tester.runAsync(
        () => _createConnectedHarness(
          engineId: 'codex-appserver',
          initialSessions: [emptySession],
          initialEvents: const [],
        ),
      );
      final gate1 = Completer<void>();
      h1!.transport.fetchEventsGate = gate1;
      h1.transport.remoteEvents = emptyEvents;

      await tester.runAsync(() async {
        await h1.work.openSession(emptySessId);
      });
      await tester.pumpWidget(_wrap(h: h1, child: const WorkPage()));
      await _frames(tester, 8);
      expect(h1.work.controllerForSession(emptySessId)!.isHydrating, isTrue);

      h1.transport.fetchEventsGate = null;
      gate1.complete();
      await tester.runAsync(() async {
        final ctrl = h1.work.controllerForSession(emptySessId)!;
        for (var i = 0; i < 40; i++) {
          if (!ctrl.isHydrating && ctrl.entries.isNotEmpty) break;
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        expect(ctrl.isHydrating, isFalse);
        expect(ctrl.entries, isNotEmpty);
      });
      await _frames(tester, 28);

      final pos1 = _timelinePosition(tester, emptySessId);
      expect(pos1.maxScrollExtent, greaterThan(200));
      expect(pos1.extentAfter, lessThan(1.0));
      expect(find.textContaining('END_MARKER_TURN_8'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await _frames(tester, 4);
      await tester.runAsync(h1.dispose);

      // Case 2: Cached local turns + newer remote turns appended during async hydrateFromRemote().
      const appendSessId = 'hyd-append-sess';
      final cachedEvents = _buildLongMultiTurnEvents(sessionId: appendSessId, turnCount: 4);
      final newerEvents = _buildLongMultiTurnEvents(
        sessionId: appendSessId,
        turnCount: 4,
        startSeq: cachedEvents.last.seq + 1,
        startTurn: 5,
      );
      final appendSession = WorkSession(
        id: appendSessId,
        nodeId: 'node-claude-code',
        workspacePath: 'ws-proj',
        workspaceName: 'mewhub-proj',
        title: 'Hydrate Append',
        engineId: 'claude-code',
        state: WorkSessionState.idle,
        hasHistory: true,
        lastAckedSeq: cachedEvents.last.seq,
      );
      final h2 = await tester.runAsync(
        () => _createConnectedHarness(
          engineId: 'claude-code',
          initialSessions: [appendSession],
          initialEvents: cachedEvents,
        ),
      );
      await tester.runAsync(() async {
        await h2!.work.openSession(appendSessId);
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      final gate2 = Completer<void>();
      addTearDown(() {
        if (!gate2.isCompleted) gate2.complete();
      });
      h2!.transport.fetchEventsGate = gate2;
      h2.transport.remoteEvents = [...cachedEvents, ...newerEvents];
      final hydrateFuture = Zone.root.run(() => h2.work.controllerForSession(appendSessId)!.hydrateFromRemote());

      await tester.pumpWidget(_wrap(h: h2, child: const WorkPage()));
      await _frames(tester, 16);
      final beforeHydrateMax = _timelinePosition(tester, appendSessId).maxScrollExtent;

      h2.transport.fetchEventsGate = null;
      gate2.complete();
      await tester.runAsync(() async {
        await hydrateFuture.timeout(const Duration(seconds: 5));
      });
      await _frames(tester, 28);

      final pos2 = _timelinePosition(tester, appendSessId);
      expect(pos2.maxScrollExtent, greaterThan(beforeHydrateMax));
      expect(pos2.extentAfter, lessThan(1.0));
      expect(find.textContaining('END_MARKER_TURN_8'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await _frames(tester, 4);
      await tester.runAsync(h2.dispose);
    });

    testWidgets('re-tapping selected task in WorkDrawerPanel snaps timeline back to maxScrollExtent', (tester) async {
      _setViewport(tester, isDesktop: true);

      const sessId = 'retap-opencode';
      final events = _buildLongMultiTurnEvents(sessionId: sessId, turnCount: 8);
      final session = WorkSession(
        id: sessId,
        nodeId: 'node-opencode',
        workspacePath: 'ws-proj',
        workspaceName: 'mewhub-proj',
        title: 'Retap Task',
        engineId: 'opencode',
        state: WorkSessionState.idle,
        hasHistory: true,
        lastAckedSeq: events.last.seq,
      );
      final h = await tester.runAsync(
        () => _createConnectedHarness(engineId: 'opencode', initialSessions: [session], initialEvents: events),
      );
      addTearDown(() => tester.runAsync(h!.dispose));
      await tester.runAsync(() => h!.work.openSession(sessId));

      await tester.pumpWidget(_wrap(h: h!, child: const WorkPage()));
      await _frames(tester, 24);
      await _ensureFolderExpanded(tester, 'ws-proj', sessId);

      expect(_timelinePosition(tester, sessId).extentAfter, lessThan(1.0));

      // Scroll up manually into history.
      await tester.drag(_timelineScrollableFinder(sessId), const Offset(0, 500));
      await _frames(tester, 16);
      expect(_timelinePosition(tester, sessId).extentAfter, greaterThan(150));

      // Re-tap the already-selected session in the embedded desktop sidebar.
      final revBefore = h.work.sessionOpenRevision;
      await tester.tap(find.byKey(const ValueKey('work-session-$sessId')));
      await tester.runAsync(() async {
        for (var i = 0; i < 40; i++) {
          if (h.work.sessionOpenRevision > revBefore) break;
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        await Future<void>.delayed(const Duration(milliseconds: 40));
      });
      await _frames(tester, 24);

      expect(_timelinePosition(tester, sessId).extentAfter, lessThan(1.0));
      expect(find.textContaining('END_MARKER_TURN_8'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('manual upward drag cancels auto-pinning so history reading is not interrupted', (tester) async {
      _setViewport(tester, isDesktop: false);

      const sessId = 'drag-cancel-codex';
      final events = _buildLongMultiTurnEvents(sessionId: sessId, turnCount: 8, activeLastTurn: true);
      final session = WorkSession(
        id: sessId,
        nodeId: 'node-codex-appserver',
        workspacePath: 'ws-proj',
        workspaceName: 'mewhub-proj',
        title: 'Drag Cancel',
        engineId: 'codex-appserver',
        state: WorkSessionState.running,
        hasHistory: true,
        lastAckedSeq: events.last.seq,
      );
      final h = await tester.runAsync(
        () => _createConnectedHarness(engineId: 'codex-appserver', initialSessions: [session], initialEvents: events),
      );
      addTearDown(() => tester.runAsync(h!.dispose));
      await tester.runAsync(() => h!.work.openSession(sessId));

      await tester.pumpWidget(_wrap(h: h!, child: const WorkPage()));
      await _frames(tester, 24);

      expect(_timelinePosition(tester, sessId).extentAfter, lessThan(1.0));

      // User manually drags downward (scrolling up into history, ScrollDirection.forward).
      await tester.drag(_timelineScrollableFinder(sessId), const Offset(0, 600));
      await _frames(tester, 12);
      final pinnedOffset = _timelinePosition(tester, sessId).pixels;
      expect(_timelinePosition(tester, sessId).extentAfter, greaterThan(200));

      // Incoming streaming delta must NOT yank the user back to the bottom.
      final nextSeq = events.last.seq + 1;
      await tester.runAsync(() async {
        final ctrl = h.work.controllerForSession(sessId)!;
        await ctrl.applyBatchEvents([
          WorkEvent(
            eventId: '$sessId-delta-$nextSeq',
            sessionId: sessId,
            turnId: 'turn-8',
            seq: nextSeq,
            tsMs: 25000,
            type: 'message.delta',
            payload: {'item_id': 'msg-8', 'delta': '\n\nMore output while reading history.\n' * 8},
          ),
        ]);
      });
      await _frames(tester, 20);

      final afterDeltaPos = _timelinePosition(tester, sessId);
      expect((afterDeltaPos.pixels - pinnedOffset).abs(), lessThan(40));
      expect(afterDeltaPos.extentAfter, greaterThan(200));
      expect(tester.takeException(), isNull);
    });
  });
}
