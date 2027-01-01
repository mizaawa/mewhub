import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/ai/message.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/data/conversation.dart';
import 'package:mewhub/data/database.dart';
import 'package:mewhub/state/app_state.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/state/tts.dart';
import 'package:mewhub/ui/chat/chat_drawer.dart';
import 'package:mewhub/ui/chat/chat_page.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/ui/work/approval_dock.dart';
import 'package:mewhub/ui/work/diff_reviewer_sheet.dart';
import 'package:mewhub/ui/work/file_tree_pane.dart';
import 'package:mewhub/ui/work/mission_plan_pill.dart';
import 'package:mewhub/ui/work/work_composer.dart';
import 'package:mewhub/ui/work/work_page.dart';
import 'package:mewhub/ui/work/work_tool_cards.dart';
import 'package:mewhub/ui/work/workspace_shell.dart';
import 'package:mewhub/work/work.dart';
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<void> _frames(WidgetTester tester, [int count = 15]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 20));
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
  late WorkAppState work;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('mewhub_work_ui_test_');
    AppPaths.support = root;
    AppPaths.cache = root;
    await AppPaths.files.create(recursive: true);
    FlutterSecureStorage.setMockInitialValues({});
    store = await SettingsStore.load();
    store.update((s) => s.copyWith(language: AppLang.zh, onboarded: true));
    await store.flush();
    I18n.apply(AppLang.zh);
    db = await AppDatabase.open('${root.path}/mewhub.db');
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
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });

  Widget wrapWithWork(Widget child, {bool disableAnimations = true}) => MultiProvider(
    providers: [
      ChangeNotifierProvider<SettingsStore>.value(value: store),
      ChangeNotifierProvider<AppState>.value(value: app),
      ChangeNotifierProvider<WorkAppState>.value(value: work),
      ChangeNotifierProvider(create: (_) => TtsService()),
    ],
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: MewTheme.light(0),
      builder: (context, appChild) => MediaQuery(
        data: MediaQuery.of(context).copyWith(disableAnimations: disableAnimations),
        child: appChild!,
      ),
      routes: {
        '/work/pair': (_) => const Scaffold(body: Center(child: Text('PAIR_ROUTE'))),
        '/work/nodes': (_) => const Scaffold(body: Center(child: Text('NODES_ROUTE'))),
      },
      home: child,
    ),
  );

  testWidgets('ChatPage and ChatDrawer stay 100% compatible without WorkAppState', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsStore>.value(value: store),
          ChangeNotifierProvider<AppState>.value(value: app),
          ChangeNotifierProvider(create: (_) => TtsService()),
        ],
        child: MaterialApp(theme: MewTheme.light(0), home: const ChatPage()),
      ),
    );
    await _frames(tester);

    expect(find.byKey(const ValueKey('chat-header-drawer')), findsOneWidget);
    expect(find.byKey(const ValueKey('chat-header-new')), findsOneWidget);
    expect(find.byKey(const ValueKey('chat-header-more')), findsOneWidget);
    expect(find.byKey(const ValueKey('chat-header-work-switch')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('WorkspaceShell toggles Chat <-> Work strictly via sidebar while preserving drafts', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(wrapWithWork(const WorkspaceShell()));
    await _frames(tester);

    // Type draft in Chat composer.
    final chatInput = find.byType(TextField).first;
    await tester.enterText(chatInput, 'Draft survives mode switch');
    await _frames(tester, 5);

    // Top-right quick-switch button is removed from ChatHeader.
    expect(find.byKey(const ValueKey('chat-header-work-switch')), findsNothing);
    expect(find.byKey(const ValueKey('chat-header-work-node-picker')), findsNothing);

    // Open drawer, verify prominent 新建聊天 CTA, and browse Work Mode via sidebar pill.
    await tester.tap(find.byKey(const ValueKey('chat-header-drawer')));
    await _frames(tester, 10);
    expect(find.byKey(const ValueKey('chat-drawer-new-chat')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('sidebar-mode-work')));
    await _frames(tester, 8);
    expect(find.byKey(const ValueKey('work-drawer-new-session')), findsOneWidget);
    tester
        .state<ScaffoldState>(
          find.ancestor(of: find.byKey(const ValueKey('sidebar-mode-work')), matching: find.byType(Scaffold)).first,
        )
        .closeDrawer();
    await _frames(tester, 20);

    // Closing the drawer without picking a work session/project leaves main page in Chat mode.
    expect(work.isWorkMode, isFalse);
    expect(find.text('Draft survives mode switch'), findsOneWidget);

    // Reopening starts back on the main page's mode (Chat).
    await tester.tap(find.byKey(const ValueKey('chat-header-drawer')));
    await _frames(tester, 12);
    expect(find.byKey(const ValueKey('chat-drawer-new-chat')), findsOneWidget);

    // Browsing Work and explicitly tapping 新建工作 (with a paired node) switches the main page to Work mode.
    await tester.runAsync(() => work.saveNode(WorkNode(id: 'node-toggle', name: 'Tokyo VPS', address: '203.0.113.10')));
    await tester.tap(find.byKey(const ValueKey('sidebar-mode-work')));
    await _frames(tester, 8);
    await tester.tap(find.byKey(const ValueKey('work-drawer-new-session')));
    await tester.runAsync(() async {
      for (var i = 0; i < 40 && !work.isWorkMode; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    await _frames(tester, 20);

    expect(work.isWorkMode, isTrue);

    // WorkHeader has cloud-computer picker instead of Chat switch button.
    expect(find.byKey(const ValueKey('work-header-chat-switch')), findsNothing);
    expect(find.byKey(const ValueKey('work-header-node-picker')), findsOneWidget);

    // Browsing Chat and closing drawer leaves main page in Work mode.
    await tester.tap(find.byKey(const ValueKey('work-header-drawer')));
    await _frames(tester, 15);
    await tester.tap(find.byKey(const ValueKey('sidebar-mode-chat')));
    await _frames(tester, 10);
    tester
        .state<ScaffoldState>(
          find.ancestor(of: find.byKey(const ValueKey('sidebar-mode-chat')), matching: find.byType(Scaffold)).first,
        )
        .closeDrawer();
    await _frames(tester, 20);
    expect(work.isWorkMode, isTrue);

    // Reopening starts on Work; toggling Chat and tapping 新建聊天 switches back to Chat mode.
    await tester.tap(find.byKey(const ValueKey('work-header-drawer')));
    await _frames(tester, 15);
    expect(find.byKey(const ValueKey('work-drawer-new-session')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('sidebar-mode-chat')));
    await _frames(tester, 10);
    await tester.tap(find.byKey(const ValueKey('chat-drawer-new-chat')));
    await _frames(tester, 20);

    expect(work.isWorkMode, isFalse);
    await tester.runAsync(() => db.listWorkSessions());
    await _frames(tester, 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Sidebar dual-mode toggle, WorkPack update notice, and Chat-to-Work handoff wormhole work', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final node = WorkNode(
      id: 'node-1',
      name: 'Tokyo Dev VPS',
      address: '203.0.113.10',
      packVersion: '2.0.0',
      availablePackVersion: '2.1.0',
      defaultWorkspace: '/srv/mewhub',
    );
    await tester.runAsync(() => work.saveNode(node));

    final conv = Conversation(
      id: 'chat-handoff',
      assistantId: store.value.currentAssistantId,
      title: 'Fix auth bug',
      nodes: [
        MessageNode(id: 'n1', messages: [ChatMessage.text(Role.user, 'Please refactor JWT validation in Go.')]),
        MessageNode(id: 'n2', messages: [ChatMessage.text(Role.assistant, 'Sure, let us inspect auth.go.')]),
      ],
    );
    await tester.runAsync(() async {
      await db.saveConversation(conv);
      await app.refreshList();
      await app.openConversation(conv.id);
    });

    await tester.pumpWidget(wrapWithWork(const WorkspaceShell()));
    await _frames(tester);

    // Open drawer and verify dual-mode toggle + WorkPack update notice.
    await tester.tap(find.byKey(const ValueKey('chat-header-drawer')));
    await _frames(tester, 15);
    expect(find.byKey(const ValueKey('sidebar-mode-chat')), findsOneWidget);
    expect(find.byKey(const ValueKey('sidebar-mode-work')), findsOneWidget);
    expect(find.byKey(const ValueKey('work-pack-update-notice')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('sidebar-mode-work')));
    await _frames(tester, 10);
    expect(find.byKey(const ValueKey('work-drawer-new-session')), findsOneWidget);
    expect(find.byKey(const ValueKey('work-drawer-node-footer')), findsOneWidget);

    // Switch back to chat and close drawer.
    await tester.tap(find.byKey(const ValueKey('sidebar-mode-chat')));
    await _frames(tester, 10);
    tester.state<ScaffoldState>(find.byType(Scaffold).first).closeDrawer();
    await _frames(tester, 20);

    // Trigger Chat-to-Work ("聊转工") from ChatHeader more menu.
    await tester.tap(find.byKey(const ValueKey('chat-header-more')));
    await _frames(tester, 15);
    expect(find.text('转到工作区执行'), findsOneWidget);
    await tester.tap(find.text('转到工作区执行'));
    await tester.pump();
    await tester.runAsync(() async {
      for (var i = 0; i < 40; i++) {
        if (work.isWorkMode &&
            work.activeSessionId != null &&
            work.controllerForSession(work.activeSessionId!)?.isLoaded == true) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      await db.listWorkSessions();
    });
    await _frames(tester, 20);

    expect(work.isWorkMode, isTrue);
    final workField = tester.widget<TextField>(find.byKey(const ValueKey('work-composer-input')));
    expect(workField.controller!.text, contains('Please refactor JWT validation in Go.'));
    expect(workField.focusNode!.hasFocus, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('L1/L2 ApprovalDock and L3 mandatory Slide-to-Approve enforce red-team safety invariants', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    WorkApprovalDecision? l1Decision;
    String? l1Feedback;

    final l1Req = WorkApprovalRequest(
      approvalId: 'ap-l1',
      sessionId: 's1',
      kind: 'command',
      riskLevel: WorkRiskLevel.l1,
      title: 'Run flutter test',
      command: 'flutter test test/work/',
      blastRadius: const WorkBlastRadius(
        touchesSensitivePaths: true,
        sensitivePaths: ['lib/auth.dart'],
        addsDependencies: true,
        addedDependencies: ['cryptography'],
        publicSymbolsChanged: 3,
        testStatus: 'passing',
      ),
      seq: 1,
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: MewTheme.light(0),
        home: Scaffold(
          body: ApprovalDock(
            approvals: [l1Req],
            onRespond: (id, decision, {rulePattern, feedback, answers}) async {
              l1Decision = decision;
              l1Feedback = feedback;
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('blast-pill-sensitive')), findsOneWidget);
    expect(find.byKey(const ValueKey('blast-pill-deps')), findsOneWidget);
    expect(find.byKey(const ValueKey('blast-pill-symbols')), findsOneWidget);
    expect(find.byKey(const ValueKey('blast-pill-tests')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('approval-allow-once')));
    await tester.pumpAndSettle();
    expect(l1Decision, WorkApprovalDecision.allowOnce);
    expect(l1Feedback, isNull);

    // Now test L3: tap cannot approve; partial drag cannot approve; full slide approves!
    WorkApprovalDecision? l3Decision;
    final l3Req = WorkApprovalRequest(
      approvalId: 'ap-l3',
      sessionId: 's1',
      kind: 'command',
      riskLevel: WorkRiskLevel.l3,
      title: 'Drop production table',
      command: 'rm -rf /var/lib/data',
      riskReasons: const ['Destructive recursive delete'],
      seq: 2,
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: MewTheme.light(0),
        builder: (context, appChild) =>
            MediaQuery(data: MediaQuery.of(context).copyWith(disableAnimations: true), child: appChild!),
        home: Scaffold(
          body: ApprovalDock(
            approvals: [l3Req],
            onRespond: (id, decision, {rulePattern, feedback, answers}) async {
              l3Decision = decision;
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('approval-allow-once')), findsNothing);
    expect(find.byKey(const ValueKey('approval-l3-open-sheet')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('approval-l3-open-sheet')));
    await tester.pumpAndSettle();

    final slider = find.byKey(const ValueKey('approval-l3-slide'));
    expect(slider, findsOneWidget);

    // Plain tap must NOT approve L3.
    await tester.tap(slider);
    await tester.pumpAndSettle();
    expect(l3Decision, isNull);

    // Partial drag (< 50%) must NOT approve L3.
    await tester.drag(find.byKey(const ValueKey('approval-l3-slide-thumb')), const Offset(80, 0));
    await tester.pumpAndSettle();
    expect(l3Decision, isNull);

    // Full right drag across slider approves L3.
    await tester.drag(find.byKey(const ValueKey('approval-l3-slide-thumb')), const Offset(340, 0));
    await tester.pumpAndSettle();
    expect(l3Decision, WorkApprovalDecision.allowOnce);
    expect(tester.takeException(), isNull);
  });

  testWidgets('MissionPlanPill, WorkToolCards, WorkComposer outbox, DiffReviewerView, and FileTreePane work', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(420, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    bool stopped = false;
    String? cancelledOutbox;
    String? sentReview;
    (String, int)? revertedHunk;

    final diffFile = WorkDiffFile(
      path: 'lib/hello.dart',
      status: 'M',
      additions: 1,
      deletions: 1,
      hunks: const [
        WorkDiffHunk(
          id: 'h0',
          header: '@@ -1,2 +1,2 @@',
          oldStart: 1,
          oldLines: 2,
          newStart: 1,
          newLines: 2,
          lines: ['-final x = 1;', '+final x = 2;', ' void main() {}'],
        ),
      ],
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: MewTheme.light(0),
        builder: (context, appChild) =>
            MediaQuery(data: MediaQuery.of(context).copyWith(disableAnimations: true), child: appChild!),
        home: Scaffold(
          body: SingleChildScrollView(
            child: Column(
              children: [
                MissionPlanPill(
                  steps: const [
                    WorkPlanStep(id: '1', title: 'Inspect repository', status: WorkPlanStepStatus.completed),
                    WorkPlanStep(id: '2', title: 'Apply patch', status: WorkPlanStepStatus.inProgress),
                  ],
                  sessionState: WorkSessionState.running,
                  onStop: () => stopped = true,
                ),
                ExplorationGroupCard(
                  group: WorkExplorationGroup(
                    id: 'g1',
                    startedAtMs: 1000,
                    completedAtMs: 1450,
                    calls: const [
                      WorkToolCall(
                        callId: 'c1',
                        kind: 'file_read',
                        title: 'Read main.dart',
                        riskLevel: WorkRiskLevel.l0,
                        status: 'completed',
                        startedAtMs: 1000,
                        seq: 1,
                      ),
                    ],
                  ),
                ),
                const WorkShellCard(
                  call: WorkToolCall(
                    callId: 'sh1',
                    kind: 'shell',
                    title: 'go test ./...',
                    output: 'line 1\nline 2\nPASS ok 0.2s',
                    status: 'completed',
                    exitCode: 0,
                    startedAtMs: 1000,
                    seq: 2,
                  ),
                ),
                WorkComposer(
                  isRunning: false,
                  isOnline: false,
                  approvalPolicy: WorkApprovalPolicy.ask,
                  modelLabel: 'gpt-5',
                  pendingOutbox: const [
                    WorkOutboxItem(
                      id: 'ob1',
                      sessionId: 's1',
                      nodeId: 'n1',
                      clientMsgId: 'msg-1',
                      kind: 'turn.start',
                      payload: {'prompt': 'Run integration tests'},
                      createdAtMs: 1000,
                    ),
                  ],
                  onSend: (_) async {},
                  onPickModel: () {},
                  onCancelOutbox: (id) => cancelledOutbox = id,
                ),
                SizedBox(
                  height: 360,
                  child: DiffReviewerView(
                    files: [diffFile],
                    onRevertHunk: (path, idx) async => revertedHunk = (path, idx),
                    onSendReviewFeedback: (prompt) async => sentReview = prompt,
                  ),
                ),
                const SizedBox(
                  height: 220,
                  child: FileTreePane(
                    workspaceId: '/srv/app',
                    initialEntries: [
                      WorkFileEntry(path: 'lib', name: 'lib', isDir: true),
                      WorkFileEntry(path: 'pubspec.yaml', name: 'pubspec.yaml', isDir: false, size: 1200),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await _frames(tester, 10);

    // Floating MissionPlanPill: concise running status + inline progress badge, no fold-down sheet, stop button wired.
    expect(find.byKey(const ValueKey('mission-plan-pill')), findsOneWidget);
    expect(find.text('1/2'), findsOneWidget);
    expect(find.byKey(const ValueKey('mission-plan-sheet')), findsNothing);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('mission-plan-pill')),
        matching: find.byIcon(Icons.expand_more_rounded),
      ),
      findsNothing,
    );
    expect(find.byKey(const ValueKey('mission-plan-steer-input')), findsNothing);
    expect(find.byKey(const ValueKey('mission-plan-steer-send')), findsNothing);
    expect(find.byKey(const ValueKey('work-composer-steer')), findsNothing);
    expect(find.byKey(const ValueKey('work-composer-kill')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('mission-plan-stop-btn')));
    await _frames(tester, 5);
    expect(stopped, isTrue);

    // Outbox dashed card cancel works.
    expect(find.byKey(const ValueKey('work-outbox-item-msg-1')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('work-outbox-cancel-msg-1')));
    await _frames(tester, 5);
    expect(cancelledOutbox, 'msg-1');

    // DiffReviewerView inline comment + send review feedback + revert hunk.
    await tester.ensureVisible(find.byKey(const ValueKey('diff-line-lib/hello.dart-1-1')));
    await tester.tap(find.byKey(const ValueKey('diff-line-lib/hello.dart-1-1')));
    await _frames(tester, 5);
    await tester.enterText(find.byType(TextField).last, 'Rename x to count');
    await tester.tap(find.text('添加批注'));
    await _frames(tester, 5);

    await tester.ensureVisible(find.byKey(const ValueKey('diff-send-review')));
    await tester.tap(find.byKey(const ValueKey('diff-send-review')));
    await _frames(tester, 5);
    expect(sentReview, contains('lib/hello.dart:1'));
    expect(sentReview, contains('Rename x to count'));

    // Revert hunk dialog confirm.
    await tester.ensureVisible(find.byKey(const ValueKey('diff-revert-hunk-0')));
    await tester.tap(find.byKey(const ValueKey('diff-revert-hunk-0')));
    await _frames(tester, 5);
    await tester.tap(find.text('回滚'));
    await _frames(tester, 5);
    expect(revertedHunk, ('lib/hello.dart', 0));

    // FileTreePane search filter works.
    await tester.ensureVisible(find.byKey(const ValueKey('file-tree-search')));
    await tester.enterText(find.byKey(const ValueKey('file-tree-search')), 'pubspec');
    await _frames(tester, 5);
    expect(find.byKey(const ValueKey('file-entry-pubspec.yaml')), findsOneWidget);
    expect(find.byKey(const ValueKey('file-entry-lib')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('WorkPage adapts cleanly across phone, landscape split, and tablet 3-column layouts', (tester) async {
    final node = WorkNode(id: 'n-resp', name: 'Studio Server', address: '198.51.100.5', defaultWorkspace: '/app');
    await tester.runAsync(() => work.saveNode(node));
    await tester.runAsync(() => work.createSession(nodeId: node.id, title: 'Responsive check'));
    work.setMode(AppWorkspaceMode.work);

    // 1. Phone portrait (<600dp): Inspector hidden until swiped/opened; drawer button visible.
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(wrapWithWork(const WorkPage()));
    await _frames(tester);
    expect(find.byKey(const ValueKey('work-header-drawer')), findsOneWidget);
    expect(find.byKey(const ValueKey('work-composer-inspector')), findsNothing);
    expect(find.byKey(const ValueKey('work-diff-stats-pill')), findsOneWidget);
    expect(find.byType(ChatDrawer), findsNothing);

    // 2. Landscape (600-899dp): 55/45 dual-column with permanent Inspector.
    tester.view.physicalSize = const Size(760, 600);
    await tester.pumpWidget(wrapWithWork(const WorkPage()));
    await _frames(tester);
    expect(find.byKey(const ValueKey('work-inspector-pane')), findsOneWidget);
    expect(find.byKey(const ValueKey('work-composer-inspector')), findsNothing);
    expect(find.byType(ChatDrawer), findsNothing);

    // 3. Tablet (>=900dp): Embedded dual-mode ChatDrawer + Timeline + permanent Inspector.
    tester.view.physicalSize = const Size(1100, 800);
    await tester.pumpWidget(wrapWithWork(const WorkPage()));
    await _frames(tester);
    expect(find.byType(ChatDrawer), findsOneWidget);
    expect(find.byKey(const ValueKey('work-inspector-pane')), findsOneWidget);
    expect(find.byKey(const ValueKey('work-header-drawer')), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
