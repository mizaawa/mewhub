import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/ai/provider_config.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/data/database.dart';
import 'package:mewhub/state/app_state.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/state/tts.dart';
import 'package:mewhub/ui/chat/chat_drawer.dart';
import 'package:mewhub/ui/chat/model_picker.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/ui/widgets/common.dart';
import 'package:mewhub/ui/widgets/desktop_layout.dart';
import 'package:mewhub/ui/widgets/mew_dropdown.dart';
import 'package:mewhub/ui/work/work_composer.dart';
import 'package:mewhub/ui/work/work_drawer_panel.dart';
import 'package:mewhub/ui/work/work_header.dart';
import 'package:mewhub/ui/work/work_node_detail_page.dart';
import 'package:mewhub/ui/work/work_page.dart';
import 'package:mewhub/ui/work/work_tool_cards.dart';
import 'package:mewhub/ui/work/workspace_shell.dart';
import 'package:mewhub/work/work.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Harness {
  _Harness({required this.tmpDir, required this.store, required this.db, required this.app});

  final Directory tmpDir;
  final SettingsStore store;
  final AppDatabase db;
  final AppState app;
}

Future<_Harness> _createHarness() async {
  final tmpDir = await Directory.systemTemp.createTemp('mewhub_v231_');
  AppPaths.support = tmpDir;
  AppPaths.cache = tmpDir;
  await AppPaths.files.create(recursive: true);
  FlutterSecureStorage.setMockInitialValues({});
  final store = await SettingsStore.load();
  store.update((s) => s.copyWith(language: AppLang.zh, onboarded: true));
  await store.flush();
  I18n.apply(AppLang.zh);
  final db = await AppDatabase.open(p.join(tmpDir.path, 'mewhub.db'));
  final app = AppState(store: store, db: db);
  await app.init();
  return _Harness(tmpDir: tmpDir, store: store, db: db, app: app);
}

Future<void> _disposeHarness(WidgetTester tester, _Harness h) async {
  await tester.runAsync(() async {
    h.app.dispose();
    await h.store.flush();
    h.store.dispose();
    await h.db.close();
    if (await h.tmpDir.exists()) {
      await h.tmpDir.delete(recursive: true);
    }
  });
}

Widget _wrap({
  required SettingsStore store,
  required AppState app,
  required WorkAppState work,
  required Widget child,
  ThemeData? theme,
  MediaQueryData? mediaQuery,
}) {
  Widget appWidget = MultiProvider(
    providers: [
      ChangeNotifierProvider<SettingsStore>.value(value: store),
      ChangeNotifierProvider<AppState>.value(value: app),
      ChangeNotifierProvider<WorkAppState>.value(value: work),
      ChangeNotifierProvider(create: (_) => TtsService()),
    ],
    child: MaterialApp(debugShowCheckedModeBanner: false, theme: theme ?? MewTheme.light(0), home: child),
  );
  if (mediaQuery != null) {
    appWidget = MediaQuery(data: mediaQuery, child: appWidget);
  }
  return appWidget;
}

Future<void> _frames(WidgetTester tester, [int count = 10]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 24));
  }
}

class _StreamingFakeTransport extends Fake implements WorkTransportClient {
  _StreamingFakeTransport({required this.node, this.livePackVersion = '2.3.0'});

  @override
  final WorkNode node;
  String livePackVersion;
  bool _connected = true;
  final StreamController<WorkEvent> _events = StreamController<WorkEvent>.broadcast();

  void emitEvent(WorkEvent event) => _events.add(event);

  @override
  bool get isConnected => _connected;

  @override
  Stream<WorkEvent> get events => _events.stream;

  @override
  Future<void> connect() async {
    _connected = true;
  }

  @override
  Future<void> close() async {
    _connected = false;
  }

  @override
  Future<WorkNodeCapabilities> fetchCapabilities() async => WorkNodeCapabilities(
    nodeId: node.id,
    nodeName: node.name,
    protocolVersion: 1,
    securityTier: WorkSecurityTier.tierB,
    vaultMode: 'machine_sealed',
    packVersion: livePackVersion,
  );

  @override
  Future<List<WorkWorkspaceInfo>> listWorkspaces() async => const [];

  @override
  Future<List<WorkSkillInfo>> listSkills({String? workspaceId}) async => const [];

  @override
  Future<WorkVaultSyncStatus> fetchSyncStatus() async => const WorkVaultSyncStatus();

  @override
  Future<WorkNodeMetrics> fetchNodeMetrics() async => const WorkNodeMetrics();

  Future<void> disposeController() async {
    await _events.close();
  }
}

class _NodeDetailFakeWorkState extends WorkAppState {
  _NodeDetailFakeWorkState({required super.store, required super.db, required List<WorkNode> nodes, this._syncStatus})
    : _nodes = List<WorkNode>.from(nodes);

  final List<WorkNode> _nodes;
  final WorkVaultSyncStatus? _syncStatus;
  final List<({String nodeId, bool fullSnapshot})> syncCalls = [];

  @override
  List<WorkNode> get nodes => List.unmodifiable(_nodes);

  @override
  String? get activeNodeId => _nodes.isEmpty ? null : _nodes.first.id;

  @override
  WorkNode? get activeNode => _nodes.isEmpty ? null : _nodes.first;

  @override
  WorkConnectionState connectionStateFor(String nodeId) => WorkConnectionState.connected;

  @override
  int? latencyFor(String nodeId) => 18;

  @override
  WorkVaultSyncStatus? syncStatusFor(String nodeId) => _syncStatus;

  @override
  Future<WorkVaultSyncStatus> fetchSyncStatus(String nodeId) async => _syncStatus ?? const WorkVaultSyncStatus();

  @override
  Future<WorkNodeMetrics> fetchNodeMetrics(String nodeId) async => const WorkNodeMetrics();

  @override
  Future<WorkSyncResult> syncNodeNow(String nodeId, {bool fullSnapshot = false}) async {
    syncCalls.add((nodeId: nodeId, fullSnapshot: fullSnapshot));
    return WorkSyncResult(nodeId: nodeId, revision: 2, pushedEntityCount: 1, isDelta: !fullSnapshot);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() {
    WorkDrawerPanel.resetPersistedStateForTest();
  });

  tearDown(() {
    WorkDrawerPanel.resetPersistedStateForTest();
  });

  group('v2.3.1 sub-agent consolidation & sorting', () {
    test('sortWorkAgentsForDisplay puts running first and completed newest-first', () {
      final sorted = sortWorkAgentsForDisplay(const [
        WorkAgentInfo(
          agentId: 'done-old',
          sessionId: 's',
          name: 'old',
          status: 'completed',
          updatedAtMs: 100,
          completedAtMs: 100,
        ),
        WorkAgentInfo(
          agentId: 'run-slow',
          sessionId: 's',
          name: 'run-slow',
          status: 'running',
          startedAtMs: 50,
          updatedAtMs: 200,
        ),
        WorkAgentInfo(
          agentId: 'done-new',
          sessionId: 's',
          name: 'new',
          status: 'completed',
          updatedAtMs: 500,
          completedAtMs: 500,
        ),
        WorkAgentInfo(
          agentId: 'run-fast',
          sessionId: 's',
          name: 'run-fast',
          status: 'running',
          startedAtMs: 80,
          updatedAtMs: 350,
        ),
      ]);

      expect(sorted.map((a) => a.agentId).toList(), ['run-fast', 'run-slow', 'done-new', 'done-old']);
    });

    testWidgets('agent_main is filtered across 2 turns (0 WorkAgentGroupCards)', (tester) async {
      final h = await tester.runAsync(_createHarness);
      final work = WorkAppState(store: h!.store, db: h.db);
      addTearDown(() async {
        work.dispose();
        await _disposeHarness(tester, h);
      });

      tester.view.physicalSize = const Size(420, 840);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      late WorkSessionController ctrl;
      await tester.runAsync(() async {
        await work.init(autoConnect: false);
        final node = WorkNode(id: 'node-main', name: 'Main VPS', address: 'main.example.com');
        await work.saveNode(node);
        ctrl = await work.createSession(nodeId: node.id, workspacePath: '_none', title: 'Main Agent Filter');
        await ctrl.applyBatchEvents([
          WorkEvent(
            eventId: 'u1',
            sessionId: ctrl.session.id,
            seq: 1,
            tsMs: 1000,
            type: 'turn.started',
            turnId: 't1',
            payload: const {'prompt': 'Turn 1 prompt'},
          ),
          WorkEvent(
            eventId: 'a1',
            sessionId: ctrl.session.id,
            seq: 2,
            tsMs: 1010,
            type: 'agent.spawned',
            turnId: 't1',
            payload: const {
              'agent_id': 'agent_main',
              'name': 'Primary Agent',
              'role': 'coordinator',
              'status': 'running',
            },
          ),
          WorkEvent(
            eventId: 'm1',
            sessionId: ctrl.session.id,
            seq: 3,
            tsMs: 1020,
            type: 'message.completed',
            turnId: 't1',
            payload: const {'text': 'Turn 1 reply'},
          ),
          WorkEvent(
            eventId: 'u2',
            sessionId: ctrl.session.id,
            seq: 4,
            tsMs: 2000,
            type: 'turn.started',
            turnId: 't2',
            payload: const {'text': 'Turn 2 prompt'},
          ),
          WorkEvent(
            eventId: 'a2',
            sessionId: ctrl.session.id,
            seq: 5,
            tsMs: 2010,
            type: 'agent.completed',
            turnId: 't2',
            payload: const {
              'agent_id': 'agent_main',
              'name': 'Primary Agent',
              'role': 'coordinator',
              'status': 'completed',
            },
          ),
          WorkEvent(
            eventId: 'm2',
            sessionId: ctrl.session.id,
            seq: 6,
            tsMs: 2020,
            type: 'message.completed',
            turnId: 't2',
            payload: const {'text': 'Turn 2 reply'},
          ),
        ]);
      });
      work.setMode(AppWorkspaceMode.work);

      await tester.pumpWidget(_wrap(store: h.store, app: h.app, work: work, child: const WorkPage()));
      await _frames(tester, 14);

      expect(find.byType(WorkAgentGroupCard), findsNothing);
      expect(find.text('Primary Agent'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'Ultra turn with interleaved reasoning/text and mismatched verifier turnId consolidates to 1 card per turn with zero cross-turn running bleed',
      (tester) async {
        final h = await tester.runAsync(_createHarness);
        final work = WorkAppState(store: h!.store, db: h.db);
        addTearDown(() async {
          work.dispose();
          await _disposeHarness(tester, h);
        });

        tester.view.physicalSize = const Size(420, 920);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        late WorkSessionController ctrl;
        await tester.runAsync(() async {
          await work.init(autoConnect: false);
          final node = WorkNode(id: 'node-u', name: 'Ultra VPS', address: 'ultra.example.com');
          await work.saveNode(node);
          ctrl = await work.createSession(nodeId: node.id, workspacePath: '_none', title: 'Ultra Consolidation');
          await ctrl.applyBatchEvents([
            // Turn 1: completed planner + interleaved reasoning + assistant text + verifier with mismatched turnId.
            WorkEvent(
              eventId: 'u1',
              sessionId: ctrl.session.id,
              seq: 1,
              tsMs: 1000,
              type: 'turn.started',
              turnId: 't1',
              payload: const {'text': 'Turn 1 Ultra task'},
            ),
            WorkEvent(
              eventId: 't1-ag1',
              sessionId: ctrl.session.id,
              seq: 2,
              tsMs: 1010,
              type: 'agent.completed',
              turnId: 't1',
              payload: const {'agent_id': 'ag-plan', 'name': 'planner', 'role': 'planner', 'status': 'completed'},
            ),
            WorkEvent(
              eventId: 't1-rs1',
              sessionId: ctrl.session.id,
              seq: 3,
              tsMs: 1020,
              type: 'reasoning.completed',
              turnId: 't1',
              payload: const {'item_id': 'rs1', 'text': 'Interleaved thought'},
            ),
            WorkEvent(
              eventId: 't1-m1',
              sessionId: ctrl.session.id,
              seq: 4,
              tsMs: 1030,
              type: 'message.completed',
              turnId: 't1',
              payload: const {'text': 'Interleaved interim text'},
            ),
            WorkEvent(
              eventId: 't1-ver',
              sessionId: ctrl.session.id,
              seq: 5,
              tsMs: 1040,
              type: 'agent.completed',
              turnId: 't1-verifier-mismatch',
              payload: const {'agent_id': 'ag-ver', 'name': 'verifier', 'role': 'verifier', 'status': 'completed'},
            ),
            // Turn 2: reuses ag-plan as running — must NOT bleed running status backward into Turn 1!
            WorkEvent(
              eventId: 'u2',
              sessionId: ctrl.session.id,
              seq: 6,
              tsMs: 2000,
              type: 'turn.started',
              turnId: 't2',
              payload: const {'text': 'Turn 2 Ultra task'},
            ),
            WorkEvent(
              eventId: 't2-ag1',
              sessionId: ctrl.session.id,
              seq: 7,
              tsMs: 2010,
              type: 'agent.spawned',
              turnId: 't2',
              payload: const {'agent_id': 'ag-plan', 'name': 'planner', 'role': 'planner', 'status': 'running'},
            ),
          ]);
        });
        work.setMode(AppWorkspaceMode.work);

        await tester.pumpWidget(_wrap(store: h.store, app: h.app, work: work, child: const WorkPage()));
        await _frames(tester, 14);

        final cards = tester.widgetList<WorkAgentGroupCard>(find.byType(WorkAgentGroupCard)).toList();
        expect(cards, hasLength(2));

        // Turn 1 card has both planner + verifier consolidated and ZERO running agents (no bleed from Turn 2).
        expect(cards[0].agents.map((a) => a.agentId).toSet(), {'ag-plan', 'ag-ver'});
        expect(cards[0].agents.any((a) => a.isActive), isFalse);

        // Turn 2 card has ag-plan running.
        expect(cards[1].agents.map((a) => a.agentId).toList(), ['ag-plan']);
        expect(cards[1].agents.single.isActive, isTrue);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('v2.3.1 sticky-header full width & Work header menu', () {
    testWidgets('Expanded WorkReasoningTile(hideHeader: true) fills full MewReadableColumn width', (tester) async {
      tester.view.physicalSize = const Size(960, 600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: Scaffold(
            body: MewReadableColumn(
              maxWidth: kReadableWorkMaxWidth,
              padding: EdgeInsets.zero,
              child: const WorkReasoningTile(
                hideHeader: true,
                expanded: true,
                entry: ReasoningEntry(
                  id: 'rs-full',
                  turnId: 't1',
                  seq: 1,
                  tsMs: 1000,
                  text: 'Short thought',
                  completed: true,
                ),
              ),
            ),
          ),
        ),
      );
      await _frames(tester, 4);

      final colWidth = tester.getSize(find.byType(MewReadableColumn)).width;
      final tileWidth = tester.getSize(find.byType(WorkReasoningTile)).width;
      // Should span the readable column width (not shrink-wrap around "Short thought").
      expect(tileWidth, greaterThanOrEqualTo(mathMinReadable(colWidth) - 1.0));
      expect(tester.takeException(), isNull);
    });

    testWidgets('WorkHeader overflow menu pins 子智能体 at top with dashed divider and removes legacy items', (
      tester,
    ) async {
      I18n.apply(AppLang.zh);
      String? picked;

      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: Scaffold(
            appBar: WorkHeader(
              title: 'Task',
              nodeName: 'Tokyo',
              workspaceLabel: 'MewHub',
              gitBranch: 'main',
              connectionState: WorkConnectionState.connected,
              hasSession: true,
              inInspector: false,
              activeAgentCount: 2,
              onNewSession: () {},
              onMenu: (action) => picked = action,
            ),
            body: const SizedBox.shrink(),
          ),
        ),
      );
      await _frames(tester, 4);

      await tester.tap(find.byKey(const ValueKey('work-header-more')));
      await _frames(tester, 10);

      expect(find.byKey(const ValueKey('work-menu')), findsOneWidget);
      expect(find.text('子智能体'), findsOneWidget);
      expect(find.byKey(const ValueKey('work-menu-agents-count')), findsOneWidget);
      expect(find.text('2'), findsOneWidget);
      expect(find.text('分叉任务 (Fork)'), findsOneWidget);
      expect(find.text('刷新同步'), findsOneWidget);
      expect(find.text('回滚检查点'), findsOneWidget);
      expect(find.text('紧急急停'), findsOneWidget);

      // Verify dashed divider is rendered below 子智能体 inside the menu.
      final menuScope = find.byKey(const ValueKey('work-menu'));
      expect(find.descendant(of: menuScope, matching: find.byType(CustomPaint)), findsWidgets);

      // Legacy removed menu items must be absent.
      expect(find.text('导出记录'), findsNothing);
      expect(find.text('检视器'), findsNothing);
      expect(find.text('节点监控'), findsNothing);
      expect(find.text('存储管理'), findsNothing);
      expect(find.text('节点详情'), findsNothing);

      // Verify order: 子智能体 is above 分叉任务 (Fork).
      expect(tester.getTopLeft(find.text('子智能体')).dy, lessThan(tester.getTopLeft(find.text('分叉任务 (Fork)')).dy));

      await tester.tap(find.text('子智能体'));
      await _frames(tester, 8);
      expect(picked, 'agents');
      expect(tester.takeException(), isNull);
    });
  });

  group('v2.3.1 cloud-scoped model_picker & WorkNodeDetailPage key update', () {
    testWidgets('pickModel strictly filters allowedProviderIds, supports remoteOnlyGroups, and calls onEmptyAction', (
      tester,
    ) async {
      final h = await tester.runAsync(_createHarness);
      final work = WorkAppState(store: h!.store, db: h.db);
      addTearDown(() async {
        work.dispose();
        await _disposeHarness(tester, h);
      });

      h.store.update(
        (s) => s.copyWith(
          providers: [
            ProviderConfig(
              id: 'local-only',
              name: 'Local Only Provider',
              kind: ProviderKind.openai,
              baseUrl: 'https://local.example.com/v1',
              models: [ModelConfig(modelId: 'local-secret-model', displayName: 'Local Secret Model')],
            ),
            ProviderConfig(
              id: 'imported-oa',
              name: 'Imported OpenAI',
              kind: ProviderKind.openai,
              baseUrl: 'https://api.openai.com/v1',
              models: [ModelConfig(modelId: 'gpt-5', displayName: 'GPT-5')],
            ),
          ],
        ),
      );
      await tester.runAsync(() => h.store.flush());

      String? selectedRef;
      var emptyActionCount = 0;

      await tester.pumpWidget(
        _wrap(
          store: h.store,
          app: h.app,
          work: work,
          child: Scaffold(
            body: Builder(
              builder: (ctx) => Column(
                children: [
                  ElevatedButton(
                    key: const ValueKey('open-scoped'),
                    onPressed: () async {
                      selectedRef = await pickModel(
                        ctx,
                        allowedProviderIds: const {'imported-oa'},
                        remoteOnlyGroups: const [
                          ModelPickerRemoteGroup(
                            providerId: 'remote-claude',
                            providerName: 'Remote Claude',
                            providerKind: 'anthropic',
                            modelIds: ['claude-sonnet-4'],
                          ),
                        ],
                      );
                    },
                    child: const Text('OPEN_SCOPED'),
                  ),
                  ElevatedButton(
                    key: const ValueKey('open-empty'),
                    onPressed: () async {
                      await pickModel(
                        ctx,
                        allowedProviderIds: const {},
                        emptyTitle: '云电脑暂无模型',
                        emptyActionLabel: '前往节点详情',
                        onEmptyAction: () => emptyActionCount++,
                      );
                    },
                    child: const Text('OPEN_EMPTY'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await _frames(tester, 4);

      // 1. Scoped picker: shows imported-oa & remote-claude, NEVER dumps local-only.
      await tester.tap(find.byKey(const ValueKey('open-scoped')));
      await _frames(tester, 12);
      expect(find.text('GPT-5'), findsOneWidget);
      expect(find.text('claude-sonnet-4'), findsOneWidget);
      expect(find.text('Local Secret Model'), findsNothing);
      expect(find.text('Local Only Provider'), findsNothing);

      // Selecting a remote model returns qualified providerId::modelId.
      await tester.tap(find.text('claude-sonnet-4'));
      await _frames(tester, 10);
      expect(selectedRef, 'remote-claude::claude-sonnet-4');

      // 2. Empty scoped picker invokes onEmptyAction without falling back to local providers.
      await tester.tap(find.byKey(const ValueKey('open-empty')));
      await _frames(tester, 12);
      expect(find.text('Local Secret Model'), findsNothing);
      expect(find.text('云电脑暂无模型'), findsOneWidget);
      await tester.tap(find.text('前往节点详情'));
      await _frames(tester, 10);
      expect(emptyActionCount, 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('WorkNodeDetailPage renders update-key button, saves API key, and triggers sync when toggle enabled', (
      tester,
    ) async {
      final h = await tester.runAsync(_createHarness);
      final node = WorkNode(id: 'node-k1', name: 'Tokyo VPS', address: 'tokyo.example.com');
      h!.store.update(
        (s) => s.copyWith(
          providers: [
            ProviderConfig(
              id: 'prov-oa',
              name: 'OpenAI',
              kind: ProviderKind.openai,
              baseUrl: 'https://api.openai.com/v1',
              apiKey: 'sk-old-1234',
              models: [ModelConfig(modelId: 'gpt-5', displayName: 'GPT-5')],
            ),
          ],
          work: s.work.copyWith(
            syncedProvidersByNode: const {
              'node-k1': ['prov-oa'],
            },
          ),
        ),
      );
      await tester.runAsync(() => h.store.flush());

      final work = _NodeDetailFakeWorkState(
        store: h.store,
        db: h.db,
        nodes: [node],
        syncStatus: const WorkVaultSyncStatus(
          providers: [
            WorkVaultProviderInventory(
              id: 'prov-oa',
              name: 'OpenAI',
              kind: 'openai',
              baseUrl: 'https://api.openai.com/v1',
              keyCount: 1,
              maskedKeys: ['sk-old-****'],
              models: ['gpt-5'],
            ),
          ],
        ),
      );
      addTearDown(() async {
        work.dispose();
        await _disposeHarness(tester, h);
      });

      tester.view.physicalSize = const Size(420, 960);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        _wrap(
          store: h.store,
          app: h.app,
          work: work,
          child: WorkNodeDetailPage(nodeId: node.id),
        ),
      );
      await _frames(tester, 12);

      final apiKeysNav = find.byKey(const ValueKey('node-settings-nav-api-keys'));
      await tester.scrollUntilVisible(apiKeysNav, 240, scrollable: find.byType(Scrollable).first);
      await _frames(tester, 6);
      await tester.tap(apiKeysNav);
      await _frames(tester, 12);

      final updateBtn = find.byKey(const ValueKey('node-provider-update-key-prov-oa'));
      await tester.scrollUntilVisible(updateBtn, 240, scrollable: find.byType(Scrollable).last);
      await _frames(tester, 6);
      expect(updateBtn, findsOneWidget);

      await tester.tap(updateBtn);
      await _frames(tester, 10);

      final syncToggle = find.byKey(const ValueKey('node-update-key-sync-toggle'));
      expect(syncToggle, findsOneWidget);
      expect(tester.widget<SwitchListTile>(syncToggle).value, isTrue);

      await tester.enterText(find.byType(TextField).last, 'sk-new-9999');
      await tester.tap(find.byKey(const ValueKey('node-update-key-save-btn')));
      await _frames(tester, 12);
      await tester.runAsync(() => h.store.flush());

      final savedProvider = h.store.value.providers.firstWhere((p) => p.id == 'prov-oa');
      expect(savedProvider.apiKey, 'sk-new-9999');
      expect(work.syncCalls, hasLength(1));
      expect(work.syncCalls.single.nodeId, 'node-k1');
      expect(work.syncCalls.single.fullSnapshot, isTrue);
      expect(tester.takeException(), isNull);
    });
  });

  group('v2.3.1 server update progress 98% stuck guard', () {
    test(
      'stale restarting (0.98) cannot overwrite updated (1.0); live packVersion completes restarting -> updated',
      () async {
        final h = await _createHarness();
        final node = WorkNode(id: 'node-up', name: 'Upgrade VPS', address: 'up.example.com', packVersion: '2.3.0');
        late _StreamingFakeTransport transport;

        final work = WorkAppState(
          store: h.store,
          db: h.db,
          transportFactory:
              ({
                required WorkNode node,
                required WorkNodeSecrets secrets,
                proxy,
                bool direct = false,
                onTokenRefreshed,
                onLatencyMeasured,
                onConnectionStateChanged,
              }) {
                transport = _StreamingFakeTransport(node: node, livePackVersion: '2.3.0');
                return transport;
              },
        );

        try {
          await work.init(autoConnect: false);
          await work.saveNode(node);
          await h.store.saveWorkNodeSecrets(
            node.id,
            const WorkNodeSecrets(deviceId: 'dev-1', deviceEd25519PrivB64: 'cHJpdg==', accessToken: 'tok-1'),
          );
          await work.connectNode(node.id);

          // 1. Emit restarting at 98%.
          transport.emitEvent(
            const WorkEvent(
              eventId: 'up-1',
              sessionId: '_node',
              seq: 1,
              tsMs: 1000,
              type: 'pack.update_progress',
              payload: {'stage': 'restarting', 'progress': 0.98, 'version': '2.3.1', 'message': 'Restarting'},
            ),
          );
          for (var i = 0; i < 40 && work.updateProgressFor(node.id)?.stage != 'restarting'; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 25));
          }
          expect(work.updateProgressFor(node.id)?.stage, 'restarting');
          expect(work.updateProgressFor(node.id)?.progress, 0.98);

          // 2. Live packVersion reaching 2.3.1 transitions restarting (0.98) -> updated (1.0).
          transport.livePackVersion = '2.3.1';
          transport.emitEvent(
            const WorkEvent(
              eventId: 'up-2',
              sessionId: '_node',
              seq: 2,
              tsMs: 1100,
              type: 'pack.updated',
              payload: {'current_version': '2.3.1', 'state': 'idle'},
            ),
          );
          for (var i = 0; i < 80 && work.updateProgressFor(node.id)?.stage != 'updated'; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 25));
          }
          expect(work.updateProgressFor(node.id)?.stage, 'updated');
          expect(work.updateProgressFor(node.id)?.progress, 1.0);

          // 3. Stale restarting (0.98) must NOT overwrite updated (1.0).
          transport.emitEvent(
            const WorkEvent(
              eventId: 'up-3',
              sessionId: '_node',
              seq: 3,
              tsMs: 1200,
              type: 'pack.update_progress',
              payload: {'stage': 'restarting', 'progress': 0.98, 'version': '2.3.1', 'message': 'Late restart'},
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 80));
          expect(work.updateProgressFor(node.id)?.stage, 'updated');
          expect(work.updateProgressFor(node.id)?.progress, 1.0);

          // Cancel auto-dismiss timer cleanly via explicit dismiss.
          work.dismissUpdateProgress(node.id);
          expect(work.updateProgressFor(node.id), isNull);
        } finally {
          work.dispose();
          await transport.disposeController();
          h.app.dispose();
          await h.store.flush();
          h.store.dispose();
          await h.db.close();
          if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
        }
      },
    );
  });

  group('v2.3.1 floating OverlayPortal slash palette & IME-tracking dropdown', () {
    testWidgets(
      'WorkSlashPalette opens in OverlayPortal above composer without clipping work-composer-card under IME',
      (tester) async {
        tester.view.physicalSize = const Size(390, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          MaterialApp(
            theme: MewTheme.light(0),
            home: MediaQuery(
              data: const MediaQueryData(
                size: Size(390, 800),
                padding: EdgeInsets.only(top: 24),
                viewInsets: EdgeInsets.only(bottom: 320),
              ),
              child: Scaffold(
                resizeToAvoidBottomInset: true,
                body: Column(
                  children: [
                    const Expanded(child: SizedBox.shrink()),
                    WorkComposer(
                      isRunning: false,
                      isOnline: true,
                      modelLabel: 'GPT-5',
                      onSend: (_) async {},
                      onSteer: (_) async {},
                      onKillSwitch: () {},
                      onPickModel: () {},
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await _frames(tester, 6);

        final composerCard = find.byKey(const ValueKey('work-composer-card'));
        final beforeHeight = tester.getSize(composerCard).height;
        final beforeTop = tester.getTopLeft(composerCard).dy;

        await tester.enterText(find.byType(TextField).first, '/');
        await _frames(tester, 10);

        final palette = find.byKey(const ValueKey('work-slash-palette'));
        expect(palette, findsOneWidget);

        // Rendered via OverlayPortal floating above composer card, leaving card size/position unclipped.
        expect(find.ancestor(of: palette, matching: find.byType(CompositedTransformFollower)), findsOneWidget);
        final paletteRect = tester.getRect(palette);
        final composerRect = tester.getRect(composerCard);
        expect(paletteRect.bottom, lessThanOrEqualTo(composerRect.top + 1.0));
        expect(paletteRect.top, greaterThanOrEqualTo(0.0));
        expect(composerRect.height, closeTo(beforeHeight, 2.0));
        expect(composerRect.top, closeTo(beforeTop, 2.0));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('MewDropdownButton popover repositions downward live as IME viewInsets.bottom goes 320 -> 0', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 800);
      tester.view.devicePixelRatio = 1;
      tester.view.viewInsets = const FakeViewPadding(bottom: 320);
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: Scaffold(
            resizeToAvoidBottomInset: true,
            body: Column(
              children: [
                const Expanded(child: SizedBox.shrink()),
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: MewDropdownButton<String>(
                    key: const ValueKey('ime-dropdown-trigger'),
                    value: 'a',
                    options: const [
                      MewDropdownOption(value: 'a', label: 'Option Alpha'),
                      MewDropdownOption(value: 'b', label: 'Option Beta'),
                    ],
                    onChanged: (_) {},
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await _frames(tester, 6);

      await tester.tap(find.byKey(const ValueKey('ime-dropdown-trigger')));
      await _frames(tester, 10);

      final optionFinder = find.text('Option Alpha');
      expect(optionFinder, findsWidgets);
      // Overlay menu option is the last occurrence (rendered above trigger).
      final topWithIme = tester.getTopLeft(optionFinder.last).dy;

      tester.view.viewInsets = FakeViewPadding.zero;
      await _frames(tester, 12);

      final topAfterDismiss = tester.getTopLeft(optionFinder.last).dy;
      expect(topAfterDismiss, greaterThan(topWithIme + 200));
      expect(tester.takeException(), isNull);
    });
  });

  group('v2.3.1 WorkEventReducer notice filtering & dedup', () {
    test('filters [features].multi_agent deprecation notice and deduplicates consecutive identical error notices', () {
      final state = WorkEventReducer.reduce(const [
        WorkEvent(
          eventId: 'n1',
          sessionId: 's',
          seq: 1,
          tsMs: 100,
          type: 'system.notice',
          turnId: 't1',
          payload: {
            'severity': 'warning',
            'message': 'Config warning: [features].multi_agent is deprecated; use multi_agent_v2 instead.',
          },
        ),
        WorkEvent(
          eventId: 'n2',
          sessionId: 's',
          seq: 2,
          tsMs: 200,
          type: 'system.notice',
          turnId: 't1',
          payload: {'severity': 'error', 'message': 'Upstream   rate limit exceeded'},
        ),
        WorkEvent(
          eventId: 'n3',
          sessionId: 's',
          seq: 3,
          tsMs: 250,
          type: 'system.notice',
          turnId: 't1',
          payload: {'severity': 'error', 'message': 'upstream rate limit exceeded'},
        ),
        WorkEvent(
          eventId: 'n4',
          sessionId: 's',
          seq: 4,
          tsMs: 300,
          type: 'system.notice',
          turnId: 't1',
          payload: {'severity': 'error', 'message': 'Different error message'},
        ),
      ]);

      final notices = state.entries.whereType<SystemNoticeEntry>().toList();
      expect(notices, hasLength(2));
      expect(notices[0].message, 'Upstream   rate limit exceeded');
      expect(notices[1].message, 'Different error message');
    });
  });

  group('v2.3.1 non-disruptive ChatDrawer toggle & warm themed confirm() dialog', () {
    testWidgets(
      'ChatDrawer toggling 工作 does not change work.mode on toggle/close, reopening restores chat, and tapping a work session switches to work',
      (tester) async {
        final h = await tester.runAsync(_createHarness);
        final work = WorkAppState(store: h!.store, db: h.db);
        addTearDown(() async {
          work.dispose();
          await _disposeHarness(tester, h);
        });

        await tester.runAsync(() async {
          await work.init(autoConnect: false);
          final node = WorkNode(id: 'node-sw', name: 'Switch VPS', address: 'sw.example.com');
          await work.saveNode(node);
          await work.createSession(nodeId: node.id, workspacePath: '_none', title: 'Existing Work Task');
        });
        work.setMode(AppWorkspaceMode.chat);

        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(_wrap(store: h.store, app: h.app, work: work, child: const WorkspaceShell()));
        await _frames(tester, 10);

        // Open drawer and toggle 工作.
        await tester.tap(find.byKey(const ValueKey('chat-header-drawer')));
        await _frames(tester, 10);
        await tester.tap(find.byKey(const ValueKey('sidebar-mode-work')));
        await _frames(tester, 10);
        expect(find.byKey(const ValueKey('work-drawer-new-session')), findsOneWidget);
        expect(work.mode, AppWorkspaceMode.chat);

        // Close drawer without selecting -> main page remains Chat.
        tester
            .state<ScaffoldState>(find.ancestor(of: find.byType(ChatDrawer), matching: find.byType(Scaffold)).first)
            .closeDrawer();
        await _frames(tester, 16);
        expect(work.mode, AppWorkspaceMode.chat);

        // Reopen drawer -> resets back to Chat.
        await tester.tap(find.byKey(const ValueKey('chat-header-drawer')));
        await _frames(tester, 12);
        expect(find.byKey(const ValueKey('chat-drawer-new-chat')), findsOneWidget);

        // Toggle 工作; scratch task renders directly under Conversations without work-folder-_none.
        await tester.tap(find.byKey(const ValueKey('sidebar-mode-work')));
        await _frames(tester, 10);
        expect(find.byKey(const ValueKey('work-folder-_none')), findsNothing);
        expect(find.byKey(const ValueKey('work-sidebar-conversations-header')), findsOneWidget);
        expect(find.text('Existing Work Task'), findsOneWidget);
        await tester.tap(find.text('Existing Work Task'));
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
        await _frames(tester, 16);
        expect(work.mode, AppWorkspaceMode.work);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'confirm() renders themed AlertDialog with warm non-pure-white surface, hairline border, icon badge, and clean buttons',
      (tester) async {
        I18n.apply(AppLang.zh);
        bool? answer;
        final theme = MewTheme.light(0);

        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: Scaffold(
              body: Builder(
                builder: (ctx) => Center(
                  child: FilledButton(
                    key: const ValueKey('open-confirm'),
                    onPressed: () async {
                      answer = await confirm(ctx, '删除该任务？', message: '此操作不可恢复。', ok: '确认删除', destructive: true);
                    },
                    child: const Text('OPEN'),
                  ),
                ),
              ),
            ),
          ),
        );
        await _frames(tester, 4);

        await tester.tap(find.byKey(const ValueKey('open-confirm')));
        await _frames(tester, 10);

        final dialogFinder = find.byType(AlertDialog);
        expect(dialogFinder, findsOneWidget);
        final bg = theme.dialogTheme.backgroundColor!;
        expect(bg, isNot(Colors.white));
        final shape = theme.dialogTheme.shape! as RoundedRectangleBorder;
        expect(shape.borderRadius, BorderRadius.circular(24));
        expect(shape.side.width, greaterThan(0));

        expect(find.descendant(of: dialogFinder, matching: find.byType(IconBadge)), findsOneWidget);
        expect(find.descendant(of: dialogFinder, matching: find.byType(TextButton)), findsOneWidget);
        expect(find.descendant(of: dialogFinder, matching: find.byType(FilledButton)), findsOneWidget);
        expect(find.text('取消'), findsOneWidget);
        expect(find.text('确认删除'), findsOneWidget);

        await tester.tap(find.text('确认删除'));
        await _frames(tester, 10);
        expect(answer, isTrue);
        expect(tester.takeException(), isNull);
      },
    );
  });
}

double mathMinReadable(double colWidth) => colWidth < kReadableWorkMaxWidth ? colWidth : kReadableWorkMaxWidth;
