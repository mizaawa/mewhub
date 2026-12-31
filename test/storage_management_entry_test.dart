import 'dart:io';

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/data/conversation.dart';
import 'package:mewhub/data/database.dart';
import 'package:mewhub/state/app_state.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/ui/pages/data_management_page.dart';
import 'package:mewhub/ui/settings/settings_page.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/work/work.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _EntryFakeWorkState extends WorkAppState {
  _EntryFakeWorkState({
    required super.store,
    required super.db,
    required List<WorkNode> nodes,
    Map<String, WorkStorageOverview>? overviewsByNode,
  }) : _nodes = List<WorkNode>.from(nodes),
       _overviewsByNode = overviewsByNode ?? const {};

  final List<WorkNode> _nodes;
  final Map<String, WorkStorageOverview> _overviewsByNode;
  final List<String> fetchedNodeIds = <String>[];

  @override
  List<WorkNode> get nodes => List<WorkNode>.unmodifiable(_nodes);

  @override
  String? get activeNodeId => _nodes.isEmpty ? null : _nodes.first.id;

  @override
  WorkNode? get activeNode => _nodes.isEmpty ? null : _nodes.first;

  @override
  WorkConnectionState connectionStateFor(String nodeId) => WorkConnectionState.connected;

  @override
  int? latencyFor(String nodeId) => 35;

  @override
  Future<WorkStorageOverview> fetchStorageOverview(String nodeId) async {
    fetchedNodeIds.add(nodeId);
    return _overviewsByNode[nodeId] ?? const WorkStorageOverview();
  }

  @override
  Future<List<WorkScratchFile>> listScratchFiles(String nodeId) async =>
      _overviewsByNode[nodeId]?.scratchFiles ?? const [];
}

WorkStorageOverview _overviewFor(String workspaceName) => WorkStorageOverview(
  dataDirBytes: 256 * 1024 * 1024,
  dbBytes: 4 * 1024 * 1024,
  blobsBytes: 12 * 1024 * 1024,
  blobsCount: 3,
  stagingBytes: 1024 * 1024,
  runtimesBytes: 32 * 1024 * 1024,
  scratchBytes: 2 * 1024 * 1024,
  scratchFileCount: 1,
  scratchDir: '/home/mew/data/scratch',
  workspacesTotalBytes: 180 * 1024 * 1024,
  diskTotalBytes: 80 * 1024 * 1024 * 1024,
  diskFreeBytes: 42 * 1024 * 1024 * 1024,
  workspaces: [
    WorkWorkspaceStorageInfo(
      id: 'ws-$workspaceName',
      name: workspaceName,
      path: '/home/mew/workspaces/$workspaceName',
      exists: true,
      isGitRepo: true,
      sizeBytes: 180 * 1024 * 1024,
      fileCount: 420,
      sessionCount: 4,
      cacheBytes: 24 * 1024 * 1024,
      cacheDirs: const ['build'],
    ),
  ],
  scratchFiles: const [
    WorkScratchFile(name: 'notes.txt', relPath: 'notes.txt', sizeBytes: 1024, modifiedMs: 1766750000000),
  ],
  sessions: const [
    WorkRemoteSessionStorageInfo(
      sessionId: 'rs-1',
      title: 'Cloud refactor run',
      workspaceId: 'ws-alpha',
      workspaceName: 'alpha',
      state: 'idle',
      archived: false,
      eventCount: 18,
      approxBytes: 64 * 1024,
      updatedAtMs: 1766750000000,
    ),
  ],
);

Future<({Directory tmpDir, AppDatabase db, SettingsStore store, AppState app})> _createHarness({
  AppLang lang = AppLang.zh,
}) async {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  FlutterSecureStorage.setMockInitialValues({});
  final tmpDir = await Directory.systemTemp.createTemp('mewhub_storage_entry_');
  final supportDir = Directory(p.join(tmpDir.path, 'support'));
  await supportDir.create(recursive: true);
  AppPaths.support = supportDir;
  AppPaths.cache = tmpDir;
  final db = await AppDatabase.open(p.join(tmpDir.path, 'test.db'));
  final store = await SettingsStore.load();
  store.update((s) => s.copyWith(language: lang));
  I18n.apply(lang);
  final app = AppState(store: store, db: db);
  await app.db.saveConversation(Conversation(id: 'local-1', title: 'Local Notes Chat', assistantId: 'default'));
  await app.db.saveConversation(
    Conversation(id: 'local-2', title: 'Pinned Local Chat', assistantId: 'default', pinned: true),
  );
  await app.refreshList();
  return (tmpDir: tmpDir, db: db, store: store, app: app);
}

Widget _wrapApp({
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
    ],
    child: MaterialApp(
      theme: brightness == Brightness.dark ? MewTheme.dark(0) : MewTheme.light(0),
      routes: {
        '/settings/storage': (ctx) {
          final arg = ModalRoute.of(ctx)?.settings.arguments;
          if (arg is DataManagementRouteArgs) {
            return DataManagementPage(initialScope: arg.scope, initialTab: arg.initialTab, initialNodeId: arg.nodeId);
          }
          if (arg is int) {
            return arg == 2
                ? const DataManagementPage(initialScope: StorageScope.local)
                : DataManagementPage(initialScope: StorageScope.remote, initialTab: arg);
          }
          return const DataManagementPage();
        },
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
  testWidgets('SettingsPage storage entry opens Local Storage first with prominent Cloud switcher', (tester) async {
    final h = await tester.runAsync(_createHarness);
    final node = WorkNode(id: 'node-1', name: 'Tokyo Cloud', address: 'tokyo.example.com', online: true);
    final work = _EntryFakeWorkState(
      store: h!.store,
      db: h.db,
      nodes: [node],
      overviewsByNode: {'node-1': _overviewFor('alpha-repo')},
    );
    addTearDown(() async {
      work.dispose();
      await tester.runAsync(() async {
        await h.store.flush();
        h.app.dispose();
        h.store.dispose();
        await h.db.close();
        if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
      });
    });

    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(_wrapApp(store: h.store, app: h.app, work: work, child: const SettingsPage()));
    await tester.pumpAndSettle();

    final tile = find.byKey(const ValueKey('settings-storage-tile'));
    await tester.scrollUntilVisible(tile, 300, scrollable: find.byType(Scrollable).first);
    await tester.ensureVisible(tile);
    await tester.pumpAndSettle();
    expect(tile, findsOneWidget);

    await tester.tap(tile);
    await _pumpUntil(
      tester,
      () => find.byType(DataManagementPage).evaluate().isNotEmpty && find.byType(BarChart).evaluate().isNotEmpty,
    );
    await tester.pumpAndSettle();

    // Must land directly on Local Storage, NOT Cloud Computer management.
    expect(find.byKey(const ValueKey('storage-scope-switcher')), findsOneWidget);
    expect(find.byKey(const ValueKey('storage-scope-local')), findsOneWidget);
    expect(find.byKey(const ValueKey('storage-scope-remote')), findsOneWidget);
    expect(find.text('本机存储'), findsOneWidget);
    expect(find.text('云电脑存储'), findsOneWidget);
    expect(find.byType(BarChart), findsOneWidget);
    expect(find.text('Local Notes Chat'), findsOneWidget);
    expect(find.byKey(const ValueKey('storage-segmented-tabs')), findsNothing);

    // Local Storage option sits to the left of Cloud Storage, aligned on identical top/bottom bounds.
    final localRect = tester.getRect(find.byKey(const ValueKey('storage-scope-local')));
    final remoteRect = tester.getRect(find.byKey(const ValueKey('storage-scope-remote')));
    expect(localRect.right, lessThanOrEqualTo(remoteRect.left));
    expect((localRect.top - remoteRect.top).abs(), lessThanOrEqualTo(0.5));
    expect((localRect.height - remoteRect.height).abs(), lessThanOrEqualTo(0.5));

    // One-tap switch to Cloud Storage shows remote workspaces & tabs.
    await tester.tap(find.byKey(const ValueKey('storage-scope-remote')));
    await _pumpUntil(tester, () => find.text('alpha-repo').evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('storage-segmented-tabs')), findsOneWidget);
    expect(find.text('alpha-repo'), findsOneWidget);

    // One-tap switch back to Local Storage returns cleanly.
    await tester.tap(find.byKey(const ValueKey('storage-scope-local')));
    await tester.pumpAndSettle();
    expect(find.byType(BarChart), findsOneWidget);
    expect(find.text('Local Notes Chat'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Default DataManagementPage (no initialScope) starts on Local Storage even with cloud nodes', (
    tester,
  ) async {
    final h = await tester.runAsync(_createHarness);
    final work = _EntryFakeWorkState(
      store: h!.store,
      db: h.db,
      nodes: [WorkNode(id: 'node-1', name: 'Prod Box', address: 'prod.example.com', online: true)],
      overviewsByNode: {'node-1': _overviewFor('prod-service')},
    );
    addTearDown(() async {
      work.dispose();
      await tester.runAsync(() async {
        await h.store.flush();
        h.app.dispose();
        h.store.dispose();
        await h.db.close();
        if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
      });
    });

    await tester.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(_wrapApp(store: h.store, app: h.app, work: work, child: const DataManagementPage()));
    await _pumpUntil(
      tester,
      () => find.byType(BarChart).evaluate().isNotEmpty && find.text('Local Notes Chat').evaluate().isNotEmpty,
    );
    await tester.pumpAndSettle();

    expect(find.byType(BarChart), findsOneWidget);
    expect(find.text('Local Notes Chat'), findsOneWidget);
    expect(find.text('prod-service'), findsNothing);
    expect(find.byKey(const ValueKey('storage-scope-local')), findsOneWidget);
    expect(find.byKey(const ValueKey('storage-scope-remote')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Cloud node route starts on Cloud Storage while keeping 1-tap Local Storage switcher visible', (
    tester,
  ) async {
    final h = await tester.runAsync(_createHarness);
    final nodes = [
      WorkNode(id: 'node-1', name: 'Primary Node', address: 'one.example.com', online: true),
      WorkNode(id: 'node-2', name: 'Secondary Long Cloud Node Name', address: 'two.example.com', online: true),
    ];
    final work = _EntryFakeWorkState(
      store: h!.store,
      db: h.db,
      nodes: nodes,
      overviewsByNode: {'node-1': _overviewFor('repo-one'), 'node-2': _overviewFor('repo-two')},
    );
    addTearDown(() async {
      work.dispose();
      await tester.runAsync(() async {
        await h.store.flush();
        h.app.dispose();
        h.store.dispose();
        await h.db.close();
        if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
      });
    });

    await tester.binding.setSurfaceSize(const Size(360, 740));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      _wrapApp(
        store: h.store,
        app: h.app,
        work: work,
        child: const DataManagementPage(initialScope: StorageScope.remote, initialNodeId: 'node-2'),
      ),
    );
    await _pumpUntil(tester, () => find.text('repo-two').evaluate().isNotEmpty);
    await tester.pumpAndSettle();

    // Opened on targeted node in Cloud Storage, with AppBar node selector & Local switcher both visible.
    expect(find.text('repo-two'), findsOneWidget);
    expect(find.byKey(const ValueKey('storage-node-selector')), findsOneWidget);
    expect(find.byKey(const ValueKey('storage-scope-local')), findsOneWidget);
    expect(find.byKey(const ValueKey('storage-scope-remote')), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 1-tap switch to Local Storage works immediately.
    await tester.tap(find.byKey(const ValueKey('storage-scope-local')));
    await _pumpUntil(tester, () => find.byType(BarChart).evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    expect(find.text('Local Notes Chat'), findsOneWidget);
    expect(find.text('repo-two'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Cloud Storage empty state with no nodes offers 1-tap return to Local Storage without overflow', (
    tester,
  ) async {
    final h = await tester.runAsync(_createHarness);
    final work = _EntryFakeWorkState(store: h!.store, db: h.db, nodes: const []);
    addTearDown(() async {
      work.dispose();
      await tester.runAsync(() async {
        await h.store.flush();
        h.app.dispose();
        h.store.dispose();
        await h.db.close();
        if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
      });
    });

    // Deliberately tight mobile viewport where non-scrollable EmptyState previously overflowed.
    await tester.binding.setSurfaceSize(const Size(360, 560));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      _wrapApp(
        store: h.store,
        app: h.app,
        work: work,
        child: const DataManagementPage(initialScope: StorageScope.remote),
      ),
    );
    await _pumpUntil(tester, () => find.byKey(const ValueKey('storage-switch-to-local-cta')).evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    await tester.tap(find.byKey(const ValueKey('storage-switch-to-local-cta')));
    await _pumpUntil(tester, () => find.byType(BarChart).evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('Local Notes Chat'), 200, scrollable: find.byType(Scrollable).first);
    expect(find.text('Local Notes Chat'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'DataManagementPage and SettingsPage have zero overflow across mobile (360px), compact (320px), and desktop (1280px)',
    (tester) async {
      for (final lang in [AppLang.zh, AppLang.en]) {
        final h = await tester.runAsync(() => _createHarness(lang: lang));
        final work = _EntryFakeWorkState(
          store: h!.store,
          db: h.db,
          nodes: [
            WorkNode(id: 'node-1', name: 'Tokyo Production Server', address: 'tokyo.example.com', online: true),
            WorkNode(id: 'node-2', name: 'Osaka Backup Node', address: 'osaka.example.com', online: false),
          ],
          overviewsByNode: {
            'node-1': _overviewFor('mewhub-monorepo-very-long-workspace-name'),
            'node-2': _overviewFor('secondary-repo'),
          },
        );

        try {
          for (final (size, brightness) in <(Size, Brightness)>[
            (const Size(320, 640), Brightness.light),
            (const Size(360, 640), Brightness.dark),
            (const Size(1280, 800), Brightness.light),
          ]) {
            await tester.binding.setSurfaceSize(size);

            // 1. SettingsPage alignment check (equal height quick status cards + centered desktop layout)
            await tester.pumpWidget(
              _wrapApp(store: h.store, app: h.app, work: work, brightness: brightness, child: const SettingsPage()),
            );
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull, reason: 'SettingsPage overflowed at $size ($lang, $brightness)');

            if (size.width >= 1200) {
              final storageTile = find.byKey(const ValueKey('settings-storage-tile'));
              await tester.scrollUntilVisible(storageTile, 300, scrollable: find.byType(Scrollable).first);
              await tester.pumpAndSettle();
              final rect = tester.getRect(storageTile);
              expect(
                rect.width,
                lessThanOrEqualTo(900),
                reason: 'Desktop settings should stay centered within maxWidth',
              );
            }

            // 2. DataManagementPage in Local scope with simulated keyboard inset on mobile
            await tester.pumpWidget(
              MediaQuery(
                data: MediaQueryData(
                  size: size,
                  viewInsets: size.width < 400 ? const EdgeInsets.only(bottom: 240) : EdgeInsets.zero,
                ),
                child: _wrapApp(
                  store: h.store,
                  app: h.app,
                  work: work,
                  brightness: brightness,
                  child: const DataManagementPage(),
                ),
              ),
            );
            await _pumpUntil(
              tester,
              () =>
                  find.byType(PieChart).evaluate().isNotEmpty &&
                  find.byType(CircularProgressIndicator).evaluate().isEmpty,
            );
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull, reason: 'Local DataManagementPage overflowed at $size ($lang)');

            // Verify local search scrolls cleanly into view, focuses, and unfocuses on scope switch.
            final searchField = find.byKey(const ValueKey('storage-chat-search'));
            await tester.scrollUntilVisible(searchField, 180, scrollable: find.byType(Scrollable).first);
            await tester.pumpAndSettle();
            expect(searchField, findsOneWidget);
            await tester.tap(searchField);
            await tester.pump();
            final searchFocusNode = tester
                .state<EditableTextState>(find.descendant(of: searchField, matching: find.byType(EditableText)))
                .widget
                .focusNode;
            expect(searchFocusNode.hasFocus, isTrue);

            await tester.tap(find.byKey(const ValueKey('storage-scope-remote')));
            await tester.pumpAndSettle();
            expect(searchFocusNode.hasFocus, isFalse);
            expect(tester.takeException(), isNull, reason: 'Scope switch with keyboard inset failed at $size ($lang)');

            // 3. Cloud scope at standard viewport (keyboard dismissed): cycle all 3 remote tabs and assert content.
            await tester.pumpWidget(
              _wrapApp(
                store: h.store,
                app: h.app,
                work: work,
                brightness: brightness,
                child: const DataManagementPage(initialScope: StorageScope.remote),
              ),
            );
            await _pumpUntil(
              tester,
              () =>
                  find.byKey(const ValueKey('storage-segmented-tabs')).evaluate().isNotEmpty &&
                  find.byType(CircularProgressIndicator).evaluate().isEmpty,
            );
            await tester.pumpAndSettle();
            await tester.scrollUntilVisible(
              find.text('mewhub-monorepo-very-long-workspace-name'),
              180,
              scrollable: find.byType(Scrollable).first,
            );
            expect(find.text('mewhub-monorepo-very-long-workspace-name'), findsOneWidget);
            expect(tester.takeException(), isNull, reason: 'Cloud Workspaces overflowed at $size ($lang)');

            await tester.tap(find.text(lang == AppLang.zh ? '无项目缓存' : 'Scratch'));
            await tester.pumpAndSettle();
            expect(find.byKey(const ValueKey('scratch-clear-all-btn')), findsOneWidget);
            expect(tester.takeException(), isNull, reason: 'Cloud Scratch overflowed at $size ($lang)');

            await tester.tap(find.text(lang == AppLang.zh ? '远端工作会话' : 'Remote Sessions'));
            await tester.pumpAndSettle();
            expect(find.byKey(const ValueKey('remote-sessions-archive-btn')), findsOneWidget);
            expect(tester.takeException(), isNull, reason: 'Cloud Remote Sessions overflowed at $size ($lang)');
          }
        } finally {
          await tester.binding.setSurfaceSize(null);
          work.dispose();
          await tester.runAsync(() async {
            await h.store.flush();
            h.app.dispose();
            h.store.dispose();
            await h.db.close();
            if (await h.tmpDir.exists()) await h.tmpDir.delete(recursive: true);
          });
        }
      }
    },
  );
}
