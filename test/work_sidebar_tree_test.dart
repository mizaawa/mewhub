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
import 'package:mewhub/ui/chat/chat_drawer.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/ui/work/work_drawer_panel.dart';
import 'package:mewhub/ui/work/work_node_detail_page.dart';
import 'package:mewhub/ui/work/work_project_sheets.dart';
import 'package:mewhub/work/work.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _RecordingWorkState extends WorkAppState {
  _RecordingWorkState({
    required super.store,
    required super.db,
    required List<WorkNode> nodes,
    required List<WorkWorkspaceInfo> workspaces,
    required List<WorkSession> sessions,
  }) : _nodes = List<WorkNode>.from(nodes),
       _workspaces = List<WorkWorkspaceInfo>.from(workspaces),
       _sessions = List<WorkSession>.from(sessions),
       _activeNodeId = nodes.isEmpty ? null : nodes.first.id;

  final List<WorkNode> _nodes;
  List<WorkWorkspaceInfo> _workspaces;
  final List<WorkSession> _sessions;
  final String? _activeNodeId;

  final List<String> archivedIds = [];
  final List<String> hardDeletedIds = [];
  final List<({String sessionId, String? title, bool createGitWorktree})> forkCalls = [];
  final List<
    ({
      String workspaceId,
      String? name,
      String? path,
      bool createIfMissing,
      bool moveFiles,
      String? defaultEngine,
      String? defaultModel,
      String? approvalPolicy,
      bool? sandboxNetwork,
    })
  >
  updateWorkspaceCalls = [];
  final List<({String mode, String? name, String? path, bool gitInit, String? adoptKey})> createWorkspaceCalls = [];
  final List<({String workspaceId, bool deleteFiles, bool deleteSessions})> deleteWorkspaceCalls = [];
  final List<({String workspaceKey, List<String> sessionIds, bool deleteFiles, bool deleteSessions})>
  deleteOrphanCalls = [];
  final List<({String workspaceKey, String? name, String? path, bool createIfMissing})> adoptWorkspaceCalls = [];
  WorkRemoteDirListing? mockDirListing;
  Object? mockDirError;

  Object? nextCreateError;

  @override
  List<WorkNode> get nodes => List.unmodifiable(_nodes);

  @override
  String? get activeNodeId => _activeNodeId;

  @override
  WorkNode? get activeNode => _nodes.where((n) => n.id == _activeNodeId).firstOrNull;

  @override
  WorkConnectionState connectionStateFor(String nodeId) => WorkConnectionState.connected;

  @override
  int? latencyFor(String nodeId) => 18;

  @override
  List<WorkWorkspaceInfo> get activeWorkspaces => List.unmodifiable(_workspaces);

  @override
  List<WorkSession> sessionsForNode(String nodeId) => _sessions.where((s) => s.nodeId == nodeId).toList();

  @override
  Future<List<WorkSession>> refreshAllConnectedSessions() async => List.unmodifiable(_sessions);

  @override
  Future<List<WorkWorkspaceInfo>> refreshActiveWorkspaces() async => List.unmodifiable(_workspaces);

  @override
  Future<WorkWorkspaceInfo> createProjectWorkspace({
    String mode = 'existing',
    String? name,
    String? path,
    String? repoUrl,
    String? branch,
    bool gitInit = false,
    String? githubToken,
    String? adoptKey,
  }) async {
    createWorkspaceCalls.add((mode: mode, name: name, path: path, gitInit: gitInit, adoptKey: adoptKey));
    final err = nextCreateError;
    if (err != null) {
      nextCreateError = null;
      throw err;
    }
    final created = WorkWorkspaceInfo(
      id: 'ws-created',
      name: (name != null && name.isNotEmpty) ? name : (path ?? 'new-project').split('/').last,
      path: path ?? '/srv/new',
    );
    _workspaces = [..._workspaces, created];
    notifyListeners();
    return created;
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
      createIfMissing: createIfMissing,
      moveFiles: moveFiles,
      defaultEngine: defaultEngine,
      defaultModel: defaultModel,
      approvalPolicy: approvalPolicy,
      sandboxNetwork: sandboxNetwork,
    ));
    final prev = _workspaces.where((ws) => ws.id == workspaceId).firstOrNull;
    final updated = WorkWorkspaceInfo(
      id: workspaceId,
      name: name ?? workspaceId,
      path: path ?? '/srv/updated',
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
    adoptWorkspaceCalls.add((workspaceKey: workspaceKey, name: name, path: path, createIfMissing: createIfMissing));
    final adopted = WorkWorkspaceInfo(
      id: 'ws-adopted',
      name: (name != null && name.isNotEmpty) ? name : workspaceKey,
      path: path ?? '/srv/workspaces/adopted',
    );
    _workspaces = [..._workspaces, adopted];
    notifyListeners();
    return adopted;
  }

  @override
  Future<WorkRemoteDirListing> listRemoteDirs(String nodeId, {String? path, bool includeHidden = false}) async {
    if (mockDirError != null) throw mockDirError!;
    return mockDirListing ??
        const WorkRemoteDirListing(
          currentPath: '/home/mew/workspaces',
          parentPath: '/home/mew',
          homeDir: '/home/mew',
          workspacesDir: '/home/mew/workspaces',
          entries: [
            WorkRemoteDirEntry(name: 'alpha', path: '/home/mew/workspaces/alpha', isGitRepo: true),
            WorkRemoteDirEntry(name: 'notes', path: '/home/mew/workspaces/notes', isGitRepo: false),
          ],
        );
  }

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

  @override
  Future<void> archiveSession(String sessionId) async {
    archivedIds.add(sessionId);
    _sessions.removeWhere((s) => s.id == sessionId);
    notifyListeners();
  }

  @override
  Future<void> hardDeleteSession(String sessionId) async {
    hardDeletedIds.add(sessionId);
    _sessions.removeWhere((s) => s.id == sessionId);
    notifyListeners();
  }

  @override
  Future<WorkSessionController> forkSession(String sessionId, {String? title, bool createGitWorktree = false}) async {
    forkCalls.add((sessionId: sessionId, title: title, createGitWorktree: createGitWorktree));
    final forked = WorkSession(
      id: 'forked-1',
      nodeId: _activeNodeId ?? 'node-1',
      workspacePath: 'ws-main',
      workspaceName: 'MewHub',
      title: title ?? 'Branched Task',
    );
    _sessions.insert(0, forked);
    notifyListeners();
    return WorkSessionController(session: forked, db: db, transportProvider: () => null);
  }

  @override
  Future<WorkSessionController> createSession({
    String? nodeId,
    String? workspacePath,
    String? title,
    WorkApprovalPolicy? approvalPolicy,
    WorkReasoningEffort? reasoningEffort,
    WorkExecutionTier? executionTier,
    String? modelRef,
    String? engineId,
  }) async {
    final created = WorkSession(
      id: 'created-${_sessions.length + 1}',
      nodeId: nodeId ?? _activeNodeId ?? 'node-1',
      workspacePath: workspacePath ?? '_none',
      title: title ?? 'New Task',
    );
    _sessions.insert(0, created);
    notifyListeners();
    return WorkSessionController(session: created, db: db, transportProvider: () => null);
  }

  @override
  Future<void> togglePinSession(String sessionId) async {}
}

Future<void> _pumpFrames(WidgetTester tester, [int count = 12]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 25));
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

  setUp(() async {
    WorkDrawerPanel.resetPersistedStateForTest();
    root = await Directory.systemTemp.createTemp('mewhub_sidebar_tree_');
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
  });

  tearDown(() async {
    WorkDrawerPanel.resetPersistedStateForTest();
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

  List<WorkSession> buildSessions(String wsId, String prefix, int count) => [
    for (var i = 1; i <= count; i++)
      WorkSession(
        id: '$prefix-$i',
        nodeId: 'node-1',
        workspacePath: wsId,
        workspaceName: 'MewHub',
        title: '$prefix Task $i',
        gitBranch: 'feat/$i',
        lastPreview: 'Summary line for $prefix task $i',
        updatedAt: DateTime(2026, 12, 27, 12, 0).subtract(Duration(minutes: i)),
      ),
  ];

  Widget wrap(Widget child, WorkAppState work, {bool disableAnimations = true}) => MultiProvider(
    providers: [
      ChangeNotifierProvider<SettingsStore>.value(value: store),
      ChangeNotifierProvider<AppState>.value(value: app),
      ChangeNotifierProvider<WorkAppState>.value(value: work),
      ChangeNotifierProvider(create: (_) => TtsService()),
    ],
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: MewTheme.light(0),
      builder: (context, inner) => MediaQuery(
        data: MediaQuery.of(context).copyWith(disableAnimations: disableAnimations),
        child: inner!,
      ),
      routes: {
        '/work/pair': (_) => const Scaffold(body: Center(child: Text('PAIR_ROUTE'))),
        '/work/nodes': (_) => const Scaffold(body: Center(child: Text('NODES_ROUTE'))),
        '/work/github': (_) => const Scaffold(body: Center(child: Text('GITHUB_ROUTE'))),
        '/settings/storage': (_) => const Scaffold(body: Center(child: Text('STORAGE_ROUTE'))),
      },
      home: child,
    ),
  );

  testWidgets(
    'Phone 360x800 starts collapsed, expands to 3 tasks + Show all/Show less, swaps folder icon, zero overflow',
    (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final work = _RecordingWorkState(
        store: store,
        db: db,
        nodes: [WorkNode(id: 'node-1', name: 'Tokyo Dev Box', address: 'tokyo.example.com')],
        workspaces: const [
          WorkWorkspaceInfo(
            id: 'ws-main',
            name: 'MewHub',
            path: '/srv/mewhub',
            isGitRepo: true,
            gitBranch: 'main',
            dirtyCount: 2,
          ),
        ],
        sessions: buildSessions('ws-main', 'alpha', 7),
      );
      work.setMode(AppWorkspaceMode.work);
      addTearDown(work.dispose);

      await tester.pumpWidget(wrap(Scaffold(body: SizedBox(width: 316, child: ChatDrawer(embedded: false))), work));
      await _pumpFrames(tester);

      // Compact coding engine pill shown on SidebarQuickNodeSwitcher.
      expect(find.byKey(const ValueKey('sidebar-quick-node-engine-badge')), findsOneWidget);
      expect(find.text('Codex CLI'), findsWidgets);

      // Collapsed visual state: closed folder icon & tasks hidden; no _none folder box.
      expect(find.byKey(const ValueKey('work-folder-ws-main')), findsOneWidget);
      expect(find.byKey(const ValueKey('work-folder-_none')), findsNothing);
      expect(find.byKey(const ValueKey('work-sidebar-projects-header')), findsOneWidget);
      expect(find.byKey(const ValueKey('work-sidebar-conversations-header')), findsOneWidget);
      expect(find.byIcon(Icons.folder_rounded), findsOneWidget);
      expect(find.byIcon(Icons.folder_open_rounded), findsNothing);
      expect(find.text('alpha Task 1'), findsNothing);

      // Expand folder: icon flips to folder_open_rounded, shows 3 tasks + 展开全部 (还有 4 条).
      await tester.tap(find.byKey(const ValueKey('work-folder-ws-main')));
      await _pumpFrames(tester);
      expect(find.byIcon(Icons.folder_open_rounded), findsOneWidget);
      expect(find.byIcon(Icons.folder_rounded), findsNothing);
      expect(find.text('alpha Task 1'), findsOneWidget);
      expect(find.text('alpha Task 3'), findsOneWidget);
      expect(find.text('alpha Task 4'), findsNothing);
      expect(find.byKey(const ValueKey('work-folder-expand-all-ws-main')), findsOneWidget);
      expect(find.text('展开全部 (还有 4 条)'), findsOneWidget);

      // Tap 展开全部 -> all 7 visible + 收起部分.
      final phoneExpandAll = find.byKey(const ValueKey('work-folder-expand-all-ws-main'));
      await tester.ensureVisible(phoneExpandAll);
      await _pumpFrames(tester, 4);
      await tester.tap(phoneExpandAll);
      await _pumpFrames(tester);
      expect(find.text('alpha Task 7'), findsOneWidget);
      final phoneCollapseSome = find.byKey(const ValueKey('work-folder-collapse-some-ws-main'));
      expect(phoneCollapseSome, findsOneWidget);

      // Tap 收起部分 -> back to 3 tasks.
      await tester.ensureVisible(phoneCollapseSome);
      await _pumpFrames(tester, 4);
      await tester.tap(phoneCollapseSome);
      await _pumpFrames(tester);
      expect(find.text('alpha Task 4'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Desktop 1280x800 embedded sidebar starts collapsed, expands to 5 tasks, expand-all and toggle-all work, zero overflow',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final work = _RecordingWorkState(
        store: store,
        db: db,
        nodes: [WorkNode(id: 'node-1', name: 'Tokyo Dev Box', address: 'tokyo.example.com')],
        workspaces: const [
          WorkWorkspaceInfo(id: 'ws-main', name: 'MewHub', path: '/srv/mewhub', isGitRepo: true, gitBranch: 'dev'),
        ],
        sessions: buildSessions('ws-main', 'desk', 7),
      );
      work.setMode(AppWorkspaceMode.work);
      addTearDown(work.dispose);

      await tester.pumpWidget(
        wrap(
          Scaffold(
            body: Row(
              children: const [
                SizedBox(width: 316, child: ChatDrawer(embedded: true)),
                Expanded(child: Center(child: Text('STAGE'))),
              ],
            ),
          ),
          work,
        ),
      );
      await _pumpFrames(tester);

      // Desktop starts collapsed with closed folder icon and tasks hidden.
      expect(find.byIcon(Icons.folder_rounded), findsOneWidget);
      expect(find.byIcon(Icons.folder_open_rounded), findsNothing);
      expect(find.text('desk Task 1'), findsNothing);

      // Expand folder -> open folder icon and 5 tasks visible + 展开全部 (还有 2 条).
      await tester.tap(find.byKey(const ValueKey('work-folder-ws-main')));
      await _pumpFrames(tester);
      expect(find.byIcon(Icons.folder_open_rounded), findsOneWidget);
      expect(find.text('desk Task 1'), findsOneWidget);
      expect(find.text('desk Task 5'), findsOneWidget);
      expect(find.text('desk Task 6'), findsNothing);
      expect(find.text('展开全部 (还有 2 条)'), findsOneWidget);

      final desktopExpandAll = find.byKey(const ValueKey('work-folder-expand-all-ws-main'));
      await tester.ensureVisible(desktopExpandAll);
      await _pumpFrames(tester, 4);
      await tester.tap(desktopExpandAll);
      await _pumpFrames(tester);
      expect(find.text('desk Task 7'), findsOneWidget);

      // Toggle all collapse -> closed folder icons; toggle all expand -> open again.
      await tester.tap(find.byKey(const ValueKey('work-drawer-toggle-all-folders')));
      await _pumpFrames(tester);
      expect(find.byIcon(Icons.folder_rounded), findsOneWidget);
      expect(find.text('desk Task 1'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('work-drawer-toggle-all-folders')));
      await _pumpFrames(tester);
      expect(find.byIcon(Icons.folder_open_rounded), findsOneWidget);
      expect(find.text('desk Task 7'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Search auto-expands matching folder, hides non-matching folders, and reveals all matching hits', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final work = _RecordingWorkState(
      store: store,
      db: db,
      nodes: [WorkNode(id: 'node-1', name: 'Tokyo Node', address: 'tokyo.example.com')],
      workspaces: const [
        WorkWorkspaceInfo(id: 'ws-a', name: 'Alpha', path: '/srv/alpha'),
        WorkWorkspaceInfo(id: 'ws-b', name: 'Beta', path: '/srv/beta'),
      ],
      sessions: [
        ...buildSessions('ws-a', 'needle', 6),
        WorkSession(
          id: 'beta-1',
          nodeId: 'node-1',
          workspacePath: 'ws-b',
          workspaceName: 'Beta',
          title: 'Unrelated Beta Task',
        ),
      ],
    );
    addTearDown(work.dispose);

    await tester.pumpWidget(
      wrap(
        Scaffold(
          body: SizedBox(width: 316, child: WorkDrawerPanel(embedded: false, onClose: () {})),
        ),
        work,
      ),
    );
    await _pumpFrames(tester);

    expect(find.text('needle Task 6'), findsNothing);
    await tester.enterText(find.byKey(const ValueKey('work-drawer-search')), 'needle');
    await _pumpFrames(tester);

    // Matching folder auto-expands and shows all 6 matches; non-matching Beta is hidden.
    expect(find.byKey(const ValueKey('work-folder-ws-a')), findsOneWidget);
    expect(find.byKey(const ValueKey('work-folder-ws-b')), findsNothing);
    expect(find.text('needle Task 1'), findsOneWidget);
    expect(find.text('needle Task 6'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Task long-press menu exposes Pin, Rename, 创建新分支, 归档, 删除 and triggers work actions', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final work = _RecordingWorkState(
      store: store,
      db: db,
      nodes: [WorkNode(id: 'node-1', name: 'Tokyo Node', address: 'tokyo.example.com')],
      workspaces: const [WorkWorkspaceInfo(id: 'ws-main', name: 'MewHub', path: '/srv/mewhub')],
      sessions: buildSessions('ws-main', 'item', 3),
    );
    addTearDown(work.dispose);

    await tester.pumpWidget(
      wrap(
        Scaffold(
          body: SizedBox(width: 316, child: WorkDrawerPanel(embedded: true, onClose: () {})),
        ),
        work,
      ),
    );
    await _pumpFrames(tester);
    await tester.tap(find.byKey(const ValueKey('work-folder-ws-main')));
    await _pumpFrames(tester);

    // Open menu on item-1 and verify all 5 actions exist.
    await tester.longPress(find.text('item Task 1'));
    await _pumpFrames(tester);
    expect(find.byKey(const ValueKey('work-action-pin')), findsOneWidget);
    expect(find.byKey(const ValueKey('work-action-rename')), findsOneWidget);
    expect(find.byKey(const ValueKey('work-action-branch')), findsOneWidget);
    expect(find.byKey(const ValueKey('work-action-archive')), findsOneWidget);
    expect(find.byKey(const ValueKey('work-action-delete')), findsOneWidget);

    // Test 创建新分支 dialog with custom title + worktree switch (default true).
    await tester.tap(find.byKey(const ValueKey('work-action-branch')));
    await _pumpFrames(tester);
    expect(find.byKey(const ValueKey('work-branch-title-input')), findsOneWidget);
    expect(find.byKey(const ValueKey('work-branch-worktree-switch')), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('work-branch-title-input')), 'Feature Spike');
    await tester.tap(find.text('创建分支'));
    await _pumpFrames(tester);
    expect(work.forkCalls, hasLength(1));
    expect(work.forkCalls.single.sessionId, 'item-1');
    expect(work.forkCalls.single.title, 'Feature Spike');
    expect(work.forkCalls.single.createGitWorktree, isTrue);

    // Test 归档 action.
    await tester.longPress(find.text('item Task 2'));
    await _pumpFrames(tester);
    await tester.tap(find.byKey(const ValueKey('work-action-archive')));
    await _pumpFrames(tester);
    expect(work.archivedIds, ['item-2']);

    // Test 删除 (hardDeleteSession) with confirmation dialog.
    await tester.longPress(find.text('item Task 3'));
    await _pumpFrames(tester);
    await tester.tap(find.byKey(const ValueKey('work-action-delete')));
    await _pumpFrames(tester);
    await tester.tap(find.text('确定'));
    await _pumpFrames(tester);
    expect(work.hardDeletedIds, ['item-3']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Project folder menu opens Edit Project Dialog on desktop and saves via updateProjectWorkspace', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final work = _RecordingWorkState(
      store: store,
      db: db,
      nodes: [WorkNode(id: 'node-1', name: 'Tokyo Node', address: 'tokyo.example.com')],
      workspaces: const [
        WorkWorkspaceInfo(
          id: 'ws-main',
          name: 'MewHub',
          path: '/srv/mewhub',
          defaultEngine: 'codex-appserver',
          approvalPolicy: 'ask',
        ),
      ],
      sessions: const [],
    );
    addTearDown(work.dispose);

    await tester.pumpWidget(
      wrap(
        Scaffold(
          body: SizedBox(width: 316, child: WorkDrawerPanel(embedded: true, onClose: () {})),
        ),
        work,
      ),
    );
    await _pumpFrames(tester);

    // Tap inline ⋯ button on expanded folder.
    await tester.tap(find.byKey(const ValueKey('work-folder-menu-ws-main')));
    await _pumpFrames(tester);
    expect(find.byKey(const ValueKey('work-ws-action-rename')), findsOneWidget);
    expect(find.byKey(const ValueKey('work-ws-action-edit')), findsOneWidget);
    expect(find.byKey(const ValueKey('work-ws-action-remove')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('work-ws-action-edit')));
    await _pumpFrames(tester);

    // Presented as centered Dialog on desktop.
    expect(find.byType(Dialog), findsOneWidget);
    expect(find.byKey(const ValueKey('edit-project-name')), findsOneWidget);
    expect(find.byKey(const ValueKey('edit-project-path')), findsOneWidget);
    expect(find.byKey(const ValueKey('edit-project-browse-dir')), findsOneWidget);
    expect(find.byKey(const ValueKey('edit-project-create-if-missing')), findsOneWidget);
    expect(find.byKey(const ValueKey('edit-project-engine')), findsNothing);
    expect(find.byKey(const ValueKey('edit-project-sandbox-network')), findsNothing);
    expect(find.byKey(const ValueKey('edit-project-policy')), findsOneWidget);

    await tester.enterText(find.byKey(const ValueKey('edit-project-name')), 'MewHub Core');
    await tester.enterText(find.byKey(const ValueKey('edit-project-path')), '/srv/mewhub-core/');
    await _pumpFrames(tester);
    expect(find.byKey(const ValueKey('edit-project-move-files')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('edit-project-submit')));
    await _pumpFrames(tester);

    expect(work.updateWorkspaceCalls, hasLength(1));
    final call = work.updateWorkspaceCalls.single;
    expect(call.workspaceId, 'ws-main');
    expect(call.name, 'MewHub Core');
    expect(call.path, '/srv/mewhub-core');
    expect(call.createIfMissing, isTrue);
    expect(call.moveFiles, isFalse);
    expect(call.defaultEngine, isNull);
    expect(call.approvalPolicy, 'ask');
    expect(tester.takeException(), isNull);
  });

  testWidgets('Create Project has only 2 tabs (no Existing or path field) and legacy-400 offers upgrade only', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final work = _RecordingWorkState(
      store: store,
      db: db,
      nodes: [WorkNode(id: 'node-1', name: 'Legacy Node', address: 'legacy.example.com')],
      workspaces: const [],
      sessions: const [],
    );
    addTearDown(work.dispose);

    await tester.pumpWidget(
      wrap(
        Builder(
          builder: (ctx) => Scaffold(
            body: Center(
              child: FilledButton(onPressed: () => showCreateProjectSheet(ctx, work), child: const Text('OPEN_CREATE')),
            ),
          ),
        ),
        work,
      ),
    );
    await _pumpFrames(tester);

    await tester.tap(find.text('OPEN_CREATE'));
    await _pumpFrames(tester);
    expect(find.byType(Dialog), findsOneWidget);

    // Only 2 tabs exist: GitHub / New project; Existing tab is gone.
    expect(find.text('从 GitHub 拉取'), findsOneWidget);
    expect(find.text('新建项目'), findsWidgets);
    expect(find.text('绑定已有路径'), findsNothing);
    expect(find.byKey(const ValueKey('create-project-existing-path')), findsNothing);

    // Switch to 新建项目 tab (last occurrence is the segmented tab label; first is the sheet header).
    await tester.tap(find.text('新建项目').last);
    await _pumpFrames(tester);

    // Manual path input is completely removed.
    expect(find.byKey(const ValueKey('create-project-folder-path')), findsNothing);
    expect(find.byKey(const ValueKey('create-project-folder-name')), findsOneWidget);

    // Empty name is blocked locally.
    await tester.tap(find.byKey(const ValueKey('create-project-folder-submit')));
    await _pumpFrames(tester);
    expect(work.createWorkspaceCalls, isEmpty);
    expect(find.text('请填写项目名称'), findsOneWidget);

    // Entering name submits mode:'create' with path omitted (null).
    await tester.enterText(find.byKey(const ValueKey('create-project-folder-name')), 'My App');
    work.nextCreateError = ApiException('workspace path must be an existing directory', status: 400);

    await tester.tap(find.byKey(const ValueKey('create-project-folder-submit')));
    await _pumpFrames(tester);
    expect(work.createWorkspaceCalls, hasLength(1));
    expect(work.createWorkspaceCalls.single.mode, 'create');
    expect(work.createWorkspaceCalls.single.name, 'My App');
    expect(work.createWorkspaceCalls.single.path, isNull);

    // Legacy 400 dialog shows ONLY 关闭 + 一键升级云电脑 (NO switch-existing button).
    expect(find.text('关闭'), findsOneWidget);
    expect(find.byKey(const ValueKey('create-project-legacy-upgrade')), findsOneWidget);
    expect(find.byKey(const ValueKey('create-project-legacy-switch-existing')), findsNothing);

    // Tap 一键升级云电脑 -> opens WorkNodeDetailPage.
    await tester.tap(find.byKey(const ValueKey('create-project-legacy-upgrade')));
    await _pumpFrames(tester);
    expect(find.byType(WorkNodeDetailPage), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Mobile persists expanded project across close/reopen with single accordion; desktop allows multi-expand',
    (tester) async {
      final work = _RecordingWorkState(
        store: store,
        db: db,
        nodes: [WorkNode(id: 'node-1', name: 'Tokyo Node', address: 'tokyo.example.com')],
        workspaces: const [
          WorkWorkspaceInfo(id: 'ws-a', name: 'Alpha', path: '/srv/alpha'),
          WorkWorkspaceInfo(id: 'ws-b', name: 'Beta', path: '/srv/beta'),
        ],
        sessions: [...buildSessions('ws-a', 'alpha', 2), ...buildSessions('ws-b', 'beta', 2)],
      );
      work.setMode(AppWorkspaceMode.work);
      addTearDown(work.dispose);

      // 1. Mobile (360x800, embedded: false): single-project accordion + persistence across close/reopen.
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        wrap(
          Scaffold(
            body: SizedBox(width: 316, child: WorkDrawerPanel(embedded: false, onClose: () {})),
          ),
          work,
        ),
      );
      await _pumpFrames(tester);

      // Expand Alpha -> Alpha visible, Beta collapsed.
      await tester.tap(find.byKey(const ValueKey('work-folder-ws-a')));
      await _pumpFrames(tester);
      expect(find.text('alpha Task 1'), findsOneWidget);
      expect(find.text('beta Task 1'), findsNothing);

      // Expand Beta -> single-project accordion automatically collapses Alpha!
      await tester.tap(find.byKey(const ValueKey('work-folder-ws-b')));
      await _pumpFrames(tester);
      expect(find.text('beta Task 1'), findsOneWidget);
      expect(find.text('alpha Task 1'), findsNothing);

      // Simulate closing and reopening the drawer (full unmount & remount).
      await tester.pumpWidget(const SizedBox.shrink());
      await _pumpFrames(tester, 4);
      await tester.pumpWidget(
        wrap(
          Scaffold(
            body: SizedBox(width: 316, child: WorkDrawerPanel(embedded: false, onClose: () {})),
          ),
          work,
        ),
      );
      await _pumpFrames(tester);
      // Persisted expansion survives close/reopen on mobile.
      expect(find.text('beta Task 1'), findsOneWidget);
      expect(find.text('alpha Task 1'), findsNothing);

      // 2. Desktop (1280x800, embedded: true): allows multiple projects expanded simultaneously.
      WorkDrawerPanel.resetPersistedStateForTest();
      tester.view.physicalSize = const Size(1280, 800);
      await tester.pumpWidget(
        wrap(
          Scaffold(
            body: Row(
              children: const [
                SizedBox(width: 316, child: ChatDrawer(embedded: true)),
                Expanded(child: Center(child: Text('STAGE'))),
              ],
            ),
          ),
          work,
        ),
      );
      await _pumpFrames(tester);

      // Desktop starts collapsed, expanding Alpha then Beta keeps both open simultaneously.
      expect(find.text('alpha Task 1'), findsNothing);
      expect(find.text('beta Task 1'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('work-folder-ws-a')));
      await _pumpFrames(tester);
      expect(find.text('alpha Task 1'), findsOneWidget);
      expect(find.text('beta Task 1'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('work-folder-ws-b')));
      await _pumpFrames(tester);
      expect(find.text('alpha Task 1'), findsOneWidget);
      expect(find.text('beta Task 1'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('work-folder-ws-a')));
      await _pumpFrames(tester);
      expect(find.text('alpha Task 1'), findsNothing);
      expect(find.text('beta Task 1'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
