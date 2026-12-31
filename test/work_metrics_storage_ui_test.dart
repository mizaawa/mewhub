import 'dart:async';
import 'dart:io';

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/core/net.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/data/conversation.dart';
import 'package:mewhub/data/database.dart';
import 'package:mewhub/state/app_state.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/ui/pages/data_management_page.dart';
import 'package:mewhub/ui/settings/settings_page.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/ui/work/skills_manager_sheet.dart';
import 'package:mewhub/ui/work/work_node_detail_page.dart';
import 'package:mewhub/ui/work/work_node_metrics_card.dart';
import 'package:mewhub/ui/work/work_preferences_page.dart';
import 'package:mewhub/work/work.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeTransport extends Fake implements WorkTransportClient {
  _FakeTransport({this.throwSkills404 = false});

  final bool throwSkills404;

  @override
  bool get isConnected => true;

  @override
  Future<List<WorkSkillInfo>> listSkills({String? workspaceId}) async {
    if (throwSkills404) {
      throw ApiException('Not Found', status: 404);
    }
    return const [
      WorkSkillInfo(
        slug: 'code-review',
        name: 'Code Review',
        description: 'Inspect diff carefully',
        source: 'codex',
        enabled: true,
      ),
    ];
  }

  @override
  Future<void> deleteWorkspace(String workspaceId, {bool deleteFiles = false, bool deleteSessions = false}) async {}
}

class _FakeWorkAppState extends WorkAppState {
  _FakeWorkAppState({
    required super.store,
    required super.db,
    required this.initialNodes,
    this.initialMetrics,
    this.initialOverview,
    this.initialPolicy = const WorkUpdatePolicy(),
    this.initialPackStatus,
    this.initialUpdateProgress,
    this.metricsError,
    this.storageError,
    this.fakeTransport,
  });

  final List<WorkNode> initialNodes;
  WorkNodeMetrics? initialMetrics;
  WorkStorageOverview? initialOverview;
  WorkUpdatePolicy initialPolicy;
  WorkPackStatus? initialPackStatus;
  WorkUpdateProgress? initialUpdateProgress;
  Object? metricsError;
  Object? storageError;
  final WorkTransportClient? fakeTransport;

  int upgradeCallCount = 0;
  bool? lastUpgradeForce;
  int checkUpdateCallCount = 0;
  WorkUpdatePolicy? lastSavedPolicy;
  String? lastCleanedWorkspace;
  List<String>? lastCleanedCategories;
  String? lastDeletedWorkspace;
  bool? lastDeleteFiles;
  String? lastDeletedScratch;
  bool clearedScratch = false;
  bool vacuumedRemote = false;

  final List<WorkNode> _mutableNodes = [];

  void seed() {
    _mutableNodes
      ..clear()
      ..addAll(initialNodes);
  }

  @override
  List<WorkNode> get nodes => List<WorkNode>.unmodifiable(_mutableNodes);

  @override
  String? get activeNodeId => _mutableNodes.isEmpty ? null : _mutableNodes.first.id;

  @override
  WorkNode? get activeNode => _mutableNodes.isEmpty ? null : _mutableNodes.first;

  @override
  WorkConnectionState connectionStateFor(String nodeId) => WorkConnectionState.connected;

  @override
  int? latencyFor(String nodeId) => 42;

  @override
  WorkTransportClient? transportForNode(String nodeId) => fakeTransport;

  @override
  WorkNodeMetrics? metricsFor(String nodeId) => initialMetrics;

  @override
  WorkPackStatus? packStatusFor(String nodeId) => initialPackStatus;

  @override
  WorkUpdateProgress? updateProgressFor(String nodeId) => initialUpdateProgress;

  @override
  WorkVersionAssessment versionStatusFor(String nodeId) {
    final pack = initialPackStatus;
    final node = _mutableNodes.where((n) => n.id == nodeId).firstOrNull;
    return evaluateNodeVersionStatus(
      clientVersion: '2.2.0',
      serverVersion: pack?.currentVersion ?? node?.packVersion ?? '2.1.0',
      cloudVersion: pack?.availableVersion ?? node?.availablePackVersion ?? '',
      minAppVersion: pack?.minAppVersion ?? '',
    );
  }

  @override
  Future<WorkNodeMetrics> fetchNodeMetrics(String nodeId) async {
    if (metricsError != null) throw metricsError!;
    final metrics = initialMetrics;
    if (metrics == null) throw StateError('offline');
    return metrics;
  }

  @override
  Future<WorkStorageOverview> fetchStorageOverview(String nodeId) async {
    if (storageError != null) throw storageError!;
    final ov = initialOverview;
    if (ov == null) throw StateError('no overview');
    return ov;
  }

  @override
  Future<List<WorkScratchFile>> listScratchFiles(String nodeId) async => initialOverview?.scratchFiles ?? const [];

  @override
  Future<WorkFileContent> readScratchFile(String nodeId, String relPath) async =>
      WorkFileContent(path: relPath, content: 'print("hello scratch")\n', size: 24);

  @override
  Future<Map<String, dynamic>> deleteScratchFile(String nodeId, String relPath) async {
    lastDeletedScratch = relPath;
    if (initialOverview != null) {
      initialOverview = initialOverview!.copyWith(
        scratchFiles: initialOverview!.scratchFiles.where((f) => f.relPath != relPath).toList(),
      );
    }
    return {'freed_bytes': 2048};
  }

  @override
  Future<Map<String, dynamic>> clearAllScratchFiles(String nodeId) async {
    clearedScratch = true;
    if (initialOverview != null) {
      initialOverview = initialOverview!.copyWith(scratchFiles: const [], scratchBytes: 0, scratchFileCount: 0);
    }
    return {'freed_bytes': 4096};
  }

  @override
  Future<WorkCleanResult> cleanWorkspaceCache(String nodeId, String workspaceId, {List<String>? categories}) async {
    lastCleanedWorkspace = workspaceId;
    lastCleanedCategories = categories;
    return const WorkCleanResult(freedBytes: 1024 * 1024 * 12, removedPaths: ['node_modules']);
  }

  @override
  Future<void> deleteProjectWorkspace(
    String workspaceId, {
    bool deleteFiles = false,
    bool deleteSessions = false,
  }) async {
    lastDeletedWorkspace = workspaceId;
    lastDeleteFiles = deleteFiles;
    if (initialOverview != null) {
      initialOverview = initialOverview!.copyWith(
        workspaces: initialOverview!.workspaces.where((w) => w.id != workspaceId).toList(),
      );
    }
  }

  @override
  Future<WorkPruneResult> pruneNodeStorage(
    String nodeId, {
    bool blobs = false,
    bool staging = false,
    bool archivedSessions = false,
    bool scratch = false,
    bool vacuumDb = false,
  }) async {
    if (vacuumDb) vacuumedRemote = true;
    return WorkPruneResult(freedBytes: 8192, removedBlobs: blobs ? 2 : 0, vacuumed: vacuumDb);
  }

  @override
  Future<({int deletedCount, int freedEvents})> bulkDeleteSessions(
    String nodeId,
    List<String> sessionIds, {
    bool hardDelete = false,
  }) async => (deletedCount: sessionIds.length, freedEvents: sessionIds.length * 10);

  @override
  Future<({WorkUpdatePolicy policy, WorkPackStatus status})> fetchUpdatePolicy(String nodeId) async {
    final status = initialPackStatus ?? const WorkPackStatus(currentVersion: '2.1.0', availableVersion: '2.2.0');
    return (policy: initialPolicy, status: status);
  }

  @override
  Future<({WorkUpdatePolicy policy, WorkPackStatus status})> saveUpdatePolicy(
    String nodeId,
    WorkUpdatePolicy policy,
  ) async {
    initialPolicy = policy;
    lastSavedPolicy = policy;
    final status = (initialPackStatus ?? const WorkPackStatus(currentVersion: '2.1.0')).copyWith(policy: policy);
    initialPackStatus = status;
    notifyListeners();
    return (policy: policy, status: status);
  }

  @override
  Future<WorkPackStatus> checkNodeUpdate(String nodeId, {bool force = false, String? mirrorPrefix}) async {
    checkUpdateCallCount++;
    return initialPackStatus ?? const WorkPackStatus(currentVersion: '2.1.0', availableVersion: '2.2.0');
  }

  @override
  Future<void> triggerNodeUpgrade(
    String nodeId, {
    String? channel,
    String? mirrorPrefix,
    bool force = false,
    String? targetVersion,
  }) async {
    upgradeCallCount++;
    lastUpgradeForce = force;
  }

  @override
  Future<void> saveNode(WorkNode node, {WorkNodeSecrets? secrets}) async {
    final idx = _mutableNodes.indexWhere((n) => n.id == node.id);
    if (idx >= 0) {
      _mutableNodes[idx] = node;
    } else {
      _mutableNodes.add(node);
    }
    notifyListeners();
  }
}

WorkNode _sampleNode() => WorkNode(
  id: 'node-1',
  name: 'Tokyo VPS',
  address: '10.0.0.8',
  port: 8443,
  useTls: true,
  online: true,
  packVersion: '2.1.0',
  codexVersion: '0.9.0',
  availablePackVersion: '2.2.0',
  defaultReasoningEffort: WorkReasoningEffort.high,
  defaultExecutionTier: WorkExecutionTier.standard,
  lastSeenAt: DateTime(2026, 12, 26),
);

WorkNodeMetrics _sampleMetrics({List<WorkMetricsSample>? history}) => WorkNodeMetrics(
  tsMs: DateTime(2026, 12, 26, 12, 0, 0).millisecondsSinceEpoch,
  hostname: 'tokyo-box-01',
  os: 'linux',
  arch: 'amd64',
  kernel: '6.8.0-generic',
  uptimeSec: 90061,
  packVersion: '2.2.0',
  codexVersion: '0.9.0',
  activeSessions: 2,
  runningTurns: 1,
  processRssBytes: 128 * 1024 * 1024,
  goroutines: 34,
  cpu: const WorkCpuMetrics(
    usagePercent: 48.2,
    cores: 8,
    model: 'AMD EPYC 7763',
    load1: 1.24,
    load5: 1.05,
    load15: 0.88,
  ),
  memory: const WorkMemoryMetrics(
    totalBytes: 16 * 1024 * 1024 * 1024,
    usedBytes: 11 * 1024 * 1024 * 1024,
    usedPercent: 72.5,
    swapTotalBytes: 2 * 1024 * 1024 * 1024,
    swapUsedBytes: 256 * 1024 * 1024,
  ),
  disk: const WorkDiskMetrics(
    mountPath: '/',
    totalBytes: 100 * 1024 * 1024 * 1024,
    usedBytes: 89 * 1024 * 1024 * 1024,
    freeBytes: 11 * 1024 * 1024 * 1024,
    usedPercent: 89.0,
    dataDirBytes: 2 * 1024 * 1024 * 1024,
  ),
  history:
      history ??
      [
        WorkMetricsSample(
          tsMs: DateTime(2026, 12, 26, 11, 59, 50).millisecondsSinceEpoch,
          cpuPercent: 32,
          memoryPercent: 68,
        ),
        WorkMetricsSample(
          tsMs: DateTime(2026, 12, 26, 11, 59, 55).millisecondsSinceEpoch,
          cpuPercent: 55,
          memoryPercent: 71,
        ),
        WorkMetricsSample(
          tsMs: DateTime(2026, 12, 26, 12, 0, 0).millisecondsSinceEpoch,
          cpuPercent: 48.2,
          memoryPercent: 72.5,
        ),
      ],
);

WorkStorageOverview _sampleOverview() => const WorkStorageOverview(
  dataDirBytes: 2048 * 1024 * 1024,
  dbBytes: 16 * 1024 * 1024,
  blobsBytes: 40 * 1024 * 1024,
  blobsCount: 5,
  stagingBytes: 4 * 1024 * 1024,
  runtimesBytes: 120 * 1024 * 1024,
  scratchDir: '/srv/mewhub/data/scratch',
  scratchBytes: 24 * 1024,
  scratchFileCount: 1,
  workspacesTotalBytes: 420 * 1024 * 1024,
  diskTotalBytes: 100 * 1024 * 1024 * 1024,
  diskFreeBytes: 40 * 1024 * 1024 * 1024,
  workspaces: [
    WorkWorkspaceStorageInfo(
      id: 'ws-1',
      name: 'mewhub-app',
      path: '/srv/projects/mewhub',
      exists: true,
      sizeBytes: 420 * 1024 * 1024,
      fileCount: 382,
      cacheBytes: 120 * 1024 * 1024,
      cacheDirs: ['build', '.dart_tool'],
      isGitRepo: true,
      sessionCount: 4,
    ),
  ],
  scratchFiles: [
    WorkScratchFile(
      name: 'debug.log',
      relPath: 'logs/debug.log',
      sizeBytes: 24 * 1024,
      isDir: false,
      modifiedMs: 1766750000000,
    ),
  ],
  sessions: [
    WorkRemoteSessionStorageInfo(
      sessionId: 'sess-1',
      title: 'Refactor metrics card',
      workspaceId: 'ws-1',
      workspaceName: 'mewhub-app',
      state: 'idle',
      archived: false,
      eventCount: 42,
      approxBytes: 128 * 1024,
      updatedAtMs: 1766750000000,
    ),
    WorkRemoteSessionStorageInfo(
      sessionId: 'sess-2',
      title: 'Old archived run',
      workspaceId: 'ws-1',
      workspaceName: 'mewhub-app',
      state: 'idle',
      archived: true,
      eventCount: 12,
      approxBytes: 32 * 1024,
      updatedAtMs: 1766000000000,
    ),
  ],
);

Future<({Directory tmpDir, AppDatabase db, SettingsStore store, AppState app})> _createTestHarness() async {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  FlutterSecureStorage.setMockInitialValues({});
  final tmpDir = await Directory.systemTemp.createTemp('mewhub_metrics_test_');
  final supportDir = Directory(p.join(tmpDir.path, 'support'));
  await supportDir.create(recursive: true);
  AppPaths.support = supportDir;
  AppPaths.cache = tmpDir;
  final db = await AppDatabase.open(p.join(tmpDir.path, 'test.db'));
  final store = await SettingsStore.load();
  store.update((s) => s.copyWith(language: AppLang.zh));
  I18n.apply(AppLang.zh);
  final app = AppState(store: store, db: db);
  await app.db.saveConversation(Conversation(id: 'c1', title: 'Large chat', assistantId: 'default'));
  await app.db.saveConversation(Conversation(id: 'c2', title: 'Pinned chat', assistantId: 'default', pinned: true));
  await app.refreshList();
  return (tmpDir: tmpDir, db: db, store: store, app: app);
}

Widget _wrapApp({
  required Widget child,
  required SettingsStore store,
  required AppState app,
  required _FakeWorkAppState work,
  Brightness brightness = Brightness.light,
}) {
  return MultiProvider(
    providers: [
      ChangeNotifierProvider<SettingsStore>.value(value: store),
      ChangeNotifierProvider<AppState>.value(value: app),
      ChangeNotifierProvider<WorkAppState>.value(value: work),
    ],
    child: MaterialApp(
      theme: brightness == Brightness.dark ? MewTheme.dark(0) : MewTheme.light(0),
      routes: {
        '/settings/storage': (ctx) {
          final arg = ModalRoute.of(ctx)?.settings.arguments;
          if (arg is DataManagementRouteArgs) {
            return DataManagementPage(initialScope: arg.scope, initialTab: arg.initialTab, initialNodeId: arg.nodeId);
          }
          return DataManagementPage(initialTab: arg is int ? arg : 0);
        },
        '/work/preferences': (_) => const WorkPreferencesPage(),
      },
      home: child,
    ),
  );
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
  testWidgets('WorkNodeMetricsCard renders gauges, fl_chart, and specs cleanly at 360px and 1440px', (tester) async {
    final h = await tester.runAsync(_createTestHarness);
    final work = _FakeWorkAppState(
      store: h!.store,
      db: h.db,
      initialNodes: [_sampleNode()],
      initialMetrics: _sampleMetrics(),
    )..seed();

    addTearDown(() async {
      work.dispose();
      await tester.runAsync(() async {
        h.app.dispose();
        await h.db.close();
        if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
      });
    });

    for (final size in [const Size(360, 800), const Size(1440, 900)]) {
      await tester.binding.setSurfaceSize(size);
      await tester.pumpWidget(
        _wrapApp(
          store: h.store,
          app: h.app,
          work: work,
          child: const Scaffold(
            body: SingleChildScrollView(
              padding: EdgeInsets.all(16),
              child: WorkNodeMetricsCard(nodeId: 'node-1'),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(tester.takeException(), isNull, reason: 'No overflow or exception at $size');
      expect(find.byKey(const ValueKey('node-metrics-card')), findsOneWidget);
      expect(find.byType(LineChart), findsOneWidget);
      expect(find.text('CPU'), findsOneWidget);
      expect(find.text('tokyo-box-01'), findsOneWidget);
      expect(find.text('1d 1h 1m'), findsOneWidget);
      expect(find.text('AMD EPYC 7763'), findsOneWidget);
      expect(find.text('42ms'), findsWidgets);
    }

    // Single-point history & empty history safety checks.
    work.initialMetrics = _sampleMetrics(
      history: const [WorkMetricsSample(tsMs: 1766750000000, cpuPercent: 40, memoryPercent: 60)],
    );
    await tester.pumpWidget(
      _wrapApp(
        store: h.store,
        app: h.app,
        work: work,
        child: const Scaffold(
          body: SingleChildScrollView(child: WorkNodeMetricsCard(nodeId: 'node-1', compact: true)),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.byType(LineChart), findsOneWidget);

    await tester.binding.setSurfaceSize(null);
  });

  testWidgets('DataManagementPage renders all 3 tabs and triggers clean/scratch/chat actions', (tester) async {
    final h = await tester.runAsync(_createTestHarness);
    final work = _FakeWorkAppState(
      store: h!.store,
      db: h.db,
      initialNodes: [_sampleNode()],
      initialOverview: _sampleOverview(),
    )..seed();

    addTearDown(() async {
      work.dispose();
      await tester.runAsync(() async {
        h.app.dispose();
        await h.db.close();
        if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
      });
    });

    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _wrapApp(
        store: h.store,
        app: h.app,
        work: work,
        child: const DataManagementPage(initialScope: StorageScope.remote),
      ),
    );
    await _pumpUntil(
      tester,
      () =>
          find.text('mewhub-app').evaluate().isNotEmpty &&
          find.byType(PieChart).evaluate().isNotEmpty &&
          find.byType(CircularProgressIndicator).evaluate().isEmpty,
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    // Separated remote vs local scope switcher
    expect(find.byKey(const ValueKey('storage-scope-switcher')), findsOneWidget);
    expect(find.byKey(const ValueKey('storage-scope-remote')), findsOneWidget);
    expect(find.byKey(const ValueKey('storage-scope-local')), findsOneWidget);

    // Pill-clipped segmented tabs replace raw Material TabBar (3 remote tabs)
    final segmentedTabs = find.byKey(const ValueKey('storage-segmented-tabs'));
    expect(segmentedTabs, findsOneWidget);
    final tabInkWells = tester.widgetList<InkWell>(find.descendant(of: segmentedTabs, matching: find.byType(InkWell)));
    expect(tabInkWells.length, 3);
    for (final inkWell in tabInkWells) {
      expect(inkWell.borderRadius, MewRadius.rPill);
    }
    expect(find.descendant(of: segmentedTabs, matching: find.byType(TabBar)), findsNothing);
    expect(find.text('项目工作区'), findsOneWidget);
    expect(find.text('无项目缓存'), findsOneWidget);
    expect(find.text('远端工作会话'), findsOneWidget);

    // Tab 0: Workspaces
    expect(find.byType(PieChart), findsOneWidget);
    expect(find.text('mewhub-app'), findsOneWidget);
    expect(find.text('Git'), findsOneWidget);
    expect(find.text('Large chat'), findsNothing);

    // Open clean cache checklist dialog and confirm
    await tester.tap(find.byKey(const ValueKey('ws-clean-cache-ws-1')));
    await tester.pumpAndSettle();
    expect(find.text('build'), findsOneWidget);
    expect(find.text('.dart_tool'), findsOneWidget);
    await tester.tap(find.text('立即清理'));
    await _pumpUntil(tester, () => work.lastCleanedWorkspace == 'ws-1');
    await tester.pumpAndSettle();
    expect(work.lastCleanedCategories, containsAll(['build', '.dart_tool']));

    // Switch to Tab 1: Scratch cache
    await tester.tap(find.text('无项目缓存'));
    await tester.pumpAndSettle();
    expect(find.text('logs/debug.log'), findsOneWidget);
    expect(find.byKey(const ValueKey('scratch-clear-all-btn')), findsOneWidget);
    expect(find.byKey(const ValueKey('scratch-vacuum-db-btn')), findsOneWidget);

    // Switch to Tab 2: Remote work sessions
    await tester.tap(find.text('远端工作会话'));
    await tester.pumpAndSettle();
    expect(find.text('Refactor metrics card'), findsOneWidget);
    expect(find.text('Old archived run'), findsOneWidget);
    expect(find.byKey(const ValueKey('remote-session-unarchive-sess-2')), findsOneWidget);

    // Switch to Local Device Storage scope (dismiss toast overlay from clean-cache first)
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('storage-scope-local')));
    await _pumpUntil(
      tester,
      () => find.byType(BarChart).evaluate().isNotEmpty && find.text('Large chat').evaluate().isNotEmpty,
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('storage-segmented-tabs')), findsNothing);
    expect(find.byType(BarChart), findsOneWidget);
    expect(find.text('Large chat'), findsOneWidget);
    expect(find.text('Pinned chat'), findsOneWidget);
    expect(find.text('Refactor metrics card'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'DataManagementPage shows upgrade card on HTTP 404 in Workspaces and Scratch tabs without local fallback',
    (tester) async {
      final h = await tester.runAsync(_createTestHarness);
      final work = _FakeWorkAppState(
        store: h!.store,
        db: h.db,
        initialNodes: [_sampleNode()],
        storageError: ApiException('Not found', status: 404),
      )..seed();

      addTearDown(() async {
        work.dispose();
        await tester.runAsync(() async {
          h.app.dispose();
          await h.db.close();
          if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
        });
      });

      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        _wrapApp(
          store: h.store,
          app: h.app,
          work: work,
          child: const DataManagementPage(initialScope: StorageScope.remote),
        ),
      );
      await _pumpUntil(
        tester,
        () =>
            find.byKey(const ValueKey('storage-remote-upgrade-card')).evaluate().isNotEmpty &&
            find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );
      await tester.pumpAndSettle();

      // Remote hero card MUST NOT fall back to local storage metrics on 404/null overview.
      expect(find.text('--'), findsOneWidget);
      final heroPie = tester.widget<PieChart>(find.byType(PieChart));
      expect(heroPie.data.sections, hasLength(1));
      expect(heroPie.data.sections.single.value, 1);
      expect(find.byType(BarChart), findsNothing);
      expect(find.text('Large chat'), findsNothing);
      expect(find.text('附件'), findsNothing);
      expect(find.text('备份'), findsNothing);

      expect(find.byKey(const ValueKey('storage-remote-upgrade-card')), findsOneWidget);
      expect(find.byKey(const ValueKey('storage-upgrade-node-btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('storage-open-node-detail-btn')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('storage-upgrade-node-btn')));
      await _pumpUntil(
        tester,
        () => work.upgradeCallCount == 1 && find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );
      await tester.pumpAndSettle();
      expect(work.upgradeCallCount, 1);
      expect(work.lastUpgradeForce, isFalse);

      // Switch to Scratch tab: also renders upgrade card on 404
      await tester.tap(find.text('无项目缓存'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('storage-remote-upgrade-card')), findsOneWidget);
      expect(find.byKey(const ValueKey('storage-upgrade-node-btn')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Non-404 network error renders generic error card instead (still no local fallback!)
      work.storageError = StateError('connection refused');
      await tester.tap(find.text('重试'));
      await _pumpUntil(
        tester,
        () =>
            find.byKey(const ValueKey('storage-remote-upgrade-card')).evaluate().isEmpty &&
            find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );
      await tester.pumpAndSettle();
      expect(find.text('无法读取无项目缓存'), findsOneWidget);
      expect(find.text('--'), findsOneWidget);
    },
  );

  testWidgets('WorkNodeMetricsCard shows upgrade-needed state on HTTP 404', (tester) async {
    final h = await tester.runAsync(_createTestHarness);
    final work = _FakeWorkAppState(
      store: h!.store,
      db: h.db,
      initialNodes: [_sampleNode()],
      metricsError: ApiException('Not found', status: 404),
    )..seed();

    addTearDown(() async {
      work.dispose();
      await tester.runAsync(() async {
        h.app.dispose();
        await h.db.close();
        if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
      });
    });

    await tester.pumpWidget(
      _wrapApp(
        store: h.store,
        app: h.app,
        work: work,
        child: const Scaffold(
          body: SingleChildScrollView(
            padding: EdgeInsets.all(16),
            child: WorkNodeMetricsCard(nodeId: 'node-1'),
          ),
        ),
      ),
    );
    await _pumpUntil(tester, () => find.byKey(const ValueKey('metrics-upgrade-needed')).evaluate().isNotEmpty);
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('metrics-upgrade-needed')), findsOneWidget);
    expect(find.byKey(const ValueKey('metrics-upgrade-node-btn')), findsOneWidget);
    expect(find.text('版本管理'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('metrics-upgrade-node-btn')));
    await tester.pumpAndSettle();
    expect(work.upgradeCallCount, 1);
    expect(work.lastUpgradeForce, isFalse);
  });

  testWidgets('WorkNodeDetailPage elevates version management, removes budgets, and renders clean terminal progress', (
    tester,
  ) async {
    final h = await tester.runAsync(_createTestHarness);
    final futureCooldown = DateTime.now().add(const Duration(minutes: 10)).millisecondsSinceEpoch;
    final work = _FakeWorkAppState(
      store: h!.store,
      db: h.db,
      initialNodes: [_sampleNode()],
      initialMetrics: _sampleMetrics(),
      initialPolicy: const WorkUpdatePolicy(autoCheckEnabled: true, autoApplyEnabled: false, checkIntervalHours: 24),
      initialPackStatus: WorkPackStatus(
        currentVersion: '2.1.0.0',
        availableVersion: '2.2.0.0',
        updateAvailable: true,
        etag: '"abc"',
        lastCheckAtMs: DateTime(2026, 12, 26, 10, 0).millisecondsSinceEpoch,
        nextCheckAtMs: DateTime(2026, 12, 27, 10, 0).millisecondsSinceEpoch,
        rateLimitedUntilMs: futureCooldown,
      ),
      initialUpdateProgress: const WorkUpdateProgress(stage: 'completed', progress: 1.0, version: '2.2.1.0'),
    )..seed();

    addTearDown(() async {
      work.dispose();
      await tester.runAsync(() async {
        h.app.dispose();
        await h.db.close();
        if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
      });
    });

    tester.view.physicalSize = const Size(1280, 960);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _wrapApp(
        store: h.store,
        app: h.app,
        work: work,
        child: const WorkNodeDetailPage(nodeId: 'node-1'),
      ),
    );
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump();

    expect(find.byKey(const ValueKey('node-hero-telemetry-glance')), findsOneWidget);
    final storageTile = find.byKey(const ValueKey('node-detail-storage-tile'));
    await tester.scrollUntilVisible(storageTile, 300, scrollable: find.byType(Scrollable).first);
    expect(storageTile, findsOneWidget);

    // Open Updates, Telemetry & Ops secondary sub-page.
    final opsNav = find.byKey(const ValueKey('node-settings-nav-server-ops'));
    await tester.scrollUntilVisible(opsNav, -300, scrollable: find.byType(Scrollable).first);
    await tester.ensureVisible(opsNav);
    await tester.pumpAndSettle();
    await tester.tap(opsNav);
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump();

    expect(find.byKey(const ValueKey('node-metrics-card')), findsOneWidget);

    final opsScrollable = find.byType(Scrollable).last;
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('node-detail-check-update-btn')),
      300,
      scrollable: opsScrollable,
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('node-detail-check-update-btn')), findsOneWidget);
    expect(find.byKey(const ValueKey('node-detail-remote-upgrade-btn')), findsOneWidget);
    expect(find.text('发现新版本 v2.2.0'), findsOneWidget);
    expect(find.text('立即更新至 v2.2.0'), findsOneWidget);
    expect(find.text('v2.1.0'), findsWidgets);
    expect(find.text('v2.2.0'), findsWidgets);
    expect(find.text('v2.1.0.0'), findsNothing);
    expect(find.text('v2.2.0.0'), findsNothing);
    expect(find.text('v2.2.1.0'), findsNothing);
    expect(find.text('服务器已更新至 v2.2.1'), findsOneWidget);
    expect(find.text('100%'), findsOneWidget);
    expect(find.byIcon(Icons.check_circle_rounded), findsOneWidget);

    // During rate-limit cooldown, re-check stays disabled so the user cannot bypass backoff (P1 #8).
    final cooledBtn = tester.widget<OutlinedButton>(find.byKey(const ValueKey('node-detail-check-update-btn')));
    expect(cooledBtn.onPressed, isNull);
    expect(find.textContaining('限流冷却'), findsWidgets);

    // Once cooldown clears, re-check is enabled and triggers checkNodeUpdate.
    work.initialPackStatus = work.initialPackStatus!.copyWith(rateLimitedUntilMs: 0);
    work.notifyListeners();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('node-detail-check-update-btn')));
    await tester.pumpAndSettle();
    expect(work.checkUpdateCallCount, 1);

    // Restore cooldown state to verify the rate-limit banner caption below.
    work.initialPackStatus = work.initialPackStatus!.copyWith(rateLimitedUntilMs: futureCooldown);
    work.notifyListeners();
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('node-policy-interval-dropdown')),
      300,
      scrollable: opsScrollable,
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('node-policy-auto-check-switch')), findsOneWidget);
    expect(find.byKey(const ValueKey('node-policy-auto-apply-switch')), findsOneWidget);
    expect(find.byKey(const ValueKey('node-policy-interval-dropdown')), findsOneWidget);
    expect(find.textContaining('ETag 304'), findsWidgets);
    expect(find.textContaining('限流冷却'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('node-detail-deploy-opencode-btn')),
      300,
      scrollable: opsScrollable,
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('node-detail-deploy-claude-btn')), findsOneWidget);
    expect(find.byKey(const ValueKey('node-detail-deploy-opencode-btn')), findsOneWidget);

    // Return to overview and open Engine & Runtime Policy secondary sub-page.
    await tester.pageBack();
    await tester.pumpAndSettle();
    final engineNav = find.byKey(const ValueKey('node-settings-nav-engine'));
    await tester.ensureVisible(engineNav);
    await tester.tap(engineNav);
    await tester.pumpAndSettle();

    final engineScrollable = find.byType(Scrollable).last;
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('node-detail-reasoning-dropdown')),
      300,
      scrollable: engineScrollable,
    );
    await tester.pump();
    expect(find.text('Codex CLI 策略与默认档位'), findsOneWidget);
    expect(find.byKey(const ValueKey('node-detail-turn-budget-field')), findsNothing);
    expect(find.byKey(const ValueKey('node-detail-daily-budget-field')), findsNothing);
    expect(find.byType(SegmentedButton<WorkExecutionTier>), findsNothing);
    expect(find.byKey(const ValueKey('node-detail-coding-engines-tile')), findsNothing);
    expect(find.byKey(const ValueKey('node-detail-sandbox-network-switch')), findsOneWidget);

    // Open effort dropdown and verify no "思考强度" text and 6 unified options exist
    await tester.tap(find.byKey(const ValueKey('node-detail-reasoning-dropdown')));
    await tester.pumpAndSettle();
    expect(find.text('思考强度'), findsNothing);
    expect(find.text('Low'), findsOneWidget);
    expect(find.text('Medium'), findsOneWidget);
    expect(find.text('High'), findsWidgets);
    expect(find.text('xHigh'), findsOneWidget);
    expect(find.text('Max'), findsOneWidget);
    expect(find.text('✦ Ultra'), findsOneWidget);

    await tester.tap(find.text('✦ Ultra'));
    await tester.pumpAndSettle();
    expect(work.activeNode?.defaultReasoningEffort, WorkReasoningEffort.ultra);
    expect(work.activeNode?.defaultExecutionTier, WorkExecutionTier.ultra);
  });

  testWidgets('SkillsManagerSheet displays upgrade-needed card on HTTP 404 and opens dialog on desktop', (
    tester,
  ) async {
    final h = await tester.runAsync(_createTestHarness);
    final work = _FakeWorkAppState(
      store: h!.store,
      db: h.db,
      initialNodes: [_sampleNode()],
      fakeTransport: _FakeTransport(throwSkills404: true),
    )..seed();

    addTearDown(() async {
      work.dispose();
      await tester.runAsync(() async {
        h.app.dispose();
        await h.db.close();
        if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
      });
    });

    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _wrapApp(
        store: h.store,
        app: h.app,
        work: work,
        child: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () => unawaited(showSkillsManagerSheet(context, work: work)),
                child: const Text('Open Skills'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('Open Skills'));
    await _pumpUntil(tester, () => find.byKey(const ValueKey('skills-upgrade-needed-card')).evaluate().isNotEmpty);
    await tester.pumpAndSettle();

    expect(find.byType(Dialog), findsOneWidget);
    expect(find.byKey(const ValueKey('skills-upgrade-needed-card')), findsOneWidget);
    expect(find.byKey(const ValueKey('skills-upgrade-server-btn')), findsOneWidget);
    expect(find.byKey(const ValueKey('skills-node-settings-btn')), findsOneWidget);
    expect(find.byKey(const ValueKey('skills-retry-btn')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('skills-upgrade-server-btn')));
    await tester.pumpAndSettle();
    expect(work.upgradeCallCount, 1);
  });

  testWidgets('WorkPreferencesPage unifies effort dropdown and SettingsPage links to /settings/storage', (
    tester,
  ) async {
    final h = await tester.runAsync(_createTestHarness);
    final work = _FakeWorkAppState(store: h!.store, db: h.db, initialNodes: [_sampleNode()])..seed();

    addTearDown(() async {
      work.dispose();
      await tester.runAsync(() async {
        h.app.dispose();
        await h.db.close();
        if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
      });
    });

    await tester.pumpWidget(_wrapApp(store: h.store, app: h.app, work: work, child: const WorkPreferencesPage()));
    await tester.pumpAndSettle();
    expect(find.byType(SegmentedButton<WorkExecutionTier>), findsNothing);
    expect(find.byKey(const ValueKey('work-pref-coding-engines-tile')), findsNothing);

    await tester.pumpWidget(_wrapApp(store: h.store, app: h.app, work: work, child: const SettingsPage()));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('存储与数据管理'), 300);
    expect(find.text('存储与数据管理'), findsOneWidget);
  });
}
