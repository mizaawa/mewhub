import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/ai/provider_config.dart';
import 'package:mewhub/ai/providers/openai_common.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/core/net.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/data/database.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/state/tts.dart';
import 'package:mewhub/ui/settings/provider_detail_page.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/ui/widgets/common.dart';
import 'package:mewhub/ui/work/work_drawer_panel.dart';
import 'package:mewhub/ui/work/work_header.dart';
import 'package:mewhub/work/work.dart';
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _LoopbackHttpOverrides extends HttpOverrides {}

class _V291FakeTransport extends Fake implements WorkTransportClient {
  _V291FakeTransport({required this.node, this.onStateChanged});

  @override
  final WorkNode node;
  final void Function(WorkConnectionState state, String? error)? onStateChanged;

  bool connected = true;
  List<WorkWorkspaceInfo> remoteWorkspaces = [];
  List<WorkSession> remoteSessions = [];
  List<WorkEvent> remoteEvents = [];
  final List<({String sessionId, String? workspaceId, String? title})> updateSessionCalls = [];
  final List<String> createSessionWorkspaces = [];
  final List<({String method, Map<String, dynamic> params})> rpcCalls = [];
  final Map<String, int> _subs = {};
  final StreamController<WorkEvent> _eventsCtrl = StreamController<WorkEvent>.broadcast();
  int _createdSeq = 0;

  void emitEvent(WorkEvent event) {
    remoteEvents = [...remoteEvents, event];
    _eventsCtrl.add(event);
  }

  @override
  bool get isConnected => connected;

  @override
  Stream<WorkEvent> get events => _eventsCtrl.stream;

  @override
  int? subscribedSeq(String sessionId) => _subs[sessionId];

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
  Future<WorkNodeCapabilities> fetchCapabilities() async =>
      WorkNodeCapabilities(nodeId: node.id, nodeName: node.name, packVersion: '2.9.4', workspaces: remoteWorkspaces);

  @override
  Future<List<WorkWorkspaceInfo>> listWorkspaces() async => List<WorkWorkspaceInfo>.from(remoteWorkspaces);

  @override
  Future<List<WorkSession>> listRemoteSessions({bool includeArchived = false}) async =>
      List<WorkSession>.from(remoteSessions);

  @override
  Future<WorkSession?> updateRemoteSession(
    String sessionId, {
    String? title,
    String? modelRef,
    WorkApprovalPolicy? approvalPolicy,
    WorkReasoningEffort? reasoningEffort,
    WorkExecutionTier? executionTier,
    bool? pinned,
    String? workspaceId,
    String? gitBranch,
  }) async {
    updateSessionCalls.add((sessionId: sessionId, workspaceId: workspaceId, title: title));
    WorkSession? updated;
    remoteSessions = [
      for (final s in remoteSessions)
        if (s.id == sessionId)
          updated = s.copyWith(
            title: title ?? s.title,
            titleSource: title != null && !WorkSession.isPlaceholderTitle(title) ? 'user' : s.titleSource,
            modelRef: modelRef ?? s.modelRef,
            approvalPolicy: approvalPolicy ?? s.approvalPolicy,
            reasoningEffort: reasoningEffort ?? s.reasoningEffort,
            executionTier: executionTier ?? s.executionTier,
            pinned: pinned ?? s.pinned,
            workspacePath: workspaceId ?? s.workspacePath,
            workspaceName: workspaceId == '_none'
                ? ''
                : (workspaceId != null
                      ? (remoteWorkspaces.where((w) => w.id == workspaceId).firstOrNull?.name ?? workspaceId)
                      : s.workspaceName),
            gitBranch: workspaceId == '_none' ? '' : (gitBranch ?? s.gitBranch),
          )
        else
          s,
    ];
    return updated;
  }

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
    createSessionWorkspaces.add(workspaceId);
    _createdSeq++;
    final ws = remoteWorkspaces.where((w) => w.id == workspaceId || w.path == workspaceId).firstOrNull;
    final defaultTitle = (title != null && title.trim().isNotEmpty)
        ? title.trim()
        : (workspaceId == '_none' ? 'Scratch session' : 'Work session in ${ws?.name ?? workspaceId}');
    final created = WorkSession(
      id: 'created-$_createdSeq',
      nodeId: node.id,
      workspacePath: workspaceId,
      workspaceName: workspaceId == '_none' ? '' : (ws?.name ?? workspaceId),
      title: defaultTitle,
      modelRef: modelRef ?? '',
      approvalPolicy: approvalPolicy ?? WorkApprovalPolicy.ask,
      reasoningEffort: reasoningEffort ?? WorkReasoningEffort.high,
      executionTier: executionTier ?? WorkExecutionTier.standard,
      pinned: pinned ?? false,
      engineId: engineId ?? node.codingEngine.id,
      gitBranch: workspaceId == '_none' ? '' : (ws?.gitBranch ?? ''),
      hasHistory: false,
      lastAckedSeq: 0,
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
    final head = matching.isEmpty ? afterSeq : matching.map((e) => e.seq).reduce(math.max);
    return (events: matching, headSeq: head, hasMore: false);
  }

  @override
  Future<List<WorkQueuedMessage>> fetchSessionQueue(String sessionId) async => const [];

  @override
  Future<List<WorkSkillInfo>> listSkills({String? workspaceId}) async => const [];

  @override
  Future<void> subscribeSession(String sessionId, {int lastSeq = 0}) async {
    _subs[sessionId] = lastSeq;
  }

  @override
  Future<void> unsubscribeSession(String sessionId) async {
    _subs.remove(sessionId);
  }

  @override
  Future<WorkVaultSyncStatus> fetchSyncStatus() async => const WorkVaultSyncStatus(providerCount: 1);

  @override
  Future<Map<String, dynamic>> sendRpc(String method, Map<String, dynamic> params, {String? clientMsgId}) async {
    rpcCalls.add((method: method, params: Map<String, dynamic>.from(params)));
    return {'ok': true, 'turn_id': 'trn-1'};
  }
}

class _TestHarness {
  _TestHarness({
    required this.root,
    required this.store,
    required this.db,
    required this.work,
    required this.transport,
  });

  final Directory root;
  final SettingsStore store;
  final AppDatabase db;
  final WorkAppState work;
  final _V291FakeTransport transport;

  Future<void> dispose() async {
    work.dispose();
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
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  }
}

Future<_TestHarness> _createHarness({
  required List<WorkWorkspaceInfo> workspaces,
  required List<WorkSession> sessions,
  String? activeSessionId,
}) async {
  final root = await Directory.systemTemp.createTemp('mewhub_v291_test_');
  AppPaths.support = root;
  AppPaths.cache = root;
  await AppPaths.files.create(recursive: true);
  FlutterSecureStorage.setMockInitialValues({});
  final store = await SettingsStore.load();
  final db = await AppDatabase.open('${root.path}/mewhub.db');
  final node = WorkNode(id: 'node-1', name: 'Tokyo Node', address: 'node.example.com');
  store.update(
    (s) => s.copyWith(
      language: AppLang.zh,
      onboarded: true,
      work: s.work.copyWith(activeNodeId: node.id),
    ),
  );
  await store.flush();

  late _V291FakeTransport transport;
  final work = WorkAppState(
    store: store,
    db: db,
    syncDebounce: const Duration(hours: 1),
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
          transport = _V291FakeTransport(node: node, onStateChanged: onConnectionStateChanged)
            ..remoteWorkspaces = List<WorkWorkspaceInfo>.from(workspaces)
            ..remoteSessions = List<WorkSession>.from(sessions);
          return transport;
        },
  );
  await work.init(autoConnect: false);
  await work.saveNode(
    node,
    secrets: const WorkNodeSecrets(
      accessSecret: 'fixture-secret',
      deviceId: 'dev-v291',
      deviceEd25519PrivB64: 'fixture-priv',
      accessToken: 'fixture-token',
    ),
  );
  for (final s in sessions) {
    await db.saveWorkSession(s);
  }
  work.selectNode(node.id);
  work.setMode(AppWorkspaceMode.work);
  await work.connectNode(node.id);
  await work.refreshAllConnectedSessions();
  await work.refreshActiveWorkspaces();
  if (activeSessionId != null && activeSessionId.isNotEmpty) {
    await work.openSession(activeSessionId);
  }
  return _TestHarness(root: root, store: store, db: db, work: work, transport: transport);
}

Widget _wrapWork(SettingsStore store, WorkAppState work, Widget child, {bool dark = false}) => MultiProvider(
  providers: [
    ChangeNotifierProvider<SettingsStore>.value(value: store),
    ChangeNotifierProvider<WorkAppState>.value(value: work),
    ChangeNotifierProvider<TtsService>(create: (_) => TtsService()),
  ],
  child: MaterialApp(theme: dark ? MewTheme.dark(0) : MewTheme.light(0), home: child),
);

Future<void> _pumpFrames(WidgetTester tester, [int count = 6]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  setUp(() {
    WorkDrawerPanel.resetPersistedStateForTest();
    I18n.apply(AppLang.zh);
  });

  group('WorkSession placeholder titles and metadata', () {
    test('isPlaceholderTitle and isDefaultPlaceholderTitle recognize all placeholders', () {
      const placeholders = [
        '',
        '   ',
        'Scratch session',
        'Work session in Foo',
        'Work session in No Project',
        '新对话',
        'New conversation',
        '新工作任务',
        'New work task',
      ];
      for (final title in placeholders) {
        expect(WorkSession.isPlaceholderTitle(title), isTrue, reason: 'Expected placeholder: "$title"');
        final session = WorkSession(id: 's', nodeId: 'n', workspacePath: '_none', title: title);
        expect(session.isDefaultPlaceholderTitle, isTrue, reason: 'Expected default placeholder: "$title"');
      }

      const realTitles = ['Fix login bug', '日常问候', 'hi', 'Alpha Roadmap'];
      for (final title in realTitles) {
        expect(WorkSession.isPlaceholderTitle(title), isFalse, reason: 'Expected real title: "$title"');
        final session = WorkSession(id: 's', nodeId: 'n', workspacePath: '_none', title: title);
        expect(session.isDefaultPlaceholderTitle, isFalse, reason: 'Expected non-placeholder: "$title"');
      }
    });

    test('fromJson / toJson / copyWith preserve hasHistory and titleSource', () {
      final parsedSnake = WorkSession.fromJson({
        'session_id': 's-1',
        'node_id': 'node-1',
        'workspace_id': '_none',
        'title': 'Fix Bug',
        'has_history': false,
        'title_source': 'ai',
      });
      expect(parsedSnake.hasHistory, isFalse);
      expect(parsedSnake.titleSource, 'ai');
      expect(parsedSnake.toJson()['hasHistory'], isFalse);
      expect(parsedSnake.toJson()['titleSource'], 'ai');

      final parsedCamel = WorkSession.fromJson({
        'id': 's-2',
        'nodeId': 'node-1',
        'workspacePath': 'ws-a',
        'title': 'Draft',
        'hasHistory': true,
        'titleSource': 'user',
      });
      expect(parsedCamel.hasHistory, isTrue);
      expect(parsedCamel.titleSource, 'user');

      final cleared = parsedCamel.copyWith(hasHistory: null);
      expect(cleared.hasHistory, isNull);
      expect(cleared.titleSource, 'user');
    });
  });

  group('buildOpenAiModelsUri', () {
    test('strips accidental /chat/completions and /responses suffixes while keeping /v1', () {
      expect(buildOpenAiModelsUri('https://api.example.com/v1').toString(), 'https://api.example.com/v1/models');
      expect(buildOpenAiModelsUri('https://api.example.com/v1/').toString(), 'https://api.example.com/v1/models');
      expect(
        buildOpenAiModelsUri('https://api.example.com/v1/chat/completions').toString(),
        'https://api.example.com/v1/models',
      );
      expect(
        buildOpenAiModelsUri('https://api.example.com/v1/chat/completions/').toString(),
        'https://api.example.com/v1/models',
      );
      expect(
        buildOpenAiModelsUri('https://api.example.com/v1/responses').toString(),
        'https://api.example.com/v1/models',
      );
      expect(
        buildOpenAiModelsUri('https://api.example.com/v1/RESPONSES///').toString(),
        'https://api.example.com/v1/models',
      );
    });
  });

  group('Empty session hiding, reuse, optimistic turn 1, and AI title updates', () {
    testWidgets(
      'WorkDrawerPanel hides untouched empty sessions in projects and No Project and counts only real sessions',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        final now = DateTime(2026, 12, 30, 12, 0);
        final alphaWs = const WorkWorkspaceInfo(id: 'ws-alpha', name: 'Alpha', path: '/srv/alpha');
        final sessions = [
          WorkSession(
            id: 'proj-empty-0',
            nodeId: 'node-1',
            workspacePath: 'ws-alpha',
            workspaceName: 'Alpha',
            title: 'Work session in Alpha',
            lastAckedSeq: 0,
            hasHistory: false,
            updatedAt: now,
          ),
          WorkSession(
            id: 'proj-empty-1',
            nodeId: 'node-1',
            workspacePath: 'ws-alpha',
            workspaceName: 'Alpha',
            title: 'Work session in Alpha',
            lastAckedSeq: 1,
            hasHistory: false,
            updatedAt: now.subtract(const Duration(minutes: 1)),
          ),
          WorkSession(
            id: 'proj-real-1',
            nodeId: 'node-1',
            workspacePath: 'ws-alpha',
            workspaceName: 'Alpha',
            title: 'Real Alpha Task',
            lastAckedSeq: 4,
            hasHistory: true,
            updatedAt: now.subtract(const Duration(minutes: 2)),
          ),
          WorkSession(
            id: 'scratch-empty-1',
            nodeId: 'node-1',
            workspacePath: '_none',
            title: 'Scratch session',
            lastAckedSeq: 0,
            hasHistory: false,
            updatedAt: now,
          ),
          WorkSession(
            id: 'scratch-empty-2',
            nodeId: 'node-1',
            workspacePath: '_none',
            title: 'Work session in No Project',
            lastAckedSeq: 1,
            hasHistory: false,
            updatedAt: now.subtract(const Duration(minutes: 1)),
          ),
          WorkSession(
            id: 'scratch-real-1',
            nodeId: 'node-1',
            workspacePath: '_none',
            title: 'Real Scratch Task',
            lastAckedSeq: 5,
            hasHistory: true,
            updatedAt: now.subtract(const Duration(minutes: 2)),
          ),
        ];

        final harness = (await tester.runAsync(
          () => _createHarness(workspaces: [alphaWs], sessions: sessions, activeSessionId: 'proj-empty-0'),
        ))!;
        addTearDown(() => tester.runAsync(harness.dispose));
        // Even with activeSessionId explicitly pointing at an untouched empty draft session, it stays hidden.
        await tester.runAsync(() => harness.work.openSession('proj-empty-0'));
        expect(harness.work.activeSessionId, 'proj-empty-0');

        await tester.pumpWidget(
          _wrapWork(
            harness.store,
            harness.work,
            Scaffold(
              body: SizedBox(width: 320, child: WorkDrawerPanel(embedded: true, onClose: () {})),
            ),
          ),
        );
        await _pumpFrames(tester);
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
        await _pumpFrames(tester);

        // Desktop starts projects collapsed; expand Alpha to inspect real vs hidden empty sessions.
        expect(find.text('Real Scratch Task'), findsOneWidget);
        expect(find.text('Real Alpha Task'), findsNothing);
        await tester.tap(find.byKey(const ValueKey('work-folder-ws-alpha')));
        await _pumpFrames(tester);

        expect(find.text('Real Alpha Task'), findsOneWidget);
        expect(find.text('Real Scratch Task'), findsOneWidget);
        expect(find.text('Work session in Alpha'), findsNothing);
        expect(find.text('Scratch session'), findsNothing);
        expect(find.text('Work session in No Project'), findsNothing);

        // Alpha folder count pill and 对话 section count pill both read "1" (not "3").
        expect(
          find.descendant(of: find.byKey(const ValueKey('work-folder-ws-alpha')), matching: find.text('1')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: find.byKey(const ValueKey('work-folder-ws-alpha')), matching: find.text('3')),
          findsNothing,
        );
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('work-sidebar-conversations-header')),
            matching: find.text('1'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('work-sidebar-conversations-header')),
            matching: find.text('3'),
          ),
          findsNothing,
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 11));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('createOrReuseEmptySession reuses and rebinds a single draft across 新建工作, project +, and 对话 +', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      const alphaWs = WorkWorkspaceInfo(id: 'ws-alpha', name: 'Alpha', path: '/srv/alpha');
      const betaWs = WorkWorkspaceInfo(id: 'ws-beta', name: 'Beta', path: '/srv/beta');
      final existingReal = WorkSession(
        id: 'real-1',
        nodeId: 'node-1',
        workspacePath: 'ws-alpha',
        workspaceName: 'Alpha',
        title: 'Existing Task',
        hasHistory: true,
        lastAckedSeq: 3,
      );

      final harness = (await tester.runAsync(
        () => _createHarness(workspaces: const [alphaWs, betaWs], sessions: [existingReal]),
      ))!;
      addTearDown(() => tester.runAsync(harness.dispose));

      await tester.pumpWidget(
        _wrapWork(
          harness.store,
          harness.work,
          Scaffold(
            body: SizedBox(width: 320, child: WorkDrawerPanel(embedded: true, onClose: () {})),
          ),
        ),
      );
      await _pumpFrames(tester);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await _pumpFrames(tester);

      // 1. 新建工作 creates the single untouched draft session.
      await tester.tap(find.byKey(const ValueKey('work-drawer-new-session')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await _pumpFrames(tester);
      expect(harness.transport.createSessionWorkspaces, hasLength(1));
      final draftId = harness.work.activeSessionId!;
      expect(draftId, 'created-1');

      // 2. Expand Project Beta so inline `+` is shown; tapping it reuses & rebinds the same draft.
      await tester.tap(find.byKey(const ValueKey('work-folder-ws-beta')));
      await _pumpFrames(tester);
      await tester.tap(find.byKey(const ValueKey('work-folder-new-ws-beta')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await _pumpFrames(tester);
      expect(harness.transport.createSessionWorkspaces, hasLength(1));
      expect(harness.work.activeSessionId, draftId);
      expect(harness.work.activeSession!.workspacePath, 'ws-beta');

      // 3. 对话 `+` reuses & rebinds the same draft back to `_none`.
      await tester.tap(find.byKey(const ValueKey('work-scratch-new')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await _pumpFrames(tester);
      expect(harness.transport.createSessionWorkspaces, hasLength(1));
      expect(harness.work.activeSessionId, draftId);
      expect(harness.work.activeSession!.workspacePath, '_none');

      // 4. Direct createOrReuseEmptySession to Alpha also reuses the same draft.
      await tester.runAsync(() => harness.work.createOrReuseEmptySession(nodeId: 'node-1', workspacePath: 'ws-alpha'));
      await _pumpFrames(tester);
      expect(harness.transport.createSessionWorkspaces, hasLength(1));
      expect(harness.work.activeSessionId, draftId);
      expect(harness.work.activeSession!.workspacePath, 'ws-alpha');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 11));
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'Sending Turn 1 reveals session with optimistic cleaned title and session.updated updates drawer & WorkHeader',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        const alphaWs = WorkWorkspaceInfo(id: 'ws-alpha', name: 'Alpha', path: '/srv/alpha');
        final draft = WorkSession(
          id: 'draft-1',
          nodeId: 'node-1',
          workspacePath: 'ws-alpha',
          workspaceName: 'Alpha',
          title: 'Work session in Alpha',
          hasHistory: false,
          lastAckedSeq: 0,
        );

        final harness = (await tester.runAsync(
          () => _createHarness(workspaces: const [alphaWs], sessions: [draft], activeSessionId: draft.id),
        ))!;
        addTearDown(() => tester.runAsync(harness.dispose));
        final ctrl = (await tester.runAsync(() => harness.work.openSession(draft.id)))!;

        await tester.pumpWidget(
          _wrapWork(
            harness.store,
            harness.work,
            Scaffold(
              body: Consumer<WorkAppState>(
                builder: (context, work, _) {
                  final active = work.activeSession;
                  return Row(
                    children: [
                      SizedBox(width: 320, child: WorkDrawerPanel(embedded: true, onClose: () {})),
                      Expanded(
                        child: Column(
                          children: [
                            WorkHeader(
                              title: active?.title ?? '',
                              nodeName: work.activeNode?.name ?? '',
                              workspaceLabel: active?.isNoProject == true ? '_none' : (active?.workspaceName ?? ''),
                              gitBranch: active?.gitBranch ?? '',
                              connectionState: WorkConnectionState.connected,
                              hasSession: active != null,
                              inInspector: false,
                              onNewSession: () {},
                              onMenu: (_) {},
                            ),
                          ],
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        );
        await _pumpFrames(tester);
        await tester.tap(find.byKey(const ValueKey('work-folder-ws-alpha')));
        await _pumpFrames(tester);

        // Initially hidden in drawer; header displays clean workspace name instead of "Work session in Alpha".
        expect(find.text('Work session in Alpha'), findsNothing);
        expect(find.byKey(const ValueKey('work-title')), findsOneWidget);
        expect(tester.widget<Text>(find.byKey(const ValueKey('work-title'))).data, 'Alpha');

        // Send Turn 1 with markdown heading + fenced code marker.
        await tester.runAsync(() => ctrl.sendTurn('# Fix Login Timeout\n```dart\nretry();\n```'));
        await _pumpFrames(tester);

        const expectedOptimistic = 'Fix Login Timeout retry();';
        expect(harness.work.activeSession!.hasHistory, isTrue);
        expect(harness.work.activeSession!.titleSource, 'prompt');
        expect(find.text(expectedOptimistic), findsNWidgets(2)); // drawer + header
        expect(tester.widget<Text>(find.byKey(const ValueKey('work-title'))).data, expectedOptimistic);

        // Server broadcasts session.updated with title_source="ai".
        final updatedMap = {
          'session_id': draft.id,
          'node_id': 'node-1',
          'workspace_id': 'ws-alpha',
          'workspace_name': 'Alpha',
          'title': 'Fix Login Timeout Bug',
          'title_source': 'ai',
          'has_history': true,
          'last_seq': 3,
          'updated_at': DateTime.now().millisecondsSinceEpoch,
        };
        harness.transport.emitEvent(
          WorkEvent(
            eventId: 'ev-upd-1',
            nodeId: 'node-1',
            sessionId: '_node',
            seq: 1,
            tsMs: DateTime.now().millisecondsSinceEpoch,
            type: 'session.updated',
            payload: {'session': updatedMap},
          ),
        );
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
        await _pumpFrames(tester);

        expect(harness.work.activeSession!.title, 'Fix Login Timeout Bug');
        expect(harness.work.activeSession!.titleSource, 'ai');
        expect(find.text('Fix Login Timeout Bug'), findsNWidgets(2)); // drawer + header
        expect(tester.widget<Text>(find.byKey(const ValueKey('work-title'))).data, 'Fix Login Timeout Bug');
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('WorkHeader placeholder cleanup', () {
    testWidgets('shows localized fallback label on blank draft sessions with single work-title key', (tester) async {
      for (final tc in [
        (lang: AppLang.zh, title: 'Scratch session', ws: '_none', hasSession: true, expected: '新对话'),
        (lang: AppLang.zh, title: 'Work session in No Project', ws: '_none', hasSession: true, expected: '新对话'),
        (lang: AppLang.en, title: 'Scratch session', ws: '_none', hasSession: true, expected: 'New conversation'),
        (lang: AppLang.zh, title: 'Work session in Alpha', ws: 'Alpha', hasSession: true, expected: 'Alpha'),
        (lang: AppLang.zh, title: '', ws: '_none', hasSession: false, expected: '工作区'),
        (lang: AppLang.en, title: '', ws: '_none', hasSession: false, expected: 'Work Mode'),
        (lang: AppLang.zh, title: 'Custom Real Title', ws: 'Alpha', hasSession: true, expected: 'Custom Real Title'),
      ]) {
        I18n.apply(tc.lang);
        await tester.pumpWidget(
          MaterialApp(
            theme: MewTheme.light(0),
            home: Scaffold(
              appBar: WorkHeader(
                title: tc.title,
                nodeName: 'Tokyo Node',
                workspaceLabel: tc.ws,
                gitBranch: '',
                connectionState: WorkConnectionState.connected,
                hasSession: tc.hasSession,
                inInspector: false,
                onNewSession: () {},
                onMenu: (_) {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final titleFinder = find.byKey(const ValueKey('work-title'));
        expect(titleFinder, findsOneWidget);
        expect(tester.widget<Text>(titleFinder).data, tc.expected);
        expect(find.text('Scratch session'), findsNothing);
        expect(find.text('Work session in No Project'), findsNothing);
        expect(find.text('Work session in Alpha'), findsNothing);
      }
      expect(tester.takeException(), isNull);
    });
  });

  group('ProviderDetailPage empty models card and remote model picker', () {
    testWidgets(
      'empty models card matches protocol card width within 1px, shows spinner while fetching, and picker search/select/badges work',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        final responseGate = Completer<void>();
        final requests = <String>[];
        final server = await tester.runAsync(() async {
          final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          srv.listen((req) async {
            requests.add(req.uri.path);
            if (req.uri.path == '/v1/models') {
              await responseGate.future;
              req.response.headers.contentType = ContentType.json;
              req.response.write(
                jsonEncode({
                  'data': [
                    {'id': 'existing-alpha', 'display_name': 'Existing Alpha'},
                    {'id': 'new-beta-id', 'display_name': 'Aurora Display'},
                    {'id': 'new-gamma-id'},
                  ],
                }),
              );
            } else {
              req.response.statusCode = HttpStatus.notFound;
            }
            await req.response.close();
          });
          return srv;
        });
        addTearDown(() async {
          if (!responseGate.isCompleted) responseGate.complete();
          await server!.close(force: true);
        });

        final setup = (await tester.runAsync(() async {
          final tmp = await Directory.systemTemp.createTemp('mewhub_provider_v291_');
          AppPaths.support = tmp;
          AppPaths.cache = tmp;
          FlutterSecureStorage.setMockInitialValues({});
          HttpOverrides.runWithHttpOverrides(Net.reconfigure, _LoopbackHttpOverrides());
          final store = await SettingsStore.load();
          store.update((s) => s.copyWith(language: AppLang.zh));
          I18n.apply(AppLang.zh);
          final provider = ProviderConfig(
            id: 'p-empty-v291',
            name: 'Empty Gateway',
            kind: ProviderKind.openai,
            baseUrl: 'http://127.0.0.1:${server!.port}/v1/chat/completions',
            apiKey: 'sk-fixture-key',
            models: const [],
          );
          store.upsertProvider(provider);
          await store.flush();
          return (tmp: tmp, store: store);
        }))!;
        final tmp = setup.tmp;
        final store = setup.store;
        addTearDown(() async {
          store.dispose();
          await store.flush();
          if (await tmp.exists()) await tmp.delete(recursive: true);
        });

        await tester.pumpWidget(
          ChangeNotifierProvider<SettingsStore>.value(
            value: store,
            child: MaterialApp(
              theme: MewTheme.light(0),
              home: const ProviderDetailPage(providerId: 'p-empty-v291'),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Scroll the page ListView (not a TextField horizontal Scrollable) to 协议 and measure its Card width.
        final pageScrollable = find.byWidgetPredicate((w) => w is Scrollable && w.axisDirection == AxisDirection.down);
        await tester.scrollUntilVisible(find.text('协议'), 200, scrollable: pageScrollable.first);
        await tester.pumpAndSettle();
        final protocolCard = find.descendant(
          of: find.ancestor(of: find.text('协议'), matching: find.byType(SettingsGroup)).first,
          matching: find.byType(Card),
        );
        final protocolWidth = tester.getSize(protocolCard).width;

        // Scroll down to 模型 0 empty card and assert full width matches 协议 Card within 1px.
        await tester.scrollUntilVisible(
          find.byKey(const ValueKey('provider-fetch-models-empty-btn')),
          200,
          scrollable: pageScrollable.first,
        );
        await tester.pumpAndSettle();

        final modelsCard = find
            .ancestor(of: find.byKey(const ValueKey('provider-fetch-models-empty-btn')), matching: find.byType(Card))
            .first;
        final modelsWidth = tester.getSize(modelsCard).width;
        expect((modelsWidth - protocolWidth).abs(), lessThanOrEqualTo(1.0));

        // Invoke fetch in the real async zone so the loopback HTTP request runs while the spinner is visible.
        final emptyFetchBtn = tester.widget<FilledButton>(
          find.byKey(const ValueKey('provider-fetch-models-empty-btn')),
        );
        Future<void>? fetchFuture;
        await tester.runAsync(() async {
          fetchFuture = (emptyFetchBtn.onPressed! as Future<void> Function())();
          for (var i = 0; i < 40 && requests.isEmpty; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 25));
          }
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(requests, ['/v1/models']);
        expect(find.text('正在获取…'), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('provider-fetch-models-empty-btn')),
            matching: find.byType(CircularProgressIndicator),
          ),
          findsOneWidget,
        );

        responseGate.complete();
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
        await _pumpFrames(tester, 12);

        // Sheet opened with all 3 models.
        expect(find.text('选择模型'), findsOneWidget);
        expect(find.text('Existing Alpha'), findsOneWidget);
        expect(find.text('Aurora Display'), findsOneWidget);
        expect(find.text('new-gamma-id'), findsOneWidget);

        // Filter by display name ("aurora").
        final searchField = find.byWidgetPredicate((w) => w is TextField && w.decoration?.hintText == '筛选');
        await tester.enterText(searchField, 'aurora');
        await _pumpFrames(tester);
        expect(find.text('Aurora Display'), findsOneWidget);
        expect(find.text('new-gamma-id'), findsNothing);

        // Filter by model ID ("gamma").
        await tester.enterText(searchField, 'gamma');
        await _pumpFrames(tester);
        expect(find.text('new-gamma-id'), findsOneWidget);
        expect(find.text('Aurora Display'), findsNothing);

        // Empty filter state disables 全选.
        await tester.enterText(searchField, 'no-such-model-xyz');
        await _pumpFrames(tester);
        expect(find.text('没有匹配的模型'), findsOneWidget);
        final selectAllBtnEmpty = tester.widget<TextButton>(find.widgetWithText(TextButton, '全选'));
        expect(selectAllBtnEmpty.onPressed, isNull);

        // Clear filter, toggle 全选 -> 取消全选, then add only Existing Alpha first.
        await tester.enterText(searchField, '');
        await _pumpFrames(tester);
        await tester.tap(find.widgetWithText(TextButton, '全选'));
        await _pumpFrames(tester);
        expect(find.widgetWithText(TextButton, '取消全选'), findsOneWidget);
        expect(find.text('添加 3 个'), findsOneWidget);
        await tester.tap(find.widgetWithText(TextButton, '取消全选'));
        await _pumpFrames(tester);
        expect(find.widgetWithText(TextButton, '全选'), findsOneWidget);

        await tester.tap(find.text('Existing Alpha'));
        await _pumpFrames(tester);
        await tester.tap(find.text('添加 1 个'));
        await _pumpFrames(tester, 12);
        await tester.runAsync(() => fetchFuture!.timeout(const Duration(seconds: 5)));
        await tester.pumpAndSettle();
        expect(store.value.providers.firstWhere((p) => p.id == 'p-empty-v291').models.map((m) => m.modelId), [
          'existing-alpha',
        ]);

        // Open picker a second time: Existing Alpha now shows 已添加 badge and disables 全选 when alone.
        final headerFetchBtn = tester.widget<TextButton>(find.widgetWithText(TextButton, '获取'));
        Future<void>? fetchFuture2;
        await tester.runAsync(() async {
          fetchFuture2 = (headerFetchBtn.onPressed! as Future<void> Function())();
          for (var i = 0; i < 40 && requests.length < 2; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 25));
          }
          await Future<void>.delayed(const Duration(milliseconds: 200));
        });
        await _pumpFrames(tester, 15);

        expect(requests, ['/v1/models', '/v1/models']);
        for (var i = 0; i < 40 && find.text('选择模型').evaluate().isEmpty; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
          await tester.pump(const Duration(milliseconds: 50));
        }
        await _pumpFrames(tester, 6);
        expect(find.text('选择模型'), findsOneWidget);
        expect(find.text('已添加'), findsOneWidget);
        final searchField2 = find.byWidgetPredicate((w) => w is TextField && w.decoration?.hintText == '筛选');
        await tester.enterText(searchField2, 'existing-alpha');
        await _pumpFrames(tester);
        final selectAllBtnAllAdded = tester.widget<TextButton>(find.widgetWithText(TextButton, '全选'));
        expect(selectAllBtnAllAdded.onPressed, isNull);
        expect(find.text('已添加'), findsOneWidget);

        // Clear filter -> 全选 selects ONLY the 2 unadded models, not the existing one.
        await tester.enterText(searchField2, '');
        await _pumpFrames(tester);
        await tester.tap(find.widgetWithText(TextButton, '全选'));
        await _pumpFrames(tester);
        expect(find.text('添加 2 个'), findsOneWidget);
        expect(find.widgetWithText(TextButton, '取消全选'), findsOneWidget);

        await tester.tap(find.text('添加 2 个'));
        await _pumpFrames(tester, 12);
        await tester.runAsync(() => fetchFuture2!.timeout(const Duration(seconds: 5)));
        await tester.pumpAndSettle();
        expect(store.value.providers.firstWhere((p) => p.id == 'p-empty-v291').models, hasLength(3));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );
  });
}
