import 'dart:io';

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
import 'package:mewhub/ui/work/work_composer.dart';
import 'package:mewhub/ui/work/work_drawer_panel.dart';
import 'package:mewhub/ui/work/work_header.dart';
import 'package:mewhub/ui/work/work_page.dart';
import 'package:mewhub/work/work.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<void> _frames(WidgetTester tester, [int count = 8]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

void _setSurface(WidgetTester tester, Size size) {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = size;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('WorkComposer layout, adaptive model chip & universal attach icon', () {
    Widget buildComposerApp({
      required String modelLabel,
      WorkReasoningEffort effort = WorkReasoningEffort.high,
      WorkExecutionTier tier = WorkExecutionTier.standard,
      String engineId = 'codex-appserver',
      bool showWorkspaceBar = true,
      bool isNoProject = false,
      String selectedWorkspaceId = 'ws-1',
      String selectedWorkspaceLabel = 'zakoai-infinite-canvas',
      bool showBranchSelector = true,
      String selectedBranch = 'main',
      List<WorkGitBranch> branches = const [
        WorkGitBranch(name: 'main', current: true),
        WorkGitBranch(name: 'feat/socks5-ui'),
      ],
      List<WorkQueuedMessage> cloudQueue = const [],
      List<WorkOutboxItem> outbox = const [],
      List<WorkComposerAttachment> attachments = const [],
      VoidCallback? onPickAttachment,
      VoidCallback? onPickModel,
      double textScale = 1.0,
    }) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: MewTheme.light(0),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(disableAnimations: true, textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: Scaffold(
        body: Align(
          alignment: Alignment.bottomCenter,
          child: WorkComposer(
            isRunning: cloudQueue.isNotEmpty,
            isOnline: true,
            approvalPolicy: WorkApprovalPolicy.ask,
            reasoningEffort: effort,
            executionTier: tier,
            engineId: engineId,
            modelLabel: modelLabel,
            onSend: (_) async {},
            onReasoningChanged: (_) {},
            onExecutionTierChanged: (_) {},
            onPickModel: onPickModel ?? () {},
            onPickAttachment: onPickAttachment,
            pendingAttachments: attachments,
            pendingOutbox: outbox,
            cloudQueue: cloudQueue,
            showWorkspaceBar: showWorkspaceBar,
            isNoProject: isNoProject,
            selectedWorkspaceId: selectedWorkspaceId,
            selectedWorkspaceLabel: selectedWorkspaceLabel,
            availableWorkspaces: [
              WorkWorkspaceInfo(
                id: selectedWorkspaceId,
                name: selectedWorkspaceLabel,
                path: '/workspace/$selectedWorkspaceLabel',
                isGitRepo: true,
                gitBranch: selectedBranch,
              ),
            ],
            onSelectWorkspace: (_) async {},
            showBranchSelector: showBranchSelector,
            selectedBranch: selectedBranch,
            availableBranches: branches,
            onSelectBranch: (_) async {},
          ),
        ),
      ),
    );

    testWidgets('model selector expands across available width without premature truncation on mobile width', (
      tester,
    ) async {
      I18n.apply(AppLang.zh);
      // Note: Flutter widget tests use Ahem (1em square glyphs, ~1.8x wider than Roboto/SF).
      // Verify at 390px that a long model selector uses ALL remaining horizontal space right up
      // to the send button (eliminating the old Flexible 3:2 dead gap), and verify a model fitting
      // within that reclaimed budget displays with zero ellipsis.
      _setSurface(tester, const Size(390, 844));

      await tester.pumpWidget(
        buildComposerApp(effort: WorkReasoningEffort.low, modelLabel: 'gpt-5.4-codex', onPickAttachment: () {}),
      );
      await _frames(tester);
      expect(tester.takeException(), isNull);

      final reasoningFinder = find.byKey(const ValueKey('work-composer-reasoning'));
      final modelChipFinder = find.byKey(const ValueKey('work-composer-model'));
      final sendFinder = find.byKey(const ValueKey('work-composer-send'));
      expect(modelChipFinder, findsOneWidget);
      expect(sendFinder, findsOneWidget);

      // Under the old Flexible(3)/Flexible(2) split, modelChip was capped at ~89px (40% of 224px),
      // leaving >40px of wasted empty space before the send button. Now it stretches right up to
      // the send button (only the 8px gap remains).
      final reasoningRect = tester.getRect(reasoningFinder);
      final modelRect = tester.getRect(modelChipFinder);
      final sendRect = tester.getRect(sendFinder);
      final gapToSend = sendRect.left - modelRect.right;
      expect(
        gapToSend,
        inInclusiveRange(6.0, 10.0),
        reason: 'Model selector must expand right up to the send button with tasteful spacing, not leave a wide gap',
      );
      expect(
        modelRect.width,
        greaterThan(115.0),
        reason: 'Model selector must reclaim unused reasoning pill width instead of capping at 40% (~89px)',
      );
      expect(reasoningRect.right, lessThan(modelRect.left));

      // Verify exact screenshot scenario: High effort + long model at 390px leaves ZERO dead gap before send button.
      await tester.pumpWidget(
        buildComposerApp(effort: WorkReasoningEffort.high, modelLabel: 'gpt-5.4-codex', onPickAttachment: () {}),
      );
      await _frames(tester);
      expect(tester.takeException(), isNull);
      final highModelRect = tester.getRect(modelChipFinder);
      final highSendRect = tester.getRect(sendFinder);
      expect(highSendRect.left - highModelRect.right, inInclusiveRange(6.0, 10.0));
      expect(highModelRect.width, greaterThan(115.0));

      // Verify a model name that exceeded the old ~89px Flexible(2) cap (6 Ahem glyphs = ~111px)
      // now fits inside the reclaimed ~120px width at 390px with zero ellipsis.
      await tester.pumpWidget(
        buildComposerApp(effort: WorkReasoningEffort.low, modelLabel: 'gpt-60', onPickAttachment: () {}),
      );
      await _frames(tester);
      expect(tester.takeException(), isNull);

      final fitTextFinder = find.descendant(of: modelChipFinder, matching: find.text('gpt-60'));
      expect(fitTextFinder, findsOneWidget);
      expect(tester.renderObject<RenderParagraph>(fitTextFinder).didExceedMaxLines, isFalse);

      // On 500px width, even full 'gpt-5.4-codex' fits in wide square Ahem glyphs with zero ellipsis.
      _setSurface(tester, const Size(500, 844));
      await tester.pumpWidget(buildComposerApp(modelLabel: 'gpt-5.4-codex', onPickAttachment: () {}));
      await _frames(tester);
      expect(tester.takeException(), isNull);
      final wideTextFinder = find.descendant(of: modelChipFinder, matching: find.text('gpt-5.4-codex'));
      expect(tester.renderObject<RenderParagraph>(wideTextFinder).didExceedMaxLines, isFalse);
    });

    testWidgets('2nd toolbar button uses universal attach_file_rounded icon and uniform circular geometry', (
      tester,
    ) async {
      I18n.apply(AppLang.zh);
      _setSurface(tester, const Size(390, 844));
      var attachTapped = 0;

      await tester.pumpWidget(buildComposerApp(modelLabel: 'claude-sonnet-4', onPickAttachment: () => attachTapped++));
      await _frames(tester);
      expect(tester.takeException(), isNull);

      final slashFinder = find.byKey(const ValueKey('work-composer-slash'));
      final attachFinder = find.byKey(const ValueKey('work-composer-attach'));
      final reasoningFinder = find.byKey(const ValueKey('work-composer-reasoning'));
      final modelFinder = find.byKey(const ValueKey('work-composer-model'));
      final sendFinder = find.byKey(const ValueKey('work-composer-send'));

      // Icon must be universal attachment (paperclip), NOT image-only add_photo_alternate.
      expect(find.descendant(of: attachFinder, matching: find.byIcon(Icons.attach_file_rounded)), findsOneWidget);
      expect(find.byIcon(Icons.add_photo_alternate_outlined), findsNothing);

      // Tooltip clearly describes both images and files.
      final tooltip = tester.widget<Tooltip>(find.descendant(of: attachFinder, matching: find.byType(Tooltip)));
      expect(tooltip.message, contains('图片'));
      expect(tooltip.message, contains('文件'));

      // Tapping invokes onPickAttachment.
      await tester.tap(attachFinder);
      await tester.pump();
      expect(attachTapped, 1);

      // Slash and Attach are true symmetric circles and all bottom controls are center-aligned vertically.
      final slashRect = tester.getRect(slashFinder);
      final attachRect = tester.getRect(attachFinder);
      final reasoningRect = tester.getRect(reasoningFinder);
      final modelRect = tester.getRect(modelFinder);
      final sendRect = tester.getRect(sendFinder);

      expect(slashRect.width, closeTo(slashRect.height, 0.01));
      expect(attachRect.width, closeTo(attachRect.height, 0.01));
      expect((slashRect.height - attachRect.height).abs(), lessThanOrEqualTo(0.5));
      expect((modelRect.height - reasoningRect.height).abs(), lessThanOrEqualTo(1.5));
      expect((slashRect.center.dy - attachRect.center.dy).abs(), lessThanOrEqualTo(0.5));
      expect((attachRect.center.dy - reasoningRect.center.dy).abs(), lessThanOrEqualTo(1.0));
      expect((reasoningRect.center.dy - modelRect.center.dy).abs(), lessThanOrEqualTo(1.0));
      expect((modelRect.center.dy - sendRect.center.dy).abs(), lessThanOrEqualTo(1.0));

      // Verify English tooltip mentions both image and file.
      I18n.apply(AppLang.en);
      await tester.pumpWidget(buildComposerApp(modelLabel: 'claude-sonnet-4', onPickAttachment: () {}));
      await _frames(tester);
      final enTooltip = tester.widget<Tooltip>(find.descendant(of: attachFinder, matching: find.byType(Tooltip)));
      expect(enTooltip.message?.toLowerCase(), contains('image'));
      expect(enTooltip.message?.toLowerCase(), contains('file'));
      I18n.apply(AppLang.zh);
    });

    testWidgets('context bar redistributes unused width between project and branch pills without truncation', (
      tester,
    ) async {
      I18n.apply(AppLang.zh);
      _setSurface(tester, const Size(390, 844));

      // Short project + long branch: under old Flexible(3)/Flexible(2), branch was capped at ~142px (40%),
      // prematurely truncating 'feat/socks5-ui' (~232px in Ahem) while 'api' left ~118px empty.
      await tester.pumpWidget(
        buildComposerApp(
          modelLabel: 'gpt-5.4-codex',
          selectedWorkspaceLabel: 'api',
          selectedBranch: 'feat/socks5-ui',
          branches: const [WorkGitBranch(name: 'feat/socks5-ui', current: true)],
          onPickAttachment: () {},
        ),
      );
      await _frames(tester);
      expect(tester.takeException(), isNull);

      final projectFinder = find.byKey(const ValueKey('work-composer-project'));
      final branchFinder = find.byKey(const ValueKey('work-composer-branch'));
      final projectRect = tester.getRect(projectFinder);
      final branchRect = tester.getRect(branchFinder);
      expect((projectRect.center.dy - branchRect.center.dy).abs(), lessThanOrEqualTo(0.5));
      expect((projectRect.height - branchRect.height).abs(), lessThanOrEqualTo(1.0));
      expect(branchRect.width, greaterThan(180.0));

      final branchParagraph = tester.renderObject<RenderParagraph>(
        find.descendant(of: branchFinder, matching: find.text('feat/socks5-ui')),
      );
      expect(branchParagraph.didExceedMaxLines, isFalse);

      // Long project + short branch: project reclaims unused branch width instead of capping at 60% (~212px).
      await tester.pumpWidget(
        buildComposerApp(
          modelLabel: 'gpt-5.4-codex',
          selectedWorkspaceLabel: 'zakoai-canvas1',
          selectedBranch: 'main',
          branches: const [WorkGitBranch(name: 'main', current: true)],
          onPickAttachment: () {},
        ),
      );
      await _frames(tester);
      expect(tester.takeException(), isNull);

      final projectRect2 = tester.getRect(projectFinder);
      expect(projectRect2.width, greaterThan(220.0));
      final projectParagraph = tester.renderObject<RenderParagraph>(
        find.descendant(of: projectFinder, matching: find.text('zakoai-canvas1')),
      );
      expect(projectParagraph.didExceedMaxLines, isFalse);
    });

    testWidgets('zero RenderFlex overflow at 360px (normal & 1.25x text scale) and 1280px with full composer state', (
      tester,
    ) async {
      I18n.apply(AppLang.zh);
      final queue = [
        const WorkQueuedMessage(
          queueId: 'q1',
          sessionId: 'sess-1',
          prompt: 'Follow-up refactoring task 1',
          position: 1,
        ),
        const WorkQueuedMessage(
          queueId: 'q2',
          sessionId: 'sess-1',
          prompt: 'Follow-up verification task 2',
          position: 2,
        ),
      ];
      final outbox = [
        const WorkOutboxItem(
          id: 'out-1',
          clientMsgId: 'o1',
          nodeId: 'node-1',
          sessionId: 'sess-1',
          kind: 'turn.send',
          payload: {'prompt': 'Offline queued prompt that is quite long for testing ellipsis'},
          createdAtMs: 1798729200000,
        ),
      ];
      const attachments = [
        WorkComposerAttachment(
          id: 'a1',
          filename: 'screenshot-layout-fix.png',
          remotePath: '/tmp/a.png',
          isImage: true,
        ),
        WorkComposerAttachment(id: 'a2', filename: 'server_logs.txt', remotePath: '/tmp/b.txt'),
      ];

      for (final scenario in [
        (size: const Size(360, 800), scale: 1.0),
        (size: const Size(360, 800), scale: 1.25),
        (size: const Size(1280, 800), scale: 1.0),
      ]) {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = scenario.size;
        await tester.pumpWidget(
          buildComposerApp(
            engineId: 'claude-code',
            effort: WorkReasoningEffort.high,
            tier: WorkExecutionTier.ultra,
            modelLabel: 'claude-sonnet-4-20250514-very-long-identifier',
            selectedWorkspaceLabel: 'zakoai-infinite-canvas-monorepo',
            selectedBranch: 'feature/very-long-branch-name-overflow-check',
            branches: const [WorkGitBranch(name: 'feature/very-long-branch-name-overflow-check', current: true)],
            cloudQueue: queue,
            outbox: outbox,
            attachments: attachments,
            onPickAttachment: () {},
            textScale: scenario.scale,
          ),
        );
        await _frames(tester);
        expect(
          tester.takeException(),
          isNull,
          reason: 'Expected zero overflow at ${scenario.size} with textScale=${scenario.scale}',
        );
      }
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
  });

  group('WorkHeader, WorkPage & WorkDrawerPanel positioning and overflow checks', () {
    late Directory root;
    late SettingsStore store;
    late AppDatabase db;
    late AppState app;
    late WorkAppState work;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('mewhub_work_composer_ui_');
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
      WorkDrawerPanel.resetPersistedStateForTest();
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
          await Future<void>.delayed(const Duration(milliseconds: 80));
        }
      }
    });

    Widget wrapWithWork(Widget child) => MultiProvider(
      providers: [
        ChangeNotifierProvider<SettingsStore>.value(value: store),
        ChangeNotifierProvider<AppState>.value(value: app),
        ChangeNotifierProvider<WorkAppState>.value(value: work),
        ChangeNotifierProvider(create: (_) => TtsService()),
      ],
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: MewTheme.light(0),
        routes: {
          '/settings/storage': (_) => const Scaffold(body: Text('storage-route')),
          '/work/nodes': (_) => const Scaffold(body: Text('nodes-route')),
          '/work/pair': (_) => const Scaffold(body: Text('pair-route')),
          '/work/github': (_) => const Scaffold(body: Text('github-route')),
        },
        builder: (context, appChild) =>
            MediaQuery(data: MediaQuery.of(context).copyWith(disableAnimations: true), child: appChild!),
        home: child,
      ),
    );

    testWidgets('WorkHeader has zero overflow at 360px & 1280px and adapts button sizing cleanly', (tester) async {
      for (final size in [const Size(360, 800), const Size(1280, 800)]) {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = size;
        await tester.pumpWidget(
          MaterialApp(
            theme: MewTheme.light(0),
            home: Scaffold(
              appBar: WorkHeader(
                title: 'Very Long Cloud Task Title That Must Ellipsize Cleanly',
                nodeName: 'cloud-dev-box-tokyo-01',
                engineLabel: 'Codex CLI',
                workspaceLabel: 'zakoai-infinite-canvas',
                gitBranch: 'feature/work-composer-layout-polish',
                connectionState: WorkConnectionState.connected,
                hasSession: true,
                inInspector: false,
                executionTier: WorkExecutionTier.ultra,
                activeAgentCount: 4,
                sidebarBadgeCount: 2,
                onDrawer: size.width < 900 ? () {} : null,
                onToggleSidebar: size.width >= 900 ? () {} : null,
                onToggleInspector: size.width >= 1080 ? () {} : null,
                onPickNode: (_) {},
                onContextTap: () {},
                onNewSession: () {},
                onMenu: (_) {},
              ),
              body: const SizedBox.shrink(),
            ),
          ),
        );
        await _frames(tester);
        expect(tester.takeException(), isNull, reason: 'WorkHeader overflowed at $size');

        final newBtnSize = tester.getSize(find.byKey(const ValueKey('work-header-new')));
        expect(newBtnSize.width, closeTo(size.width < 400 ? 36.0 : 39.0, 0.01));
        expect(newBtnSize.height, closeTo(newBtnSize.width, 0.01));
      }
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    testWidgets('WorkPage renders with zero overflow at 360px, 700px & 1280px and docked inspector clears WorkHeader', (
      tester,
    ) async {
      await tester.runAsync(() async {
        final node = WorkNode(
          id: 'node-ui-1',
          name: 'Cloud Dev Box Ultra',
          address: '127.0.0.1',
          port: 19443,
          spkiPin: 'fp-test',
          defaultWorkspace: '/workspace/zakoai-infinite-canvas',
          defaultModelRef: 'gpt-5.4-codex',
          defaultReasoningEffort: WorkReasoningEffort.high,
        );
        await work.saveNode(node);
        await work.createSession(
          nodeId: node.id,
          workspacePath: '/workspace/zakoai-infinite-canvas',
          title: 'Work UI Audit',
        );
      });
      work.setMode(AppWorkspaceMode.work);

      for (final size in [const Size(360, 800), const Size(700, 600), const Size(1280, 800)]) {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = size;
        await tester.pumpWidget(wrapWithWork(const WorkPage()));
        await _frames(tester);
        expect(tester.takeException(), isNull, reason: 'WorkPage overflowed at $size');

        // Verify telemetry bar pills have uniform height and vertical alignment.
        final policyRect = tester.getRect(find.byKey(const ValueKey('work-policy-pill')));
        final agentsRect = tester.getRect(find.byKey(const ValueKey('work-agents-pill')));
        final skillsRect = tester.getRect(find.byKey(const ValueKey('work-skills-pill')));
        expect(agentsRect.height, greaterThanOrEqualTo(30.0));
        expect((policyRect.center.dy - agentsRect.center.dy).abs(), lessThanOrEqualTo(1.5));
        expect((agentsRect.center.dy - skillsRect.center.dy).abs(), lessThanOrEqualTo(0.5));

        // On docked inspector layouts (700px landscape split & 1280px desktop), inspector tabs MUST sit below WorkHeader.
        if (size.width >= 600) {
          final headerRect = tester.getRect(find.byType(WorkHeader));
          final inspectorTabsRect = tester.getRect(find.byKey(const ValueKey('work-inspector-tabs')));
          expect(
            inspectorTabsRect.top,
            greaterThanOrEqualTo(headerRect.bottom),
            reason: 'Docked inspector tabs must not collide with WorkHeader at $size',
          );
        }
      }
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    testWidgets('WorkDrawerPanel aligns CTA row, search bar & footer with zero overflow on narrow 296px and 320px', (
      tester,
    ) async {
      await tester.runAsync(() async {
        final node = WorkNode(
          id: 'node-drawer-1',
          name: 'Tokyo Dev Node',
          address: '127.0.0.1',
          port: 19443,
          spkiPin: 'fp-test',
          defaultWorkspace: '/workspace/zakoai-infinite-canvas',
        );
        await work.saveNode(node);
      });

      for (final lang in [AppLang.zh, AppLang.en]) {
        I18n.apply(lang);
        for (final drawerWidth in [280.0, 304.0, 320.0, 390.0]) {
          tester.view.devicePixelRatio = 1.0;
          tester.view.physicalSize = Size(drawerWidth >= 390 ? 1280 : 400, 800);
          await tester.pumpWidget(
            wrapWithWork(
              Scaffold(
                body: SizedBox(
                  width: drawerWidth,
                  height: 800,
                  child: WorkDrawerPanel(embedded: drawerWidth >= 320, onClose: () {}),
                ),
              ),
            ),
          );
          await _frames(tester);
          expect(tester.takeException(), isNull, reason: 'WorkDrawerPanel overflowed at width=$drawerWidth lang=$lang');

          final newSessionRect = tester.getRect(find.byKey(const ValueKey('work-drawer-new-session')));
          final newProjectRect = tester.getRect(find.byKey(const ValueKey('work-drawer-new-project')));
          final refreshRect = tester.getRect(find.byKey(const ValueKey('work-drawer-refresh')));
          final searchRect = tester.getRect(find.byKey(const ValueKey('work-drawer-search')));
          expect((newSessionRect.width - newProjectRect.width).abs(), lessThanOrEqualTo(1.5));
          expect(newSessionRect.height, closeTo(36.0, 1.0));
          expect(newProjectRect.height, closeTo(36.0, 1.0));
          expect(
            (refreshRect.right - searchRect.right).abs(),
            lessThanOrEqualTo(1.5),
            reason: 'Trailing refresh button should align flush with search bar right edge at width=$drawerWidth',
          );

          // Footer GitHub pill, storage button, and node settings button align vertically.
          final githubRect = tester.getRect(find.byKey(const ValueKey('work-drawer-github-badge')));
          final storageRect = tester.getRect(find.byKey(const ValueKey('work-drawer-storage')));
          final settingsRect = tester.getRect(find.byKey(const ValueKey('work-drawer-node-settings')));
          expect((githubRect.center.dy - storageRect.center.dy).abs(), lessThanOrEqualTo(1.0));
          expect((storageRect.center.dy - settingsRect.center.dy).abs(), lessThanOrEqualTo(0.5));
        }
      }
      I18n.apply(AppLang.zh);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
  });
}
