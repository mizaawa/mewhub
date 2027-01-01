import 'dart:io';

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/ai/provider_config.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/core/net.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/data/conversation.dart';
import 'package:mewhub/data/database.dart';
import 'package:mewhub/data/defaults.dart';
import 'package:mewhub/data/settings.dart';
import 'package:mewhub/state/app_state.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/state/tts.dart';
import 'package:mewhub/ui/chat/chat_drawer.dart';
import 'package:mewhub/ui/chat/chat_page.dart';
import 'package:mewhub/ui/chat/model_picker.dart';
import 'package:mewhub/ui/pages/data_management_page.dart';
import 'package:mewhub/ui/pages/misc_settings.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/ui/widgets/motion.dart';
import 'package:mewhub/ui/work/approval_dock.dart';
import 'package:mewhub/ui/work/work_composer.dart';
import 'package:mewhub/ui/work/work_drawer_panel.dart';
import 'package:mewhub/ui/work/work_node_detail_page.dart';
import 'package:mewhub/ui/work/work_page.dart';
import 'package:mewhub/ui/work/work_project_sheets.dart';
import 'package:mewhub/ui/work/work_subagent_view.dart';
import 'package:mewhub/ui/work/work_tool_cards.dart';
import 'package:mewhub/work/work.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _V23FakeTransport extends Fake implements WorkTransportClient {
  _V23FakeTransport({this.gitNotRepo = false, this.agentEventsById = const {}, this.agentMetaById = const {}});

  bool gitNotRepo;
  int gitInitCalls = 0;
  final Map<String, List<WorkEvent>> agentEventsById;
  final Map<String, WorkAgentInfo> agentMetaById;

  @override
  bool get isConnected => true;

  @override
  Future<WorkGitStatus> gitStatus(String workspaceId) async {
    if (gitNotRepo) {
      throw ApiException('not a git repository', status: 400);
    }
    return const WorkGitStatus(branch: 'main');
  }

  @override
  Future<Map<String, dynamic>> gitInit(String workspaceId) async {
    gitInitCalls++;
    gitNotRepo = false;
    return {'ok': true, 'branch': 'main'};
  }

  @override
  Future<List<WorkGitBranch>> gitBranches(String workspaceId) async => const [];

  @override
  Future<({List<WorkDiffFile> files, WorkDiffSummary summary})> gitDiffSummary(
    String workspaceId, {
    String? path,
  }) async => (summary: const WorkDiffSummary(), files: const <WorkDiffFile>[]);

  @override
  Future<({WorkAgentInfo? agent, List<WorkEvent> events})> fetchAgentEvents(String sessionId, String agentId) async {
    return (agent: agentMetaById[agentId], events: agentEventsById[agentId] ?? const <WorkEvent>[]);
  }

  @override
  Future<List<WorkSkillInfo>> listSkills({String? workspaceId}) async => const [];

  @override
  Future<void> markSessionRead(String sessionId, {int? lastReadSeq}) async {}

  final List<bool> sandboxNetworkUpdates = [];

  @override
  Future<bool?> updateNodeSandboxNetwork(bool enabled) async {
    sandboxNetworkUpdates.add(enabled);
    return enabled;
  }

  @override
  Future<void> deleteWorkspace(String workspaceId, {bool deleteFiles = false, bool deleteSessions = false}) async {}

  @override
  Future<Map<String, dynamic>> purgeOrphanWorkspace(
    String workspaceKey, {
    bool deleteFiles = true,
    bool deleteSessions = true,
  }) async => {'ok': true};
}

class _V23FakeWorkState extends WorkAppState {
  _V23FakeWorkState({
    required super.store,
    required super.db,
    required List<WorkNode> nodes,
    List<WorkWorkspaceInfo> workspaces = const [],
    List<WorkSession> sessions = const [],
    List<WorkSession> archivedSessions = const [],
    this.fakeTransport,
    this.overview,
  }) : _nodes = List<WorkNode>.from(nodes),
       _workspaces = List<WorkWorkspaceInfo>.from(workspaces),
       _sessions = List<WorkSession>.from(sessions),
       _archivedSessions = List<WorkSession>.from(archivedSessions),
       _activeNodeId = nodes.isEmpty ? null : nodes.first.id;

  final List<WorkNode> _nodes;
  List<WorkWorkspaceInfo> _workspaces;
  final List<WorkSession> _sessions;
  final List<WorkSession> _archivedSessions;
  final String? _activeNodeId;
  final _V23FakeTransport? fakeTransport;
  WorkStorageOverview? overview;

  final List<({String workspaceId, bool deleteFiles, bool deleteSessions})> deleteWorkspaceCalls = [];
  final List<({String workspaceKey, List<String> sessionIds, bool deleteFiles, bool deleteSessions})>
  deleteOrphanCalls = [];
  final List<
    ({String workspaceId, String? name, String? path, bool moveFiles, bool createIfMissing, bool? sandboxNetwork})
  >
  updateWorkspaceCalls = [];
  final List<({String workspaceKey, String? name, String? path, bool createIfMissing})> adoptCalls = [];
  final List<({String nodeId, bool enabled})> setSandboxNetworkCalls = [];
  final List<String> unarchivedIds = [];

  @override
  Future<void> setNodeSandboxNetwork(String nodeId, bool enabled) async {
    setSandboxNetworkCalls.add((nodeId: nodeId, enabled: enabled));
    final idx = _nodes.indexWhere((n) => n.id == nodeId);
    if (idx >= 0) {
      _nodes[idx] = _nodes[idx].copyWith(sandboxNetwork: enabled);
      notifyListeners();
    }
    await fakeTransport?.updateNodeSandboxNetwork(enabled);
  }

  WorkRemoteDirListing dirListing = const WorkRemoteDirListing(
    currentPath: '/home/mew/workspaces',
    parentPath: '/home/mew',
    homeDir: '/home/mew',
    workspacesDir: '/home/mew/workspaces',
    entries: [
      WorkRemoteDirEntry(name: 'alpha-repo', path: '/home/mew/workspaces/alpha-repo', isGitRepo: true),
      WorkRemoteDirEntry(name: 'plain-docs', path: '/home/mew/workspaces/plain-docs', isGitRepo: false),
    ],
  );

  @override
  List<WorkNode> get nodes => List.unmodifiable(_nodes);

  @override
  String? get activeNodeId => _activeNodeId;

  @override
  WorkNode? get activeNode => _nodes.where((n) => n.id == _activeNodeId).firstOrNull;

  @override
  WorkConnectionState connectionStateFor(String nodeId) => WorkConnectionState.connected;

  @override
  int? latencyFor(String nodeId) => 22;

  @override
  WorkTransportClient? transportForNode(String nodeId) => fakeTransport;

  @override
  List<WorkWorkspaceInfo> get activeWorkspaces => List.unmodifiable(_workspaces);

  @override
  List<WorkSession> sessionsForNode(String nodeId) => _sessions.where((s) => s.nodeId == nodeId).toList();

  @override
  List<WorkSession> runningSessionsForNode(String nodeId) =>
      _sessions.where((s) => s.nodeId == nodeId && s.state.isActive).toList();

  @override
  List<WorkSession> unreadCompletedSessionsForNode(String nodeId) =>
      _sessions.where((s) => s.nodeId == nodeId && s.hasUnreadCompletion).toList();

  @override
  Future<List<WorkWorkspaceInfo>> refreshActiveWorkspaces() async => List.unmodifiable(_workspaces);

  @override
  Future<List<WorkSession>> refreshAllConnectedSessions() async => List.unmodifiable(_sessions);

  @override
  Future<List<WorkSession>> listArchivedRemoteSessions(String nodeId) async =>
      List<WorkSession>.from(_archivedSessions);

  @override
  Future<WorkSession?> unarchiveSession(String sessionId, {String? nodeId}) async {
    unarchivedIds.add(sessionId);
    final idx = _archivedSessions.indexWhere((s) => s.id == sessionId);
    if (idx < 0) return null;
    final restored = _archivedSessions.removeAt(idx).copyWith(archived: false, state: WorkSessionState.idle);
    _sessions.insert(0, restored);
    notifyListeners();
    return restored;
  }

  @override
  Future<WorkStorageOverview> fetchStorageOverview(String nodeId) async {
    final ov = overview;
    if (ov == null) throw StateError('no overview');
    return ov;
  }

  @override
  Future<WorkWorkspaceInfo> updateProjectWorkspace(
    String workspaceId, {
    String? name,
    String? path,
    bool createIfMissing = false,
    bool moveFiles = false,
    String? defaultEngine,
    String? defaultModel,
    String? approvalPolicy,
    bool? sandboxNetwork,
    bool? pinned,
  }) async {
    updateWorkspaceCalls.add((
      workspaceId: workspaceId,
      name: name,
      path: path,
      moveFiles: moveFiles,
      createIfMissing: createIfMissing,
      sandboxNetwork: sandboxNetwork,
    ));
    final prev = _workspaces.where((ws) => ws.id == workspaceId).firstOrNull;
    final updated = WorkWorkspaceInfo(
      id: workspaceId,
      name: name ?? workspaceId,
      path: path ?? '/home/mew/workspaces/moved',
      defaultEngine: defaultEngine ?? '',
      defaultModel: defaultModel ?? '',
      approvalPolicy: approvalPolicy ?? '',
      sandboxNetwork: sandboxNetwork ?? false,
      pinned: pinned ?? prev?.pinned ?? false,
    );
    _workspaces = [for (final ws in _workspaces) ws.id == workspaceId ? updated : ws];
    notifyListeners();
    return updated;
  }

  @override
  Future<WorkWorkspaceInfo> adoptProjectWorkspace({
    required String workspaceKey,
    String? name,
    String? path,
    bool createIfMissing = false,
  }) async {
    adoptCalls.add((workspaceKey: workspaceKey, name: name, path: path, createIfMissing: createIfMissing));
    final created = WorkWorkspaceInfo(
      id: 'ws-adopted',
      name: (name != null && name.isNotEmpty) ? name : workspaceKey,
      path: path ?? '/home/mew/workspaces/adopted',
    );
    _workspaces = [..._workspaces, created];
    notifyListeners();
    return created;
  }

  @override
  Future<WorkRemoteDirListing> listRemoteDirs(String nodeId, {String? path, bool includeHidden = false}) async =>
      dirListing;

  @override
  Future<void> deleteProjectWorkspace(
    String workspaceId, {
    bool deleteFiles = false,
    bool deleteSessions = false,
  }) async {
    deleteWorkspaceCalls.add((workspaceId: workspaceId, deleteFiles: deleteFiles, deleteSessions: deleteSessions));
    _workspaces = _workspaces.where((w) => w.id != workspaceId).toList();
    if (deleteSessions) {
      _sessions.removeWhere((s) => s.workspacePath == workspaceId);
    }
    notifyListeners();
  }

  @override
  Future<void> deleteOrphanProject(
    String workspaceKey,
    List<String> sessionIds, {
    bool deleteFiles = true,
    bool deleteSessions = true,
  }) async {
    deleteOrphanCalls.add((
      workspaceKey: workspaceKey,
      sessionIds: List<String>.from(sessionIds),
      deleteFiles: deleteFiles,
      deleteSessions: deleteSessions,
    ));
    if (deleteSessions) {
      _sessions.removeWhere((s) => sessionIds.contains(s.id));
    }
    notifyListeners();
  }
}

Future<({Directory tmpDir, AppDatabase db, SettingsStore store, AppState app})> _createHarness({
  List<ProviderConfig> providers = const [],
  String? chatModelId,
}) async {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  FlutterSecureStorage.setMockInitialValues({});
  final tmpDir = await Directory.systemTemp.createTemp('mewhub_v23_test_');
  AppPaths.support = tmpDir;
  AppPaths.cache = tmpDir;
  final db = await AppDatabase.open(p.join(tmpDir.path, 'v23.db'));
  final store = await SettingsStore.load();
  store.update(
    (s) => s.copyWith(language: AppLang.zh, onboarded: true, providers: providers, chatModelId: chatModelId),
  );
  await store.flush();
  I18n.apply(AppLang.zh);
  final app = AppState(store: store, db: db);
  await app.init();
  return (tmpDir: tmpDir, db: db, store: store, app: app);
}

Widget _wrap({
  required Widget child,
  required SettingsStore store,
  required AppState app,
  required WorkAppState work,
  Brightness brightness = Brightness.light,
}) {
  return MultiProvider(
    providers: [
      ChangeNotifierProvider<SettingsStore>.value(value: store),
      ChangeNotifierProvider<AppState>.value(value: app),
      ChangeNotifierProvider<WorkAppState>.value(value: work),
      ChangeNotifierProvider(create: (_) => TtsService()),
    ],
    child: MaterialApp(
      theme: brightness == Brightness.dark ? MewTheme.dark(0) : MewTheme.light(0),
      builder: (ctx, c) => MediaQuery(data: MediaQuery.of(ctx).copyWith(disableAnimations: true), child: c!),
      routes: {
        '/settings/storage': (ctx) {
          final arg = ModalRoute.of(ctx)?.settings.arguments;
          if (arg is DataManagementRouteArgs) {
            return DataManagementPage(initialScope: arg.scope, initialTab: arg.initialTab, initialNodeId: arg.nodeId);
          }
          return DataManagementPage(initialTab: arg is int ? arg : 0);
        },
        '/work/pair': (_) => const Scaffold(body: Center(child: Text('PAIR_ROUTE'))),
        '/work/nodes': (_) => const Scaffold(body: Center(child: Text('NODES_ROUTE'))),
      },
      home: child,
    ),
  );
}

Future<void> _frames(WidgetTester tester, [int count = 12]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
}

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 6),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 10));
    if (predicate()) return;
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
  }
  await tester.pump();
  expect(predicate(), isTrue, reason: 'Timed out waiting for condition');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Collapsible WorkShellCard, deduplicated WorkAgentGroupCard & sticky collapse header', () {
    testWidgets('WorkShellCard starts collapsed and expands on tap', (tester) async {
      final h = await tester.runAsync(_createHarness);
      final work = _V23FakeWorkState(store: h!.store, db: h.db, nodes: const []);
      addTearDown(() async {
        work.dispose();
        await tester.runAsync(() async {
          h.app.dispose();
          await h.store.flush();
          h.store.dispose();
          await h.db.close();
          if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
        });
      });

      const call = WorkToolCall(
        callId: 'sh-1',
        kind: 'shell',
        title: 'Run tests',
        argsPreview: 'flutter test',
        output: 'UNIQUE_SHELL_OUTPUT_LINE_42',
        status: 'completed',
        exitCode: 0,
        seq: 1,
        startedAtMs: 1000,
      );

      await tester.pumpWidget(
        _wrap(
          store: h.store,
          app: h.app,
          work: work,
          child: const Scaffold(
            body: SingleChildScrollView(child: WorkShellCard(call: call)),
          ),
        ),
      );
      await _frames(tester);

      expect(find.byKey(const ValueKey('work-shell-card-sh-1')), findsOneWidget);
      expect(find.textContaining('UNIQUE_SHELL_OUTPUT_LINE_42'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('work-shell-card-sh-1')));
      await _frames(tester);
      expect(find.textContaining('UNIQUE_SHELL_OUTPUT_LINE_42'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('WorkAgentGroupCard dedupes agents by id and splits Running / Completed sections', (tester) async {
      final h = await tester.runAsync(_createHarness);
      final work = _V23FakeWorkState(store: h!.store, db: h.db, nodes: const []);
      addTearDown(() async {
        work.dispose();
        await tester.runAsync(() async {
          h.app.dispose();
          await h.store.flush();
          h.store.dispose();
          await h.db.close();
          if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
        });
      });

      WorkAgentInfo? opened;
      final agents = [
        const WorkAgentInfo(agentId: 'ag-1', name: 'planner', status: 'running', taskSummary: 'Planning v2.3'),
        const WorkAgentInfo(agentId: 'ag-1', name: 'planner', status: 'completed', taskSummary: 'Plan ready'),
        const WorkAgentInfo(agentId: 'ag-2', name: 'verifier', status: 'running', taskSummary: 'Running checks'),
      ];

      await tester.pumpWidget(
        _wrap(
          store: h.store,
          app: h.app,
          work: work,
          child: Scaffold(
            body: SingleChildScrollView(
              child: WorkAgentGroupCard(agents: agents, groupId: 'grp-1', onOpenAgent: (agent) => opened = agent),
            ),
          ),
        ),
      );
      await _frames(tester);

      expect(find.byKey(const ValueKey('agent-group-grp-1')), findsOneWidget);
      // Collapsed by default.
      expect(find.byKey(const ValueKey('agent-group-row-ag-1')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('agent-group-grp-1')));
      await _frames(tester);

      // Deduplicated to exactly 2 rows: verifier running, planner completed.
      expect(find.byKey(const ValueKey('agent-group-row-ag-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('agent-group-row-ag-2')), findsOneWidget);
      expect(find.text('运行中 (1)'), findsOneWidget);
      expect(find.text('已完成 (1)'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('agent-group-row-ag-2')));
      await _frames(tester);
      expect(opened?.agentId, 'ag-2');
      expect(tester.takeException(), isNull);
    });

    testWidgets('WorkPage shows sticky-collapse-* button when scrolling inside expanded shell card', (tester) async {
      final h = await tester.runAsync(_createHarness);
      final work = WorkAppState(store: h!.store, db: h.db);
      addTearDown(() async {
        work.dispose();
        await tester.runAsync(() async {
          h.app.dispose();
          await h.store.flush();
          h.store.dispose();
          await h.db.close();
          if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
        });
      });

      tester.view.physicalSize = const Size(420, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      late WorkSessionController ctrl;
      await tester.runAsync(() async {
        await work.init(autoConnect: false);
        final node = WorkNode(id: 'node-s', name: 'Scroll VPS', address: 'scroll.example.com');
        await work.saveNode(node);
        ctrl = await work.createSession(nodeId: node.id, workspacePath: '_none', title: 'Sticky Test');
        final longOut = List.generate(120, (i) => 'output line #$i payload').join('\n');
        await ctrl.applyBatchEvents([
          WorkEvent(
            eventId: 'ev-cmd-start',
            sessionId: ctrl.session.id,
            seq: 1,
            tsMs: 1000,
            type: 'tool.started',
            payload: const {'call_id': 'cmd-sticky', 'kind': 'shell', 'title': 'cat big.log', 'command': 'cat big.log'},
          ),
          WorkEvent(
            eventId: 'ev-cmd-done',
            sessionId: ctrl.session.id,
            seq: 2,
            tsMs: 1200,
            type: 'tool.completed',
            payload: {
              'call_id': 'cmd-sticky',
              'kind': 'shell',
              'title': 'cat big.log',
              'command': 'cat big.log',
              'output': longOut,
              'exit_code': 0,
            },
          ),
          WorkEvent(
            eventId: 'ev-asst-end',
            sessionId: ctrl.session.id,
            seq: 3,
            tsMs: 1300,
            type: 'message.completed',
            payload: {'text': 'Done reading log.\n\n' * 30},
          ),
        ]);
      });
      work.setMode(AppWorkspaceMode.work);

      await tester.pumpWidget(_wrap(store: h.store, app: h.app, work: work, child: const WorkPage()));
      await _frames(tester, 16);

      // WorkPage auto-pins existing multi-turn conversations to the bottom on open;
      // scroll back up to reveal the shell card before expanding it.
      final timeline = find.byKey(ValueKey('work-timeline-${ctrl.session.id}'));
      final scrollable = find.descendant(of: timeline, matching: find.byType(Scrollable)).first;
      final cardFinder = find.byKey(const ValueKey('work-shell-card-cmd-sticky'));
      await tester.scrollUntilVisible(cardFinder, -240, scrollable: scrollable);
      await _frames(tester, 8);
      if (tester.getTopLeft(cardFinder).dy < 120) {
        await tester.drag(scrollable, const Offset(0, 140));
        await _frames(tester, 8);
      }

      // Expand the shell card.
      expect(cardFinder, findsOneWidget);
      await tester.tap(cardFinder);
      await _frames(tester, 10);

      // Scroll down so the expanded shell header moves under the pinned sticky header.
      await tester.drag(scrollable, const Offset(0, -420));
      await _frames(tester, 10);

      final stickyBtn = find.byWidgetPredicate(
        (w) => w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('sticky-collapse-'),
      );
      expect(stickyBtn, findsWidgets);

      await tester.tap(stickyBtn.first);
      await _frames(tester, 10);
      expect(find.textContaining('output line #80'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('WorkSubagentChatPage read-only chat layout', () {
    testWidgets('fetches agent events, omits sibling chips, and renders prompt, steps, transcript, and read-only bar', (
      tester,
    ) async {
      final h = await tester.runAsync(_createHarness);
      final node = WorkNode(id: 'node-1', name: 'Tokyo VPS', address: 'tokyo.example.com');
      final session = WorkSession(id: 'sess-sub', nodeId: node.id, workspacePath: '_none', title: 'Main Task');
      const agentA = WorkAgentInfo(
        agentId: 'ag-a',
        sessionId: 'sess-sub',
        name: 'architect',
        role: 'planner',
        status: 'running',
        prompt: 'Design schema',
        outputPreview: 'Drafting tables',
      );
      const agentB = WorkAgentInfo(
        agentId: 'ag-b',
        sessionId: 'sess-sub',
        name: 'reviewer',
        role: 'verifier',
        status: 'completed',
        prompt: 'Review PR',
        outputPreview: 'All green',
      );
      final transport = _V23FakeTransport(
        agentMetaById: const {'ag-a': agentA, 'ag-b': agentB},
        agentEventsById: {
          'ag-a': const [
            WorkEvent(
              eventId: 'ea-0',
              sessionId: 'sess-sub',
              seq: 1,
              tsMs: 990,
              type: 'reasoning.completed',
              payload: {'item_id': 'rs-a1', 'text': 'Inspecting schema constraints'},
            ),
            WorkEvent(
              eventId: 'ea-1',
              sessionId: 'sess-sub',
              seq: 2,
              tsMs: 1000,
              type: 'message.completed',
              payload: {'text': 'Subagent A transcript content'},
            ),
          ],
          'ag-b': const [
            WorkEvent(
              eventId: 'eb-1',
              sessionId: 'sess-sub',
              seq: 1,
              tsMs: 1100,
              type: 'message.completed',
              payload: {'text': 'Subagent B completed transcript'},
            ),
          ],
        },
      );
      final work = _V23FakeWorkState(store: h!.store, db: h.db, nodes: [node], fakeTransport: transport);
      final ctrl = WorkSessionController(session: session, db: h.db, transportProvider: () => transport);
      await tester.runAsync(() async {
        await ctrl.applyBatchEvents([
          const WorkEvent(
            eventId: 's-1',
            sessionId: 'sess-sub',
            seq: 1,
            tsMs: 900,
            type: 'agent.spawned',
            payload: {'agent_id': 'ag-a', 'name': 'architect', 'role': 'planner', 'status': 'running'},
          ),
          const WorkEvent(
            eventId: 's-2',
            sessionId: 'sess-sub',
            seq: 2,
            tsMs: 950,
            type: 'agent.spawned',
            payload: {'agent_id': 'ag-b', 'name': 'reviewer', 'role': 'verifier', 'status': 'completed'},
          ),
        ]);
      });

      addTearDown(() async {
        ctrl.dispose();
        work.dispose();
        await tester.runAsync(() async {
          h.app.dispose();
          await h.store.flush();
          h.store.dispose();
          await h.db.close();
          if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
        });
      });

      await tester.pumpWidget(
        _wrap(
          store: h.store,
          app: h.app,
          work: work,
          child: WorkSubagentChatPage(work: work, controller: ctrl, initialAgent: agentA),
        ),
      );
      await _pumpUntil(tester, () => find.textContaining('Subagent A transcript content').evaluate().isNotEmpty);

      // Top sibling-switcher chip bar is removed in v2.3.1.
      expect(find.byKey(const ValueKey('subagent-chip-ag-a')), findsNothing);
      expect(find.byKey(const ValueKey('subagent-chip-ag-b')), findsNothing);

      // Redesigned read-only chat layout: prompt bubble, collapsible 执行步骤, transcript, read-only bar & back buttons.
      expect(find.byKey(const ValueKey('subagent-prompt-bubble')), findsOneWidget);
      expect(find.text('Design schema'), findsOneWidget);
      final stepsToggle = find.byKey(const ValueKey('subagent-steps-toggle'));
      expect(stepsToggle, findsOneWidget);
      expect(find.textContaining('执行步骤'), findsOneWidget);
      await tester.tap(stepsToggle);
      await _frames(tester, 8);
      expect(find.byType(WorkReasoningTile), findsOneWidget);

      expect(find.textContaining('Subagent A transcript content'), findsOneWidget);
      expect(find.byKey(const ValueKey('subagent-readonly-bar')), findsOneWidget);
      expect(find.byKey(const ValueKey('subagent-back-btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('subagent-readonly-back')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('Remote file download chips & non-Git graceful UI', () {
    test('extractDownloadableFilePaths handles CJK filenames and rejects unsafe/non-file tokens', () {
      const md = '''
已生成 `岳阳楼记.txt` 和 `./src/app.dart`，再确认一次 `岳阳楼记.txt`。
排除：`/etc/passwd`、`../secret.env`、`https://example.com/a.txt`、`flutter test`、`--flag.txt`、`.gitignore`、`dir/`、`unknown.foo123`。
```
`inside_fence.txt`
```
''';
      final extracted = extractDownloadableFilePaths(md);
      expect(extracted, ['岳阳楼记.txt', 'src/app.dart']);
    });

    testWidgets('WorkAssistantMessageCard renders inline download chip and triggers callback', (tester) async {
      final h = await tester.runAsync(_createHarness);
      final work = _V23FakeWorkState(store: h!.store, db: h.db, nodes: const []);
      addTearDown(() async {
        work.dispose();
        await tester.runAsync(() async {
          h.app.dispose();
          await h.store.flush();
          h.store.dispose();
          await h.db.close();
          if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
        });
      });

      final downloaded = <String>[];
      const entry = AssistantMessageEntry(
        id: 'a-dl-1',
        seq: 1,
        tsMs: 1000,
        text: '已导出 `岳阳楼记.txt` 到工作区根目录。',
        completed: true,
      );

      await tester.pumpWidget(
        _wrap(
          store: h.store,
          app: h.app,
          work: work,
          child: Scaffold(
            body: WorkAssistantMessageCard(
              entry: entry,
              nodeName: 'Tokyo VPS',
              engineId: 'codex-appserver',
              onDownloadFile: (path) async => downloaded.add(path),
            ),
          ),
        ),
      );
      await _frames(tester);

      expect(find.byIcon(Icons.download_rounded), findsOneWidget);
      await tester.tap(find.byIcon(Icons.download_rounded));
      await _frames(tester);
      expect(downloaded, ['岳阳楼记.txt']);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Git workflow sheet shows git-not-repo-card and calls gitInit; WorkPage hides work-git-pill', (
      tester,
    ) async {
      final h = await tester.runAsync(_createHarness);
      final transport = _V23FakeTransport(gitNotRepo: true);
      final node = WorkNode(id: 'node-ng', name: 'Docs Box', address: 'docs.example.com');
      final work = _V23FakeWorkState(
        store: h!.store,
        db: h.db,
        nodes: [node],
        workspaces: const [WorkWorkspaceInfo(id: 'ws-docs', name: 'Docs', path: '/srv/docs', isGitRepo: false)],
        sessions: [
          WorkSession(id: 'sess-ng', nodeId: node.id, workspacePath: 'ws-docs', workspaceName: 'Docs', title: 'Write'),
        ],
        fakeTransport: transport,
      );
      addTearDown(() async {
        work.dispose();
        await tester.runAsync(() async {
          h.app.dispose();
          await h.store.flush();
          h.store.dispose();
          await h.db.close();
          if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
        });
      });

      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        _wrap(
          store: h.store,
          app: h.app,
          work: work,
          child: Builder(
            builder: (ctx) => Scaffold(
              body: Center(
                child: FilledButton(
                  onPressed: () => showGitWorkflowSheet(ctx, work, 'ws-docs'),
                  child: const Text('OPEN_GIT'),
                ),
              ),
            ),
          ),
        ),
      );
      await _frames(tester);
      await tester.tap(find.text('OPEN_GIT'));
      await _pumpUntil(tester, () => find.byKey(const ValueKey('git-not-repo-card')).evaluate().isNotEmpty);

      expect(find.byKey(const ValueKey('git-not-repo-card')), findsOneWidget);
      expect(find.byKey(const ValueKey('git-init-repo-btn')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('git-init-repo-btn')));
      await _pumpUntil(tester, () => transport.gitInitCalls == 1);
      expect(transport.gitInitCalls, 1);

      // WorkPage hides work-git-pill when workspace is not a Git repo.
      await tester.pumpWidget(_wrap(store: h.store, app: h.app, work: work, child: const WorkPage()));
      await _frames(tester);
      expect(find.byKey(const ValueKey('work-git-pill')), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('Cascade delete, Chat/Work archive, activity strip & cloud read sync', () {
    test('WorkSession read sync computes hasUnreadCompletion from lastCompletedSeq and lastReadSeq', () {
      final unread = WorkSession.fromJson({
        'id': 's1',
        'node_id': 'n1',
        'state': 'idle',
        'last_completed_seq': 12,
        'last_read_seq': 10,
      });
      final read = unread.copyWith(lastReadSeq: 12);
      final running = unread.copyWith(state: WorkSessionState.running);
      expect(unread.hasUnreadCompletion, isTrue);
      expect(read.hasUnreadCompletion, isFalse);
      expect(running.hasUnreadCompletion, isFalse);
    });

    testWidgets(
      'WorkDrawerPanel exposes activity strip, archived sheet restore, and registered/orphan cascade delete',
      (tester) async {
        final h = await tester.runAsync(_createHarness);
        final node = WorkNode(id: 'node-1', name: 'Tokyo VPS', address: 'tokyo.example.com');
        final work = _V23FakeWorkState(
          store: h!.store,
          db: h.db,
          nodes: [node],
          workspaces: const [WorkWorkspaceInfo(id: 'ws-main', name: 'MewHub', path: '/srv/mewhub')],
          sessions: [
            WorkSession(
              id: 's-run',
              nodeId: node.id,
              workspacePath: 'ws-main',
              title: 'Running Task',
              state: WorkSessionState.running,
            ),
            WorkSession(
              id: 's-unread',
              nodeId: node.id,
              workspacePath: 'ws-main',
              title: 'Unread Done',
              state: WorkSessionState.idle,
              lastCompletedSeq: 9,
              lastReadSeq: 3,
            ),
            WorkSession(
              id: 's-orphan',
              nodeId: node.id,
              workspacePath: '/srv/legacy-orphan',
              workspaceName: 'Legacy Orphan',
              title: 'Orphan Task',
            ),
          ],
          archivedSessions: [
            WorkSession(
              id: 's-arch',
              nodeId: node.id,
              workspacePath: 'ws-main',
              title: 'Archived Work Item',
              archived: true,
            ),
          ],
        );
        addTearDown(() async {
          work.dispose();
          await tester.runAsync(() async {
            h.app.dispose();
            await h.store.flush();
            h.store.dispose();
            await h.db.close();
            if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
          });
        });

        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          _wrap(
            store: h.store,
            app: h.app,
            work: work,
            child: Scaffold(
              body: SizedBox(width: 320, child: WorkDrawerPanel(embedded: true, onClose: () {})),
            ),
          ),
        );
        await _frames(tester);

        // Standalone activity strip banner is removed while folder pills remain.
        expect(find.byKey(const ValueKey('work-drawer-activity-strip')), findsNothing);
        expect(find.text('正在运行 (1)'), findsNothing);
        expect(find.textContaining('已完成未读'), findsNothing);
        expect(find.byKey(const ValueKey('work-folder-unread-ws-main')), findsOneWidget);
        expect(find.text('1 未读'), findsOneWidget);

        // Archived tasks sheet & unarchive button (use fixed frames because s-run spinner animates behind the sheet).
        await tester.tap(find.byKey(const ValueKey('work-drawer-archived')));
        await _pumpUntil(tester, () => find.text('Archived Work Item').evaluate().isNotEmpty);
        await _frames(tester, 40);
        await tester.tap(find.byKey(const ValueKey('work-unarchive-s-arch')));
        await _pumpUntil(tester, () => work.unarchivedIds.contains('s-arch'));
        await tester.tap(find.byTooltip('关闭'));
        await _frames(tester, 40);

        // Cascade delete registered project.
        await tester.tap(find.byKey(const ValueKey('work-folder-menu-ws-main')));
        await _frames(tester);
        await tester.tap(find.byKey(const ValueKey('work-ws-action-remove')));
        await _frames(tester);
        expect(find.byKey(const ValueKey('work-ws-remove-delete-files')), findsOneWidget);
        expect(find.byKey(const ValueKey('work-ws-remove-delete-sessions')), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('work-ws-remove-confirm')));
        await _frames(tester);
        expect(work.deleteWorkspaceCalls, hasLength(1));
        expect(work.deleteWorkspaceCalls.single.workspaceId, 'ws-main');
        expect(work.deleteWorkspaceCalls.single.deleteFiles, isTrue);
        expect(work.deleteWorkspaceCalls.single.deleteSessions, isTrue);

        // Cascade delete orphan project.
        await tester.tap(find.byKey(const ValueKey('work-folder-menu-/srv/legacy-orphan')));
        await _frames(tester);
        await tester.tap(find.byKey(const ValueKey('work-ws-action-remove')));
        await _frames(tester);
        await tester.tap(find.byKey(const ValueKey('work-ws-remove-confirm')));
        await _frames(tester);
        expect(work.deleteOrphanCalls, hasLength(1));
        expect(work.deleteOrphanCalls.single.workspaceKey, '/srv/legacy-orphan');
        expect(work.deleteOrphanCalls.single.sessionIds, ['s-orphan']);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('ChatDrawer archives via conv-action-archive and restores from archived sheet', (tester) async {
      final h = await tester.runAsync(_createHarness);
      final work = _V23FakeWorkState(store: h!.store, db: h.db, nodes: const []);
      await tester.runAsync(() async {
        await h.db.saveConversation(Conversation(id: 'chat-1', title: 'Archive Me', assistantId: defaultAssistantId));
        await h.app.refreshList();
      });
      addTearDown(() async {
        work.dispose();
        await tester.runAsync(() async {
          h.app.dispose();
          await h.store.flush();
          h.store.dispose();
          await h.db.close();
          if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
        });
      });

      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        _wrap(
          store: h.store,
          app: h.app,
          work: work,
          child: const Scaffold(body: SizedBox(width: 320, child: ChatDrawer(embedded: true))),
        ),
      );
      await _frames(tester);

      expect(find.text('Archive Me'), findsOneWidget);
      await tester.longPress(find.text('Archive Me'));
      await _frames(tester);
      expect(find.byKey(const ValueKey('conv-action-archive')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('conv-action-archive')));
      await _pumpUntil(tester, () => find.text('Archive Me').evaluate().isEmpty);

      final archived = await tester.runAsync(() => h.db.listArchivedConversations());
      expect(archived!.map((c) => c.id), ['chat-1']);

      await tester.tap(find.byKey(const ValueKey('chat-drawer-archived-btn')));
      await _pumpUntil(tester, () => find.byKey(const ValueKey('chat-unarchive-chat-1')).evaluate().isNotEmpty);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('chat-unarchive-chat-1')));
      await _pumpUntil(tester, () => find.byKey(const ValueKey('chat-unarchive-chat-1')).evaluate().isEmpty);
      final restored = await tester.runAsync(() => h.db.listConversations());
      expect(restored!.map((c) => c.id), ['chat-1']);
      expect(tester.takeException(), isNull);
    });
  });

  group('Model defaults removal & smart resolveEffectiveWorkModelRef priority', () {
    test('resolveEffectiveWorkModelRef prioritizes current -> assistant msg -> node -> latest session -> settings', () {
      final provider = ProviderConfig(
        id: 'prov-a',
        kind: ProviderKind.openai,
        name: 'OpenAI',
        baseUrl: 'https://api.example.com/v1',
        apiKey: 'k',
        models: [
          ModelConfig(id: 'm1', modelId: 'gpt-first'),
          ModelConfig(id: 'm2', modelId: 'gpt-second'),
          ModelConfig(id: 'm3', modelId: 'gpt-node'),
        ],
      );
      final settings = AppSettings.initial().copyWith(providers: [provider], chatModelId: 'm1', lastChatModelId: 'm2');
      final nodeWithDefault = WorkNode(id: 'n1', name: 'N', address: 'n.local', defaultModelRef: 'prov-a/gpt-node');

      // 1. Current session model wins.
      expect(
        resolveEffectiveWorkModelRef(
          settings,
          session: WorkSession(id: 's1', nodeId: 'n1', workspacePath: '_none', modelRef: 'prov-a/gpt-first'),
          node: nodeWithDefault,
        ),
        'prov-a/gpt-first',
      );

      // 2. Node remembered model wins when session has none.
      expect(
        resolveEffectiveWorkModelRef(
          settings,
          session: WorkSession(id: 's2', nodeId: 'n1', workspacePath: '_none', modelRef: ''),
          node: nodeWithDefault,
        ),
        'prov-a/gpt-node',
      );

      // 3. Most recent node session model wins over global fallback when node has no defaultModelRef.
      final nodeBlank = WorkNode(id: 'n2', name: 'N2', address: 'n2.local');
      expect(
        resolveEffectiveWorkModelRef(
          settings,
          node: nodeBlank,
          nodeSessions: [
            WorkSession(
              id: 'old',
              nodeId: 'n2',
              workspacePath: '_none',
              modelRef: 'prov-a/gpt-first',
              updatedAt: DateTime(2026, 1, 1),
            ),
            WorkSession(
              id: 'new',
              nodeId: 'n2',
              workspacePath: '_none',
              modelRef: 'prov-a/gpt-node',
              updatedAt: DateTime(2026, 12, 1),
            ),
          ],
        ),
        'prov-a/gpt-node',
      );

      // 4. Falls back to settings lastChatModelId -> chatModelId -> first available.
      expect(resolveEffectiveWorkModelRef(settings, node: nodeBlank), 'prov-a/gpt-second');
    });

    testWidgets('model_picker hides 跟随默认, WorkNodeDetailPage hides 节点默认模型, DefaultModelsPage hides 未设置', (
      tester,
    ) async {
      final provider = ProviderConfig(
        id: 'prov-1',
        kind: ProviderKind.openai,
        name: 'TestProvider',
        baseUrl: 'https://api.example.com/v1',
        apiKey: 'secret',
        models: [ModelConfig(id: 'mod-1', modelId: 'gpt-demo', displayName: 'GPT Demo')],
      );
      final h = await tester.runAsync(() => _createHarness(providers: [provider], chatModelId: ''));
      final node = WorkNode(id: 'node-1', name: 'Tokyo VPS', address: 'tokyo.example.com');
      final work = _V23FakeWorkState(store: h!.store, db: h.db, nodes: [node]);
      addTearDown(() async {
        work.dispose();
        await tester.runAsync(() async {
          h.app.dispose();
          await h.store.flush();
          h.store.dispose();
          await h.db.close();
          if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
        });
      });

      // 1. DefaultModelsPage shows effective first model on 对话模型 row instead of 未设置 / 默认对话.
      await tester.pumpWidget(_wrap(store: h.store, app: h.app, work: work, child: const DefaultModelsPage()));
      await _frames(tester);
      final chatModelTile = find.ancestor(of: find.text('对话模型'), matching: find.byType(ListTile));
      expect(chatModelTile, findsOneWidget);
      expect(find.descendant(of: chatModelTile, matching: find.text('未设置')), findsNothing);
      expect(find.descendant(of: chatModelTile, matching: find.textContaining('GPT Demo')), findsOneWidget);
      expect(find.text('默认对话'), findsNothing);

      // 2. pickModel hides 跟随默认 even when allowNone: true is passed.
      await tester.pumpWidget(
        _wrap(
          store: h.store,
          app: h.app,
          work: work,
          child: Builder(
            builder: (ctx) => Scaffold(
              body: Center(
                child: FilledButton(onPressed: () => pickModel(ctx, allowNone: true), child: const Text('PICK_MODEL')),
              ),
            ),
          ),
        ),
      );
      await _frames(tester);
      await tester.tap(find.text('PICK_MODEL'));
      await _frames(tester);
      expect(find.text('跟随默认'), findsNothing);
      expect(find.text('GPT Demo'), findsOneWidget);

      // 3. WorkNodeDetailPage removes node-detail-model-tile / 节点默认模型.
      tester.view.physicalSize = const Size(1280, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        _wrap(
          store: h.store,
          app: h.app,
          work: work,
          child: const WorkNodeDetailPage(nodeId: 'node-1'),
        ),
      );
      await _frames(tester);
      expect(find.byKey(const ValueKey('node-detail-model-tile')), findsNothing);
      expect(find.text('节点默认模型'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('Spurious folder prevention, Rename/Edit dir browser, Storage separation & orphan adoption', () {
    test('WorkSession.fromJson canonicalizes scratch paths, workspace_id, and trailing slashes', () {
      final scratch1 = WorkSession.fromJson({
        'id': 'a',
        'workspace_path': '/srv/mewhub/data/scratch/',
        'workspace_name': 'No Project',
      });
      final scratch2 = WorkSession.fromJson({'id': 'b', 'workspace_id': '_none', 'workspace_path': '/tmp/x'});
      final byId = WorkSession.fromJson({
        'id': 'c',
        'workspace_id': 'ws_default',
        'workspace_path': '/home/mew/proj/',
        'workspace_name': 'Default',
      });
      final trailingSlash = WorkSession.fromJson({'id': 'd', 'workspace_path': '/home/mew/proj/'});

      expect(scratch1.isNoProject, isTrue);
      expect(scratch1.workspacePath, '_none');
      expect(scratch1.workspaceName, '');
      expect(scratch2.isNoProject, isTrue);
      expect(byId.workspacePath, 'ws_default');
      expect(trailingSlash.workspacePath, '/home/mew/proj');
    });

    testWidgets('WorkDrawerPanel merges No Project, ws_default & trailing-slash paths without duplicate folders', (
      tester,
    ) async {
      final h = await tester.runAsync(_createHarness);
      final node = WorkNode(id: 'node-1', name: 'Tokyo VPS', address: 'tokyo.example.com');
      final work = _V23FakeWorkState(
        store: h!.store,
        db: h.db,
        nodes: [node],
        workspaces: const [WorkWorkspaceInfo(id: 'ws_default', name: 'Primary', path: '/srv/primary')],
        sessions: [
          WorkSession(
            id: 's1',
            nodeId: node.id,
            workspacePath: '/srv/mewhub/data/scratch/',
            workspaceName: 'No Project',
            title: 'Scratch 1',
          ),
          WorkSession(id: 's2', nodeId: node.id, workspacePath: '_none', title: 'Scratch 2'),
          WorkSession(id: 's3', nodeId: node.id, workspacePath: 'ws_default', title: 'By ID'),
          WorkSession(id: 's4', nodeId: node.id, workspacePath: '/srv/primary/', title: 'By Slash Path'),
        ],
      );
      addTearDown(() async {
        work.dispose();
        await tester.runAsync(() async {
          h.app.dispose();
          await h.store.flush();
          h.store.dispose();
          await h.db.close();
          if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
        });
      });

      await tester.pumpWidget(
        _wrap(
          store: h.store,
          app: h.app,
          work: work,
          child: Scaffold(
            body: SizedBox(width: 320, child: WorkDrawerPanel(embedded: true, onClose: () {})),
          ),
        ),
      );
      await _frames(tester);

      expect(find.byKey(const ValueKey('work-folder-ws_default')), findsOneWidget);
      expect(find.byKey(const ValueKey('work-folder-_none')), findsNothing);
      expect(find.byKey(const ValueKey('work-sidebar-conversations-header')), findsOneWidget);
      expect(find.text('Scratch 1'), findsOneWidget);
      expect(find.text('Scratch 2'), findsOneWidget);
      expect(find.byKey(const ValueKey('work-folder-/srv/primary')), findsNothing);
      expect(find.byKey(const ValueKey('work-folder-/srv/mewhub/data/scratch')), findsNothing);
      expect(find.text('No Project'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('showRenameProjectDialog & showEditProjectSheet (dir browser + moveFiles) update workspace', (
      tester,
    ) async {
      final h = await tester.runAsync(_createHarness);
      final node = WorkNode(id: 'node-1', name: 'Tokyo VPS', address: 'tokyo.example.com');
      const ws = WorkWorkspaceInfo(id: 'ws-1', name: 'OldName', path: '/home/mew/workspaces/old');
      final work = _V23FakeWorkState(store: h!.store, db: h.db, nodes: [node], workspaces: const [ws]);
      addTearDown(() async {
        work.dispose();
        await tester.runAsync(() async {
          h.app.dispose();
          await h.store.flush();
          h.store.dispose();
          await h.db.close();
          if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
        });
      });

      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        _wrap(
          store: h.store,
          app: h.app,
          work: work,
          child: Builder(
            builder: (ctx) => Scaffold(
              body: Column(
                children: [
                  FilledButton(onPressed: () => showRenameProjectDialog(ctx, work, ws), child: const Text('RENAME')),
                  FilledButton(onPressed: () => showEditProjectSheet(ctx, work, ws), child: const Text('EDIT')),
                ],
              ),
            ),
          ),
        ),
      );
      await _frames(tester);

      // Rename dialog
      await tester.tap(find.text('RENAME'));
      await _frames(tester);
      await tester.enterText(find.byKey(const ValueKey('rename-project-name')), 'NewName');
      await tester.tap(find.byKey(const ValueKey('rename-project-submit')));
      await _frames(tester);
      expect(work.updateWorkspaceCalls.single.name, 'NewName');

      // Edit dialog: dir browser + moveFiles toggle
      await tester.tap(find.text('EDIT'));
      await _frames(tester);
      await tester.tap(find.byKey(const ValueKey('edit-project-browse-dir')));
      await _pumpUntil(tester, () => find.text('alpha-repo').evaluate().isNotEmpty);
      expect(find.text('Git'), findsOneWidget);
      await tester.tap(find.text('alpha-repo'));
      await _frames(tester);
      await tester.tap(find.text('选择当前目录'));
      await _frames(tester);

      // Entering a different path reveals moveFiles toggle and hides/disables createIfMissing when enabled.
      await tester.enterText(find.byKey(const ValueKey('edit-project-path')), '/home/mew/workspaces/alpha-new');
      await _frames(tester);
      expect(find.byKey(const ValueKey('edit-project-move-files')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('edit-project-move-files')));
      await _frames(tester);
      await tester.tap(find.byKey(const ValueKey('edit-project-submit')));
      await _frames(tester);

      expect(work.updateWorkspaceCalls, hasLength(2));
      expect(work.updateWorkspaceCalls.last.path, '/home/mew/workspaces/alpha-new');
      expect(work.updateWorkspaceCalls.last.moveFiles, isTrue);
      expect(work.updateWorkspaceCalls.last.createIfMissing, isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets('DataManagementPage separates remote/local scopes and shows adopt/purge actions for orphan projects', (
      tester,
    ) async {
      final h = await tester.runAsync(_createHarness);
      await tester.runAsync(() async {
        await h!.db.saveConversation(Conversation(id: 'lc-1', title: 'Local Only Chat', assistantId: 'default'));
        await h.app.refreshList();
      });
      final node = WorkNode(id: 'node-1', name: 'Tokyo VPS', address: 'tokyo.example.com');
      final work = _V23FakeWorkState(
        store: h!.store,
        db: h.db,
        nodes: [node],
        overview: const WorkStorageOverview(
          dataDirBytes: 512 * 1024 * 1024,
          dbBytes: 8 * 1024 * 1024,
          blobsBytes: 16 * 1024 * 1024,
          stagingBytes: 0,
          runtimesBytes: 64 * 1024 * 1024,
          scratchBytes: 0,
          workspacesTotalBytes: 256 * 1024 * 1024,
          diskTotalBytes: 50 * 1024 * 1024 * 1024,
          diskFreeBytes: 25 * 1024 * 1024 * 1024,
          workspaces: [
            WorkWorkspaceStorageInfo(
              id: 'ws-reg',
              name: 'Registered App',
              path: '/home/mew/workspaces/reg',
              exists: true,
              sizeBytes: 128 * 1024 * 1024,
              registered: true,
              source: 'registered',
            ),
            WorkWorkspaceStorageInfo(
              id: 'orphan-key',
              name: 'Orphan Dir',
              path: '/home/mew/workspaces/orphan',
              exists: true,
              sizeBytes: 128 * 1024 * 1024,
              registered: false,
              source: 'discovered_dir',
            ),
          ],
        ),
      );
      addTearDown(() async {
        work.dispose();
        await tester.runAsync(() async {
          h.app.dispose();
          await h.store.flush();
          h.store.dispose();
          await h.db.close();
          if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
        });
      });

      tester.view.physicalSize = const Size(1280, 960);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        _wrap(
          store: h.store,
          app: h.app,
          work: work,
          child: const DataManagementPage(initialScope: StorageScope.remote),
        ),
      );
      await _pumpUntil(tester, () => find.text('Registered App').evaluate().isNotEmpty);

      expect(find.byKey(const ValueKey('storage-new-project-btn')), findsOneWidget);
      expect(find.text('未登记目录'), findsOneWidget);
      expect(find.byKey(const ValueKey('ws-adopt-orphan-key')), findsOneWidget);
      expect(find.byKey(const ValueKey('ws-purge-orphan-orphan-key')), findsOneWidget);
      expect(find.text('Local Only Chat'), findsNothing);

      // Switching to Local isolates local chat data and hides remote cards.
      await tester.tap(find.byKey(const ValueKey('storage-scope-local')));
      await _pumpUntil(tester, () => find.byType(BarChart).evaluate().isNotEmpty);
      expect(find.text('Local Only Chat'), findsOneWidget);
      expect(find.text('Registered App'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('Desktop performance invariants', () {
    testWidgets('AmbientBackground is a static StatelessWidget with no Ticker/AnimationController', (tester) async {
      const widget = AmbientBackground(child: SizedBox(width: 100, height: 100));
      expect(widget, isA<StatelessWidget>());

      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: const Scaffold(body: widget),
        ),
      );
      await _frames(tester);
      expect(find.descendant(of: find.byWidget(widget), matching: find.byType(AnimatedBuilder)), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('ChatPage uses chat-top-fade-overlay DecoratedBox instead of ShaderMask', (tester) async {
      final h = await tester.runAsync(_createHarness);
      final work = _V23FakeWorkState(store: h!.store, db: h.db, nodes: const []);
      addTearDown(() async {
        work.dispose();
        await tester.runAsync(() async {
          h.app.dispose();
          await h.store.flush();
          h.store.dispose();
          await h.db.close();
          if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
        });
      });

      await tester.pumpWidget(_wrap(store: h.store, app: h.app, work: work, child: const ChatPage()));
      await _frames(tester);
      expect(find.byKey(const ValueKey('chat-top-fade')), findsOneWidget);
      expect(find.byKey(const ValueKey('chat-top-fade-overlay')), findsOneWidget);
      expect(find.byType(ShaderMask), findsNothing);
      expect(tester.takeException(), isNull);
    });

    test('WorkEventReducer silently filters worker_idle_sleep notices', () {
      final reduced = WorkEventReducer.reduce(const [
        WorkEvent(
          eventId: 'idle-1',
          sessionId: 's1',
          seq: 1,
          tsMs: 1000,
          type: 'system.notice',
          payload: {'code': 'worker_idle_sleep', 'message': 'Worker paused'},
        ),
        WorkEvent(
          eventId: 'idle-2',
          sessionId: 's1',
          seq: 2,
          tsMs: 1100,
          type: 'system.notice',
          payload: {'message': 'Codex worker entered idle sleep to conserve memory.'},
        ),
        WorkEvent(
          eventId: 'ok-1',
          sessionId: 's1',
          seq: 3,
          tsMs: 1200,
          type: 'system.notice',
          payload: {'code': 'info', 'message': 'Keep this notice'},
        ),
      ]);
      final notices = reduced.entries.whereType<SystemNoticeEntry>().toList();
      expect(notices.map((e) => e.message), ['Keep this notice']);
    });
  });

  group(r'Codex 0.180.0 parity (slash, user_input Q&A, composer attach/@/$, sandbox network)', () {
    test('/undo, /shell, /ps are present in kWorkNativeSlashCommands and parse commands & aliases', () {
      final byId = {for (final cmd in kWorkNativeSlashCommands) cmd.id: cmd};
      expect(byId[WorkSlashCommandId.undo]?.name, 'undo');
      expect(byId[WorkSlashCommandId.shell]?.name, 'shell');
      expect(byId[WorkSlashCommandId.ps]?.name, 'ps');

      final cases = <(String, WorkSlashCommandId, String)>[
        ('/undo', WorkSlashCommandId.undo, ''),
        ('/revert', WorkSlashCommandId.undo, ''),
        ('/shell ls -la', WorkSlashCommandId.shell, 'ls -la'),
        ('/sh pwd', WorkSlashCommandId.shell, 'pwd'),
        ('/exec echo hi', WorkSlashCommandId.shell, 'echo hi'),
        ('/ps', WorkSlashCommandId.ps, ''),
        ('/terminals', WorkSlashCommandId.ps, ''),
        ('/bg', WorkSlashCommandId.ps, ''),
      ];
      for (final (raw, expectedId, expectedArgs) in cases) {
        final parsed = parseWorkSlashInput(raw);
        expect(parsed.kind, WorkSlashInvocationKind.nativeCommand, reason: raw);
        expect(parsed.command?.id, expectedId, reason: raw);
        expect(parsed.args, expectedArgs, reason: raw);
      }
    });

    testWidgets('ApprovalDock renders interactive user_input Q&A card, submits answers, and handles skip', (
      tester,
    ) async {
      String? lastId;
      WorkApprovalDecision? lastDecision;
      Map<String, List<String>>? lastAnswers;

      const req = WorkApprovalRequest(
        approvalId: 'ap-ui-1',
        sessionId: 's1',
        kind: 'user_input',
        riskLevel: WorkRiskLevel.l0,
        title: 'Choose deploy target',
        questions: [
          WorkUserInputQuestion(
            id: 'env',
            header: 'Environment',
            question: 'Which environment should be targeted?',
            options: [
              WorkUserInputOption(label: 'Staging', description: 'Pre-production'),
              WorkUserInputOption(label: 'Prod', description: 'Live traffic'),
            ],
          ),
          WorkUserInputQuestion(id: 'note', header: 'Note', question: 'Optional release note?', isOther: true),
        ],
        seq: 1,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: Scaffold(
            body: ApprovalDock(
              approvals: const [req],
              onRespond: (id, decision, {rulePattern, feedback, answers}) async {
                lastId = id;
                lastDecision = decision;
                lastAnswers = answers;
              },
            ),
          ),
        ),
      );
      await _frames(tester);

      expect(find.byKey(const ValueKey('approval-user-input-card')), findsOneWidget);
      await tester.tap(find.text('Staging'));
      await tester.enterText(find.byKey(const ValueKey('approval-user-input-field-ap-ui-1-note')), 'ship it');
      await _frames(tester);
      await tester.tap(find.byKey(const ValueKey('approval-user-input-submit')));
      await _frames(tester);

      expect(lastId, 'ap-ui-1');
      expect(lastDecision, WorkApprovalDecision.allowOnce);
      expect(lastAnswers, {
        'env': ['Staging'],
        'note': ['ship it'],
      });

      const skipReq = WorkApprovalRequest(
        approvalId: 'ap-ui-2',
        sessionId: 's1',
        kind: 'user_input',
        riskLevel: WorkRiskLevel.l0,
        title: 'Skip test',
        questions: [WorkUserInputQuestion(id: 'q', question: 'Proceed?')],
        seq: 2,
      );

      lastId = null;
      lastDecision = null;
      lastAnswers = null;
      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: Scaffold(
            body: ApprovalDock(
              approvals: const [skipReq],
              onRespond: (id, decision, {rulePattern, feedback, answers}) async {
                lastId = id;
                lastDecision = decision;
                lastAnswers = answers;
              },
            ),
          ),
        ),
      );
      await _frames(tester);

      await tester.tap(find.byKey(const ValueKey('approval-user-input-skip')));
      await _frames(tester);
      expect(lastId, 'ap-ui-2');
      expect(lastDecision, WorkApprovalDecision.deny);
      expect(lastAnswers, isNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets('WorkComposer supports attach button, ready attachment send, @file mention, and \$skill palette', (
      tester,
    ) async {
      var pickTapped = 0;
      String? removedId;
      final sent = <String>[];

      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          builder: (ctx, c) => MediaQuery(data: MediaQuery.of(ctx).copyWith(disableAnimations: true), child: c!),
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: WorkComposer(
                isRunning: false,
                isOnline: true,
                modelLabel: 'gpt-5',
                onSend: (text) async => sent.add(text),
                onSteer: (_) async {},
                onKillSwitch: () {},
                onPickModel: () {},
                onPickAttachment: () => pickTapped++,
                onRemoveAttachment: (id) => removedId = id,
                pendingAttachments: const [
                  WorkComposerAttachment(
                    id: 'att-1',
                    filename: 'diagram.png',
                    remotePath: '/srv/uploads/diagram.png',
                    isImage: true,
                  ),
                ],
                workspaceFiles: const ['lib/main.dart', 'lib/app_router.dart', 'README.md'],
                availableSkills: const [
                  WorkSkillInfo(slug: 'review-pr', name: 'Review PR', description: 'Check diffs', enabled: true),
                  WorkSkillInfo(slug: 'secret-disabled', name: 'Disabled', enabled: false),
                ],
              ),
            ),
          ),
        ),
      );
      await _frames(tester);

      expect(find.byKey(const ValueKey('work-composer-attach')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('work-composer-attach')));
      await _frames(tester);
      expect(pickTapped, 1);

      expect(find.text('diagram.png'), findsOneWidget);
      // Ready attachment enables Send even when text input is empty.
      await tester.tap(find.byKey(const ValueKey('work-composer-send')));
      await _frames(tester);
      expect(sent, ['']);

      await tester.tap(find.byIcon(Icons.close_rounded));
      await _frames(tester);
      expect(removedId, 'att-1');

      // @file mention palette filters workspaceFiles and inserts `@path `.
      final input = find.byKey(const ValueKey('work-composer-input'));
      await tester.enterText(input, 'check @router');
      await _frames(tester);
      expect(find.byKey(const ValueKey('work-mention-palette')), findsOneWidget);
      expect(find.text('app_router.dart'), findsOneWidget);
      expect(find.text('README.md'), findsNothing);
      await tester.tap(find.text('app_router.dart'));
      await _frames(tester);
      expect(tester.widget<TextField>(input).controller?.text, 'check @lib/app_router.dart ');

      // $skill mention palette filters enabled skills only and inserts `$slug `.
      await tester.enterText(input, r'run $');
      await _frames(tester);
      expect(find.byKey(const ValueKey('work-skill-palette')), findsOneWidget);
      expect(find.text(r'$review-pr'), findsOneWidget);
      expect(find.text(r'$secret-disabled'), findsNothing);
      await tester.enterText(input, r'run $rev');
      await _frames(tester);
      await tester.tap(find.text(r'$review-pr'));
      await _frames(tester);
      expect(tester.widget<TextField>(input).controller?.text, r'run $review-pr ');
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'showEditProjectSheet omits sandbox network switch; WorkNodeDetailPage exposes node-level switch defaulting to true',
      (tester) async {
        final h = await tester.runAsync(_createHarness);
        final transport = _V23FakeTransport();
        final node = WorkNode(id: 'node-1', name: 'Tokyo VPS', address: 'tokyo.example.com');
        expect(node.sandboxNetwork, isTrue);
        const ws = WorkWorkspaceInfo(
          id: 'ws-net',
          name: 'NetProj',
          path: '/home/mew/workspaces/net',
          sandboxNetwork: false,
        );
        final work = _V23FakeWorkState(
          store: h!.store,
          db: h.db,
          nodes: [node],
          workspaces: const [ws],
          fakeTransport: transport,
        );
        addTearDown(() async {
          work.dispose();
          await tester.runAsync(() async {
            h.app.dispose();
            await h.store.flush();
            h.store.dispose();
            await h.db.close();
            if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
          });
        });

        tester.view.physicalSize = const Size(1280, 1400);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          _wrap(
            store: h.store,
            app: h.app,
            work: work,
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
        expect(find.byKey(const ValueKey('edit-project-sandbox-network')), findsNothing);
        expect(find.byKey(const ValueKey('edit-project-engine')), findsNothing);
        expect(find.byKey(const ValueKey('edit-project-policy')), findsOneWidget);

        // Close dialog before mounting WorkNodeDetailPage so Scrollable.first resolves to the page list.
        await tester.tapAt(const Offset(10, 10));
        await _frames(tester);

        await tester.pumpWidget(
          _wrap(
            store: h.store,
            app: h.app,
            work: work,
            child: const WorkNodeDetailPage(nodeId: 'node-1'),
          ),
        );
        await _frames(tester);

        final engineNav = find.byKey(const ValueKey('node-settings-nav-engine'));
        await tester.scrollUntilVisible(engineNav, 300, scrollable: find.byType(Scrollable).first);
        await _frames(tester);
        await tester.tap(engineNav);
        await _frames(tester);

        final nodeSwitch = find.byKey(const ValueKey('node-detail-sandbox-network-switch'));
        await tester.scrollUntilVisible(nodeSwitch, 300, scrollable: find.byType(Scrollable).last);
        await _frames(tester);
        expect(nodeSwitch, findsOneWidget);
        expect(tester.widget<SwitchListTile>(nodeSwitch).value, isTrue);

        await tester.tap(nodeSwitch);
        await _frames(tester);
        expect(tester.widget<SwitchListTile>(nodeSwitch).value, isFalse);
        expect(work.setSandboxNetworkCalls, [(nodeId: 'node-1', enabled: false)]);
        expect(transport.sandboxNetworkUpdates, [false]);
        expect(tester.takeException(), isNull);
      },
    );
  });
}
