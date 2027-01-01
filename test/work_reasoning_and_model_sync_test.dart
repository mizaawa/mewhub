import 'dart:convert';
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
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/ui/work/work_composer.dart';
import 'package:mewhub/ui/work/work_node_detail_page.dart';
import 'package:mewhub/ui/work/work_sync_overview_page.dart';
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
  final tmpDir = await Directory.systemTemp.createTemp('mewhub_work_v290_');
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
}) => MultiProvider(
  providers: [
    ChangeNotifierProvider<SettingsStore>.value(value: store),
    ChangeNotifierProvider<AppState>.value(value: app),
    ChangeNotifierProvider<WorkAppState>.value(value: work),
    ChangeNotifierProvider(create: (_) => TtsService()),
  ],
  child: MaterialApp(debugShowCheckedModeBanner: false, theme: MewTheme.light(0), home: child),
);

Future<void> _frames(WidgetTester tester, [int count = 10]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 24));
  }
}

class _FakeSyncWorkState extends WorkAppState {
  _FakeSyncWorkState({required super.store, required super.db, required List<WorkNode> nodes, this._syncStatus})
    : _nodes = List<WorkNode>.from(nodes);

  final List<WorkNode> _nodes;
  final WorkVaultSyncStatus? _syncStatus;
  final List<({String nodeId, bool fullSnapshot})> syncCalls = [];
  int fetchStatusCalls = 0;

  @override
  List<WorkNode> get nodes => List.unmodifiable(_nodes);

  @override
  String? get activeNodeId => _nodes.isEmpty ? null : _nodes.first.id;

  @override
  WorkNode? get activeNode => _nodes.isEmpty ? null : _nodes.first;

  @override
  WorkConnectionState connectionStateFor(String nodeId) => WorkConnectionState.connected;

  @override
  int? latencyFor(String nodeId) => 16;

  @override
  WorkVaultSyncStatus? syncStatusFor(String nodeId) => _syncStatus;

  @override
  Future<WorkVaultSyncStatus> fetchSyncStatus(String nodeId) async {
    fetchStatusCalls++;
    return _syncStatus ?? const WorkVaultSyncStatus();
  }

  @override
  Future<WorkNodeMetrics> fetchNodeMetrics(String nodeId) async => const WorkNodeMetrics();

  @override
  Future<WorkSyncResult> syncNodeNow(String nodeId, {bool fullSnapshot = false}) async {
    syncCalls.add((nodeId: nodeId, fullSnapshot: fullSnapshot));
    return WorkSyncResult(nodeId: nodeId, revision: 3, pushedEntityCount: 2, isDelta: !fullSnapshot);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('WorkReasoningEffort & engine-adapted effort UI', () {
    test('places persistent between max and ultra and adapts options/display per engine', () {
      expect(WorkReasoningEffort.values, [
        WorkReasoningEffort.low,
        WorkReasoningEffort.medium,
        WorkReasoningEffort.high,
        WorkReasoningEffort.xhigh,
        WorkReasoningEffort.max,
        WorkReasoningEffort.persistent,
        WorkReasoningEffort.ultra,
      ]);
      expect(WorkReasoningEffort.fromWire('persistent'), WorkReasoningEffort.persistent);
      expect(WorkReasoningEffort.fromWire('persist'), WorkReasoningEffort.persistent);

      // Codex CLI: shows Persistent between Max and Ultra, and includes Ultra.
      final codexDefault = WorkReasoningEffort.availableEffortsFor(engineId: 'codex-appserver');
      expect(codexDefault, [
        WorkReasoningEffort.low,
        WorkReasoningEffort.medium,
        WorkReasoningEffort.high,
        WorkReasoningEffort.xhigh,
        WorkReasoningEffort.max,
        WorkReasoningEffort.persistent,
        WorkReasoningEffort.ultra,
      ]);
      expect(
        WorkReasoningEffort.displayEffortForEngine(
          WorkReasoningEffort.medium,
          WorkExecutionTier.ultra,
          'codex-appserver',
        ),
        WorkReasoningEffort.ultra,
      );

      // Claude Code: omits Ultra, shows Persistent only for GPT models, preserves effort when tier=ultra.
      expect(WorkReasoningEffort.availableEffortsFor(engineId: 'claude-code', modelId: 'claude-sonnet-4-6'), [
        WorkReasoningEffort.low,
        WorkReasoningEffort.medium,
        WorkReasoningEffort.high,
        WorkReasoningEffort.xhigh,
        WorkReasoningEffort.max,
      ]);
      expect(WorkReasoningEffort.availableEffortsFor(engineId: 'claude-code', modelId: 'gpt-6.3-astra'), [
        WorkReasoningEffort.low,
        WorkReasoningEffort.medium,
        WorkReasoningEffort.high,
        WorkReasoningEffort.xhigh,
        WorkReasoningEffort.max,
        WorkReasoningEffort.persistent,
      ]);
      expect(
        WorkReasoningEffort.displayEffortForEngine(WorkReasoningEffort.medium, WorkExecutionTier.ultra, 'claude-code'),
        WorkReasoningEffort.medium,
      );
      expect(
        WorkReasoningEffort.displayEffortForEngine(WorkReasoningEffort.ultra, WorkExecutionTier.ultra, 'claude-code'),
        WorkReasoningEffort.high,
      );

      // OpenCode: omits Ultra, preserves effort when tier=ultra.
      expect(WorkReasoningEffort.availableEffortsFor(engineId: 'opencode', modelId: 'deepseek-r1'), [
        WorkReasoningEffort.low,
        WorkReasoningEffort.medium,
        WorkReasoningEffort.high,
        WorkReasoningEffort.xhigh,
        WorkReasoningEffort.max,
      ]);
      expect(
        WorkReasoningEffort.displayEffortForEngine(WorkReasoningEffort.xhigh, WorkExecutionTier.ultra, 'opencode'),
        WorkReasoningEffort.xhigh,
      );
    });

    testWidgets('Claude Code composer omits Ultra option and UltraCode footer switch toggles tier orthogonally', (
      tester,
    ) async {
      I18n.apply(AppLang.en);
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final calls = <(WorkReasoningEffort, WorkExecutionTier)>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: WorkComposer(
                isRunning: false,
                isOnline: true,
                modelLabel: 'claude-sonnet-4-6',
                modelId: 'claude-sonnet-4-6',
                engineId: 'claude-code',
                engineLabel: 'Claude Code',
                reasoningEffort: WorkReasoningEffort.medium,
                executionTier: WorkExecutionTier.standard,
                onSend: (_) async {},
                onPickModel: () {},
                onReasoningAndTierChanged: (e, t) => calls.add((e, t)),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('work-composer-reasoning')));
      await tester.pumpAndSettle();

      expect(find.text('✦ Ultra'), findsNothing);
      final switchFinder = find.byKey(const ValueKey('work-composer-ultracode-switch'));
      expect(switchFinder, findsOneWidget);
      expect(find.text('UltraCode'), findsOneWidget);
      expect(find.text('MULTI-AGENT'), findsOneWidget);

      await tester.tap(switchFinder);
      await tester.pumpAndSettle();
      expect(calls, [(WorkReasoningEffort.medium, WorkExecutionTier.ultra)]);
      expect(tester.takeException(), isNull);
    });

    testWidgets('OpenCode composer omits Ultra option and renders OPENCODE SWARM UltraCode footer switch', (
      tester,
    ) async {
      I18n.apply(AppLang.en);
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final calls = <(WorkReasoningEffort, WorkExecutionTier)>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: WorkComposer(
                isRunning: false,
                isOnline: true,
                modelLabel: 'gpt-6.3-astra',
                modelId: 'gpt-6.3-astra',
                engineId: 'opencode',
                engineLabel: 'OpenCode',
                reasoningEffort: WorkReasoningEffort.persistent,
                executionTier: WorkExecutionTier.standard,
                onSend: (_) async {},
                onPickModel: () {},
                onReasoningAndTierChanged: (e, t) => calls.add((e, t)),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('work-composer-reasoning')));
      await tester.pumpAndSettle();

      expect(find.text('✦ Ultra'), findsNothing);
      final switchFinder = find.byKey(const ValueKey('work-composer-ultracode-switch'));
      expect(switchFinder, findsOneWidget);
      expect(find.text('UltraCode'), findsOneWidget);
      expect(find.text('OPENCODE SWARM'), findsOneWidget);

      await tester.tap(switchFinder);
      await tester.pumpAndSettle();
      expect(calls, [(WorkReasoningEffort.persistent, WorkExecutionTier.ultra)]);
      expect(tester.takeException(), isNull);
    });
  });

  group('workProviderModelsFingerprint & hasProviderModelSyncChanges', () {
    test('produces exact canonical 16-hex SHA-256 fingerprint matching Go vault.ModelsFingerprint vector', () {
      // Mirrors server/internal/vault/v290_test.go TestModelsFingerprintAndNormalization byte-for-byte.
      final models = [
        ModelConfig(modelId: '  '),
        ModelConfig(
          modelId: 'gpt-5.3-codex',
          displayName: 'GPT 5.3 Codex',
          contextLength: 200000,
          abilities: {ModelAbility.reasoning, ModelAbility.tool},
          input: {Modality.text, Modality.image},
          reasoningLevels: {ReasoningLevel.persistent, ReasoningLevel.max, ReasoningLevel.low},
        ),
        ModelConfig(
          modelId: 'claude-sonnet-4',
          displayName: '',
          contextLength: 0,
          abilities: {ModelAbility.reasoning, ModelAbility.tool},
          input: {Modality.text},
          // Non-GPT model must strip persistent and fall back to {low, medium, high, xhigh}.
          reasoningLevels: {ReasoningLevel.persistent},
        ),
        // Duplicate ID must keep first occurrence.
        ModelConfig(modelId: 'gpt-5.3-codex', displayName: 'DUPLICATE IGNORED', contextLength: 999),
        ModelConfig(
          modelId: 'custom-model',
          displayName: 'Custom GPT Wrapper',
          contextLength: 64000,
          abilities: {},
          input: {Modality.text},
          reasoningLevels: {ReasoningLevel.high, ReasoningLevel.persistent},
        ),
      ];

      final canonical = [
        'mewhub-models-fp-v1',
        'claude-sonnet-4\tclaude-sonnet-4\t128000\t1\t0\t1\thigh,low,medium,xhigh',
        'custom-model\tCustom GPT Wrapper\t64000\t0\t0\t0\thigh,persistent',
        'gpt-5.3-codex\tGPT 5.3 Codex\t200000\t1\t1\t1\tlow,max,persistent',
      ].join('\n');
      final expectedHex = sha256HexSync(utf8.encode(canonical)).substring(0, 16);
      final actualHex = workProviderModelsFingerprint(models);

      expect(actualHex, expectedHex);
      expect(actualHex, '41a07eac68366c10');
      expect(workProviderModelsFingerprint([ModelConfig(modelId: '   ')]), '');
    });

    test('detects added/removed models, display name, capability, and reasoningLevels edits', () {
      final baseModel = ModelConfig(
        modelId: 'gpt-6.3-astra',
        displayName: 'GPT 6.3 Astra',
        contextLength: 200000,
        abilities: {ModelAbility.reasoning, ModelAbility.tool},
        input: {Modality.text, Modality.image},
        reasoningLevels: {ReasoningLevel.low, ReasoningLevel.medium, ReasoningLevel.high, ReasoningLevel.xhigh},
      );
      final baseProvider = ProviderConfig(
        id: 'p1',
        name: 'Gateway',
        kind: ProviderKind.openai,
        useResponsesApi: true,
        baseUrl: 'https://gateway.example.test/v1',
        apiKey: 'sk-dummy',
        models: [baseModel],
      );
      final baseFp = workProviderModelsFingerprint(baseProvider.models);
      final singleRemote = WorkVaultProviderInventory(
        id: 'p1',
        sourceDevices: const ['dev-a'],
        models: const ['gpt-6.3-astra'],
        modelsFingerprint: baseFp,
        modelEntries: const [
          WorkVaultModelSummary(
            id: 'gpt-6.3-astra',
            displayName: 'GPT 6.3 Astra',
            contextLength: 200000,
            reasoning: true,
            vision: true,
            tools: true,
            reasoningLevels: ['low', 'medium', 'high', 'xhigh'],
          ),
        ],
      );

      expect(hasProviderModelSyncChanges(local: baseProvider, remote: null), isFalse);
      expect(hasProviderModelSyncChanges(local: baseProvider, remote: singleRemote), isFalse);

      final added = baseProvider.copyWith(
        models: [
          ...baseProvider.models,
          ModelConfig(modelId: 'claude-4'),
        ],
      );
      final removed = baseProvider.copyWith(models: []);
      final renamed = baseProvider.copyWith(models: [baseModel.copyWith(displayName: 'Renamed GPT')]);
      final capChanged = baseProvider.copyWith(
        models: [
          baseModel.copyWith(input: {Modality.text}),
        ],
      );
      final levelsChanged = baseProvider.copyWith(
        models: [
          baseModel.copyWith(reasoningLevels: {...baseModel.reasoningLevels, ReasoningLevel.persistent}),
        ],
      );

      for (final edited in [added, removed, renamed, capChanged, levelsChanged]) {
        expect(hasProviderModelSyncChanges(local: edited, remote: singleRemote), isTrue);
      }

      // Multi-device inventory checks per-model metadata for every local model.
      final multiRemote = WorkVaultProviderInventory(
        id: 'p1',
        sourceDevices: const ['dev-a', 'dev-b'],
        models: const ['gpt-6.3-astra', 'other-device-model'],
        modelsFingerprint: '0123456789abcdef',
        modelEntries: const [
          WorkVaultModelSummary(
            id: 'gpt-6.3-astra',
            displayName: 'GPT 6.3 Astra',
            contextLength: 200000,
            reasoning: true,
            vision: true,
            tools: true,
            reasoningLevels: ['high', 'low', 'medium', 'xhigh'],
          ),
        ],
      );
      expect(hasProviderModelSyncChanges(local: baseProvider, remote: multiRemote), isFalse);
      for (final edited in [added, renamed, capChanged, levelsChanged]) {
        expect(hasProviderModelSyncChanges(local: edited, remote: multiRemote), isTrue);
      }
    });
  });

  group('Cloud model sync UI (WorkNodeDetailPage & WorkSyncOverviewPage)', () {
    testWidgets('WorkNodeDetailPage surfaces modified callout, row sync pill, and dialog sync button', (tester) async {
      final h = await tester.runAsync(_createHarness);
      final node = WorkNode(id: 'node-sync-v290', name: 'Tokyo VPS', address: 'tokyo.example.test');
      final localProvider = ProviderConfig(
        id: 'prov-sync',
        name: 'Gateway',
        kind: ProviderKind.openai,
        useResponsesApi: true,
        baseUrl: 'https://gateway.example.test/v1',
        apiKey: 'sk-old-dummy',
        models: [
          ModelConfig(
            modelId: 'gpt-6.3-astra',
            displayName: 'GPT 6.3 Astra',
            abilities: {ModelAbility.reasoning, ModelAbility.tool},
            reasoningLevels: {ReasoningLevel.low, ReasoningLevel.high, ReasoningLevel.persistent},
          ),
          ModelConfig(modelId: 'claude-sonnet-4-6', displayName: 'Claude Sonnet 4.6'),
        ],
      );
      h!.store.update(
        (s) => s.copyWith(
          providers: [localProvider],
          work: s.work.copyWith(
            syncedProvidersByNode: const {
              'node-sync-v290': ['prov-sync'],
            },
          ),
        ),
      );
      await tester.runAsync(() => h.store.flush());

      final work = _FakeSyncWorkState(
        store: h.store,
        db: h.db,
        nodes: [node],
        syncStatus: const WorkVaultSyncStatus(
          providers: [
            WorkVaultProviderInventory(
              id: 'prov-sync',
              name: 'Gateway',
              kind: 'openai_responses',
              baseUrl: 'https://gateway.example.test/v1',
              keyCount: 1,
              maskedKeys: ['sk-old-****'],
              sourceDevices: ['dev-a'],
              modelCount: 1,
              models: ['gpt-6.3-astra'],
              modelsFingerprint: 'deadbeefdeadbeef',
              modelEntries: [
                WorkVaultModelSummary(
                  id: 'gpt-6.3-astra',
                  displayName: 'GPT 6.3 Astra',
                  reasoning: true,
                  tools: true,
                  reasoningLevels: ['low', 'high'],
                ),
              ],
            ),
          ],
        ),
      );
      addTearDown(() async {
        work.dispose();
        await _disposeHarness(tester, h);
      });

      tester.view.physicalSize = const Size(412, 915);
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

      final syncNav = find.byKey(const ValueKey('node-settings-nav-sync'));
      await tester.scrollUntilVisible(syncNav, 240, scrollable: find.byType(Scrollable).first);
      await _frames(tester, 6);
      await tester.tap(syncNav);
      await _frames(tester, 12);

      final callout = find.byKey(const ValueKey('node-detail-models-modified-callout'));
      await tester.scrollUntilVisible(callout, 240, scrollable: find.byType(Scrollable).last);
      await _frames(tester, 6);
      expect(callout, findsOneWidget);
      expect(find.byKey(const ValueKey('node-detail-callout-sync-btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('node-provider-sync-btn-prov-sync')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('node-detail-callout-sync-btn')));
      await _frames(tester, 10);
      expect(work.syncCalls, hasLength(1));
      expect(work.syncCalls.single.fullSnapshot, isTrue);

      // Clear top-mounted sync toast before tapping row icon button below AppBar.
      await tester.pump(const Duration(seconds: 3));
      await _frames(tester, 10);

      // Open Update Key dialog and verify model status + dedicated sync button.
      final updateBtn = find.byKey(const ValueKey('node-provider-update-key-prov-sync'));
      await Scrollable.ensureVisible(tester.element(updateBtn), alignment: 0.5);
      await _frames(tester, 6);
      await tester.tap(updateBtn);
      await _frames(tester, 10);

      expect(find.byKey(const ValueKey('node-update-key-models-status-prov-sync')), findsOneWidget);
      final dialogSyncBtn = find.byKey(const ValueKey('node-update-key-sync-models-btn'));
      expect(dialogSyncBtn, findsOneWidget);

      await tester.tap(dialogSyncBtn);
      await _frames(tester, 10);
      expect(work.syncCalls, hasLength(2));
      expect(work.syncCalls.last.fullSnapshot, isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('WorkSyncOverviewPage renders modified badge and one-tap sync button', (tester) async {
      final h = await tester.runAsync(_createHarness);
      final node = WorkNode(id: 'node-ov-1', name: 'EU Node', address: 'eu.example.test');
      final localProvider = ProviderConfig(
        id: 'prov-ov',
        name: 'Overview GW',
        kind: ProviderKind.openai,
        useResponsesApi: true,
        baseUrl: 'https://gateway.example.test/v1',
        apiKey: 'sk-dummy',
        models: [
          ModelConfig(
            modelId: 'gpt-6.3-astra',
            displayName: 'GPT 6.3 Astra',
            abilities: {ModelAbility.reasoning},
            reasoningLevels: {ReasoningLevel.high, ReasoningLevel.persistent},
          ),
        ],
      );
      h!.store.update(
        (s) => s.copyWith(
          providers: [localProvider],
          work: s.work.copyWith(
            syncedProvidersByNode: const {
              'node-ov-1': ['prov-ov'],
            },
          ),
        ),
      );
      await tester.runAsync(() => h.store.flush());

      final work = _FakeSyncWorkState(
        store: h.store,
        db: h.db,
        nodes: [node],
        syncStatus: const WorkVaultSyncStatus(
          providers: [
            WorkVaultProviderInventory(
              id: 'prov-ov',
              name: 'Overview GW',
              kind: 'openai_responses',
              baseUrl: 'https://gateway.example.test/v1',
              keyCount: 1,
              maskedKeys: ['sk-****'],
              sourceDevices: ['dev-a'],
              modelCount: 1,
              models: ['gpt-6.3-astra'],
              modelsFingerprint: 'cafebabecafebabe',
              modelEntries: [
                WorkVaultModelSummary(
                  id: 'gpt-6.3-astra',
                  displayName: 'GPT 6.3 Astra',
                  reasoning: true,
                  reasoningLevels: ['high'],
                ),
              ],
            ),
          ],
        ),
      );
      addTearDown(() async {
        work.dispose();
        await _disposeHarness(tester, h);
      });

      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(_wrap(store: h.store, app: h.app, work: work, child: const WorkSyncOverviewPage()));
      await _frames(tester, 12);

      expect(find.byKey(const ValueKey('sync-overview-models-modified-prov-ov')), findsOneWidget);
      final syncBtn = find.byKey(const ValueKey('sync-overview-sync-models-prov-ov'));
      expect(syncBtn, findsOneWidget);

      await tester.tap(syncBtn);
      await _frames(tester, 10);
      expect(work.syncCalls, hasLength(1));
      expect(work.syncCalls.single.nodeId, 'node-ov-1');
      expect(work.syncCalls.single.fullSnapshot, isTrue);
      expect(tester.takeException(), isNull);
    });
  });
}
