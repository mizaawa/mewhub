import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/data/database.dart';
import 'package:mewhub/state/app_state.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/state/tts.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/ui/widgets/common.dart';
import 'package:mewhub/ui/work/mission_plan_pill.dart';
import 'package:mewhub/ui/work/work_page.dart';
import 'package:mewhub/ui/work/work_tool_cards.dart';
import 'package:mewhub/work/work.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<void> _frames(WidgetTester tester, [int count = 8]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

List<WorkTimelineEntry> _sampleMixedEntries({int errorCount = 2}) => [
  const ToolCallEntry(
    id: 'tc-1',
    turnId: 't1',
    seq: 1,
    tsMs: 1000,
    call: WorkToolCall(
      callId: 'sh-1',
      kind: 'shell',
      title: '/bin/bash -lc "rg -n func"',
      status: 'completed',
      exitCode: 0,
      durationMs: 12,
      startedAtMs: 1000,
      seq: 1,
    ),
  ),
  if (errorCount >= 1)
    const ToolCallEntry(
      id: 'tc-err-1',
      turnId: 't1',
      seq: 2,
      tsMs: 1020,
      call: WorkToolCall(
        callId: 'sh-err-1',
        kind: 'shell',
        title: '/bin/bash -lc "sed -n 98,128p missing.go"',
        status: 'failed',
        exitCode: 1,
        durationMs: 18,
        startedAtMs: 1020,
        seq: 2,
      ),
    ),
  const ReasoningEntry(
    id: 'r-1',
    turnId: 't1',
    seq: 3,
    tsMs: 1050,
    text: 'Inspecting repository structure',
    completed: true,
    reasoningEffort: 'ultra',
  ),
  if (errorCount >= 2)
    const ToolCallEntry(
      id: 'tc-err-2',
      turnId: 't1',
      seq: 4,
      tsMs: 1080,
      call: WorkToolCall(
        callId: 'sh-err-2',
        kind: 'shell',
        title: '/bin/bash -lc "cd /tmp/nonexistent"',
        status: 'failed',
        exitCode: 2,
        durationMs: 9,
        startedAtMs: 1080,
        seq: 4,
      ),
    ),
  const ReasoningEntry(id: 'r-empty', turnId: 't1', seq: 5, tsMs: 1090, text: '   ', completed: true),
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('Requirement 1 & 2: Activity group neutral styling, red error-count badge & hideHeader borders', () {
    test('workActivityErrorCount counts only visible error entries', () {
      expect(workActivityErrorCount(_sampleMixedEntries(errorCount: 0)), 0);
      expect(workActivityErrorCount(_sampleMixedEntries(errorCount: 1)), 1);
      expect(workActivityErrorCount(_sampleMixedEntries(errorCount: 2)), 2);

      final withExplorationError = [
        ..._sampleMixedEntries(errorCount: 1),
        ExplorationGroupEntry(
          id: 'exp-err',
          turnId: 't1',
          seq: 6,
          tsMs: 1100,
          group: WorkExplorationGroup(
            id: 'g-err',
            startedAtMs: 1100,
            completedAtMs: 1120,
            calls: const [
              WorkToolCall(
                callId: 'rd-err',
                kind: 'file_read',
                title: 'Read missing.dart',
                status: 'failed',
                startedAtMs: 1100,
                seq: 6,
              ),
            ],
          ),
        ),
      ];
      expect(workActivityErrorCount(withExplorationError), 2);
    });

    testWidgets('collapsed WorkActivityGroupCard stays neutral on errors and appends red error-count badge (zh/en)', (
      tester,
    ) async {
      for (final dark in [false, true]) {
        final theme = dark ? MewTheme.dark(0) : MewTheme.light(0);
        final scheme = theme.colorScheme;
        final mew = MewThemeColors.resolve(theme);

        // 2 errors in zh
        I18n.apply(AppLang.zh);
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey('act-err-$dark'),
            theme: theme,
            themeAnimationDuration: Duration.zero,
            home: Scaffold(
              body: Padding(
                padding: const EdgeInsets.all(14),
                child: WorkActivityGroupCard(groupId: 'grp-err', entries: _sampleMixedEntries(errorCount: 2)),
              ),
            ),
          ),
        );
        await _frames(tester, 4);
        expect(tester.takeException(), isNull);

        // Outer container remains calm neutral surface & border (never tinted red).
        final container = tester.widget<Container>(find.byKey(const ValueKey('activity-group-grp-err')));
        final dec = container.decoration! as BoxDecoration;
        expect(dec.color, mew.cardSurface.withValues(alpha: dark ? 0.72 : 0.80));
        expect(dec.border, Border.all(color: mew.cardBorder.withValues(alpha: dark ? 0.82 : 0.90), width: 0.75));
        expect(dec.borderRadius, BorderRadius.circular(16));

        // Leading wrench icon stays neutral onSurfaceVariant (NOT scheme.error).
        final wrench = tester.widget<Icon>(find.byIcon(Icons.handyman_outlined));
        expect(wrench.color, scheme.onSurfaceVariant);

        // Red error badge appended right after summary text.
        final badgeFinder = find.byKey(const ValueKey('activity-group-error-badge-grp-err'));
        expect(badgeFinder, findsOneWidget);
        final badge = tester.widget<MewPillBadge>(badgeFinder);
        expect(badge.label, '2 个错误');
        expect(badge.color, scheme.error);
        expect(badge.compact, isTrue);

        // 1 error in en -> singular '1 error', 2 errors -> plural '2 errors'.
        I18n.apply(AppLang.en);
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: Scaffold(
              body: Padding(
                padding: const EdgeInsets.all(14),
                child: WorkActivityGroupCard(groupId: 'grp-one', entries: _sampleMixedEntries(errorCount: 1)),
              ),
            ),
          ),
        );
        await _frames(tester, 3);
        expect(
          tester.widget<MewPillBadge>(find.byKey(const ValueKey('activity-group-error-badge-grp-one'))).label,
          '1 error',
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: Scaffold(
              body: Padding(
                padding: const EdgeInsets.all(14),
                child: WorkActivityGroupCard(groupId: 'grp-two', entries: _sampleMixedEntries(errorCount: 2)),
              ),
            ),
          ),
        );
        await _frames(tester, 3);
        expect(
          tester.widget<MewPillBadge>(find.byKey(const ValueKey('activity-group-error-badge-grp-two'))).label,
          '2 errors',
        );

        // 0 errors -> badge omitted completely.
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: Scaffold(
              body: Padding(
                padding: const EdgeInsets.all(14),
                child: WorkActivityGroupCard(groupId: 'grp-ok', entries: _sampleMixedEntries(errorCount: 0)),
              ),
            ),
          ),
        );
        await _frames(tester, 3);
        expect(find.byKey(const ValueKey('activity-group-error-badge-grp-ok')), findsNothing);
      }
      I18n.apply(AppLang.zh);
    });

    testWidgets('all hideHeader expanded cards render cleanly without non-uniform Border + borderRadius errors', (
      tester,
    ) async {
      I18n.apply(AppLang.zh);
      for (final dark in [false, true]) {
        await tester.pumpWidget(
          MaterialApp(
            theme: dark ? MewTheme.dark(0) : MewTheme.light(0),
            home: Scaffold(
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(14),
                child: Column(
                  children: [
                    WorkActivityGroupCard(
                      groupId: 'hide-act',
                      entries: _sampleMixedEntries(errorCount: 2),
                      expanded: true,
                      hideHeader: true,
                    ),
                    const WorkShellCard(
                      call: WorkToolCall(
                        callId: 'hide-sh',
                        kind: 'shell',
                        title: 'flutter test',
                        output: 'ok',
                        status: 'failed',
                        exitCode: 1,
                        startedAtMs: 1000,
                        seq: 1,
                      ),
                      expanded: true,
                      hideHeader: true,
                    ),
                    WorkAgentGroupCard(
                      groupId: 'hide-ag',
                      agents: const [
                        WorkAgentInfo(
                          agentId: 'ag-1',
                          name: 'Worker 1',
                          role: 'coder',
                          status: 'failed',
                          taskSummary: 'Patch build',
                        ),
                      ],
                      expanded: true,
                      hideHeader: true,
                    ),
                    ExplorationGroupCard(
                      group: WorkExplorationGroup(
                        id: 'hide-exp',
                        startedAtMs: 1000,
                        completedAtMs: 1200,
                        calls: const [
                          WorkToolCall(
                            callId: 'rd-1',
                            kind: 'file_read',
                            title: 'Read lib/app.dart',
                            status: 'completed',
                            startedAtMs: 1000,
                            seq: 1,
                          ),
                        ],
                      ),
                      expanded: true,
                      hideHeader: true,
                    ),
                    const WorkReasoningTile(
                      entry: ReasoningEntry(
                        id: 'hide-reason',
                        turnId: 't1',
                        seq: 1,
                        tsMs: 1000,
                        text: 'Checking edge cases',
                        completed: true,
                      ),
                      expanded: true,
                      hideHeader: true,
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await _frames(tester, 4);
        expect(tester.takeException(), isNull);

        // Verify none of the hideHeader Containers combine non-uniform Border with borderRadius.
        for (final key in [
          const ValueKey('activity-group-hide-act'),
          const ValueKey('work-shell-card-hide-sh'),
          const ValueKey('agent-group-hide-ag'),
          const ValueKey('exploration-group-hide-exp'),
          const ValueKey('work-reasoning-hide-reason'),
        ]) {
          final container = tester.widget<Container>(find.byKey(key));
          final dec = container.decoration! as BoxDecoration;
          expect(dec.border, isNull, reason: 'Border for $key must be painted via _BottomRoundedBorderPainter');
          expect(dec.borderRadius, const BorderRadius.vertical(bottom: Radius.circular(16)));
        }
      }
    });
  });

  group('WorkPage integration: sticky header corners, error badges & floating top-center MissionPlanPill', () {
    late Directory root;
    late SettingsStore store;
    late AppDatabase db;
    late AppState app;
    late WorkAppState work;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('mewhub_timeline_polish_');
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
      work = WorkAppState(store: store, db: db);
      await work.init(autoConnect: false);
    });

    tearDown(() async {
      work.dispose();
      app.dispose();
      await store.flush();
      store.dispose();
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

    Widget wrapWorkPage({bool dark = false}) => MultiProvider(
      providers: [
        ChangeNotifierProvider<SettingsStore>.value(value: store),
        ChangeNotifierProvider<AppState>.value(value: app),
        ChangeNotifierProvider<WorkAppState>.value(value: work),
        ChangeNotifierProvider(create: (_) => TtsService()),
      ],
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: dark ? MewTheme.dark(0) : MewTheme.light(0),
        routes: {
          '/settings/storage': (_) => const Scaffold(body: Text('storage-route')),
          '/work/nodes': (_) => const Scaffold(body: Text('nodes-route')),
          '/work/pair': (_) => const Scaffold(body: Text('pair-route')),
          '/work/github': (_) => const Scaffold(body: Text('github-route')),
        },
        builder: (context, appChild) =>
            MediaQuery(data: MediaQuery.of(context).copyWith(disableAnimations: true), child: appChild!),
        home: const WorkPage(),
      ),
    );

    Future<WorkSessionController> seedTimeline({
      required bool running,
      int shellCount = 12,
      bool includeFailedAgent = false,
      bool includePlanSteps = true,
    }) async {
      final node = WorkNode(
        id: 'node-tp-1',
        name: 'Tokyo Codex',
        address: '127.0.0.1',
        port: 19443,
        spkiPin: 'fp-tp',
        defaultWorkspace: '/workspace/demo',
      );
      await work.saveNode(node);
      final ctrl = await work.createSession(
        nodeId: node.id,
        workspacePath: '/workspace/demo',
        title: 'Timeline Polish',
      );
      final sid = ctrl.session.id;
      final baseTs = DateTime.now().millisecondsSinceEpoch - 45000;
      var seq = 1;
      final events = <WorkEvent>[
        WorkEvent(
          eventId: 'e-turn',
          sessionId: sid,
          seq: seq++,
          tsMs: baseTs,
          type: 'turn.started',
          turnId: 't1',
          payload: const {'text': 'Check workspace and run verification commands'},
        ),
        if (includePlanSteps)
          WorkEvent(
            eventId: 'e-plan',
            sessionId: sid,
            seq: seq++,
            tsMs: baseTs + 10,
            type: 'plan.updated',
            turnId: 't1',
            payload: const {
              'steps': [
                {'id': 's1', 'title': 'Inspect codebase thoroughly', 'status': 'completed'},
                {'id': 's2', 'title': 'Execute long validation checklist', 'status': 'in_progress'},
                {'id': 's3', 'title': 'Summarize final result', 'status': 'pending'},
              ],
            },
          ),
      ];

      for (var i = 0; i < shellCount; i++) {
        final failed = i == 1 || i == 3;
        final cid = 'sh-$i';
        events.add(
          WorkEvent(
            eventId: 'e-s-$i',
            sessionId: sid,
            seq: seq++,
            tsMs: baseTs + 100 + i * 20,
            type: 'tool.started',
            turnId: 't1',
            payload: {'call_id': cid, 'kind': 'shell', 'title': '/bin/bash -lc "cmd-$i"'},
          ),
        );
        events.add(
          WorkEvent(
            eventId: 'e-d-$i',
            sessionId: sid,
            seq: seq++,
            tsMs: baseTs + 110 + i * 20,
            type: 'tool.completed',
            turnId: 't1',
            payload: {
              'call_id': cid,
              'status': failed ? 'failed' : 'completed',
              'exit_code': failed ? (i == 1 ? 1 : 2) : 0,
              'output': failed ? 'command failed with error' : 'ok',
              'duration_ms': 15 + i,
            },
          ),
        );
      }

      if (includeFailedAgent) {
        events.addAll([
          WorkEvent(
            eventId: 'e-ag-1',
            sessionId: sid,
            seq: seq++,
            tsMs: 2500,
            type: 'agent.spawned',
            turnId: 't1',
            payload: const {'agent_id': 'sub-1', 'name': 'Sub Worker', 'role': 'coder', 'status': 'running'},
          ),
          WorkEvent(
            eventId: 'e-ag-2',
            sessionId: sid,
            seq: seq++,
            tsMs: 2600,
            type: 'agent.failed',
            turnId: 't1',
            payload: const {
              'agent_id': 'sub-1',
              'name': 'Sub Worker',
              'role': 'coder',
              'status': 'failed',
              'message': 'build error',
            },
          ),
        ]);
      }

      if (!running) {
        events.add(
          WorkEvent(
            eventId: 'e-msg',
            sessionId: sid,
            seq: seq++,
            tsMs: 3000,
            type: 'message.completed',
            turnId: 't1',
            payload: const {'text': 'Done inspecting all commands.'},
          ),
        );
        events.add(
          WorkEvent(
            eventId: 'e-done',
            sessionId: sid,
            seq: seq++,
            tsMs: 3010,
            type: 'turn.completed',
            turnId: 't1',
            payload: const {},
          ),
        );
      }

      await ctrl.applyBatchEvents(events);
      return ctrl;
    }

    testWidgets('standalone MissionPlanPill renders only for active/error states, never folds, and hides when idle', (
      tester,
    ) async {
      const steps = [
        WorkPlanStep(id: '1', title: 'Verbose step title', status: WorkPlanStepStatus.completed),
        WorkPlanStep(id: '2', title: 'Another long step', status: WorkPlanStepStatus.inProgress),
      ];
      I18n.apply(AppLang.zh);
      var stopped = false;

      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.light(0),
          home: Scaffold(
            body: Center(
              child: MissionPlanPill(
                steps: steps,
                sessionState: WorkSessionState.running,
                startedAt: DateTime.now().subtract(const Duration(seconds: 75)),
                onStop: () => stopped = true,
              ),
            ),
          ),
        ),
      );
      await _frames(tester, 4);
      expect(find.byKey(const ValueKey('mission-plan-pill')), findsOneWidget);
      expect(find.text('运行中'), findsOneWidget);
      expect(find.text('1/2'), findsOneWidget);
      expect(find.text('Another long step'), findsNothing);
      expect(find.byIcon(Icons.expand_more_rounded), findsNothing);
      expect(find.byKey(const ValueKey('mission-plan-sheet')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('mission-plan-stop-btn')));
      await _frames(tester, 2);
      expect(stopped, isTrue);

      // Idle hides completely even with steps.
      await tester.pumpWidget(
        MaterialApp(
          theme: MewTheme.dark(0),
          home: const Scaffold(
            body: Center(
              child: MissionPlanPill(steps: steps, sessionState: WorkSessionState.idle),
            ),
          ),
        ),
      );
      await _frames(tester, 2);
      expect(find.byKey(const ValueKey('mission-plan-pill')), findsNothing);
    });

    testWidgets(
      'sticky expanded activity & agent headers keep top-only 16px corners (unpinned & pinned), stay neutral, and show red error badges',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(390, 760);
        addTearDown(tester.view.reset);

        await tester.runAsync(() => seedTimeline(running: false, shellCount: 16, includeFailedAgent: true));
        work.setMode(AppWorkspaceMode.work);

        await tester.pumpWidget(wrapWorkPage());
        await _frames(tester, 14);
        expect(tester.takeException(), isNull);

        // Idle session with plan steps must auto-hide MissionPlanPill completely.
        expect(find.byKey(const ValueKey('mission-plan-pill')), findsNothing);

        // Collapsed activity group shows red '2 个错误' badge on a calm neutral bar.
        final collapsedGroup = find.byType(WorkActivityGroupCard);
        expect(collapsedGroup, findsOneWidget);
        expect(find.text('2 个错误'), findsOneWidget);

        // Expand the activity group -> sticky header appears with top-only 16px ClipRRect, neutral surface, and red badge.
        await tester.tap(collapsedGroup);
        await _frames(tester, 12);
        expect(tester.takeException(), isNull);

        final stickyHeaderFinder = find.byWidgetPredicate(
          (w) => w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('sticky-header-activity:'),
        );
        expect(stickyHeaderFinder, findsOneWidget);
        final unpinnedClip = tester.widget<ClipRRect>(stickyHeaderFinder);
        expect(unpinnedClip.borderRadius, const BorderRadius.vertical(top: Radius.circular(16)));

        final stickyErrorBadge = find.byWidgetPredicate(
          (w) =>
              w.key is ValueKey<String> &&
              (w.key! as ValueKey<String>).value.startsWith('sticky-error-badge-activity:'),
        );
        expect(stickyErrorBadge, findsOneWidget);
        final scheme = MewTheme.light(0).colorScheme;
        expect(tester.widget<MewPillBadge>(stickyErrorBadge).label, '2 个错误');
        expect(tester.widget<MewPillBadge>(stickyErrorBadge).color, scheme.error);

        // Per-row red exit badges remain intact inside expanded body.
        expect(find.text('exit 1'), findsOneWidget);
        expect(find.text('exit 2'), findsOneWidget);

        // Scroll timeline down so sticky header enters PINNED state (shrinkOffset > 0 / overlapsContent).
        final scrollView = tester.widget<CustomScrollView>(find.byType(CustomScrollView));
        scrollView.controller!.jumpTo(180);
        await _frames(tester, 8);
        expect(tester.takeException(), isNull);

        // Even while pinned, sticky header MUST keep top-only 16px radius (never 4-corner 14px!) and stay visible.
        final pinnedClip = tester.widget<ClipRRect>(stickyHeaderFinder);
        expect(pinnedClip.borderRadius, const BorderRadius.vertical(top: Radius.circular(16)));
        expect(
          find.byWidgetPredicate(
            (w) =>
                w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('sticky-collapse-activity:'),
          ),
          findsOneWidget,
        );

        // Also verify agent group sticky header keeps neutral styling + red error badge when a subagent failed.
        scrollView.controller!.jumpTo(scrollView.controller!.position.maxScrollExtent);
        await _frames(tester, 8);
        await tester.tap(find.byType(WorkAgentGroupCard));
        await _frames(tester, 10);
        final agentStickyBadge = find.byWidgetPredicate(
          (w) =>
              w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('sticky-error-badge-agents:'),
        );
        expect(agentStickyBadge, findsOneWidget);
        expect(tester.widget<MewPillBadge>(agentStickyBadge).label, '1 个错误');
        expect(tester.widget<MewPillBadge>(agentStickyBadge).color, scheme.error);
      },
    );

    testWidgets(
      'MissionPlanPill floats top-center over timeline with pass-through scrolling, stop button, and zero overflow at 360px & 1280px (light/dark)',
      (tester) async {
        await tester.runAsync(() => seedTimeline(running: true, shellCount: 2, includePlanSteps: true));
        // Add enough user/assistant turns so timeline overflows vertically and can scroll smoothly.
        final ctrl = work.activeSessionController!;
        await tester.runAsync(() async {
          final extra = <WorkEvent>[];
          var seq = 200;
          for (var i = 0; i < 16; i++) {
            extra.add(
              WorkEvent(
                eventId: 'msg-scroll-$i',
                sessionId: ctrl.session.id,
                seq: seq++,
                tsMs: DateTime.now().millisecondsSinceEpoch - 20000 + i * 50,
                type: 'message.completed',
                turnId: 't-scroll-$i',
                payload: {
                  'text': 'Timeline scroll verification paragraph #$i with enough content to exceed the viewport.',
                },
              ),
            );
          }
          await ctrl.applyBatchEvents(extra);
        });
        work.setMode(AppWorkspaceMode.work);

        for (final cfg in [
          (size: const Size(360, 800), dark: false),
          (size: const Size(360, 800), dark: true),
          (size: const Size(1280, 800), dark: false),
          (size: const Size(1280, 800), dark: true),
        ]) {
          tester.view.devicePixelRatio = 1.0;
          tester.view.physicalSize = cfg.size;

          await tester.pumpWidget(wrapWorkPage(dark: cfg.dark));
          await _frames(tester, 12);
          expect(tester.takeException(), isNull, reason: 'Overflow at ${cfg.size} dark=${cfg.dark}');

          final pillFinder = find.byKey(const ValueKey('mission-plan-pill'));
          expect(pillFinder, findsOneWidget);
          expect(find.descendant(of: pillFinder, matching: find.text('运行中')), findsOneWidget);
          expect(find.descendant(of: pillFinder, matching: find.text('1/3')), findsOneWidget);
          expect(find.text('Execute long validation checklist'), findsNothing);
          expect(find.descendant(of: pillFinder, matching: find.byIcon(Icons.expand_more_rounded)), findsNothing);
          expect(find.byKey(const ValueKey('mission-plan-sheet')), findsNothing);

          // Capsule is centered horizontally within the timeline viewport and leaves wide pass-through space on both sides.
          final timelineFinder = find.byType(CustomScrollView);
          final timelineRect = tester.getRect(timelineFinder);
          final pillRect = tester.getRect(pillFinder);
          expect((pillRect.center.dx - timelineRect.center.dx).abs(), lessThanOrEqualTo(2.0));
          expect(pillRect.width, lessThan(timelineRect.width - 80));
          expect(pillRect.top, closeTo(timelineRect.top + 6.0, 1.5));

          // Verify pass-through scrolling on BOTH left and right of the floating capsule at its exact vertical center.
          if (cfg.size.width == 360 && !cfg.dark) {
            final scrollCtrl = tester.widget<CustomScrollView>(timelineFinder).controller!;
            expect(scrollCtrl.position.maxScrollExtent, greaterThan(400));
            scrollCtrl.jumpTo(260);
            await _frames(tester, 4);
            final beforeLeftDrag = scrollCtrl.offset;
            await tester.dragFrom(Offset(timelineRect.left + 16, pillRect.center.dy), const Offset(0, -100));
            await _frames(tester, 4);
            expect(
              scrollCtrl.offset,
              greaterThan(beforeLeftDrag),
              reason: 'Dragging to the left of floating MissionPlanPill must pass through to CustomScrollView',
            );

            final beforeRightDrag = scrollCtrl.offset;
            await tester.dragFrom(Offset(timelineRect.right - 16, pillRect.center.dy), const Offset(0, 100));
            await _frames(tester, 4);
            expect(
              scrollCtrl.offset,
              lessThan(beforeRightDrag),
              reason: 'Dragging to the right of floating MissionPlanPill must pass through to CustomScrollView',
            );

            // Tapping stop button opens the Emergency Kill Switch sheet.
            await tester.tap(find.byKey(const ValueKey('mission-plan-stop-btn')));
            await _frames(tester, 8);
            expect(find.byKey(const ValueKey('kill-level-soft')), findsOneWidget);
            await tester.tapAt(const Offset(10, 10));
            await _frames(tester, 6);
          }
        }
        tester.view.reset();
      },
    );

    testWidgets(
      'pixel check: expanded sticky header and hideHeader bodies clip all 4 rounded corners cleanly in light & dark themes',
      (tester) async {
        const sentinelScaffold = Color(0xFFFF00FF);
        const contrastingCanvas = Color(0xFF00CC66);

        Future<Uint8List> captureRgba(GlobalKey boundaryKey, ui.Size expectedSize) async {
          final boundary = boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
          final bytes = await tester.runAsync(() async {
            final img = await boundary.toImage(pixelRatio: 1.0);
            try {
              expect(img.width, expectedSize.width.round());
              expect(img.height, expectedSize.height.round());
              final data = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
              return data!.buffer.asUint8List();
            } finally {
              img.dispose();
            }
          });
          return bytes!;
        }

        Color pixelAt(Uint8List rgba, int width, int x, int y) {
          final i = (y * width + x) * 4;
          return Color.fromARGB(rgba[i + 3], rgba[i], rgba[i + 1], rgba[i + 2]);
        }

        bool colorClose(Color a, Color b, {int tol = 8}) =>
            (a.r * 255 - b.r * 255).abs() <= tol &&
            (a.g * 255 - b.g * 255).abs() <= tol &&
            (a.b * 255 - b.b * 255).abs() <= tol;

        // 1. Standalone hideHeader bottom corners over a solid contrasting canvas.
        for (final dark in [false, true]) {
          final boundaryKey = GlobalKey();
          final baseTheme = dark ? MewTheme.dark(0) : MewTheme.light(0);
          tester.view.devicePixelRatio = 1.0;
          tester.view.physicalSize = const Size(420, 900);
          addTearDown(tester.view.reset);

          await tester.pumpWidget(
            MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: baseTheme.copyWith(scaffoldBackgroundColor: sentinelScaffold),
              home: RepaintBoundary(
                key: boundaryKey,
                child: ColoredBox(
                  color: contrastingCanvas,
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      children: [
                        WorkActivityGroupCard(
                          groupId: 'px-act',
                          entries: _sampleMixedEntries(errorCount: 1),
                          expanded: true,
                          hideHeader: true,
                        ),
                        const WorkShellCard(
                          call: WorkToolCall(
                            callId: 'px-sh',
                            kind: 'shell',
                            title: 'echo ok',
                            output: 'ok',
                            status: 'completed',
                            exitCode: 0,
                            startedAtMs: 1000,
                            seq: 1,
                          ),
                          expanded: true,
                          hideHeader: true,
                        ),
                        WorkAgentGroupCard(
                          groupId: 'px-ag',
                          agents: const [
                            WorkAgentInfo(
                              agentId: 'ag-px',
                              name: 'Worker',
                              role: 'coder',
                              status: 'completed',
                              taskSummary: 'Done',
                            ),
                          ],
                          expanded: true,
                          hideHeader: true,
                        ),
                        ExplorationGroupCard(
                          group: WorkExplorationGroup(
                            id: 'px-exp',
                            startedAtMs: 1000,
                            completedAtMs: 1200,
                            calls: const [
                              WorkToolCall(
                                callId: 'rd-px',
                                kind: 'file_read',
                                title: 'Read lib/app.dart',
                                status: 'completed',
                                startedAtMs: 1000,
                                seq: 1,
                              ),
                            ],
                          ),
                          expanded: true,
                          hideHeader: true,
                        ),
                        const WorkReasoningTile(
                          entry: ReasoningEntry(
                            id: 'px-rs',
                            turnId: 't1',
                            seq: 1,
                            tsMs: 1000,
                            text: 'Reasoning details',
                            completed: true,
                          ),
                          expanded: true,
                          hideHeader: true,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          );
          await _frames(tester, 4);
          final rgba = await captureRgba(boundaryKey, const Size(420, 900));

          for (final key in [
            const ValueKey('activity-group-px-act'),
            const ValueKey('work-shell-card-px-sh'),
            const ValueKey('agent-group-px-ag'),
            const ValueKey('exploration-group-px-exp'),
            const ValueKey('work-reasoning-px-rs'),
          ]) {
            final rect = tester.getRect(find.byKey(key));
            final bl = pixelAt(rgba, 420, rect.left.round() + 1, rect.bottom.round() - 2);
            final br = pixelAt(rgba, 420, rect.right.round() - 2, rect.bottom.round() - 2);
            expect(
              colorClose(bl, contrastingCanvas),
              isTrue,
              reason: '$key dark=$dark bottom-left corner bled: $bl (expected $contrastingCanvas)',
            );
            expect(
              colorClose(br, contrastingCanvas),
              isTrue,
              reason: '$key dark=$dark bottom-right corner bled: $br (expected $contrastingCanvas)',
            );
          }
        }

        // 2. WorkPage expanded sticky header (unpinned & pinned) + body corners over AmbientBackground
        //    with contrasting sentinel scaffoldBackgroundColor.
        await tester.runAsync(() => seedTimeline(running: false, shellCount: 16, includeFailedAgent: false));
        work.setMode(AppWorkspaceMode.work);

        for (final dark in [false, true]) {
          final boundaryKey = GlobalKey();
          final baseTheme = dark ? MewTheme.dark(0) : MewTheme.light(0);
          tester.view.devicePixelRatio = 1.0;
          tester.view.physicalSize = const Size(390, 760);

          await tester.pumpWidget(
            MultiProvider(
              providers: [
                ChangeNotifierProvider<SettingsStore>.value(value: store),
                ChangeNotifierProvider<AppState>.value(value: app),
                ChangeNotifierProvider<WorkAppState>.value(value: work),
                ChangeNotifierProvider(create: (_) => TtsService()),
              ],
              child: MaterialApp(
                debugShowCheckedModeBanner: false,
                theme: baseTheme.copyWith(scaffoldBackgroundColor: sentinelScaffold),
                routes: {
                  '/settings/storage': (_) => const Scaffold(body: Text('storage-route')),
                  '/work/nodes': (_) => const Scaffold(body: Text('nodes-route')),
                  '/work/pair': (_) => const Scaffold(body: Text('pair-route')),
                  '/work/github': (_) => const Scaffold(body: Text('github-route')),
                },
                builder: (context, appChild) =>
                    MediaQuery(data: MediaQuery.of(context).copyWith(disableAnimations: true), child: appChild!),
                home: RepaintBoundary(key: boundaryKey, child: const WorkPage()),
              ),
            ),
          );
          await _frames(tester, 12);

          final collapsedGroup = find.byType(WorkActivityGroupCard);
          if (collapsedGroup.evaluate().isNotEmpty) {
            await tester.tap(collapsedGroup);
            await _frames(tester, 10);
          }

          final stickyHeaderFinder = find.byWidgetPredicate(
            (w) =>
                w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('sticky-header-activity:'),
          );
          final bodyFinder = find.byWidgetPredicate(
            (w) => w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('activity-group-'),
          );
          expect(stickyHeaderFinder, findsOneWidget);
          expect(bodyFinder, findsOneWidget);

          // Unpinned state: check top-left & top-right exterior corners of sticky header.
          final unpinnedRect = tester.getRect(stickyHeaderFinder);
          final rgbaUnpinned = await captureRgba(boundaryKey, const Size(390, 760));
          final utl = pixelAt(rgbaUnpinned, 390, unpinnedRect.left.round() + 1, unpinnedRect.top.round() + 1);
          final utr = pixelAt(rgbaUnpinned, 390, unpinnedRect.right.round() - 2, unpinnedRect.top.round() + 1);
          final utlBg = pixelAt(rgbaUnpinned, 390, unpinnedRect.left.round() - 6, unpinnedRect.top.round() + 1);
          final utrBg = pixelAt(rgbaUnpinned, 390, unpinnedRect.right.round() + 5, unpinnedRect.top.round() + 1);
          expect(colorClose(utl, sentinelScaffold, tol: 20), isFalse, reason: 'dark=$dark unpinned TL bled scaffold');
          expect(colorClose(utr, sentinelScaffold, tol: 20), isFalse, reason: 'dark=$dark unpinned TR bled scaffold');
          expect(colorClose(utl, utlBg, tol: 12), isTrue, reason: 'dark=$dark unpinned TL=$utl != bg=$utlBg');
          expect(colorClose(utr, utrBg, tol: 12), isTrue, reason: 'dark=$dark unpinned TR=$utr != bg=$utrBg');

          // Scroll down to pinned state and verify top-left & top-right exterior corners remain transparent.
          final scrollView = tester.widget<CustomScrollView>(find.byType(CustomScrollView));
          scrollView.controller!.jumpTo(180);
          await _frames(tester, 8);
          final pinnedRect = tester.getRect(stickyHeaderFinder);
          final rgbaPinned = await captureRgba(boundaryKey, const Size(390, 760));
          final ptl = pixelAt(rgbaPinned, 390, pinnedRect.left.round() + 1, pinnedRect.top.round() + 1);
          final ptr = pixelAt(rgbaPinned, 390, pinnedRect.right.round() - 2, pinnedRect.top.round() + 1);
          final ptlBg = pixelAt(rgbaPinned, 390, pinnedRect.left.round() - 6, pinnedRect.top.round() + 1);
          final ptrBg = pixelAt(rgbaPinned, 390, pinnedRect.right.round() + 5, pinnedRect.top.round() + 1);
          expect(colorClose(ptl, sentinelScaffold, tol: 20), isFalse, reason: 'dark=$dark pinned TL bled scaffold');
          expect(colorClose(ptr, sentinelScaffold, tol: 20), isFalse, reason: 'dark=$dark pinned TR bled scaffold');
          expect(colorClose(ptl, ptlBg, tol: 12), isTrue, reason: 'dark=$dark pinned TL=$ptl != bg=$ptlBg');
          expect(colorClose(ptr, ptrBg, tol: 12), isTrue, reason: 'dark=$dark pinned TR=$ptr != bg=$ptrBg');

          // Scroll to reveal bottom of expanded activity group body and check BL/BR exterior corners.
          scrollView.controller!.jumpTo(scrollView.controller!.position.maxScrollExtent);
          await _frames(tester, 8);
          final bodyRect = tester.getRect(bodyFinder);
          if (bodyRect.bottom < 740) {
            final rgbaBody = await captureRgba(boundaryKey, const Size(390, 760));
            final bbl = pixelAt(rgbaBody, 390, bodyRect.left.round() + 1, bodyRect.bottom.round() - 2);
            final bbr = pixelAt(rgbaBody, 390, bodyRect.right.round() - 2, bodyRect.bottom.round() - 2);
            final bblBg = pixelAt(rgbaBody, 390, bodyRect.left.round() - 6, bodyRect.bottom.round() - 2);
            final bbrBg = pixelAt(rgbaBody, 390, bodyRect.right.round() + 5, bodyRect.bottom.round() - 2);
            expect(colorClose(bbl, bblBg, tol: 12), isTrue, reason: 'dark=$dark body BL=$bbl != bg=$bblBg');
            expect(colorClose(bbr, bbrBg, tol: 12), isTrue, reason: 'dark=$dark body BR=$bbr != bg=$bbrBg');
          }
        }
        tester.view.reset();
      },
    );
  });
}
